import Foundation

/// Only the three one-byte preference values and structural checks can leave
/// Settings. Identifiers, key material and the rest of NVDM are never encoded.
struct PreferenceSummary: Sendable {
    let keys: [String]
    let offsets: [Int]
    let info: String
    init(lengths: [String: Int], limits: [String: Int], values: [String: UInt8], offsets: [String: Int]) {
        let names = ["FC04", "FB03", "FB00"]
        keys = names.map { key in
            guard let count = lengths[key] else { return "--" }
            return values[key].map { String(format: "%02X", $0) } ?? (count < 0 ? "++" : "!!")
        }
        self.offsets = names.map { offsets[$0] ?? -1 }
        info = ["FB00", "FB01", "FB17", "FB18", "FB02", "FB07", "FB19", "FB24"].map {
            (1...(limits[$0] ?? 1)).contains(lengths[$0] ?? 0) ? "1" : "0"
        }.joined()
    }
}

struct SupportEar: Sendable, Encodable {
    var level = -1
    var state = -1
    var mcu = "-"
    var boot = "-"
    var dsp = "-"
    var keys = ["-", "-", "-"]
    var offsets = [-1, -1, -1]
    var hashes: [String] { [boot, dsp, mcu] }
}

func allowedText(_ text: String, _ pattern: String) -> String {
    guard text.utf8.count < 128, let match = text.range(of: pattern, options: .regularExpression),
        match == text.startIndex..<text.endIndex
    else { return "-" }
    return text
}

/// A small, closed projection, built from observations already needed by the
/// workflow. This type itself is deliberately not Encodable.
public struct SupportEvidence: Sendable {
    var ears = [SupportEar(), SupportEar()]
    var routes = -1
    var binding = "-"
    var model = "-"
    var build = "-"
    var version = "-"
    var sdk = "-"
    var sample = "-"
    var info = ["-", "-"]
    var zip = false
    var last = "-"
    var role = -1
    var offset = -1
    var match = "-"
    private var programs: Data?
    private var capturedHashes: [[String]] = []
    public init() {}

    mutating func command(_ id: Int, role: Int, offset: Int) {
        switch id {
        case 0x301, 0x1e08, 0xd00, 0xd01, 0x402, 0x403, 0x431, 0x433, 0xa00,
            0xcd4, 0xcd6, 0xcd7, 0x1c01, 0x1c06, 0x1c07, 0x1c08, 0x1c0a, 0x1c11,
            0x1c12, 0x1c14, 0x1c1b, 0x1c1c:
            last = String(format: "%04x", id)
        default: last = "-"
        }
        self.role = (0...1).contains(role) ? role : -1
        self.offset = (0..<Flash.size).contains(offset) && offset % 256 == 0 ? offset : -1
    }

