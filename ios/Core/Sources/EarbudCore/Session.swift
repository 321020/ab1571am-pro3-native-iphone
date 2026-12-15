import Foundation

/// Only these two fields survive a submit with an uncertain outcome.
/// Persisted by the app in a protected, non-backed-up file before sending.
public struct PendingInstallation: Codable, Equatable, Sendable {
    public let target: Firmware
    let pair: String
    private let online: Bool?
    public var isUpdate: Bool { online == true }
    public var identified: Bool { pair != "-" }
    init(target: Firmware, bindings: [String], update: Bool = false) {
        self.target = target
        self.online = update ? true : nil
        pair = update && bindings.isEmpty ? "-" : digest(Data(bindings.sorted().joined().utf8))
    }
}

@MainActor public final class EarbudSession {
    public enum Step: Equatable {
        case connected, inspected, backedUp, exported, prepared, writing, staged, submitted, verified, closed
    }
    public private(set) var step: Step = .connected
    public private(set) var inspection: Inspection?
    public private(set) var archive: Data?
    public var isRechecking: Bool { installation?.alreadyStaged == true }
    public var usesActive: Bool { installation?.fast == true }
    public var target: Firmware? { installation?.target }
    public var featureAdvice: String? {
        guard step == .prepared, let target, target != .original, let snapshot else { return nil }
        return FeaturePreferences.advice(snapshot.features, for: target)
    }
    public var support: SupportEvidence { wire.support }
    private let wire: Wire
    private var snapshot: Snapshot?
    private var installation: Installation?
    private var running = false

    public init(link: EarbudLink) {
        wire = Wire(link) { ms in try await Task.sleep(nanoseconds: ms * 1_000_000) }
    }
    init(testLink: EarbudLink, pause: @escaping (UInt64) async throws -> Void) {
        wire = Wire(testLink, pause: pause)
    }

    public func close() {
        step = .closed
        wire.link.close()
        snapshot = nil
        installation = nil
        archive = nil
    }

    private func begin(_ allowed: [Step]) throws {
        try Task.checkCancellation()
        try require(!running && wire.link.connected && allowed.contains(step), "当前连接已失效或操作顺序错误。")
        running = true
    }
    private func checkLive() throws {
        try Task.checkCancellation()
        try require(wire.link.connected && step != .closed, "检测已中断。")
    }
    private func matchLive(_ keys: [String], _ peer: [UInt8]) async throws {
        let observed = try await wire.binding(peer)
        wire.support.match = keys.count == 2 && observed == keys.sorted() ? "-" : "changed"
        try require(keys.count == 2 && observed == keys.sorted(), "备份与实际连接的两耳不一致，请检查设备。")
    }

    @discardableResult public func inspect(online: Bool = false, progress: OperationProgress = { _, _ in }) async throws -> Inspection
    {
        try begin([.connected])
        defer { running = false }
        do {
            let info = try await wire.inspect(progress, online: online)
            try checkLive()
            inspection = info
            step = .inspected
            return info
        } catch {
            close()
            throw error
        }
    }

    /// This check never opens an update session, creates a backup or selects an install target.
    public func diagnose(progress: OperationProgress = { _, _ in }) async throws -> PairDiagnostic {
        try begin([.inspected])
        defer { running = false }
        guard let info = inspection else { throw WorkflowError("请先检测双耳。") }
        try info.eligible(for: nil)
        do {
            let before = try await wire.inspect()
            try before.eligible(for: nil)
            try require(before.sameAs(info), "连接或固件已变化。")
            let settings = try await wire.verifiedSettings(peer: info.peer) { index, fraction in
                progress(index == 0 ? "只读检查连接耳配置" : "只读检查另一耳配置",
                    (Double(index) + fraction) / 2)
            }
            let after = try await wire.inspect()
            try checkLive()
            try require(before.sameAs(after), "检查中耳机或连接角色发生变化。")
            try after.eligible(for: nil)
            inspection = after
            let bindings = settings.compactMap { $0.binding }
            return PairDiagnostic(source: "已连接的双耳", hash: after.hash, hardwareMatches: after.hardwareMatches,
                bindings: bindings, features: settings.map { $0.features })
        } catch {
            close()
            throw error
        }
    }

    public func match(_ reference: BackupReference) async throws {
        try begin([.inspected, .backedUp, .exported])
        defer { running = false }
        guard let info = inspection, let target = reference.target else { throw WorkflowError("这份 ZIP 只能留档。") }
        try info.eligible(for: target)
        try await matchLive(reference.bindings, info.peer)
    }

    /// Always capture the currently connected pair, even when restoring from a ZIP.
    @discardableResult public func backup(progress: OperationProgress = { _, _ in }) async throws -> Data {
        try begin([.inspected])
        defer { running = false }
        guard let info = inspection else { throw WorkflowError("请先检测双耳。") }
        try info.eligible(for: nil)
        do {
            let initial = try await wire.inspect()
            try require(info.sameAs(initial), "设备或固件已变化，请重新连接。")
            let pair = try await wire.capture(initial, progress: progress)
            progress("核对镜像并生成备份", 1)
            let zip = try await Task.detached(priority: .userInitiated) { try LocalArchive.encode(pair) }.value
            try checkLive()
            let end = try await wire.inspect()
            try require(initial.sameAs(end), "备份期间耳机发生变化，未生成备份。")
            try checkLive()
            inspection = end
            archive = zip
            snapshot = pair
            wire.support.capture(pair)
            step = .backedUp
            return zip
        } catch {
            close()
            throw error
        }
    }

