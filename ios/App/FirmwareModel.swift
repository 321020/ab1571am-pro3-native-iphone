import EarbudCore
import SwiftUI

@MainActor
final class FirmwareModel: ObservableObject {
    enum Phase: Equatable {
        case idle, search, check, connected, backup, export, download, prepared, writing, staged, commit
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var choices = [BluetoothProbe.Choice]()
    @Published private(set) var status = "先在 iPhone 的蓝牙设置中连接双耳。"
    @Published private(set) var issue: String?
    @Published private(set) var info: Inspection?
    @Published private(set) var sample = false
    @Published private(set) var target: Firmware?
    @Published private(set) var pending: PendingInstallation?
    @Published private(set) var completed: Firmware?
    @Published private(set) var reference: BackupReference?
    @Published private(set) var saved = false
    @Published private(set) var progress = 0.0
    @Published private(set) var started = Date()
    @Published private(set) var pinging = false
    @Published private(set) var journalError = false
    private var radio: BluetoothProbe?
    private var session: EarbudSession?
    private var task: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var priorIdle: Bool?
    private var generation = UUID()
    var foreground = true

    var report: Report? { sample ? .sample : info?.report }
    var backupData: Data? { session?.archive }
    var featureAdvice: String? { session?.featureAdvice }
    var rechecking: Bool { session?.isRechecking == true }
    var locked: Bool { [.writing, .staged, .commit].contains(phase) }
    var working: Bool { [.search, .check, .backup, .download, .writing, .commit].contains(phase) }
    var allowsImport: Bool {
        if phase == .idle { return !sample && !journalError && pending == nil }
        return phase == .connected && !saved && info?.installationIssue == nil
    }
    private var intervalStart: (date: Date, fraction: Double)?
    @Published private(set) var estimate: (minutes: Int, updated: Date)?
    var maySelect: Bool {
        if phase == .idle { return !sample && pending == nil && !journalError }
        return (phase == .connected || phase == .prepared) && info?.installationIssue == nil
    }
    var mayStop: Bool { phase != .idle && !locked }
    var canExport: Bool { phase == .export && backupData != nil }
    var usesActive: Bool { session?.usesActive == true }
    var installTime: String {
        if rechecking { return "两耳已暂存相同成品包，只复核已有内容。" }
        if info?.fast == false { return "此固件需逐页读取并分批写入。网页参考用时 35–40 分钟。" }
        return "自动快速备份和写入。网页参考用时 10–15 分钟，iPhone 以实际进度为准。"
    }

    init() { reloadReceipt() }
    private func reloadReceipt() {
        do {
            pending = try ReceiptStore.load()
            journalError = false
            if pending != nil { status = "请等待耳机重启并重新连接，然后复核安装。" }
        } catch {
            journalError = true
            issue = "本机存在无法读取的安装记录。请解锁 iPhone 后重新打开，切勿重复安装。"
        }
    }

    private func display(_ text: String, _ fraction: Double) {
        let linear = (phase == .backup && info?.fast == false) || (phase == .writing && !rechecking)
        if !linear || fraction <= 0 || fraction == 0.5 || fraction >= 1 {
            intervalStart = nil
            estimate = nil
        } else if let base = intervalStart, (base.fraction < 0.5) == (fraction < 0.5) {
            let duration = Date().timeIntervalSince(base.date)
            let end = fraction < 0.5 ? 0.5 : 1.0
            if duration >= 12 && fraction > base.fraction {
                let seconds = duration * (end - fraction) / (fraction - base.fraction)
                if seconds.isFinite && seconds > 0 && seconds < 36000 {
                    estimate = (Int(ceil(seconds / 60)), Date())
                }
            }
        } else {
            intervalStart = (Date(), fraction)
            estimate = nil
        }
        status = text
        progress = min(1, max(0, fraction))
    }
    private func transition(_ value: Phase, _ text: String) {
        phase = value
        started = Date()
        display(text, 0)
        let keep = working || locked
        if keep {
            if priorIdle == nil { priorIdle = UIApplication.shared.isIdleTimerDisabled }
            UIApplication.shared.isIdleTimerDisabled = true
        } else if let priorIdle {
            UIApplication.shared.isIdleTimerDisabled = priorIdle
            self.priorIdle = nil
        }
    }

