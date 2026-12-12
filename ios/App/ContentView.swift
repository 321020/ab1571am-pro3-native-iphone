import SwiftUI
import EarbudCore

struct ContentView: View {
    @StateObject private var bluetooth = BluetoothProbe()
    @Environment(\.scenePhase) private var scene

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    connection
                    if let report = bluetooth.report {
                        results(report)
                        export(report)
                    }
                    DisclosureGroup("检测范围") {
                        Text("仅核对第三方 AB1571AM Pro 3 指定构建。通过系统已连接的 GATT 服务发送查询。不会读取配对数据、上传结果、写入固件或改变耳机配置。检测完成后释放连接。")
                            .foregroundStyle(.secondary)
                            .font(.subheadline)
                            .padding(.top, 6)
                    }
                    .panel()
                }
                .padding(18)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("耳机检测")
        }
        .tint(.indigo)
        .onChange(of: scene) { phase in
            if phase == .background { bluetooth.cancel() }
        }
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Pro 3", systemImage: "earbuds")
                    .font(.title2.bold())
                Spacer()
                Text("只读").font(.subheadline.weight(.medium))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.indigo.opacity(0.12), in: Capsule())
            }
            Text(bluetooth.status)
            if let error = bluetooth.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if bluetooth.busy {
                if bluetooth.choices.isEmpty {
                    if bluetooth.progress > 0 {
                        ProgressView(value: bluetooth.progress)
                    } else { ProgressView() }
                } else {
                    ForEach(bluetooth.choices) { item in
                        Button { bluetooth.select(item.id) } label: {
                            VStack(alignment: .leading) {
                                Text(item.label)
                                Text("本机标识尾号 " + String(item.id.uuidString.suffix(4))).font(.caption)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                Button("停止检测") { bluetooth.cancel() }.buttonStyle(.bordered)
            } else {
                Button { bluetooth.start() } label: {
                    Label("查找已连接耳机", systemImage: "wave.3.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                if bluetooth.report?.isDemo != true {
                    Button("查看示例报告") { bluetooth.loadSample() }
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(20)
        .background(LinearGradient(colors: [.blue.opacity(0.11), .indigo.opacity(0.16)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 24))
    }

    private func results(_ r: Report) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if r.isDemo {
                Label("演示数据 · 未连接耳机", systemImage: "doc.text.magnifyingglass")
                    .font(.subheadline.bold()).foregroundStyle(.orange)
            }
            Text("双耳概况").font(.title3.bold())
            HStack(spacing: 14) {
                battery("连接耳", r.levels[0])
                battery("另一耳", r.levels[1])
            }
            LabeledContent("固件版本", value: r.version)
            LabeledContent("主控校验", value: r.variant)
            Divider()
            Text(r.batteryNote)
            Text(r.stateNote)
            Text("连接角色与左右耳不固定。此结果不能作为刷写许可。")
                .font(.footnote).foregroundStyle(.secondary)
        }.panel()
    }

    private func battery(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text("\(value)%").font(.title.bold().monospacedDigit())
            ProgressView(value: Double(value), total: 100)
                .tint(value < 60 ? Color.orange : Color.green)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func export(_ r: Report) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("诊断报告", systemImage: "doc.text").font(.headline)
            Text("汇总双耳主控校验值、升级状态和电量差，方便留档或交给维修人员。")
                .foregroundStyle(.secondary)
            DisclosureGroup("查看报告内容") {
                Text(r.exportText()).font(.footnote.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled).padding(.top, 8)
            }
            ShareLink(item: r.exportText()) {
                Label("分享文本报告", systemImage: "square.and.arrow.up")
            }.buttonStyle(.borderedProminent)
        }
        .panel()
    }
}

private extension View {
    func panel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 20))
    }
}