    /// The caller only reports success after the system file exporter completes.
    public func confirmExport(of data: Data) throws {
        try require(
            step == .backedUp && !running && archive == data && !data.isEmpty && wire.link.connected,
            "请先将本次完整备份保存到文件。")
        step = .exported
    }

    public func prepareUpdate(_ file: Data, offer: UpdateOffer) async throws {
        try begin([.inspected])
        defer { running = false }
        guard let initial = inspection, initial.online,
              offer.lookupVersion == UpdateOffer.lookup(initial.versions), !offer.current
        else { throw WorkflowError("请重新查询双耳更新。") }
        let current = try await wire.inspect(online: true)
        try require(current.sameAs(initial), "下载后耳机信息发生变化，请重新查询。")
        try current.updateReady()
        let first = try await wire.region(0, Flash.storage)
        let second = try await wire.region(1, Flash.storage)
        let stored = first == Firmware.popup.packageHash && second == first
        let blank = digest(Data(repeating: 255, count: Flash.storage.count))
        try require(stored || (first == blank && second == blank), "暂存区有未完成或不同的内容，请先核实。")
        // This read is only for identifying the pair after a reboot.
        let ids = (try? await wire.binding(current.peer)) ?? []
        try checkLive()
        let plan = try Installation(update: file, source: current, stored: stored, bindings: ids)
        try await wire.verifySplitReads(current)
        try checkLive()
        inspection = current
        installation = plan
        step = .prepared
    }

    public func prepare(_ target: Firmware, package: Data, restoring reference: BackupReference? = nil)
        async throws
    {
        try begin([.exported])
        defer { running = false }
        guard let info = inspection, let snapshot else { throw WorkflowError("请先备份本次连接的双耳。") }
        let plan = try await Task.detached(priority: .userInitiated) {
            try Installation(package, target: target, snapshot: snapshot, source: info, restore: reference)
        }.value
        try checkLive()
        try await matchLive(plan.bindings, info.peer)
        // The first TestFlight pass can stop at preparation without ever
        // starting an OTA session. Recheck the same link on explicit approval.
        try await wire.verifySplitReads(info)
        try checkLive()
        installation = plan
        step = .prepared
    }

    /// User may return to target selection before staging. No radio writes here.
    public func deselect() {
        if !running && step == .prepared {
            installation = nil
            step = inspection?.online == true ? .inspected : .exported
        }
    }

    public func stage(
        confirmed target: Firmware, foreground: @escaping @MainActor () -> Bool,
        progress: OperationProgress = { _, _ in }
    ) async throws {
        try begin([.prepared])
        defer { running = false }
        guard let plan = installation, let before = inspection, plan.target == target,
            foreground()
        else { throw WorkflowError("目标或前台状态已变化，尚未写入。") }
        do {
            progress("复查双耳及分段通信", 0)
            let current = try await wire.inspect(online: before.online)
            try require(current.sameAs(before), "连接耳、硬件或固件已变化。")
            if before.online {
                try current.updateReady()
            } else {
                guard let snapshot else { throw WorkflowError("缺少本次备份。") }
                try current.eligible(for: target)
                _ = try await wire.continuity(
                    current, expected: snapshot.continuity, beforeStage: true, snapshotKeys: snapshot.orderedBindings)
            }
            try checkLive()
            step = .writing
            try await wire.programPair(plan, source: current, foreground: foreground, progress: progress)
            try checkLive()
            step = .staged
        } catch {
            close()
            throw error
        }
    }

    public func keepAlive() async throws {
        try begin([.staged])
        defer { running = false }
        do { try await wire.expect(0x1c1b, [1, 1], [1, 1]) } catch {
            close()
            throw error
        }
    }

    /// Commit is consumed on entry, never automatically retransmitted after a
    /// lost ACK. The callback must write the durable intent synchronously.
    public func install(confirmed target: Firmware, beforeSend: (PendingInstallation) throws -> Void)
        async throws
    {
        try begin([.staged])
        defer { running = false }
        guard let plan = installation, plan.target == target else { throw WorkflowError("与暂存目标不同。") }
        step = .submitted
        do {
            try await wire.ready(plan)
            let levels = try await wire.charge(session: true)
            let online = inspection?.online == true
            try require(levels.allSatisfy { $0 >= (online ? 21 : 60) }, "双耳电量不足，未发送安装指令。")
            try checkLive()
            try beforeSend(PendingInstallation(target: target, bindings: plan.bindings, update: online))
            try await wire.expect(0x1c11, [], [], ack: true)
        } catch {
            close()
            throw error
        }
    }

    public func verify(_ pending: PendingInstallation) async throws {
        try begin([.inspected])
        defer { running = false }
        guard let info = inspection else { throw WorkflowError("缺少检测结果。") }
        try require(pending.isUpdate == info.online, "请通过原升级入口复核。")
        if pending.identified {
            let observed = try await wire.binding(info.peer)
            try require(
                PendingInstallation(target: pending.target, bindings: observed, update: pending.isUpdate) == pending,
                "这不是上次提交安装的两耳。请连接原设备复核。")
        }
        let matches = info.online ? info.hashes.allSatisfy { $0 == pending.target.runningHash }
            : info.hardwareMatches && info.hash == pending.target.runningHash
        try require(
            matches && info.states == [0x101, 0x101],
            "双耳未同时确认目标主控及安装完成状态。请勿重复提交。")
        try checkLive()
        step = .verified
    }
}
