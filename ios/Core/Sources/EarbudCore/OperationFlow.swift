import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A preselected switch is not permission to transmit. Only a confirmed
/// preference can start a session. Radio work never waits for these requests.
@MainActor public final class OperationFlow {
    public enum Step: String, Sendable {
        case open, choose, connect, inspect, hardware, ready, backup, archive, save, package, download,
            prepared, confirm, staging, first, second, verify, staged, committing, sent, reboot,
            complete, report, attachment
        case importing = "import"
        case switching = "switch"
    }
    public enum Outcome: String, Sendable { case start, ok, fail, cancel, pause, resume, leave, progress, wait }
    private struct Identity: Codable {
        let actor: String
        let expires: TimeInterval
        var pending: Session?
    }
    private struct Session: Codable {
        let run: String
        let started: TimeInterval
        var seq: Int
    }
    struct Event: Encodable {
        let actor: String
        let client = "ios"
        let code: String
        let ms, percent: Int
        let result, run: String
        let seq: Int
        let step, target: String
        let v = 1
    }
    // This marker has no user identifier and does not expire with a session.
    private static let disabled = Data("off-v1".utf8)
    public private(set) var needsConfirmation = true
    public var selected: Bool { needsConfirmation || identity != nil }
    private var identity: Identity?
    private var current: Session?
    private var last: Step?
    private var previous: Outcome?
    private var bucket = 0
    private var target = "none"
    private var finished = false
    private let store: (Data?) throws -> Void
    private let now: () -> TimeInterval
    private let deliver: (URLRequest) -> Void
    private static let lifetime: TimeInterval = 7 * 86400

    public var runID: String? {
        guard let identity, identity.expires > now() else { return nil }
        return current?.run
    }

    public convenience init(saved: Data?, reviewing: Bool, store: @escaping (Data?) throws -> Void) {
        self.init(
            saved: saved, reviewing: reviewing, store: store, now: { Date().timeIntervalSince1970 },
            deliver: { request in
                Task(priority: .utility) {
                    let response = HTTPStream.open(request, total: 8, limit: 128)
                    defer { response.cancel() }
                    do { for try await _ in response.events {} } catch {
                        // Best effort only. Never block or retry the device operation.
                    }
                }
            })
    }
    init(
        saved: Data?, reviewing: Bool, store: @escaping (Data?) throws -> Void,
        now: @escaping () -> TimeInterval, deliver: @escaping (URLRequest) -> Void
    ) {
        self.store = store
        self.now = now
        self.deliver = deliver
        guard let saved else { return }
        needsConfirmation = false
        if saved == Self.disabled { return }
        guard let pref = try? JSONDecoder().decode(Identity.self, from: saved),
            pref.expires > 0, pref.expires <= now() + Self.lifetime,
            allowedText(pref.actor, "^[a-f0-9]{32}$") != "-"
        else {
            allow(false)
            return
        }
        // Existing approved installations retain their choice but never reuse
        // an expired alias or tie the new alias to a prior pending flow.
        if pref.expires <= now() {
            allow(true)
            return
        }
        identity = pref
        if reviewing, let pending = pref.pending, pending.started <= now(),
            now() - pending.started < 86400, (1..<2048).contains(pending.seq),
            allowedText(pending.run, "^[a-f0-9]{32}$") != "-"
        {
            current = pending
        } else {
            self.identity?.pending = nil
            begin()
        }
        record(.open, .ok)
    }
    private static func random() -> String {
        UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }
    private func begin() {
        current = Session(run: Self.random(), started: now(), seq: 0)
        last = nil
        previous = nil
        bucket = 0
        target = "none"
        finished = false
    }
    public func allow(_ on: Bool) {
        identity = nil
        current = nil
        needsConfirmation = false
        guard on else {
            do { try store(Self.disabled) } catch { try? store(nil) }
            return
        }
        let pref = Identity(actor: Self.random(), expires: now() + Self.lifetime)
        do { try store(JSONEncoder().encode(pref)) } catch { return }
        identity = pref
        begin()
        record(.open, .ok)
    }

    public func record(
        _ step: Step, _ result: Outcome = .start, percent: Int = 0,
        target selected: Firmware? = nil, backupOnly: Bool = false, failure: SupportCase? = nil
    ) {
        if let identity, identity.expires <= now() {
            allow(true)
            if step == .open { return }
        }
        guard let identity else { return }
        let extra = step == .report || step == .attachment
        if finished && !extra {
            guard [.connect, .choose, .importing, .backup, .download].contains(step) else { return }
            begin()
        }
        guard var session = current, session.seq < 2048 else { return }
        if let selected {
            target = selected == .native ? "upgrade" : "rollback"
        } else if backupOnly {
            target = "backup"
        } else if step == .choose {
            target = "none"
        }
        if !extra && result != .leave {
            if last != step || result == .start { bucket = 0 }
            last = step
            previous = result
        }
        session.seq += 1
        current = session
        if (step == .complete || step == .save && target == "backup") && result == .ok { finished = true }
        if step == .sent || step == .reboot || finished || identity.pending != nil {
            self.identity?.pending = finished ? nil : session
            if let pref = self.identity { try? store(JSONEncoder().encode(pref)) }
        }
        let ms = Int(max(0, min(86_400_000, (now() - session.started) * 1000)))
        let event = Event(
            actor: identity.actor, code: failure?.report.issue ?? "-", ms: ms,
            percent: min(100, max(0, percent)), result: result.rawValue, run: session.run,
            seq: session.seq, step: step.rawValue, target: target)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let body = try? encoder.encode(event), body.count <= 512 else { return }
        var request = URLRequest(url: URL(string: "https://www.helious.xyz/pro3/api/flow")!, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/vnd.helious.pro3.ios-v1.flow+json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        deliver(request)
    }

    public func fail(_ failure: SupportCase) {
        guard let step = Step(rawValue: failure.report.step) else { return }
        record(step, .fail, percent: failure.report.percent, failure: failure)
    }
    public func progress(_ percent: Int) {
        guard identity != nil, let last, previous != .fail, percent / 25 > bucket, percent < 100 else { return }
        bucket = percent / 25
        record(last, .progress, percent: percent)
    }
    public func leave() {
        if let last, !finished { record(last, .leave) }
    }
}
