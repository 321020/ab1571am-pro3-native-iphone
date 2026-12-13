import Foundation

/// A sample never flows back into the probe and can never identify a connected device.
public struct Report: Equatable {
    public let isDemo: Bool
    public let levels: [Int]
    public let states: [Int]
    public let version: String
    public let hashes: [String]
    public let build: String

    public init(checked p: ProbeResult, build: String = "2026/10/12 15:44:12 GMT +08:00") {
        isDemo = false
        self.build = build
        levels = p.levels
        version = p.version
        states = p.states
        hashes = p.hashes
    }

    public static var sample: Report { Report() }
    private init() {
        isDemo = true
        build = Flash.build
        levels = [88, 83]
        version = "V310.1.865.11"
        states = [0xffff, 0xffff]
        hashes = [ProbeResult.originalHash, ProbeResult.originalHash]
    }

    public var variant: String {
        guard hashes.count == 2, hashes[0] == hashes[1] else { return "双耳不一致" }
        switch hashes[0] {
        case ProbeResult.originalHash: return "原版主控"
        case ProbeResult.patchedHash: return "修改版主控"
        case ProbeResult.popupHash: return "原生控制弹窗版"
        default: return "未知主控"
        }
    }

    public var batteryNote: String {
        if levels.contains(where: { $0 < 60 }) { return "至少一耳电量低于 60%，建议先充电。" }
        return "两耳电量均达到 60%。"
    }

    public var stateNote: String {
        switch states {
        case [0xffff, 0xffff]: return "两耳均报告空闲。"
        case [0x0101, 0x0101]: return "两耳均报告上次安装已完成。"
        case [0x0311, 0x0311]: return "两耳均有暂存记录，请勿重复操作。"
        default: return "状态未知或双耳不同步，请停止固件操作。"
        }
    }

    public func exportText() -> String {
        let status = states.map { String(format: "0x%04X", $0) }.joined(separator: " / ")
        return [
            isDemo ? "【演示数据】非实机检测结果" : "Pro 3 双耳只读检测报告",
            "范围　AB157x · " + build,
            "版本　" + version + " · " + variant,
            "连接耳　电量 \(levels[0])%　主控 SHA-256　\(hashes[0])",
            "另一耳　电量 \(levels[1])%　主控 SHA-256　\(hashes[1])",
            "双耳电量差　\(abs(levels[0] - levels[1])) 个百分点",
            batteryNote, "升级状态　" + status, stateNote,
            "此报告不含蓝牙地址或设备名称。只读检测不能证明可以安全刷写。",
        ].joined(separator: "\n")
    }
}
