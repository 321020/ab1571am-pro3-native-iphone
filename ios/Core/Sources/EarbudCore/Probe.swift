import Foundation

/// A complete observation. Role 0 is the connected ear, role 1 is its peer.
/// The order is not a left/right assignment or authorization to update.
public struct ProbeResult: Equatable {
    // Recognize the verified website build without adding an iOS installation target.
    public static let popupHash = "aa3d241e359d71d2694c5f9d62cdc700294e7d36bf95e12addab00c5eccbcfc9"
    public static let originalHash = "4618fb38ff33a8453ced99e3d797b6ebd5f841039748116d7cc2bf6c7a474fb4"
    public static let patchedHash = "4e472427dbb9c277a4ea030b2bf383a53e2c030ebd10f5d624e0dbab48c7b9e7"
    public let levels: [Int]
    public let version: String
    public let states: [Int]
    public let hashes: [String]
}

private struct ProbeFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func le16(_ n: Int) -> [UInt8] {
    [UInt8(truncatingIfNeeded: n), UInt8(truncatingIfNeeded: n >> 8)]
}

private func word(_ b: [UInt8], _ i: Int) -> Int {
    Int(b[i]) | (Int(b[i + 1]) << 8)
}

private func dword(_ b: [UInt8], _ i: Int) -> Int {
    word(b, i) | (word(b, i + 2) << 16)
}

/// One instance per connection. Only the metadata and fixed-scope queries
/// in the plan can be emitted. Timeouts and cancellation discard the instance.
public struct Probe {
    private enum Command: Int {
        case sdk = 0x0301
        case build = 0x1e08
        case destinations = 0x0d00
        case relay = 0x0d01
        case channel = 0x0cd4
        case level = 0x0cd6
        case version = 0x1c07
        case states = 0x1c12
        case partitions = 0x1c14
        case hash = 0x0431

        var finalType: UInt8 {
            switch self {
            case .sdk, .build, .destinations, .channel: return 0x5b
            default: return 0x5d
            }
        }

        func frame(_ body: [UInt8] = [], type: UInt8 = 0x5a) -> [UInt8] {
            [5, type] + le16(body.count + 2) + le16(rawValue) + body
        }
    }

    private struct Query {
        let command: Command
        let title: String
        let role: UInt8
        let inner: Command?

        init(_ command: Command, _ title: String, role: UInt8 = 0, inner: Command? = nil) {
            self.command = command
            self.title = title
            self.role = role
            self.inner = inner
        }

        var parameters: [UInt8] {
            switch command {
            case .level, .version: return [role]
            case .partitions: return [0]
            case .hash:
                // Storage 0, role, active MCU offset 0x1ca000, length 0x23e000.
                return [0, role, 0, 0xa0, 0x1c, 0, 0, 0xe0, 0x23, 0]
            default: return []
            }
        }
    }

    private static let plan: [Query] = [
        Query(.sdk, "核对连接耳 SDK"),
        Query(.build, "核对连接耳构建信息"),
        Query(.destinations, "查找另一耳"),
        Query(.relay, "核对另一耳 SDK", inner: .sdk),
        Query(.relay, "核对另一耳构建信息", inner: .build),
        Query(.channel, "确认双耳连接角色"),
        Query(.level, "读取连接耳电量"),
        Query(.level, "读取另一耳电量", role: 1),
        Query(.version, "读取连接耳固件版本"),
        Query(.version, "读取另一耳固件版本", role: 1),
        Query(.states, "读取双耳升级状态"),
        Query(.partitions, "检查双耳升级分区"),
        Query(.hash, "核对连接耳主控校验值"),
        Query(.hash, "核对另一耳主控校验值", role: 1),
    ]
    private static let version = "V310.1.865.11"
    private static let sdk = "IoT_SDK_for_BT_Audio_V3.10.0.c43sp_YFY_1"
    private static let sdkReply: [UInt8] = [UInt8(sdk.utf8.count + 1)] + Array(sdk.utf8) + [0]
    private static let buildReply: [UInt8] = {
        func field(_ s: String, _ width: Int) -> [UInt8] {
            Array(s.utf8) + [UInt8](repeating: 0, count: width - s.utf8.count)
        }
        var b: [UInt8] = [0]
        b += field("ab157x_evk", 16)
        b += field(sdk, 48)
        b += field("2026/10/12 15:44:12 GMT +08:00", 48)
        return b
    }()

    private var next = 0
    private var failed = false
    private var pending: [UInt8] = []
    private var frameCount = 0
    private var acked = false
    private var route: [UInt8]?
    private var levels: [Int] = []
    private var states: [Int] = []
    private var hashes: [String] = []
    public private(set) var result: ProbeResult?

    public init() {}

    public var outgoing: Data? {
        guard !failed, next < Self.plan.count else { return nil }
        let q = Self.plan[next]
        if let inner = q.inner {
            guard let route else { return nil }
            return Data(Command.relay.frame(route + inner.frame()))
        }
        return Data(q.command.frame(q.parameters))
    }

    public var step: String {
        if failed { return "检查已停止" }
        return next < Self.plan.count ? Self.plan[next].title : "双耳检查完成"
    }

    public var progress: Double { Double(next) / Double(Self.plan.count) }

