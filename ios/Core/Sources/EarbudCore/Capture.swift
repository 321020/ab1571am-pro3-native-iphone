import Foundation

private struct Section {
    let end: Int
    let label: String
    let holes: [Range<Int>]
    let shared: Bool
    init(_ end: Int, _ label: String, _ holes: [Range<Int>] = [], shared: Bool = false) {
        self.end = end
        self.label = label
        self.holes = holes
        self.shared = shared
    }
}

// Aligned sections cover the whole flash. An empty-looking candidate is never
// accepted until its byte-for-byte digest matches the device's own computation.
private let sections = [
    Section(0x14000, "启动区"),
    Section(0x1ca000, "音频程序", [0xd0000..<0x1ca000], shared: true),
    Section(0x408000, "主控程序", [0x367000..<0x408000], shared: true),
    Section(0x4b1000, "设备数据", [0x428000..<0x46f000, 0x497000..<0x4b1000]),
    Section(0x6f0000, "暂存区", [0x4b1000..<0x6f0000]),
    Section(0x7ef000, "保留区", [0x6f0000..<0x7ef000]),
    Section(Flash.size, "单耳配置"),
]

extension Wire {
    func capture(_ info: Inspection, progress: OperationProgress) async throws -> Snapshot {
        try info.eligible(for: nil)
        let initial = try await continuity(info, verification: { role, fraction in
            progress("核对双耳识别记录 \(Int((Double(role) + fraction) * 50))%", 0)
        })
        var images = [Data]()
        var records = [Coverage]()
        for index in 0...1 {
            let tag = index == 0 ? "连接耳" : "另一耳"
            let route = index == 0 ? nil : info.peer
            var data = Data(repeating: 255, count: Flash.size)
            var record = Coverage(blank: 0)
            var start = 0
            func show(_ text: String, done: Int) {
                progress(text, Double(index * Flash.size + min(done, Flash.size - 1)) / Double(Flash.size * 2))
            }
            for part in sections {
                let range = start..<part.end
                var loaded = 0
                func fill(_ r: Range<Int>) async throws {
                    if r.isEmpty { return }
                    try await pages(r, peer: route) { pos, bytes in
                        if pos == Flash.sample {
                            try require(initial.samples[index].elementsEqual(bytes), "设备与开始备份时不同，已停止。")
                        }
                        data.replaceSubrange(pos..<(pos + 256), with: bytes)
                        loaded += 256
                        record.read += 256
                        if loaded % 16384 == 0 { show("读取" + tag + "的" + part.label, done: start + loaded) }
                    }
                }
                show("读取" + tag + "的" + part.label, done: start)
                if !info.fast {
                    try await fill(range)
                } else {
                    if index == 1 && part.shared {
                        data.replaceSubrange(range, with: images[0][range])
                        record.shared += range.count
                    } else {
                        var pos = start
                        for hole in part.holes {
                            try await fill(pos..<hole.lowerBound)
                            pos = hole.upperBound
                        }
                        try await fill(pos..<part.end)
                    }
                    show("核对" + tag + "的" + part.label, done: start + loaded)
                    let proof = try await region(UInt8(index), range)
                    if part.shared {
                        try require(
                            proof == (range == Flash.dsp ? Flash.dspHash : info.hash),
                            "备份期间程序发生变化。")
                    }
                    if digest(data[range]) != proof {
                        if !part.shared { for hole in part.holes { try await fill(hole) } }
                        try require(digest(data[range]) == proof, tag + "的" + part.label + "与设备校验值不一致。")
                    }
                }
                start = part.end
            }
            try require(start == Flash.size, "备份范围不完整。")
            try require(info.observed.count == 2, "缺少程序校验值。")
            let expectedProgram = info.observed[index]
            try require(
                digest(data[Flash.boot]) == expectedProgram.boot && digest(data[Flash.dsp]) == expectedProgram.dsp,
                "备份中的程序与预检校验值不一致。")
            if !info.fast && !initial.ordered.isEmpty {
                let expected = try await region(UInt8(index), Flash.configRegion)
                try require(digest(data[Flash.configRegion]) == expected, tag + "的配置区校验失败。")
            }
            _ = try await continuity(info, expected: initial)
            images.append(data)
            record.blank = Flash.size - record.read - record.shared
            if info.fast {
                try record.validate(index)
                records.append(record)
            }
        }
        let snapshot = try Snapshot(images, hash: info.hash, coverage: info.fast ? records : nil)
        try require(snapshot.continuity == initial, "备份与初始双耳的识别记录或连接顺序不匹配。")
        return snapshot
    }
}