    mutating func recordProfile(_ profile: PairProfile) {
        model = "A3065"
        build = allowedText(
            profile.build,
            #"^20[0-9]{2}/[0-9]{2}/[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT [+-][0-9]{2}:[0-9]{2}$"#)
        let name = profile.sdk.split(separator: "_").first { $0.hasPrefix("V") }
        sdk = allowedText(
            String(name?.split(separator: ".").prefix(3).joined(separator: ".") ?? ""),
            #"^V[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$"#)
    }
    mutating func recordVersion(_ text: String) {
        version = allowedText(text, #"^V[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,4}\.[0-9]{1,4}$"#)
    }
    mutating func region(_ role: Int, range: Range<Int>, sum: String) {
        switch range {
        case Flash.boot: ears[role].boot = sum
        case Flash.dsp: ears[role].dsp = sum
        case Flash.mcu: ears[role].mcu = sum
        default: break  // In particular, never collect hashes of settings or storage.
        }
    }
    mutating func compareSamples(_ pair: [Data]) {
        if pair[0] != pair[1] {
            sample = "different"
        } else if pair[0].allSatisfy({ $0 == 255 }) {
            sample = "ff"
        } else if pair[0].allSatisfy({ $0 == 0 }) {
            sample = "zero"
        } else {
            sample = "equal"
        }
    }
    mutating func capture(_ snapshot: Snapshot) {
        zip = true
        compareSamples(snapshot.continuity.samples)
        binding =
            snapshot.bindings.count != 2
            ? "missing" : (snapshot.bindings[0] == snapshot.bindings[1] ? "same" : "distinct")
        for (i, prefs) in snapshot.diagnostics.enumerated() {
            ears[i].keys = prefs.keys
            ears[i].offsets = prefs.offsets
            info[i] = prefs.info
        }
        programs = nil
        guard binding == "distinct", model == "A3065", ears[0].mcu == ears[1].mcu else { return }
        // Only a live, validated pair enters here, never an imported ZIP. Copy
        // the allowlisted partitions into a fresh buffer, never retain a slice
        // of the 8 MiB image. Verify each ear even when deduplicating.
        var file = Data()
        for (index, range) in [Flash.boot, Flash.dsp, Flash.mcu].enumerated() {
            for i in 0..<2 {
                let data = snapshot.images[i].subdata(in: range)
                guard digest(data) == ears[i].hashes[index],
                    !(data.first == 0 || data.first == 255) || !data.allSatisfy({ $0 == data.first })
                else { return }
                if i == 0 || ears[0].hashes[index] != ears[1].hashes[index] { file.append(data) }
            }
        }
        capturedHashes = ears.map(\.hashes)
        programs = file
    }
    var attachment: Data? {
        guard binding == "distinct", match != "changed", capturedHashes == ears.map(\.hashes) else {
            return nil
        }
        return programs
    }
}

public enum FailureStage: String, Sendable {
    case connect, inspect, hardware, backup, archive, download, package, staging, staged, committing, sent,
        reboot
    case importing = "import"

    /// A local message selects a fixed code. No device text, OS errors, URL,
    /// contact, filenames or user-entered messages are copied into the report.
    func classify(_ message: String) -> (issue: String, reason: String) {
        if self == .download { return ("D304", "download") }
        if self == .reboot || self == .sent { return ("D402", "receipt") }
        if self == .committing { return ("D402", "commit") }
        if self == .importing { return ("D303", "archive") }
        if self == .archive { return ("D303", "export") }
        let cases: [(String, String, [String])] = [
            ("D102", "permission", ["允许此应用访问蓝牙", "蓝牙已关闭", "不支持所需的蓝牙服务"]),
            ("D104", "timeout", ["超时"]), ("D104", "disconnect", ["已断开", "连接已中断"]),
            ("D103", "route", ["路由", "等待互联"]), ("D110", "layout", ["分区"]),
            ("D110", "model", ["型号", "平台"]), ("D112", "hardware", ["启动程序", "音频程序"]),
            ("D113", "battery", ["电量"]), ("D114", "state", ["状态不一致", "已有暂存", "暂存区有"]),
            ("D203", "sample", ["抽样相同"]),
            ("D203", "identity", ["独立标识", "识别记录", "区分这两只", "与实际连接", "完全相同"]),
            ("D204", "integrity", ["配置区校验失败", "无效的校验值", "校验范围或连接耳错误"]),
            ("D302", "settings", ["配置区", "配置记录", "配置键"]),
            ("D111", "mismatch", ["校验值不一致，已停止", "版本不一致", "构建信息不一致", "角色发生变化"]),
            ("D204", "integrity", ["校验失败", "校验值不一致", "读页地址"]),
            ("D105", "response", ["回复", "拒绝", "未确认请求", "未接受", "回执异常"]),
            ("D104", "background", ["进入后台", "离开前台"]),
        ]
        for (issue, reason, words) in cases where words.contains(where: { message.contains($0) }) {
            return (self == .staging || self == .staged ? "D401" : issue, reason)
        }
        switch self {
        case .connect: return ("D102", "connect")
        case .backup: return ("D202", "mismatch")
        case .package: return ("D305", "prepare")
        case .staging, .staged: return ("D401", "stage")
        default: return ("D499", "unknown")
        }
    }
}
