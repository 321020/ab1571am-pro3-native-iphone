import Foundation

/// The only source of page bytes is an exact, pinned distribution container.
struct Installation {
    struct Page {
        let offset: Int
        let record: [UInt8]
    }
    let target: Firmware
    let pages: [Page]
    let sectors: Set<Int>
    let alreadyStaged: Bool
    let fast: Bool
    let bindings: [String]

    init(_ file: Data, target: Firmware, snapshot: Snapshot, source: Inspection, restore: BackupReference?)
        throws
    {
        try source.eligible(for: target)
        try require(source.hash == snapshot.hash, "当前主控与本次备份不同。")
        try snapshot.checkHardware()
        try require(snapshot.profileID == source.profileID, "备份程序组合与连接的双耳不符。")
        if snapshot.continuity.samples[0] == snapshot.continuity.samples[1] {
            try require(
                source.canVerifyEqualSamples && snapshot.continuity.ordered.count == 2,
                "两耳抽样相同，缺少可复核的双耳记录。")
        }
        if let restore {
            try require(
                restore.target == target && restore.bindings == snapshot.bindings,
                "所选 ZIP 与当前两耳或目标固件不一致。")
        }
        let stored = try snapshot.staged(target)
        try self.init(file, target: target, source: source, stored: stored, bindings: snapshot.bindings)
    }

    init(update file: Data, source: Inspection, stored: Bool, bindings: [String]) throws {
        try source.updateReady()
        try self.init(file, target: .popup, source: source, stored: stored, bindings: bindings)
    }

    private init(_ file: Data, target: Firmware, source: Inspection, stored: Bool, bindings: [String]) throws {
        try require(!stored || source.states == [0xffff, 0xffff], "已有暂存记录，请先核实两耳状态。")
        try target.verify(file)
        let bytes = Array(file)
        var list = [Page]()
        var blocks = Set<Int>()
        for i in stride(from: 0, to: bytes.count, by: 256) {
            let bytesAtPage = bytes[i..<(i + 256)]
            if bytesAtPage.allSatisfy({ $0 == 255 }) { continue }
            let address = Flash.storage.lowerBound + i
            var record = [Self.crc8(bytesAtPage)]
            record += little(address)
            record += bytesAtPage
            list.append(Page(offset: address, record: record))
            blocks.insert(i / 4096)
        }
        try require(list.count == 6608 && blocks.count == 414, "成品包数据页布局异常。")
        self.pages = list
        self.sectors = blocks
        self.target = target
        self.alreadyStaged = stored
        self.fast = (source.online ? source.onlineFast : source.fast) && !stored
        self.bindings = bindings
    }

    private static func crc8(_ data: ArraySlice<UInt8>) -> UInt8 {
        var c: UInt8 = 0
        for byte in data {
            c ^= byte
            for _ in 0..<8 { c = (c << 1) ^ (c & 128 != 0 ? 0x31 : 0) }
        }
        var r: UInt8 = 0
        for _ in 0..<8 {
            r = (r << 1) | (c & 1)
            c >>= 1
        }
        return r
    }
}

extension Wire {
    func expect(_ id: Int, _ args: [UInt8], _ echo: [UInt8], ack: Bool = false) async throws {
        let answer = try await control(id, args, ack: ack, session: true)
        try require(answer == echo, "升级步骤未收到匹配的确认。已停止，不会自动重试。")
    }

    func verifyStored(_ plan: Installation, session: Bool = true) async throws {
        for role: UInt8 in [0, 1] {
            let sha = try await region(role, Flash.storage, session: session)
            try require(sha == plan.target.packageHash, "双耳暂存包校验未通过，禁止提交。")
        }
    }

    func ready(_ plan: Installation) async throws {
        let values = try await states(session: true)
        try require(values == [0x311, 0x311], "两耳未同时完成暂存，禁止安装。")
        try await verifyStored(plan)
    }

    func verifyMap(_ plan: Installation, pass: Int) async throws {
        let base = Flash.storage.lowerBound
        for role: UInt8 in [0, 1] {
            for i in stride(from: 0, to: Flash.storage.count, by: 0x80000) {
                let length = min(0x80000, Flash.storage.count - i)
                let scope: [UInt8] = [0, role] + little(base + i) + little(length)
                let map = try await control(0x433, scope, session: true)
                let size = (length + 32767) / 32768
                try require(
                    map.count == 12 + size && map.starts(with: scope) && map.le(10) == size,
                    "暂存区映射范围错误。")
                for bit in 0..<(length / 4096) {
                    let blank = map[12 + (bit >> 3)] & (0x80 >> (bit & 7)) != 0
                    let required =
                        (plan.alreadyStaged || (pass == 1 && role == 1))
                        && plan.sectors.contains(i / 4096 + bit)
                    try require(blank != required, "暂存区存在未知内容或写入位置不符，不会擦除。")
                }
            }
        }
    }

