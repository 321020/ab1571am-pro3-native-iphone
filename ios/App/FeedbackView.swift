import EarbudCore
import SwiftUI

@MainActor struct FeedbackView: View {
    let failure: SupportCase
    let flow: OperationFlow
    let acknowledged: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var contact = ""
    @State private var includeProgram = false
    @State private var upload: SupportUpload?
    @State private var task: Task<Void, Never>?
    @State private var status: SupportUpload.Status?
    @State private var interrupted = false
    @FocusState private var editing: Bool

    private var busy: Bool { task != nil }
    private var partial: Bool { upload?.received == true && upload?.complete != true }
    private var valid: Bool { SupportCase.validContact(contact) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if status == .complete {
                        Label("反馈已收到", systemImage: "checkmark.circle.fill")
                            .font(.title2.bold()).foregroundStyle(.green)
                        Text("请等待开发者通过你留下的联系方式联系你。无需重复提交。")
                        Button("完成") { dismiss() }.primaryAction()
                    } else if busy {
                        if case .sendingProgram(let fraction) = status {
                            Label("小报告和联系方式已收到", systemImage: "checkmark.circle.fill")
                                .font(.headline).foregroundStyle(.green)
                            ProgressView(value: fraction) {
                                Text("正在上传程序固件 \(Int(fraction * 100))%").monospacedDigit()
                            }
                        } else {
                            ProgressView("正在提交小报告和联系方式")
                        }
                        Text("请保持应用在前台。停止后不会自动重传。")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button("停止上传") { task?.cancel() }.secondaryAction()
                    } else if interrupted {
                        Label(
                            partial ? "小报告和联系方式已收到" : "暂时无法确认提交结果",
                            systemImage: partial ? "checkmark.circle.fill" : "wifi.exclamationmark"
                        )
                        .font(.headline)
                        Text(
                            partial
                                ? "程序固件还未确认收到。可以只重试附件，也可以直接等待开发者联系。"
                                : "请检查网络。重试会沿用本次提交记录。")
                        Button(partial ? "只重试程序固件" : "重试提交") { submit() }.primaryAction()
                        Button(partial ? "完成" : "关闭") { dismiss() }.secondaryAction()
                    } else {
                        form
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("上传排障包")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if editing {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("收起键盘") { editing = false }
                    }
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .onChange(of: scene) { if $0 == .background { task?.cancel() } }
        .onDisappear { task?.cancel() }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("留下联系方式", systemImage: "person.crop.circle")
                .font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Text("开发者会通过你填写的方式联系你。").font(.subheadline)
            TextField("微信号、手机号或邮箱", text: $contact)
                .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never)
                .autocorrectionDisabled().keyboardType(.asciiCapable).focused($editing)
                .accessibilityIdentifier("support-contact")
                .onSubmit { editing = false }
            if !contact.isEmpty && !valid {
                Text("请检查格式。国际手机号请加国家或地区代码。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Divider()
            Label("小报告", systemImage: "doc.text").font(.headline)
            Text("包括失败步骤、网络状态、双耳型号和版本、电量、程序校验值、功能设置及双耳核对结果。")
                .font(.subheadline).foregroundStyle(.secondary)
            if failure.programBytes > 0 {
                Toggle("附上程序固件", isOn: $includeProgram).font(.headline)
                    .accessibilityIdentifier("support-program")
                Text(
                    "可选，约 " + String(format: "%.1f", Double(failure.programBytes) / 1_048_576)
                        + " MiB。仅包含启动、音频和主控程序，供开发者复现问题。程序可能含厂商标识，慢网下可能需要几分钟。"
                )
                .font(.subheadline).foregroundStyle(.secondary)
            }
            if flow.runID != nil { Text("已开启操作统计，本次反馈会关联流程记录。").font(.footnote).foregroundStyle(.secondary) }
            Label(
                "不上传完整备份、配对记录、蓝牙地址或校准数据。仅用于排障和联系，服务器最多保存 7 天。",
                systemImage: "lock.shield"
            ).font(.footnote).foregroundStyle(.secondary)
            Button(includeProgram ? "提交小报告和程序固件" : "提交小报告") { submit() }
                .primaryAction().disabled(!valid).accessibilityIdentifier("support-submit")
            Button("暂不上传") {
                flow.record(.report, .cancel)
                dismiss()
            }.secondaryAction()
        }
    }

    private func submit() {
        guard task == nil, valid, scene == .active else { return }
        editing = false
        interrupted = false
        status = .sendingReport
        task = Task { @MainActor in
            let prior = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                UIApplication.shared.isIdleTimerDisabled = prior
                task = nil
            }
            do {
                #if DEBUG && targetEnvironment(simulator)
                    // The UI rehearsal cannot submit even when accidentally tapped.
                    if ProcessInfo.processInfo.arguments.contains("--simulate-pro3-failure") {
                        interrupted = true
                        return
                    }
                #endif
                if upload == nil {
                    upload = try SupportUpload(
                        failure, contact: contact, includeProgram: includeProgram, flow: flow)
                }
                guard let upload else { return }
                let retryAttachment = upload.received
                try await upload.send { event in
                    switch event {
                    case .sendingReport: flow.record(.report)
                    case .sendingProgram:
                        if case .sendingProgram = status { break }
                        if !retryAttachment { flow.record(.report, .ok, percent: 100) }
                        flow.record(.attachment)
                    case .complete: flow.record(includeProgram ? .attachment : .report, .ok, percent: 100)
                    }
                    status = event
                }
                acknowledged(failure.id)
            } catch {
                flow.record(partial ? .attachment : .report, Task.isCancelled ? .cancel : .fail)
                if partial { acknowledged(failure.id) }
                interrupted = true
            }
        }
    }
}
