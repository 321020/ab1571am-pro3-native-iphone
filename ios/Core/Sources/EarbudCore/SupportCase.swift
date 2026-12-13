import Foundation

/// The optional program buffer is kept outside the JSON model, even if the user
/// opted in. Only the separate attachment request has access to it.
public struct SupportCase: Identifiable, Sendable {
    public let id = UUID()
    let report: DiagnosticReport
    let program: Data?
    public var programBytes: Int { program?.count ?? 0 }

    public init(
        stage: FailureStage, message: String, evidence: SupportEvidence,
        target: Firmware?, fraction: Double, seconds: TimeInterval,
        fast: Bool?, rechecking: Bool = false, transfer: DownloadProgress? = nil, run: String? = nil
    ) {
        let failure = stage.classify(message)
        let duration = Int(min(86400, max(0, seconds)))
        let app = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let number = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        let writing = [.staging, .staged, .committing, .sent].contains(stage)
        let mode =
            rechecking
            ? "resume"
            : fast.map {
                writing ? ($0 ? "active" : "background") : ($0 ? "fast" : "full")
            } ?? "none"
        let download = transfer.flatMap { $0.tries > 0 ? $0 : nil }
        let detail = IOSObservation(
            app: allowedText(app + "/" + number, #"^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/[0-9]{1,10}$"#),
            reason: failure.reason, role: evidence.role, offset: evidence.offset)
        report = DiagnosticReport(
            issue: failure.issue, step: stage.rawValue, mode: mode,
            target: target.map { $0 == .native ? "upgrade" : "rollback" } ?? "none",
            percent: Int(min(1, max(0, fraction)) * 100), seconds: duration, zip: evidence.zip,
            model: evidence.model, version: evidence.version, build: evidence.build, sdk: evidence.sdk,
            sample: evidence.sample, binding: evidence.binding, command: evidence.last,
            a: evidence.ears[0], b: evidence.ears[1],
            trace: [Point(step: "start", s: 0), Point(step: stage.rawValue, s: duration)],
            extra: Extra(
                routes: evidence.routes, match: evidence.match, info: evidence.info, transfer: download,
                run: run.flatMap { allowedText($0, "^[a-f0-9]{32}$") == "-" ? nil : $0 }),
            ios: detail)
        program = evidence.attachment
    }

    public static func validContact(_ text: String) -> Bool {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...120).contains(s.utf8.count) else { return false }
        let direct = #"^(1[3-9][0-9]{9}|\+[1-9][0-9]{6,14}|[A-Za-z][A-Za-z0-9_-]{5,19})$"#
        let mail =
            #"^[A-Za-z0-9_+%-]+(\.[A-Za-z0-9_+%-]+)*@[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*\.[A-Za-z]{2,24}$"#
        if allowedText(s, direct) != "-" { return true }
        guard let sep = s.firstIndex(of: "@"), s[..<sep].utf8.count <= 64 else { return false }
        return allowedText(s, mail) != "-"
    }
}

struct SupportForm: Encodable {
    let v = 3
    let contact: String
    let ticket: String
    var report: DiagnosticReport
}
struct Point: Encodable, Sendable {
    let step: String
    let s: Int
}
struct IOSObservation: Encodable, Sendable {
    let app, reason: String
    let role, offset: Int
}
struct Extra: Encodable, Sendable {
    var consent = "none"
    let connection = "-"
    let routes: Int
    let relation = ["-", "-"]
    let retired = [[-1, -1], [-1, -1]]
    let match: String
    let info: [String]
    let transfer: DownloadProgress?
    var run: String?
}
struct DiagnosticReport: Encodable, Sendable {
    let v = 1
    let web = 14  // Shared diagnostic schema revision, not an app version.
    let source = "ios"
    let platform = "ios"
    let browser = "other"
    let issue, step, mode, target: String
    let percent, seconds: Int
    let zip: Bool
    let model, version, build, sdk, sample, binding, command: String
    let a, b: SupportEar
    let trace: [Point]
    var extra: Extra
    let ios: IOSObservation
}
