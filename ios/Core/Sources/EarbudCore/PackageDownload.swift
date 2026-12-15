import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Fixed vocabulary for both local progress and the optional failure report.
public struct DownloadProgress: Sendable, Encodable {
    public internal(set) var bytes = 0
    public internal(set) var tries = 0
    public internal(set) var resumes = 0
    public internal(set) var ms = 0
    public internal(set) var idle = 0
    public internal(set) var status = 0
    public internal(set) var reason = "-"
    public internal(set) var retryIn = 0
    public internal(set) var speed = 0
    public internal(set) var verified = false
    enum CodingKeys: String, CodingKey { case bytes, tries, resumes, ms, idle, status, reason }
    public var fraction: Double {
        verified ? 1 : min(0.99, Double(bytes) / Double(Firmware.fileSize))
    }
}

/// One instance per target per live connection. No temporary files and no radio operations.
@MainActor public final class PackageDownload {
    public let target: Firmware
    public private(set) var progress = DownloadProgress()
    public var retainedBytes: Int { prefix.count }
    private var prefix = Data()
    private var validator: String?
    private var busy = false
    private let open: HTTPStream.Open
    private let pause: (Int) async throws -> Void
    private static let delays = [2, 5, 10]
    private static let transient = [408, 425, 429, 500, 502, 503, 504]
    private var started = Date()
    private var lastByte = Date()
    private var lastUpdate = Date.distantPast
    private var received = 0

    public convenience init(_ target: Firmware) {
        self.init(target, open: HTTPStream.open) { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        }
    }
    init(_ target: Firmware, open: @escaping HTTPStream.Open, pause: @escaping (Int) async throws -> Void) {
        self.target = target
        self.open = open
        self.pause = pause
    }
    public static func fetch(_ target: Firmware) async throws -> Data {
        try await PackageDownload(target).fetch()
    }

    private struct Failure: Error {
        let reason: String
        let retry: Int?
        init(_ reason: String, retry: Int? = nil) {
            self.reason = reason
            self.retry = retry
        }
    }
    private func clear() {
        prefix = Data()
        validator = nil
    }
    private func tick() {
        let now = Date()
        progress.bytes = prefix.count
        progress.ms = max(0, min(86_400_000, Int(now.timeIntervalSince(started) * 1000)))
        progress.idle = max(0, min(progress.ms, Int(now.timeIntervalSince(lastByte) * 1000)))
        progress.speed = received * 1000 / max(1000, progress.ms)
        lastUpdate = now
    }
    private func accept(_ http: HTTPURLResponse) throws {
        guard http.url == target.url else { throw Failure("url") }
        progress.status = http.statusCode
        if Self.transient.contains(http.statusCode) {
            let after = http.value(forHTTPHeaderField: "Retry-After").map { Int($0) ?? 61 } ?? 0
            throw Failure("http", retry: (0...60).contains(after) ? after : nil)
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            throw Failure(http.statusCode == 416 ? "range" : "http")
        }
        let tag = http.value(forHTTPHeaderField: "ETag").flatMap { value -> String? in
            guard value.utf8.count <= 128, value.hasPrefix("\""), value.hasSuffix("\""),
                value.utf8.allSatisfy({ (33...126).contains($0) })
            else { return nil }
            return value
        }
        let range = http.value(forHTTPHeaderField: "Content-Range")
        if http.statusCode == 200 {
            // A server ignoring Range (or a new validator) returns the entire file.
            guard range == nil else { throw Failure("range") }
            clear()
            validator = tag
        } else {
            guard !prefix.isEmpty,
                range == "bytes \(prefix.count)-\(Firmware.fileSize - 1)/\(Firmware.fileSize)",
                validator == nil || validator == tag
            else { throw Failure("range") }
            progress.resumes += 1
            validator = tag
        }
        guard http.expectedContentLength == Int64(Firmware.fileSize - prefix.count),
            (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
        else { throw Failure("length") }
    }

    private func attempt(_ update: (DownloadProgress) -> Void) async throws {
        var request = URLRequest(url: target.url, timeoutInterval: 180)
        #if os(iOS)
        request.allowsCellularAccess = false
        #endif
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !prefix.isEmpty {
            request.setValue("bytes=\(prefix.count)-", forHTTPHeaderField: "Range")
            request.setValue(validator, forHTTPHeaderField: "If-Range")
        }
        let stream = open(request, nil, Firmware.fileSize)
        defer { stream.cancel() }
        var accepted = false
        for try await event in stream.events {
            try Task.checkCancellation()
            switch event {
            case .response(let http):
                guard !accepted else { throw Failure("range") }
                try accept(http)
                accepted = true
                lastByte = Date()
            case .data(let data):
                guard accepted, data.count <= Firmware.fileSize - prefix.count else { throw Failure("length") }
                prefix.append(data)
                received += data.count
                lastByte = Date()
                if lastByte.timeIntervalSince(lastUpdate) >= 0.15 {
                    tick()
                    update(progress)
                }
            case .sent: break
            }
        }
        try Task.checkCancellation()
        guard accepted, prefix.count == Firmware.fileSize else { throw Failure("short", retry: 0) }
        do { try target.verify(prefix) } catch { throw Failure("content") }
    }

    public func fetch(progress update: (DownloadProgress) -> Void = { _ in }) async throws -> Data {
        try require(!busy, "固件正在下载。")
        busy = true
        defer { busy = false }
        if prefix.count == Firmware.fileSize { clear() }
        started = Date()
        received = 0
        progress = DownloadProgress()
        while true {
            try Task.checkCancellation()
            progress.tries += 1
            progress.status = 0
            progress.retryIn = 0
            progress.reason = "-"
            lastByte = Date()
            tick()
            update(progress)
            do {
                try await attempt(update)
                progress.verified = true
                tick()
                update(progress)
                let file = prefix
                clear()
                return file
            } catch {
                try Task.checkCancellation()
                let failure: Failure
                if let local = error as? Failure {
                    failure = local
                } else if let network = error as? URLError {
                    switch network.code {
                    case .timedOut: failure = Failure("idle", retry: 0)
                    case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                        .cannotConnectToHost, .dnsLookupFailed, .resourceUnavailable:
                        failure = Failure("network", retry: 0)
                    case .dataLengthExceedsMaximum: failure = Failure("length")
                    default: failure = Failure("network")
                    }
                } else {
                    failure = Failure("network")
                }
                tick()
                progress.reason = failure.reason
                let invalid = ["url", "length", "range", "content"].contains(failure.reason)
                if invalid || prefix.count == Firmware.fileSize { clear() }
                guard let delay = failure.retry, progress.tries <= Self.delays.count else {
                    update(progress)
                    throw WorkflowError(
                        invalid
                            ? "成品包校验未通过，已丢弃下载数据。没有写入耳机。"
                            : "下载中断，请检查网络。备份已保留，没有写入耳机。")
                }
                progress.retryIn = max(Self.delays[progress.tries - 1], delay)
                update(progress)
                try await pause(progress.retryIn)
            }
        }
    }
}
