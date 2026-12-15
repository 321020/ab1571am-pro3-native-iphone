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
    @Published private(set) var issue: String? {
        didSet {
            if issue == nil {
                failure = nil
                feedbackSent = false
            }
        }
    }
    @Published private(set) var failure: SupportCase?
    @Published private(set) var feedbackSent = false
    @Published private(set) var downloadState: DownloadProgress?
    @Published private(set) var resumableBytes = 0
    private var transfer: PackageDownload?
    private var lastDownload: DownloadProgress?
    private var activeStep: FailureStage = .connect
    private var sessionStarted = Date()
    private var radioStep: OperationFlow.Step?
    private var stageFast: Bool?
    private var wasRechecking = false
    private(set) lazy var flow = OperationFlow(
        saved: FlowPreference.read(), reviewing: pending != nil,
        store: FlowPreference.write)
    @Published private(set) var sharing = true
    @Published private(set) var confirmStatistics = false
    private func refreshStatistics() {
        sharing = flow.selected
        confirmStatistics = flow.needsConfirmation
    }
    func shareFlow(_ enabled: Bool) {
        flow.allow(enabled)
        refreshStatistics()
    }
    @Published private(set) var info: Inspection?
    @Published private(set) var sample = false
    @Published private(set) var diagnostic: PairDiagnostic?
    @Published private(set) var target: Firmware? = .defaultTarget
    @Published private(set) var pending: PendingInstallation?
    @Published private(set) var completed: Firmware?
    @Published private(set) var maintenance = false
    @Published private(set) var offer: UpdateOffer?
    @Published private(set) var queried = false
    @Published private(set) var verifiedPair = true

    func toggleMaintenance() {
        guard phase == .idle, pending == nil, !journalError, task == nil else { return }
        maintenance.toggle()
        target = .popup
        reference = nil
        issue = nil
        info = nil
        completed = nil
        diagnostic = nil
        status = maintenance ? "备份与维护可选用原有的完整备份流程。" : "先在 iPhone 的蓝牙设置中连接双耳。"
    }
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

    init() {
        reloadReceipt()
        refreshStatistics()
        #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--simulate-pro3-failure") {
                notice("未能连接耳机的诊断服务。", at: .connect)
            }
        #endif
    }

    private func context(_ message: String, at step: FailureStage) -> SupportCase {
        SupportCase(
            stage: step, message: message, evidence: session?.support ?? SupportEvidence(),
            target: pending?.target ?? target, fraction: progress,
            seconds: Date().timeIntervalSince(sessionStarted),
            fast: stageFast ?? info?.fast, rechecking: wasRechecking,
            transfer: lastDownload, run: flow.runID)
    }
    private func notice(_ message: String?, at step: FailureStage) {
        issue = message
        failure = message.map { context($0, at: step) }
        if let failure { flow.fail(failure) }
        feedbackSent = false
    }
    func submitted(_ id: UUID) {
        guard failure?.id == id else { return }
        failure = nil
        feedbackSent = true
    }
    private func resetDownload() {
        transfer = nil
        lastDownload = nil
        downloadState = nil
        resumableBytes = 0
        stageFast = nil
        wasRechecking = false
    }
    private func reloadReceipt() {
        do {
            pending = try ReceiptStore.load()
            journalError = false
            if pending != nil {
                target = nil
                status = "请等待耳机重启并重新连接，然后复核安装。"
            }
        } catch {
            journalError = true
            notice("本机存在无法读取的安装记录。请解锁 iPhone 后重新打开，切勿重复安装。", at: .reboot)
        }
    }

    private func display(_ text: String, _ fraction: Double) {
        if phase == .writing {
            let step: OperationFlow.Step? =
                text.contains("写入第一耳")
                ? .first
                : text.contains("切换连接耳")
                    ? .switching : text.contains("写入第二耳") ? .second : text.contains("复核两耳暂存包") ? .verify : nil
            if let step, step != radioStep {
                if let radioStep { flow.record(radioStep, .ok, percent: 100) }
                flow.record(step)
                radioStep = step
            }
        }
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
        if [.backup, .download, .writing].contains(phase) { flow.progress(Int(progress * 100)) }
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
        offer = nil
        queried = false
        generation = UUID()
        diagnostic = nil
        resetDownload()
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
        let step: FailureStage = pending != nil ? (phase == .commit ? .sent : .reboot) : activeStep
        let diagnostic = context(text, at: step)
        if phase == .writing, let radioStep {
            flow.record(radioStep, .fail, percent: Int(progress * 100), failure: diagnostic)
        }
        flow.fail(diagnostic)
        stopLink("已断开检测连接。")
        reloadReceipt()
        if journalError { return }
        failure = diagnostic
        feedbackSent = false
        if pending != nil {
            issue = text + " 安装结果尚未确认。只可重连复核，切勿重复提交。"
        } else if caution {
            issue = text + " 请重新检查双耳状态，切勿重复写入。"
        } else {
            issue = text
        }
    }
    private func perform(
        _ next: Phase, _ title: String, step: FailureStage,
        action: @escaping @MainActor () async throws -> Void
    ) {
        guard task == nil else { return }
        issue = nil
        activeStep = step
        if let action = OperationFlow.Step(rawValue: step.rawValue) {
            flow.record(action, target: target ?? pending?.target, backupOnly: next == .backup && target == nil)
        }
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
        if foreground, let action = OperationFlow.Step(rawValue: activeStep.rawValue) {
            flow.record(action, .cancel, percent: Int(progress * 100))
        }
        stopLink("已断开连接，未提交安装。")
        issue = nil
        reloadReceipt()
    }
    func scene(_ phase: ScenePhase) {
        foreground = phase == .active
        if foreground { refreshStatistics() }
        if phase == .background { flow.leave() }
        if phase == .background && self.phase != .idle {
            if locked { problem("应用已进入后台，通信停止。") } else { cancel() }
        }
    }

    func showSample() {
        guard phase == .idle && pending == nil else { return }
        diagnostic = nil
        issue = nil
        completed = nil
        info = nil
        sample.toggle()
    }
    func find() {
        guard phase == .idle, foreground else { return }
        diagnostic = nil
        issue = nil
        info = nil
        sample = false
        completed = nil
        reloadReceipt()
        guard !journalError else { return }
        if pending == nil && !maintenance { target = .popup }
        sessionStarted = Date()
        activeStep = .connect
        flow.record(.connect, target: pending?.target ?? target)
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
        flow.record(.connect, .ok, percent: 100)
        let s = EarbudSession(link: link)
        session = s
        perform(.check, "正在检测双耳", step: .inspect) { [self] in
            let online = pending?.isUpdate ?? !maintenance
            let result = try await s.inspect(online: online, progress: display)
            try Task.checkCancellation()
            info = result
            flow.record(.inspect, .ok, percent: 100)
            if !online && (result.current == target || result.installationIssue != nil) {
                target = nil
                reference = nil
            }
            if let receipt = pending {
                flow.record(.reboot, target: receipt.target)
                try await s.verify(receipt)
                try ReceiptStore.verified(receipt)
                pending = nil
                completed = receipt.target
                verifiedPair = receipt.identified
                flow.record(.reboot, .ok, percent: 100)
                if receipt.identified { flow.record(.complete, .ok, percent: 100) }
                stopLink("两耳均已安装" + receipt.target.title + "。", clearInfo: false)
            } else if online {
                transition(.connected, "已连接 Pro 3，请查询更新。")
                activeStep = .hardware
                flow.record(.ready, .ok, percent: 100)
            } else {
                if let reference {
                    try await s.match(reference)
                    try Task.checkCancellation()
                    transition(.connected, "已核实备份属于当前双耳。恢复前还会备份当前版本。")
                } else {
                    transition(.connected, "已核对两耳主控和型号。")
                }
                activeStep = .hardware
                notice(result.backupIssue ?? result.installationIssue, at: .hardware)
                if issue == nil {
                    flow.record(.hardware, .ok, percent: 100)
                    flow.record(.ready, .ok, percent: 100)
                }
            }
        }
    }

    func choose(_ item: Firmware?) {
        if phase == .idle && maySelect {
            if reference != nil { status = "先在 iPhone 蓝牙设置中连接双耳，再开始检测。" }
            reference = nil
            resetDownload()
            flow.record(.choose, .ok, target: item)
            target = item
            return
        }
        guard maySelect, let info, info.installationIssue == nil, info.current != item || item == nil else {
            return
        }
        session?.deselect()
        resetDownload()
        reference = nil
        flow.record(.choose, .ok, target: item)
        target = item
        issue = nil
        transition(.connected, saved ? "已保存本次备份。" : "预检完成，请确认目标固件。")
    }
    func checkZIP(_ url: URL) {
        guard phase == .idle, maySelect, foreground, task == nil else { return }
        diagnostic = nil
        sessionStarted = Date()
        perform(.check, "正在本机检查双耳 ZIP", step: .importing) { [self] in
            do {
                let report = try await Task.detached {
                    try PairDiagnostic.checkZIP(BackupDocument.read(url))
                }.value
                try Task.checkCancellation()
                diagnostic = report
                flow.record(.importing, .ok, percent: 100)
                transition(.idle, "ZIP 检查完成，未更改所选固件。")
            } catch {
                try Task.checkCancellation()
                let reason = (error as? LocalizedError)?.errorDescription ?? "无法读取 ZIP，请选择双耳原始备份。"
                notice(reason, at: .importing)
                transition(.idle, "检查未通过，未写入耳机。")
            }
        }
    }
    func diagnose() {
        guard phase == .connected, !saved, let s = session, info?.backupIssue == nil,
            pending == nil, foreground, task == nil else { return }
        diagnostic = nil
        perform(.check, "正在只读检查双耳配置", step: .hardware) { [self] in
            let report = try await s.diagnose(progress: display)
            try Task.checkCancellation()
            info = s.inspection
            diagnostic = report
            flow.record(.hardware, .ok, percent: 100)
            transition(.connected, "只读检查完成，未写入耳机。")
        }
    }
    func importZip(_ url: URL) {
        guard allowsImport else { return }
        diagnostic = nil
        let s = session
        let previous = phase
        reference = nil
        target = nil
        if s == nil { sessionStarted = Date() }
        perform(.check, "在本机校验备份与两耳身份", step: .importing) { [self] in
            let result: BackupReference
            do {
                result = try await Task.detached {
                    try BackupReference.read(BackupDocument.read(url))
                }.value
            } catch {
                try Task.checkCancellation()
                notice("无法使用这个 ZIP。请选择本工具为当前双耳导出的原始文件。", at: .importing)
                transition(previous, "文件校验未通过。未写入耳机。")
                return
            }
            try Task.checkCancellation()
            guard let destination = result.target else {
                flow.record(.importing, .ok, percent: 100)
                transition(previous, "备份有效，该版本目前只能留档。")
                return
            }
            if let s { try await s.match(result) }
            target = result.target
            reference = result
            flow.record(.importing, .ok, percent: 100, target: destination)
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
        perform(.backup, "正在读取双耳", step: .backup) { [self] in
            _ = try await s.backup(progress: display)
            try Task.checkCancellation()
            info = s.inspection
            flow.record(.backup, .ok, percent: 100)
            activeStep = .archive
            transition(.export, "备份已校验，请保存到“文件”。")
        }
    }
    func exported(_ result: Result<URL, Error>) {
        guard canExport, let s = session, let data = s.archive else { return }
        guard case let .success(url) = result else {
            flow.record(.save, .cancel)
            issue = "尚未保存备份。请完成保存后再继续。"
            return
        }
        perform(.check, "复核已保存的文件", step: .archive) { [self] in
            let exact = try? await Task.detached { try BackupDocument.read(url) == data }.value
            try Task.checkCancellation()
            guard exact == true else {
                notice("无法读回刚保存的 ZIP。请改存到“我的 iPhone”后再试。", at: .archive)
                transition(.export, "请重新保存双耳备份。")
                return
            }
            try s.confirmExport(of: data)
            saved = true
            flow.record(.archive, .ok, percent: 100)
            flow.record(.save, .ok, percent: 100)
            transition(.connected, "已保存并重新核对双耳备份。")
            activeStep = .hardware
            notice(info?.backupIssue ?? info?.installationIssue, at: .hardware)
        }
    }
    func exportFailed() { notice("备份未保存，没有写入耳机。", at: .archive) }

    func download() {
        guard let s = session, let target, phase == .connected,
              maintenance ? (saved && info?.installationIssue == nil) : (target == .popup && offer?.current == false) else {
            return
        }
        guard task == nil, foreground else { return }
        if transfer?.target != target { resetDownload() }
        let request = transfer ?? PackageDownload(target)
        transfer = request
        perform(.download, "正在连接固件服务器", step: .download) { [self] in
            let data: Data
            do {
                data = try await request.fetch { state in
                    guard session === s, transfer === request else { return }
                    downloadState = state
                    lastDownload = state
                    let text =
                        state.retryIn > 0
                        ? "连接中断，\(state.retryIn) 秒后重试（\(state.tries)/3）"
                        : (state.verified ? "成品包校验通过" : "正在下载并校验成品包")
                    display(text, state.fraction)
                }
            } catch {
                guard session === s, transfer === request else { return }
                resumableBytes = request.retainedBytes
                downloadState = nil
                if Task.isCancelled {
                    flow.record(.download, .pause, percent: Int(progress * 100))
                    transition(.connected, "已暂停下载。请保持当前连接。")
                } else {
                    lastDownload = request.progress
                    notice(error.localizedDescription, at: .download)
                    transition(.connected, resumableBytes > 0 ? "已保留下载进度。" : "可重新下载。")
                }
                activeStep = .hardware
                return
            }
            try Task.checkCancellation()
            transfer = nil
            resumableBytes = 0
            downloadState = nil
            flow.record(.download, .ok, percent: 100)
            activeStep = .package
            flow.record(.package)
            display("正在用只读查询核实双耳分段通信", 0)
            if maintenance {
                try await s.prepare(target, package: data, restoring: reference)
            } else {
                guard let offer else { throw TransportError("请重新查询。") }
                try await s.prepareUpdate(data, offer: offer)
            }
            try Task.checkCancellation()
            stageFast = s.usesActive
            wasRechecking = s.isRechecking
            flow.record(.package, .ok, percent: 100)
            flow.record(.prepared, .ok, percent: 100)
            transition(.prepared, "成品包和双耳分段通信已核对，尚未写入。")
        }
    }

    func pauseDownload() {
        guard phase == .download, transfer != nil, downloadState?.verified == false else { return }
        task?.cancel()
    }

    func queryUpdate() {
        guard !maintenance, let info, phase == .connected, task == nil, foreground else { return }
        perform(.check, "正在查询更新", step: .package) { [self] in
            do {
                let found = try await UpdateOffer.query(for: info)
                try Task.checkCancellation()
                offer = found
                queried = true
                flow.record(.package, .ok, percent: 100)
                let message = found.map { $0.current ? "双耳已是最新版本。" : "发现新版本。" }
                transition(.connected, message ?? "暂无适用的固件。")
            } catch {
                try Task.checkCancellation()
                notice("无法查询更新，请稍后重试。", at: .package)
                transition(.connected, "更新目录暂时不可用。")
            }
        }
    }

    func cancelUpdate() {
        guard !maintenance, !working, !locked, phase == .prepared || phase == .connected else { return }
        session?.deselect()
        resetDownload()
        offer = nil
        queried = false
        issue = nil
        flow.record(.choose, .cancel)
        transition(.connected, "已取消更新，未写入耳机。")
    }

    func write(_ item: Firmware) {
        guard let s = session, phase == .prepared, item == target, foreground, tokenAvailable() else { return }
        perform(.writing, "检查双耳状态", step: .staging) { [self] in
            radioStep = nil
            try await s.stage(
                confirmed: item,
                foreground: { [weak self] in
                    self?.foreground == true && self?.session === s
                }, progress: display)
            try Task.checkCancellation()
            if let radioStep { flow.record(radioStep, .ok, percent: 100) }
            radioStep = nil
            flow.record(.staging, .ok, percent: 100)
            flow.record(.staged, .ok, percent: 100)
            if !maintenance {
                guard foreground && self.session === s && tokenAvailable() else {
                    throw TransportError("安装状态已变化，请重新核对。")
                }
                activeStep = .committing
                flow.record(.committing, target: item)
                transition(.commit, "正在安装并重启双耳")
                try await submit(s, item)
                return
            }
            activeStep = .staged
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
        perform(.commit, "复核两耳暂存包及电量", step: .committing) { [self] in
            try await submit(s, item)
        }
    }
    private func submit(_ s: EarbudSession, _ item: Firmware) async throws {
        try await s.install(confirmed: item) { proof in
            guard foreground, self.session === s else { throw TransportError("应用状态已变化。") }
            try ReceiptStore.reserve(proof)
            pending = proof
        }
        try Task.checkCancellation()
        flow.record(.committing, .ok, percent: 100)
        flow.record(.sent, .wait, percent: 100)
        stopLink("请等待双耳重启并重新连接 iPhone，然后复核。")
        if pending?.isUpdate == true {
            let id = generation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self, self.generation == id, self.pending != nil, self.foreground, self.phase == .idle else { return }
                self.find()
            }
        }
    }
}
