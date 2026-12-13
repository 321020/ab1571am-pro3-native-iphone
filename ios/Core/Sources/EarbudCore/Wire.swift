import Foundation

/// Implemented by CoreBluetooth on the phone and by a deterministic peer in tests.
/// No arbitrary address, filename or outgoing packet is accepted by the app UI.
@MainActor public protocol EarbudLink: AnyObject {
    var connected: Bool { get }
    func send(_ packet: Data, splitProof: Bool) async throws
    func nextFrame(timeout: TimeInterval) async throws -> Data
    func close()
}

public struct GATTFramer {
    private var partial = [UInt8]()
    public init() {}

    /// Use short acknowledged characteristic writes, never an unbounded ATT long write.
    /// The two halves of the read-only transport test must arrive in order at the device.
    public static func fragments(_ frame: Data, limit: Int, splitProof: Bool) throws -> [Data] {
        let bytes = Array(frame)
        try require(
            (6...530).contains(bytes.count) && [5, 21].contains(bytes[0]) && bytes[1] == 90
                && bytes.le(2) + 4 == bytes.count && limit >= 20, "蓝牙写入长度或帧格式不支持。")
        if splitProof {
            try require(
                bytes[0] == 5 && bytes.le(4) == 0x431 && bytes.count == 16,
                "只能使用只读查询验证分段。")
        }
        let width = splitProof ? 8 : min(limit, 512)
        return stride(from: 0, to: bytes.count, by: width).map {
            Data(bytes[$0..<min(bytes.count, $0 + width)])
        }
    }

    public mutating func feed(_ bytes: Data) throws -> [Data] {
        try require(!bytes.isEmpty && bytes.count <= 16_384 - partial.count, "蓝牙回复长度异常。")
        partial.append(contentsOf: bytes)
        var packets = [Data]()
        while partial.count >= 4 {
            let size = partial.le(2) + 4
            try require(
                [5, 21].contains(partial[0]) && (90...93).contains(partial[1]) && (6...8196).contains(size),
                "蓝牙回复帧格式异常，已停止。")
            if partial.count < size { break }
            let data = Data(partial.prefix(size))
            partial.removeFirst(size)
            try require(![0x1c03, 0x1c15].contains(data.le(4)), "耳机已取消本次操作。")
            packets.append(data)
            try require(packets.count <= 48, "蓝牙消息过多，请断开其他耳机工具。")
        }
        return packets
    }
}

struct Frame {
    let pipe: UInt8
    let type: UInt8
    let id: Int
    let body: [UInt8]
    init(_ data: Data) throws {
        let raw = Array(data)
        try require(
            (6...8196).contains(raw.count) && raw.le(2) + 4 == raw.count && [5, 21].contains(raw[0])
                && (90...93).contains(raw[1]), "蓝牙回复长度或类型不匹配。")
        pipe = raw[0]
        type = raw[1]
        id = raw.le(4)
        body = Array(raw.dropFirst(6))
    }
    static func make(_ id: Int, _ body: [UInt8] = [], session: Bool = false) -> Data {
        var bytes: [UInt8] = [session ? 21 : 5, 90]
        bytes += little(body.count + 2, 2)
        bytes += little(id, 2)
        bytes += body
        return Data(bytes)
    }
}

@MainActor final class Wire {
    let link: EarbudLink
    var support = SupportEvidence()
    var receivedSwitch: UInt8?
    var switching = false
    let pause: (UInt64) async throws -> Void
    init(_ link: EarbudLink, pause: @escaping (UInt64) async throws -> Void) {
        self.link = link
        self.pause = pause
    }

    func send(
        _ id: Int, _ payload: [UInt8], session: Bool = false, splitProof: Bool = false,
        role: Int = -1, offset: Int = -1
    ) async throws {
        try Task.checkCancellation()
        try require(link.connected, "耳机连接已断开。")
        support.command(id, role: role, offset: offset)
        try await link.send(Frame.make(id, payload, session: session), splitProof: splitProof)
    }

    func receive(_ id: Int, session: Bool = false, timeout: TimeInterval = 15) async throws -> Frame {
        let deadline = Date().addingTimeInterval(timeout)
        for _ in 0..<32 {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            try require(remaining > 0, "等待耳机回复超时。")
            let r = try await Frame(link.nextFrame(timeout: remaining))
            if r.id == 0x1c03 || r.id == 0x1c15 { throw WorkflowError("耳机已取消本次操作。") }
            if r.id == 0x900 && r.type == 90 && r.body.first == 20 {
                try require(
                    switching && receivedSwitch == nil && r.body.count == 4 && r.body[1] == 0 && r.body[2] == 0
                        && r.body[3] <= 1, "双耳连接角色意外变化。")
                receivedSwitch = r.body[3]
                if id == 0x900 { return r }
                continue
            }
            // Ordinary headset status events may be interleaved with the transaction.
            if [0x2100, 0x1c1f].contains(r.id) || r.type == 92 { continue }
            try require(
                r.id == id && r.pipe == (session ? 21 : 5) && [91, 93].contains(r.type),
                "收到不属于当前请求的回复，已停止。")
            return r
        }
        throw WorkflowError("无关的耳机消息过多。")
    }