    /// Returns true once this request has its final response. Never advance
    /// on a transport ACK, a partial notification, or an unrelated event.
    public mutating func receive(_ data: Data) throws -> Bool {
        guard !failed, next < Self.plan.count else { throw ProbeFailure("本次检查已结束。") }
        do {
            guard data.count <= 4096 - pending.count else { throw ProbeFailure("蓝牙接收数据超出限制。") }
            pending.append(contentsOf: data)
            let q = Self.plan[next]
            var complete = false
            while pending.count >= 4 {
                let n = word(pending, 2) + 4
                guard [5, 0x15].contains(pending[0]), (0x5a...0x5d).contains(pending[1]),
                    (6...1024).contains(n)
                else { throw ProbeFailure("蓝牙回复帧格式异常。") }
                if pending.count < n { break }
                let packet = Array(pending.prefix(n))
                pending.removeFirst(n)
                frameCount += 1
                guard frameCount <= 32 else { throw ProbeFailure("无关蓝牙回复过多，已停止。") }
                let id = word(packet, 4)
                if id == 0x1c03 || (id == 0x0900 && packet[1] == 0x5a && packet.dropFirst(6).first == 20) {
                    throw ProbeFailure("耳机取消操作或切换了连接角色，请重新检查。")
                }
                guard let command = Command(rawValue: id) else { continue }
                guard !complete, command == q.command else { throw ProbeFailure("耳机回复与当前检查步骤不符。") }
                if [.sdk, .build, .destinations, .relay].contains(command), packet[0] != 5 {
                    throw ProbeFailure("诊断回复通道不符。")
                }
                let body = Array(packet.dropFirst(6))
                if command.finalType == 0x5d && packet[1] == 0x5b {
                    guard !acked, body == [0] else { throw ProbeFailure("耳机拒绝查询或重复确认。") }
                    acked = true
                    continue
                }
                guard packet[1] == command.finalType else { throw ProbeFailure("耳机回复类型不符。") }
                try validate(body, for: q)
                complete = true
            }
            guard complete else { return false }
            // A partial next reply cannot belong to a not-yet-sent command.
            guard pending.isEmpty else { throw ProbeFailure("回复尾部存在未确认数据。") }
            next += 1
            frameCount = 0
            acked = false
            if next == Self.plan.count {
                result = ProbeResult(levels: levels, version: Self.version, states: states, hashes: hashes)
            }
            return true
        } catch {
            failed = true
            pending.removeAll()
            throw error
        }
    }

    private mutating func validate(_ b: [UInt8], for q: Query) throws {
        switch q.command {
        case .sdk, .build:
            guard b == (q.command == .sdk ? Self.sdkReply : Self.buildReply) else {
                throw ProbeFailure("连接耳平台、SDK 或构建时间不匹配。")
            }
        case .destinations:
            guard b.count.isMultiple(of: 2) else { throw ProbeFailure("双耳路由信息不完整。") }
            let peers = stride(from: 0, to: b.count, by: 2).filter { b[$0] == 5 }
            guard peers.count == 1, let i = peers.first else { throw ProbeFailure("未找到唯一的另一耳。") }
            route = [5, b[i + 1]]
        case .relay:
            guard let inner = q.inner, let route else { throw ProbeFailure("无法核对双耳路由。") }
            let expected = inner == .sdk ? Self.sdkReply : Self.buildReply
            guard b == route + inner.frame(expected, type: 0x5b) else {
                throw ProbeFailure("另一耳路由、SDK 或构建信息不匹配。")
            }
        case .channel:
            guard b.count == 2, b[0] == 0, b[1] <= 1 else { throw ProbeFailure("无法确认连接耳角色。") }
        case .level:
            guard b.count == 3, b[0] == 0, b[1] == q.role, b[2] <= 100 else {
                throw ProbeFailure("双耳电量或角色信息异常。")
            }
            levels.append(Int(b[2]))
        case .version:
            guard b == [0, q.role, UInt8(Self.version.utf8.count)] + Array(Self.version.utf8) else {
                throw ProbeFailure("双耳升级版本不匹配。")
            }
        case .states:
            guard b.count == 5, b[0] == 0 else { throw ProbeFailure("双耳升级状态回复异常。") }
            states = [word(b, 1), word(b, 3)]
        case .partitions:
            guard b.count == 20, b[0] == 0, b[1] == 0 else { throw ProbeFailure("无法核对双耳升级分区。") }
            for i in [2, 11] {
                guard b[i] == 0, dword(b, i + 1) == 0x4b1000,
                    (0x241000...0x33f000).contains(dword(b, i + 5))
                else {
                    throw ProbeFailure("双耳升级分区位置或大小不匹配。")
                }
            }
        case .hash:
            guard b.count == 43, b[0] == 0, b.dropFirst().starts(with: q.parameters) else {
                throw ProbeFailure("主控校验范围或角色不符。")
            }
            let digest = b.suffix(32).map { String(format: "%02x", $0) }.joined()
            guard digest == ProbeResult.originalHash || digest == ProbeResult.patchedHash else {
                throw ProbeFailure("当前主控校验值不在已知版本中。")
            }
            if let first = hashes.first, first != digest { throw ProbeFailure("两耳主控校验值不一致。") }
            hashes.append(digest)
        }
    }
}
