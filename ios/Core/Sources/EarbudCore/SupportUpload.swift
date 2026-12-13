import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Created only by the explicit submit action. A button retry uses the exact
/// same ticket, contact and diagnostic bytes, including after a lost receipt.
@MainActor public final class SupportUpload {
    public enum Status: Equatable, Sendable {
        case sendingReport
        case sendingProgram(Double)
        case complete
    }
    public private(set) var received = false
    public private(set) var complete = false
    public private(set) var sending = false
    private let open: HTTPStream.Open
    private let form: Data
    private let ticket: String
    private let file: Data?
    private let checksum: String?
    static let reportURL = URL(string: "https://www.helious.xyz/pro3/api/report")!
    static let programURL = URL(string: "https://www.helious.xyz/pro3/api/firmware")!
    static let reportType = "application/vnd.helious.pro3.ios-v1+json"
    static let programType = "application/vnd.helious.pro3.ios-v1.program"

    public convenience init(
        _ failure: SupportCase, contact: String, includeProgram: Bool = false, flow: OperationFlow? = nil
    ) throws {
        try self.init(
            failure, contact: contact, includeProgram: includeProgram, run: flow?.runID, open: HTTPStream.open)
    }

    init(
        _ failure: SupportCase, contact: String, includeProgram: Bool, run: String? = nil,
        open: @escaping HTTPStream.Open
    ) throws {
        let trimmed = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        try require(SupportCase.validContact(trimmed), "请填写可用的微信号、手机号或邮箱。")
        try require(!includeProgram || failure.program != nil, "本次没有可核验的程序固件。")
        var random = SystemRandomNumberGenerator()
        let token = hexString((0..<32).map { _ in UInt8.random(in: 0...255, using: &random) })
        var request = SupportForm(contact: trimmed, ticket: token, report: failure.report)
        if run != request.report.extra.run { request.report.extra.run = nil }
        request.report.extra.consent = includeProgram ? "program-v1" : "none"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(request)
        try require(encoded.count <= 8192, "报告大小异常，未发送。")
        self.open = open
        ticket = token
        form = encoded
        file = includeProgram ? failure.program : nil
        checksum = file.map(digest)
    }

    public func send(progress: (Status) -> Void = { _ in }) async throws {
        try require(!sending && !complete, "反馈已提交或正在上传。")
        sending = true
        defer { sending = false }
        try Task.checkCancellation()
        if !received {
            progress(.sendingReport)
            let data = try await post(form, program: false, progress: progress)
            let expected = file == nil ? #"{"received":true}"# : #"{"received":true,"firmware":"ready"}"#
            try require(data == Data(expected.utf8), "没有收到有效的报告回执。")
            received = true
        }
        if let file, let checksum {
            try Task.checkCancellation()
            progress(.sendingProgram(0))
            let body = Data(ticket.utf8) + file
            let data = try await post(body, program: true, progress: progress)
            let expected = #"{"firmware":"verified","bytes":\#(file.count),"sha256":"\#(checksum)"}"#
            try require(data == Data(expected.utf8), "没有收到匹配的程序固件回执。")
        }
        complete = true
        progress(.complete)
    }

    private func post(_ bytes: Data, program: Bool, progress: (Status) -> Void) async throws -> Data {
        try Task.checkCancellation()
        let url = program ? Self.programURL : Self.reportURL
        let timeout: TimeInterval = program ? 1200 : 90
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = bytes
        request.setValue(program ? Self.programType : Self.reportType, forHTTPHeaderField: "Content-Type")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let stream = open(request, timeout, 512)
        defer { stream.cancel() }
        var accepted = false
        var body = Data()
        for try await event in stream.events {
            try Task.checkCancellation()
            switch event {
            case .response(let http):
                try require(
                    !accepted && http.url == url && http.statusCode == 201
                        && http.mimeType == "application/json", "服务未确认收到，请稍后再试。")
                accepted = true
            case .data(let data):
                try require(accepted && data.count <= 512 - body.count, "回执异常。")
                body.append(data)
            case .sent(let n):
                if program {
                    progress(.sendingProgram(min(0.99, max(0, Double(n) / Double(bytes.count)))))
                }
            }
        }
        try Task.checkCancellation()
        try require(accepted, "未收到上传回执。")
        return body
    }
}
