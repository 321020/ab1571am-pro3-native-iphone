import EarbudCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var model = FirmwareModel()
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.colorScheme) private var colors
    @State private var guide = false
    @State private var importer = false
    @State private var checkOnly = false
    @State private var exporter = false
    @State private var approval: Approval?
    @State private var awaitingConfirmation = false
    @State private var expanded = false
    @State private var reportOpen = false
    @State private var feedback: SupportCase?
    @State private var approveUpdate = false
    private var waiting: Bool { model.pending != nil || model.journalError }
    private var dark: Bool { colors == .dark }
    private var surface: Color {
        dark ? Color(.systemGroupedBackground) : Color(red: 0.959, green: 0.965, blue: 0.99)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header.padding(.horizontal, 18).padding(.vertical, 6)
                    .background(surface)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if model.sample {
                                if let report = model.report {
                                    Label("演示数据 · 未连接耳机", systemImage: "info.circle.fill")
                                        .font(.subheadline.bold()).foregroundStyle(.orange)
                                    overview(report)
                                    reportPanel(report)
                                }
                                Button("返回连接耳机") { model.showSample() }.secondaryAction()
                            } else {
                                hero
                                notices
                                if !model.maintenance {
                                    if let info = model.info, info.versions.count == 2, !model.locked {
                                        otaPair(info)
                                    }
                                    if !waiting { workflow.id("work") }
                                }
                                if !model.working && !model.locked {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Toggle(
                                            "允许发送操作统计",
                                            isOn: Binding(get: { model.sharing }, set: model.shareFlow)
                                        )
                                        .font(.subheadline.weight(.medium))
                                        .accessibilityIdentifier("flow-consent")
                                        Text("用随机编号记录平台、时间、所选固件、步骤、进度和结果，最多保留 7 天。提交排障包时会关联本次流程。关闭不影响刷写。")
                                            .font(.caption).foregroundStyle(.secondary)
                                        if model.confirmStatistics {
                                            Text("首次确认前不发送，可直接继续使用。")
                                                .font(.caption).foregroundStyle(.secondary)
                                            Button("同意并发送操作统计") { model.shareFlow(true) }
                                                .font(.subheadline.weight(.medium))
                                                .accessibilityIdentifier("flow-confirm")
                                                .frame(minHeight: 44)
                                        }
                                    }.padding(.horizontal, 4)
                                }
                                if model.maintenance, let report = model.report { overview(report) }
                                if let summary = model.diagnostic, !model.working && !model.locked {
                                    diagnosis(summary)
                                }
                                if model.maintenance && !waiting && !model.locked {
                                    if model.phase == .connected && !model.saved {
                                        Button {
                                            model.diagnose()
                                        } label: {
                                            Label("只读检查双耳配置", systemImage: "stethoscope")
                                        }.secondaryAction().disabled(model.info?.backupIssue != nil)
                                        backupOnly
                                    }
                                    if [.idle, .connected, .prepared].contains(model.phase) { picker }
                                }
                                if model.maintenance { workflow.id("work") }
                                if model.maintenance, let r = model.report, !model.working && !model.locked { reportPanel(r) }
                                if model.phase == .idle && !waiting {
                                    Button(model.maintenance ? "返回固件更新" : "备份与维护") {
                                        model.toggleMaintenance()
                                    }.secondaryAction()
                                }
                                if model.maintenance && model.phase == .idle && !waiting {
                                    Button {
                                        checkOnly = true
                                        importer = true
                                    } label: {
                                        Label("只读检查备份 ZIP", systemImage: "doc.text.magnifyingglass")
                                    }.secondaryAction()
                                    Button {
                                        checkOnly = false
                                        importer = true
                                    } label: {
                                        Label("从备份恢复主控", systemImage: "doc.badge.clock")
                                    }.secondaryAction()
                                    Button("查看示例报告") {
                                        reportOpen = false
                                        model.showSample()
                                    }
                                    .font(.subheadline.weight(.semibold)).frame(
                                        maxWidth: .infinity, minHeight: 42)
                                }
                                Label(model.maintenance ? "双耳备份仅保存在你选择的位置" : "仅在确认升级后写入双耳", systemImage: "lock.shield")
                                    .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                            }
                        }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 26).id("top")
                    }
                    .clipped()
                    .onChange(of: model.phase) { phase in
                        if [.export, .prepared, .writing, .staged, .commit, .backup, .download].contains(phase)
                        {
                            withAnimation { proxy.scrollTo("work", anchor: .center) }
                        } else if phase == .idle || (phase == .connected && model.issue != nil) {
                            withAnimation { proxy.scrollTo("top", anchor: .top) }
                        }
                    }
                    .onChange(of: model.sample) { _ in proxy.scrollTo("top", anchor: .top) }
                }
            }.background(surface.ignoresSafeArea()).toolbar(.hidden, for: .navigationBar)
        }
        .tint(dark ? Color(red: 0.73, green: 0.75, blue: 1) : Color.brand)
        .sheet(isPresented: $guide) { GuideView() }
        .alert("升级并重启双耳？", isPresented: $approveUpdate) {
            Button("取消", role: .cancel) { model.flow.record(.confirm, .cancel) }
            Button("确认升级") {
                model.flow.record(.confirm, .ok, percent: 100)
                model.write(.popup)
            }
        } message: {
            Text("将安装 iPhone 弹窗版 R1。写入双耳并校验后会自动提交安装，不自动备份。部分批次尚未实机验证，请保持连接和亮屏。")
        }
        .sheet(item: $feedback) { failure in
            FeedbackView(failure: failure, flow: model.flow, acknowledged: model.submitted)
        }
        .sheet(
            item: $approval,
            onDismiss: {
                if awaitingConfirmation && (model.phase == .prepared || model.phase == .staged) {
                    model.flow.record(.confirm, .cancel)
                }
                awaitingConfirmation = false
            }
        ) { request in
            ConfirmationView(
                request: request, rechecking: model.rechecking, rapid: model.usesActive,
                different: model.info?.known == false
            ) {
                awaitingConfirmation = false
                model.flow.record(.confirm, .ok, percent: 100)
                approval = nil
                if request.commit { model.install(request.item) } else { model.write(request.item) }
            }
        }
        .onChange(of: model.phase) { next in
            if next != .staged && next != .prepared { approval = nil }
            if next != .prepared { approveUpdate = false }
        }
        .onChange(of: scene) { value in model.scene(value) }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.zip]) { result in
            if case let .success(url) = result {
                if checkOnly { model.checkZIP(url) } else { model.importZip(url) }
            }
            checkOnly = false
        }
        .fileExporter(
            isPresented: $exporter, document: model.backupData.map { BackupDocument(data: $0) },
            contentType: .zip, defaultFilename: "Pro3-双耳备份-" + String(Int(Date().timeIntervalSince1970))
        ) {
            model.exported($0)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform").font(.headline).foregroundStyle(.white)
                .frame(width: 34, height: 34).background(
                    Color.brand.gradient, in: RoundedRectangle(cornerRadius: 10))
            Text("耳机固件助手").font(.headline.bold())
            Spacer()
            Button {
                guide = true
            } label: {
                Label("使用指南", systemImage: "book").font(.subheadline.weight(.medium))
            }.disabled(model.working || model.locked).frame(minHeight: 44)
        }
    }
    @ViewBuilder private var notices: some View {
        if let text = model.issue {
            VStack(alignment: .leading, spacing: 12) {
                Label(text, systemImage: "exclamationmark.triangle.fill").font(.subheadline)
                    .foregroundStyle(dark ? Color.orange : Color(red: 0.53, green: 0.24, blue: 0.01))
                if model.feedbackSent {
                    Label("小报告已收到，请等待开发者联系。", systemImage: "checkmark.circle.fill")
                        .font(.subheadline).foregroundStyle(.green)
                } else if let failure = model.failure, !model.working, !model.locked {
                    Button("上传排障包") { feedback = failure }.secondaryAction()
                }
            }.panel()
        }
        if let item = model.completed {
            VStack(alignment: .leading, spacing: 9) {
                Label(model.verifiedPair ? "双耳复核通过" : "已核对当前双耳，无法确认原设备身份", systemImage: "checkmark.seal.fill").font(.headline).foregroundStyle(.green)
                Text(item.title + "已在两耳运行。")
                if item != .original {
                    Text("请戴好双耳，在 iPhone 蓝牙设置里测试降噪、通透和耳机柄同步。若控制项未出现，请按使用指南重新配对。没有弹窗无需重刷。")
                }
            }.panel()
        }
    }
    private var hero: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        Circle().fill(
                            model.phase == .idle ? (waiting ? Color.orange : Color.secondary) : Color.teal
                        ).frame(width: 7, height: 7)
                        Text(
                            model.phase == .idle
                                ? (waiting ? "待复核" : "未连接") : model.phase == .search ? "查找中" : "已连接"
                        )
                        .font(.caption.weight(.medium))
                    }.padding(.vertical, 5).padding(.horizontal, 11).background(.thinMaterial, in: Capsule())
                    Text(waiting ? "复核安装" : model.phase == .idle ? "连接 Pro 3" : "Pro 3")
                        .font(.system(.largeTitle, design: .rounded).weight(.bold))
                        .minimumScaleFactor(0.72).lineLimit(1).accessibilityAddTraits(.isHeader)
                }.layoutPriority(1)
                Spacer(minLength: 0)
                if !textSize.isAccessibilitySize {
                    Image("Pro3").resizable().scaledToFit().frame(maxWidth: 150, maxHeight: 116)
                        .rotationEffect(.degrees(-7)).shadow(color: .indigo.opacity(0.22), radius: 7, y: 6)
                        .accessibilityHidden(true)
                }
            }
            Text(model.status).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            if model.phase == .idle && !waiting && !model.maintenance {
                Text("iPhone 弹窗版 · 高于 20% 电量并取出双耳后升级。部分批次尚未实机验证，升级失败可能导致耳机无法使用。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if model.phase == .idle && !waiting {
                DisclosureGroup("快速刷写参考 10–15 分钟", isExpanded: $expanded) {
                    Text("参考网页实测。iPhone 使用独立的蓝牙通道，实际时间以传输进度为准。两耳均需至少 60% 电量。")
                        .font(.footnote).padding(.top, 5)
                }.font(.subheadline.weight(.semibold)).foregroundStyle(dark ? Color.white : Color.indigo)
            }
            if model.phase == .idle {
                Button {
                    model.find()
                } label: {
                    Label(waiting ? "重连并复核" : "连接耳机", systemImage: "wave.3.right")
                }.primaryAction()
            } else if model.phase == .search {
                if model.choices.isEmpty { ProgressView() }
                ForEach(model.choices) { item in
                    Button {
                        model.select(item.id)
                    } label: {
                        HStack {
                            Text(item.label).lineLimit(2)
                            Spacer()
                            Text("尾号 " + String(item.id.uuidString.suffix(4))).font(.caption)
                        }
                    }.secondaryAction()
                }
            } else if model.phase == .check {
                ProgressView()
            }
            if model.mayStop && model.phase != .download {
                Button(model.working ? "停止检测" : "断开连接") { model.cancel() }.font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
        }
        .padding(20)
        .background {
            let light = [
                Color(red: 0.90, green: 0.94, blue: 1), Color(red: 0.88, green: 0.87, blue: 1),
                Color(red: 0.78, green: 0.84, blue: 1),
            ]
            let dim = [Color(red: 0.11, green: 0.15, blue: 0.27), Color(red: 0.20, green: 0.19, blue: 0.36)]
            RoundedRectangle(cornerRadius: 25).fill(
                LinearGradient(colors: dark ? dim : light, startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }

    private func diagnosis(_ r: PairDiagnostic) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("双耳自助排障", systemImage: "stethoscope").font(.headline)
            Text(r.source + " · " + r.version).font(.subheadline.weight(.medium))
            Text(r.hardwareMatches ? "启动和音频程序匹配" : "启动或音频程序不匹配，请勿安装。")
            ForEach(r.programDifferences, id: \.self) { text in Text(text).font(.footnote) }
            Text(r.distinct ? "可区分双耳识别记录" : "无法确认两耳独立身份，请勿安装。")
            ForEach(r.infoComplete.indices, id: \.self) { i in
                Text((i == 0 ? "连接耳" : "另一耳") + (r.infoComplete[i] ? " · 信息字段完整" : " · 部分信息字段未确认"))
            }
            Text(r.advice).foregroundStyle(.secondary)
            DisclosureGroup("弹窗版的表现") { Text(r.popupAdvice).padding(.top, 6) }
            Text("仅供排障。安装前仍需核对实际双耳和本次备份。").font(.caption).foregroundStyle(.secondary)
        }.font(.subheadline).panel()
    }

    private func overview(_ r: Report) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("双耳概况").font(.headline)
                Spacer()
                Text(r.variant).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
            }
            HStack(spacing: 20) {
                battery("连接耳", r.levels[0])
                battery("另一耳", r.levels[1])
            }
            HStack {
                Text("固件版本").foregroundStyle(.secondary)
                Spacer()
                Text(r.version).monospacedDigit()
            }
            .font(.subheadline)
            if let info = model.info {
                Divider()
                Label(info.profileID.map { $0 + " · 双耳匹配" } ?? "A3065 · 未验证的组合，仅可备份", systemImage: "earbuds")
                    .font(.subheadline)
            }
            Text(r.stateNote).font(.footnote).foregroundStyle(.secondary)
        }.panel()
    }

    private func battery(_ name: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text("\(value)%").font(.title2.bold().monospacedDigit())
            ProgressView(value: Double(value), total: 100).tint(value < 60 ? Color.orange : Color.green)
        }
    }

    private var backupOnly: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                model.backup(only: true)
            } label: {
                Label("只备份当前固件", systemImage: "square.and.arrow.down")
            }
            .secondaryAction().disabled(model.info?.backupIssue != nil)
            Button {
                importer = true
            } label: {
                Label("从备份恢复主控", systemImage: "doc.badge.clock")
            }
            .secondaryAction().disabled(!model.allowsImport)
            Text("可选择网页或本 App 保存的原始 ZIP。仅用于核对耳机和选择版本。").font(.footnote).foregroundStyle(.secondary)
        }.panel()
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择固件").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            ForEach(Firmware.allCases) { item in
                let selected = model.target == item
                let current = model.info?.current == item
                let tint = item == .original ? Color.blue : Color.brand
                let symbol = item == .popup ? "rectangle.badge.plus" : (item == .native ? "waveform" : "arrow.counterclockwise")
                Button {
                    model.choose(selected ? nil : item)
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: symbol)
                            .font(.title3).foregroundStyle(tint)
                            .frame(width: 42, height: 42)
                            .background(
                                tint.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.title).font(.headline).foregroundStyle(.primary)
                            Text(item.detail)
                                .font(.subheadline).foregroundStyle(.secondary).fixedSize(
                                    horizontal: false, vertical: true)
                            Text(current ? "当前版本" : item == Firmware.defaultTarget ? "V310.1.865.11 · 默认版" : "V310.1.865.11").font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? Color.brand : Color.secondary).font(.title3)
                    }.panel().overlay(
                        RoundedRectangle(cornerRadius: 20).stroke(
                            selected ? Color.brand : Color.clear, lineWidth: 2))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title).accessibilityValue(current ? "当前版本" : selected ? "已选择" : "未选择")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(current || !model.maySelect)
            }
            if model.phase == .idle {
                Text("仅支持适配的第三方 Pro 3。选择版本不会写入耳机。").font(.footnote).foregroundStyle(.secondary)
            } else if model.target != nil && model.phase == .connected && !model.saved {
                Text(model.installTime).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func otaPair(_ info: Inspection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("当前耳机").font(.headline)
            ForEach(0..<2, id: \.self) { i in
                HStack {
                    Text(i == 0 ? "主耳" : "副耳")
                    Spacer()
                    Text(info.versions[i]).monospacedDigit()
                    Spacer()
                    Text("\(info.levels[i])%").monospacedDigit().foregroundStyle(.teal)
                }.font(.subheadline)
            }
        }.panel()
    }

    @ViewBuilder private var updateAction: some View {
        if model.phase == .connected {
            if let offer = model.offer {
                VStack(alignment: .leading, spacing: 12) {
                    Text(offer.current ? "已是最新版本" : "发现新版本").font(.headline)
                    Text(offer.label)
                    if !offer.current {
                        Text(offer.notes).font(.subheadline).foregroundStyle(.secondary)
                        Button(model.resumableBytes > 0 ? "继续下载" : "下载") { model.download() }.primaryAction()
                        Button("取消") { model.cancelUpdate() }.secondaryAction()
                    }
                }.panel()
            } else {
                Button(model.queried ? "重新查询" : "查询更新") { model.queryUpdate() }.primaryAction()
            }
        } else if model.phase == .prepared {
            VStack(alignment: .leading, spacing: 12) {
                Text("下载完成 · iPhone 弹窗版 R1").font(.headline)
                Text("请暂停播放和通话，取出双耳并保持在附近。").font(.subheadline)
                Button("开始升级") {
                    model.flow.record(.confirm)
                    approveUpdate = true
                }.primaryAction()
                Button("取消") { model.cancelUpdate() }.secondaryAction()
            }.panel()
        }
    }
    @ViewBuilder private var workflow: some View {
        if [.backup, .download, .writing, .commit].contains(model.phase) {
            VStack(alignment: .leading, spacing: 14) {
                Label(model.status, systemImage: "waveform.path").font(.headline)
                if model.progress > 0 || model.downloadState != nil {
                    ProgressView(value: model.progress)
                    HStack {
                        Text("\(Int(model.progress*100))%")
                        Spacer()
                        Text("已用")
                        Text(model.started, style: .timer).monospacedDigit().fixedSize()
                    }.font(.subheadline)
                    if let estimate = model.estimate {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            if context.date.timeIntervalSince(estimate.updated) < 8 {
                                Text("本耳传输预计还需约 " + String(estimate.minutes) + " 分钟")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else {
                    ProgressView()
                }
                Text(model.locked ? "保持亮屏、双耳在仓外。不要切换应用、接听电话或播放音频。" : "请保持应用在前台。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let state = model.downloadState, !state.verified {
                    Text(
                        "\(state.bytes / 1024) / \(Firmware.fileSize / 1024) KiB · \(state.speed / 1024) KiB/s"
                    )
                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    Button("暂停下载") { model.pauseDownload() }.secondaryAction()
                }
                if model.phase == .backup { Button("停止备份") { model.cancel() }.secondaryAction() }
            }.panel()
        } else if !model.maintenance {
            updateAction
        } else if model.phase == .export {
            VStack(alignment: .leading, spacing: 12) {
                Text("双耳备份已校验").font(.headline)
                Text("每耳 8 MiB。ZIP 含配对和校准数据，请存到“我的 iPhone”，不要分享给他人。")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("保存双耳备份") {
                    model.flow.record(.save)
                    exporter = true
                }.primaryAction()
            }.panel()
        } else if model.phase == .connected && model.target != nil && model.info?.installationIssue == nil {
            if model.resumableBytes > 0 {
                Text("已下载 \(model.resumableBytes / 1024) / \(Firmware.fileSize / 1024) KiB。断开连接或更换固件会清除下载进度。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button(model.resumableBytes > 0 ? "继续下载" : model.saved ? "下载并校验成品包" : "备份并检查") {
                if model.saved { model.download() } else { model.backup(only: false) }
            }.primaryAction()
        } else if model.phase == .prepared, let target = model.target {
            VStack(alignment: .leading, spacing: 12) {
                Text(target.title).font(.headline)
                Text(model.rechecking ? "已找到相同的完整暂存包，将重新核对，不重写数据页。" : "备份已保存，成品包校验通过。请先暂停播放并结束通话。")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let advice = model.featureAdvice {
                    Label("iPhone 蓝牙控制与配对提示", systemImage: "info.circle").font(.subheadline)
                    Text(advice).font(.footnote).foregroundStyle(.secondary)
                }
                Button(model.rechecking ? "复核已有暂存" : "准备暂存") {
                    awaitingConfirmation = true
                    model.flow.record(.confirm)
                    approval = Approval(item: target, commit: false)
                }.primaryAction()
            }.panel()
        } else if model.phase == .staged, let target = model.target {
            VStack(alignment: .leading, spacing: 12) {
                Label("双耳暂存校验通过", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                Text("尚未安装。请保持连接，确认后安装并重启双耳。").font(.subheadline)
                Button("复核并安装") {
                    awaitingConfirmation = true
                    model.flow.record(.confirm)
                    approval = Approval(item: target, commit: true)
                }.primaryAction().disabled(
                    model.pinging)
            }.panel()
        }
    }

    private func reportPanel(_ r: Report) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("诊断报告", systemImage: "doc.text").font(.headline)
            DisclosureGroup("查看报告内容", isExpanded: $reportOpen) {
                Text(r.exportText()).font(.footnote.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
            ShareLink(item: r.exportText()) { Label("分享文本报告", systemImage: "square.and.arrow.up") }
                .secondaryAction()
        }.panel()
    }
}

extension Color {
    static var brand: Color { Color(red: 0.32, green: 0.30, blue: 0.89) }
}

extension View {
    func panel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(17)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }
    func primaryAction() -> some View { buttonStyle(ActionStyle(prominent: true)) }
    func secondaryAction() -> some View { buttonStyle(ActionStyle(prominent: false)) }
}

private struct ActionStyle: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    @Environment(\.colorScheme) var colors
    let prominent: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline)
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(prominent ? Color.white : colors == .dark ? Color.white : Color.brand)
            .background(
                prominent ? Color.brand : Color.brand.opacity(0.09), in: RoundedRectangle(cornerRadius: 14)
            )
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
    }
}