    private func stopLink(_ text: String, clearInfo: Bool = true) {
        generation = UUID()
        task?.cancel()
        task = nil
        heartbeat?.cancel()
        heartbeat = nil
        pinging = false
        session?.close()
        session = nil
        radio?.close()
        radio = nil
        choices = []
        reference = nil
        target = nil
        saved = false
        if clearInfo { info = nil }
        transition(.idle, text)
    }
    private func problem(_ text: String) {
        let caution = locked
        stopLink("已断开检测连接。")
        reloadReceipt()
        if journalError { return }
        if pending != nil {
            issue = text + " 安装结果尚未确认。只可重连复核，切勿重复提交。"
        } else if caution {
            issue = text + " 请保留备份，重新检查双耳状态，切勿重复写入。"
        } else {
            issue = text
        }
    }
    private func perform(_ next: Phase, _ title: String, action: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        issue = nil
        transition(next, title)
        let id = generation
        task = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == id { self.task = nil } }
            do { try await action() } catch {
                guard self.generation == id else { return }
                self.problem(error.localizedDescription)
            }
        }
    }
    func cancel() {
        guard mayStop else { return }
        stopLink("已断开连接，未提交安装。")
        issue = nil
        reloadReceipt()
    }
    func scene(_ phase: ScenePhase) {
        foreground = phase == .active
        if phase == .background && self.phase != .idle {
            if locked { problem("应用已进入后台，通信停止。") } else { cancel() }
        }
    }

    func showSample() {
        guard phase == .idle && pending == nil else { return }
        issue = nil
        completed = nil
        info = nil
        sample.toggle()
    }
    func find() {
        guard phase == .idle, foreground else { return }
        issue = nil
        info = nil
        sample = false
        completed = nil
        reloadReceipt()
        guard !journalError else { return }
        let link = BluetoothProbe()
        radio = link
        let id = generation
        link.status = { [weak self] text in
            guard let self, self.generation == id else { return }
            self.status = text
            self.choices = []
        }
        link.candidates = { [weak self] items in
            guard let self, self.generation == id else { return }
            self.choices = items
            self.status = items.isEmpty ? "正在查找已连接耳机的诊断服务" : "选择要检查的耳机"
        }
        link.stopped = { [weak self] text in
            guard let self, self.generation == id else { return }
            self.problem(text)
        }
        link.ready = { [weak self, weak link] in
            guard let self, let link, self.generation == id else { return }
            self.check(link)
        }
        transition(.search, "等待蓝牙授权")
        link.start()
    }
    func select(_ id: UUID) {
        guard phase == .search, choices.contains(where: { $0.id == id }) else { return }
        choices = []
        radio?.select(id)
    }
    private func check(_ link: BluetoothProbe) {
        let s = EarbudSession(link: link)
        session = s
        perform(.check, "正在检测双耳") { [self] in
            let result = try await s.inspect(progress: display)
            try Task.checkCancellation()
            info = result
            if result.current == target || result.installationIssue != nil {
                target = nil
                reference = nil
            }
            if let receipt = pending {
                try await s.verify(receipt)
                try ReceiptStore.verified(receipt)
                pending = nil
                completed = receipt.target
                stopLink("两耳均已安装" + receipt.target.title + "。", clearInfo: false)
            } else {
                if let reference {
                    try await s.match(reference)
                    try Task.checkCancellation()
                    transition(.connected, "已核实备份属于当前双耳。恢复前还会备份当前版本。")
                } else {
                    transition(.connected, "已核对两耳主控和型号。")
                }
                issue = result.backupIssue ?? result.installationIssue
            }
        }
    }

    func choose(_ item: Firmware?) {
        if phase == .idle && maySelect {
            if reference != nil { status = "先在 iPhone 蓝牙设置中连接双耳，再开始检测。" }
            reference = nil
            target = item
            return
        }
        guard maySelect, let info, info.installationIssue == nil, info.current != item || item == nil else {
            return
        }
        session?.deselect()
        reference = nil
        target = item
        issue = nil
        transition(.connected, saved ? "已保存本次备份。" : "预检完成，请确认目标固件。")
    }
    func importZip(_ url: URL) {
        guard allowsImport else { return }
        let s = session
        let previous = phase
        reference = nil
        target = nil
        perform(.check, "在本机校验备份与两耳身份") { [self] in
            let result: BackupReference
            do {
                result = try await Task.detached {
                    try BackupReference.read(BackupDocument.read(url))
                }.value
            } catch {
                try Task.checkCancellation()
                issue = "无法使用这个 ZIP。请选择本工具为当前双耳导出的原始文件。"
                transition(previous, "文件校验未通过。未写入耳机。")
                return
            }
            try Task.checkCancellation()
            guard let destination = result.target else {
                transition(previous, "备份有效，该版本目前只能留档。")
                return
            }
            if let s { try await s.match(result) }
            target = result.target
            reference = result
            transition(
                previous, s == nil ? "备份对应“" + destination.title + "”。请连接原耳机核对双耳。" : "已匹配当前双耳。恢复前仍会备份当前版本。")
        }
    }
    func backup(only: Bool) {
        guard phase == .connected, let s = session, info?.backupIssue == nil, !saved else { return }
        if only {
            target = nil
            reference = nil
        } else if target == nil {
            return
        }
        perform(.backup, "正在读取双耳") { [self] in
            _ = try await s.backup(progress: display)
            try Task.checkCancellation()
            info = s.inspection
            transition(.export, "备份已校验，请保存到“文件”。")
        }
    }
    func exported(_ result: Result<URL, Error>) {
        guard canExport, let s = session, let data = s.archive else { return }
        guard case let .success(url) = result else {
            issue = "尚未保存备份。请完成保存后再继续。"
            return
        }
        perform(.check, "复核已保存的文件") { [self] in
            let exact = try? await Task.detached { try BackupDocument.read(url) == data }.value
            try Task.checkCancellation()
            guard exact == true else {
                issue = "无法读回刚保存的 ZIP。请改存到“我的 iPhone”后再试。"
                transition(.export, "请重新保存双耳备份。")
                return
            }
            try s.confirmExport(of: data)
            saved = true
            transition(.connected, "已保存并重新核对双耳备份。")
            issue = info?.backupIssue ?? info?.installationIssue
        }
    }
    func exportFailed() { issue = "备份未保存，没有写入耳机。" }

    func download() {
        guard let s = session, let target, phase == .connected, saved, info?.installationIssue == nil else {
            return
        }
        perform(.download, "下载并核对固定成品包") { [self] in
            let data: Data
            do { data = try await PackageDownload.fetch(target) } catch {
                try Task.checkCancellation()
                issue = "无法下载或核实成品包。请检查网络后重新校验。没有写入耳机。"
                transition(.connected, "备份已保存。")
                return
            }
            try Task.checkCancellation()
            display("正在用只读查询核实双耳分段通信", 0)
            try await s.prepare(target, package: data, restoring: reference)
            transition(.prepared, "成品包和双耳分段通信已核对，尚未写入。")
        }
    }

    func write(_ item: Firmware) {
        guard let s = session, phase == .prepared, item == target, foreground, tokenAvailable() else { return }
        perform(.writing, "检查双耳状态") { [self] in
            try await s.stage(
                confirmed: item,
                foreground: { [weak self] in
                    self?.foreground == true && self?.session === s
                }, progress: display)
            try Task.checkCancellation()
            transition(.staged, "双耳暂存校验通过，尚未安装。")
            maintain(s)
        }
    }
    private func tokenAvailable() -> Bool {
        do {
            guard try ReceiptStore.load() == nil else {
                problem("存在未复核的安装。")
                return false
            }
            return true
        } catch {
            problem("无法检查安装记录。")
            return false
        }
    }
    private func maintain(_ s: EarbudSession) {
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
                guard let self, self.session === s, self.phase == .staged else { return }
                self.pinging = true
                do { try await s.keepAlive() } catch {
                    if self.session === s { self.problem("未能保持暂存连接。") }
                    return
                }
                self.pinging = false
            }
        }
    }
    func install(_ item: Firmware) {
        guard let s = session, phase == .staged, item == target, foreground, !pinging, tokenAvailable() else {
            return
        }
        heartbeat?.cancel()
        heartbeat = nil
        perform(.commit, "复核两耳暂存包及电量") { [self] in
            try await s.install(confirmed: item) { proof in
                guard foreground, self.session === s else { throw TransportError("应用状态已变化。") }
                try ReceiptStore.reserve(proof)
                pending = proof
            }
            try Task.checkCancellation()
            stopLink("已收到安装回执。请等待双耳重启并连接 iPhone，然后重连复核。")
        }
    }
}
