import AVKit
import EarbudCore
import SwiftUI

struct Approval: Identifiable {
    let item: Firmware
    let commit: Bool
    let id = UUID()
}
struct ConfirmationView: View {
    @Environment(\.dismiss) private var dismiss
    let request: Approval
    let rechecking: Bool
    let rapid: Bool
    let different: Bool
    let proceed: () -> Void
    @State private var accepted = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Label(request.item.title, systemImage: "earbuds").font(.title2.bold())
                    Text(
                        request.commit
                            ? "将重新核对两耳暂存包和电量，然后提交一次安装。耳机会断开并重启，重新连接后请先复核。"
                            : rechecking
                                ? "两耳已有完整的同一成品包。将复核暂存内容，不重复写数据页。"
                                : "会将核验过的完整成品包写入两耳暂存区。完成后仍需你确认安装。")
                    if different { Text("当前固件与实测批次不同。跨版本安装只做过模拟测试，不保证能恢复原来的未知版本。") }
                    if !request.commit && !rechecking {
                        Text(rapid ? "使用耳机回执控制写入进度。iPhone 蓝牙传输仍在内测。" : "此版本需要分批传输，请留足时间。")
                    }
                    Label(
                        "请暂停播放、结束通话，两耳保持在仓外。不要锁屏、切换应用或断开蓝牙。刷写中断可能导致耳机无法使用，备份不能保证恢复。",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.subheadline).padding().background(
                        Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
                    Toggle(request.commit ? "我确认安装并重启，不会重复提交。" : "我已保存双耳备份、停止播放和通话，了解写入风险。", isOn: $accepted)
                        .font(.subheadline).tint(.brand)
                    Button(request.commit ? "确认安装" : rechecking ? "开始复核" : "开始暂存") {
                        guard accepted else { return }
                        accepted = false
                        proceed()
                    }.primaryAction().disabled(!accepted)
                }.padding()
            }
            .navigationTitle(request.commit ? "确认安装并重启" : "确认写入暂存区")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}

struct GuideView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var video: Movie?
    private struct Movie: Identifiable {
        let id: String
        var url: URL { URL(string: "https://www.helious.xyz/pro3/media/" + id + ".mp4?v=iphone-2")! }
    }
    var body: some View {
        NavigationStack {
            List {
                Section("开始前") {
                    Text("仅用于适配的第三方 Pro 3（A3065）。本工具与 Apple 和耳机制造商无隶属关系，不支持原装 AirPods。")
                    Text("先在 iPhone“设置”中用蓝牙连接两耳，保持在仓外。在线升级需要两耳电量均高于 20%。音频已连接时，也可能没有可用的升级服务。")
                    Text("部分批次及 iPhone 实际写入尚未验证。中断可能导致耳机无法使用。在线升级不会导出备份，需保留原版本时先进入备份与维护。")
                }
                Section("固件更新") {
                    Text("连接耳机，查看主副耳版本和电量。点“查询更新”，有适用的弹窗版时点“下载”。")
                    Text("下载后点“开始升级”，确认一次即可写入、安装并重启。保持前台和连接，完成后重连复核，切勿重复提交。")
                }
                Section("备份与维护 · 需要 60% 电量") {
                    Text("1. 点“连接耳机”，允许蓝牙访问，核对目标设备后查看两耳信息。")
                    Text("2. 可只保存当前备份，或选择目标固件，点“备份并检查”。App 自动选择兼容的最快方式。")
                    Text("3. 保存 ZIP 到“我的 iPhone”，回到 App 下载并校验成品包。导入网页或本 App 的旧备份时仍需备份当前版本。")
                    Text("4. 确认暂存，再单独确认安装。保持前台直到重启。断开后先重新连接并复核，不重复提交。")
                    Text("若暂存区存在未知数据或安装结果未确认，请停止操作并保留备份。无法确认设备时不会自动重写。")
                }
                Section("安装后重新配对") {
                    Text(
                        "双耳均复核通过后，如此前配对过，可在“设置”中打开“蓝牙”，点目标耳机旁的 ⓘ，选择“忽略此设备”并确认。首次配对跳过这一步。取消配对可能影响同一 Apple 账户下的其他设备。"
                    )
                    Text("按耳机说明重新进入配对模式并连接。戴好两耳，测试降噪、通透和长按同步。弹窗、图片及充电仓电量取决于设备配置，缺失时不要重复刷写。")
                }
                Section("网页实机演示") {
                    Button {
                        video = Movie(id: "Pro3-guide-mobile")
                    } label: {
                        Label("观看竖屏教程", systemImage: "play.rectangle")
                    }
                    Button {
                        video = Movie(id: "Pro3-guide")
                    } label: {
                        Label("观看横屏教程", systemImage: "play.rectangle")
                    }
                    Text("视频演示的是网页操作。iPhone 版直接访问蓝牙，不需要浏览器授权。仅点播放时加载视频。").font(.footnote).foregroundStyle(
                        .secondary)
                }
                Section("下载与排障") {
                    Text("已有备份时可直接点“只读检查备份 ZIP”。连接后可点“只读检查双耳配置”，不需要先做完整备份。检查不会写入或选择恢复目标。")
                    Text("下载可暂停。网络短暂中断时最多自动重试 3 次，连续 180 秒没有新数据才按超时处理。请保持前台和蓝牙连接，继续下载无需重做备份。")
                    Text("失败后可点“上传排障包”，填写微信号、手机号或邮箱并主动提交小报告。程序固件另行勾选，默认关闭。附件中断时小报告仍会保留。")
                    Text("反馈只用于排障和联系，保留不超过 7 天。上传不会触发刷写或重新提交安装。")
                }
                Section("成品包和隐私") {
                    Text("默认选择原生控制弹窗版。三种主控都显示 V310.1.865.11，靠完整校验值区分。只下载所选成品包，保留配对和校准区，不从用户备份生成安装包。")
                    ForEach(Firmware.allCases) { item in
                        DisclosureGroup(item.title + " · SHA-256") {
                            Text(item.detail)
                            Text("整包").font(.caption.bold())
                            Text(item.packageHash).font(.footnote.monospaced()).textSelection(.enabled)
                            Text("主控").font(.caption.bold())
                            Text(item.runningHash).font(.footnote.monospaced()).textSelection(.enabled)
                        }
                    }
                    Text(
                        "无需账号或付费。备份含私密设备数据，请妥善保管。App 不上传完整备份、配对和校准记录、名称或蓝牙地址。待复核时仅在本机保留目标和双耳摘要。下载或播放时，服务器可能留存 IP 地址、资源路径和请求状态等访问日志，用于提供服务和排查故障。"
                    )
                    Link(
                        "查看隐私说明",
                        destination: URL(
                            string:
                                "https://github.com/JoJoJoinme/ab1571am-pro3-native-iphone/blob/main/ios/PRIVACY.md"
                        )!)
                    if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
                    {
                        Text("EarbudLab \(version) (\(build))").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("使用指南")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .sheet(item: $video) { value in TutorialView(url: value.url) }
        }
    }
}

private struct TutorialView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer
    init(url: URL) { _player = State(initialValue: AVPlayer(url: url)) }
    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .onAppear { player.play() }.onDisappear { player.pause() }
                .navigationTitle("网页实机演示").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("关闭") {
                            player.pause()
                            dismiss()
                        }
                    }
                }
        }
    }
}