    /// All control replies carry status. A relay ACK never satisfies its nested query.
    func control(
        _ id: Int, _ args: [UInt8] = [], ack: Bool = false, session: Bool = false,
        proof: Bool = false, role: Int = -1, offset: Int = -1
    ) async throws -> [UInt8] {
        try await send(id, args, session: session, splitProof: proof, role: role, offset: offset)
        let timeout: TimeInterval = id == 0x431 ? 35 : 15
        var r = try await receive(id, session: session, timeout: timeout)
        if !ack && r.type == 91 {
            try require(r.body == [0], id == 0x1c08 ? "耳机未接受升级，请先停止播放和通话。" : "耳机未确认请求。")
            r = try await receive(id, session: session, timeout: timeout)
        }
        try require(r.type == (ack ? 91 : 93) && r.body.first == 0, "耳机拒绝操作或确认类型错误，已停止。")
        return Array(r.body.dropFirst())
    }

    func nested(_ r: Frame, _ id: Int, _ peer: [UInt8]?) throws -> [UInt8] {
        var response = r
        if let peer {
            try require(r.type == 93 && r.id == 0xd01 && r.body.starts(with: peer), "另一耳的路由不匹配。")
            response = try Frame(Data(r.body.dropFirst(2)))
        }
        try require(response.id == id && response.type == 91 && response.pipe == 5, "读取回复与当前查询不符。")
        return response.body
    }

    func read(_ id: Int, _ peer: [UInt8]? = nil, key: Int? = nil) async throws -> [UInt8] {
        var payload: [UInt8] = []
        if let key {
            try require(id == 0xa00 && [0xfb02, 0xf33e, 0xf33f].contains(key), "不允许查询该配置。")
            payload = little(key, 2) + [0xe8, 3]
        } else {
            try require([0x301, 0x1e08].contains(id) || (id == 0xd00 && peer == nil), "无效的诊断操作。")
        }
        if let peer {
            try await send(0xd01, peer + Array(Frame.make(id, payload)), role: 1)
        } else {
            try await send(id, payload, role: 0)
        }
        var r = try await receive(peer == nil ? id : 0xd01)
        if peer != nil && r.type == 91 {
            try require(r.body == [0], "另一耳未接受查询。")
            r = try await receive(0xd01)
        }
        return try nested(r, id, peer)
    }

    /// Bounded groups. Page replies are addressed and may arrive out of order.
    func pages(_ range: Range<Int>, peer: [UInt8]?, consume: (Int, [UInt8]) throws -> Void) async throws {
        try require(
            range.lowerBound >= 0 && range.upperBound <= Flash.size && range.lowerBound % 256 == 0
                && range.upperBound % 256 == 0, "读取超出设备范围。")
        for offset in stride(from: range.lowerBound, to: range.upperBound, by: 1024) {
            var wanted = Set<Int>()
            for p in stride(from: offset, to: min(offset + 1024, range.upperBound), by: 256) {
                let address = Flash.base + p
                let payload: [UInt8] = [0, 1] + little(address)
                if let peer {
                    try await send(0xd01, peer + Array(Frame.make(0x403, payload)), role: 1, offset: p)
                } else {
                    try await send(0x403, payload, role: 0, offset: p)
                }
                wanted.insert(address)
            }
            var ackLimit = wanted.count
            while !wanted.isEmpty {
                let r = try await receive(peer == nil ? 0x403 : 0xd01, timeout: 10)
                if peer != nil && r.type == 91 {
                    try require(r.body == [0] && ackLimit > 0, "另一耳拒绝或重复确认读页。")
                    ackLimit -= 1
                    continue
                }
                let b = try nested(r, 0x403, peer)
                try require(b.count == 264 && b.prefix(3).elementsEqual([0, 0, 0]), "耳机读页失败。")
                let address = b.le(4, 4)
                guard wanted.remove(address) != nil else { throw WorkflowError("读页地址错误或重复。") }
                try consume(address - Flash.base, Array(b.dropFirst(8)))
            }
        }
    }

    func sample(_ peer: [UInt8]?) async throws -> Data {
        var bytes = Data()
        try await pages(Flash.sample..<(Flash.sample + 256), peer: peer) { _, b in bytes = Data(b) }
        return bytes
    }
}