    /// Replies may arrive out of order, but a gap at the front always holds
    /// the entire window back. No packet is ever retried.
    private func program(_ plan: Installation, pass: Int, interval: Int, progress: OperationProgress)
        async throws
    {
        let pages = plan.pages
        let window = plan.fast ? 4 : 3
        let count = pages.count / 2
        var sent = 0
        var first = 0
        var waiting = [Int: Int]()
        var received = Set<Int>()
        while first < count {
            let bound = plan.fast ? first + window : ((first / window) + 1) * window
            while sent < min(bound, count) {
                let a = pages[sent * 2]
                let b = pages[sent * 2 + 1]
                let packet: [UInt8] = [0, 2] + a.record + b.record
                try await send(0x402, packet, session: true, role: pass, offset: a.offset)
                waiting[a.offset] = sent
                sent += 1
            }
            let ack = try await receive(0x402, session: true)
            let bytes = ack.body
            try require(
                ack.type == 91 && bytes.count == 11 && Array(bytes.prefix(3)) == [0, 0, 2],
                "写入回执异常。请停止操作，不要重复刷写。")
            guard let i = waiting.removeValue(forKey: bytes.le(3, 4)), bytes.le(7, 4) == pages[i * 2 + 1].offset
            else {
                throw WorkflowError("写入地址不符或回执重复。")
            }
            received.insert(i)
            while received.remove(first) != nil { first += 1 }
            if first % 8 == 0 || first == count {
                let n = Double(pass * count + first) / Double(2 * count)
                progress(pass == 0 ? "写入第一耳暂存区" : "写入第二耳暂存区", n)
            }
            if !plan.fast && first == sent { try await pause(UInt64(interval + 10)) }
        }
        try require(waiting.isEmpty && received.isEmpty, "存在未确认的写入数据。")
    }

    func verifySplitReads(_ source: Inspection) async throws {
        // Prove the actual headset can reassemble a split read-only command.
        // No state or firmware changes are made until both checks succeed.
        for role: UInt8 in [0, 1] {
            let hash = try await region(role, Flash.mcu, proof: true)
            try require(hash == (source.online ? source.hashes[Int(role)] : source.hash), "分段通信复核失败，未开始写入。")
        }
    }

    func programPair(
        _ plan: Installation, source: Inspection, foreground: () -> Bool,
        progress: OperationProgress
    ) async throws {
        if plan.alreadyStaged { try await verifyStored(plan, session: false) }
        try await verifySplitReads(source)
        let mode: UInt8 = plan.fast ? 1 : 0
        for pass in 0...1 {
            progress("核对双耳暂存区", Double(pass) / 2)
            try await pause(220)
            try require(foreground(), "请保持应用在前台。")
            try await expect(0x1c08, [3, mode], [3, mode])
            try await pause(220)
            let answer = try await control(0x1c1c, [1, 0], session: true)
            try require(
                answer.count == 4 && answer[0] == 1 && answer[1] == 0 && [200, 350].contains(answer.le(2)),
                "耳机返回了未经验证的传输参数。")
            try await pause(300)
            try await verifyMap(plan, pass: pass)
            if plan.alreadyStaged {
                try await verifyStored(plan)
            } else if pass == 1 {
                let sha = try await region(1, Flash.storage, session: true)
                try require(sha == plan.target.packageHash, "换耳后第一耳成品包校验失败。")
            }
            try require(foreground(), "应用已离开前台，请先核实两耳状态。")
            try await pause(220)
            try await expect(0x1c0a, [], [], ack: true)
            try await pause(220)
            try await expect(0x1c06, [0x10, 3], [0x10, 3], ack: true)
            try await pause(350)
            if !plan.alreadyStaged {
                try await program(plan, pass: pass, interval: answer.le(2), progress: progress)
            }
            try await expect(0x1c01, [1, 0, 0], [1, 0, 0])
            try await pause(220)
            try await expect(0x1c06, [0x11, 3], [0x11, 3], ack: true)
            try await pause(220)
            let s = try await states(session: true)
            try require(s == [0x311, pass == 0 ? source.states[1] : 0x311], "双耳暂存状态不匹配。")
            if pass == 0 {
                progress("切换连接耳", 0.5)
                try await pause(1200)
                switching = true
                receivedSwitch = nil
                try await expect(0xcd7, [], [])
                if receivedSwitch == nil { _ = try await receive(0x900, timeout: 8) }
                switching = false
                try require(receivedSwitch == 1 - source.channel, "没有收到正确的换耳通知。")
                try await pause(500)
                let next = try await liveState(online: source.online)
                let matched = source.online ? next.versions == Array(source.versions.reversed()) : next.version == source.version
                try require(
                    next.channel == 1 - source.channel && next.levels.allSatisfy { $0 >= (source.online ? 21 : 60) }
                        && matched && next.states == [source.states[1], 0x311],
                    "换耳后的电量、版本或状态不匹配，禁止继续。")
            }
        }
        progress("复核两耳暂存包", 1)
        try await ready(plan)
    }
}
