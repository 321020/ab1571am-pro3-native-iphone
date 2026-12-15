import Foundation

public typealias OperationProgress = @MainActor (_ message: String, _ fraction: Double) -> Void

// Equal samples require verified configuration and live, ordered identities.
struct PairContinuity: Equatable, Sendable {
    let samples: [Data]
    let ordered: [String]
}

struct PairProfile: Equatable {
    let sdk: String
    let build: String
    let peer: [UInt8]
}

struct LiveState {
    let channel: UInt8
    let levels: [Int]
    let version: String
    let states: [Int]
    let versions: [String]
}

extension Wire {
    func textField(_ input: ArraySlice<UInt8>) throws -> String {
        guard let zero = input.firstIndex(of: 0), zero != input.startIndex,
            input[zero...].allSatisfy({ $0 == 0 }), input[..<zero].allSatisfy({ (32...126).contains($0) })
        else { throw WorkflowError("无法识别耳机构建信息。") }
        return String(decoding: input[..<zero], as: UTF8.self)
    }

    func model(_ peer: [UInt8]?) async throws -> (String, String) {
        let sdk = try await read(0x301, peer)
        let build = try await read(0x1e08, peer)
        try require(
            (3...49).contains(sdk.count) && Int(sdk[0]) == sdk.count - 1 && build.count == 113 && build[0] == 0,
            "双耳平台信息异常。")
        let name = try textField(sdk[1...])
        let board = try textField(build[1..<17])
        let copy = try textField(build[17..<65])
        try require(
            board == "ab157x_evk" && name == copy && name.hasPrefix("IoT_SDK_for_BT_Audio_"),
            "不支持此耳机平台。")
        let code = try await read(0x0a00, peer, key: 0xfb02)
        try require(code == [5, 0] + Array("A3065".utf8), "耳机型号不匹配，仅支持本项目验证过的第三方 Pro 3。")
        var header = Data(count: 768)
        try await pages(0..<768, peer: peer) { pos, bytes in
            header.replaceSubrange(pos..<(pos + 256), with: bytes)
        }
        try Flash.validateLayout(header)
        return (name, try textField(build[65...]))
    }

    func profile(online: Bool = false) async throws -> PairProfile {
        let local = online ? ("", "") : try await model(nil)
        let routes = try await read(0xd00)
        try require(routes.count % 2 == 0, "双耳路由异常。")
        let choices = stride(from: 0, to: routes.count, by: 2).filter { routes[$0] == 5 }
        support.routes = min(2, choices.count)
        guard choices.count == 1, let index = choices.first else { throw WorkflowError("请取出双耳，等待互联后重试。") }
        let route: [UInt8] = [5, routes[index + 1]]
        if online {
            for peer in [nil, Optional(route)] {
                let board = try await read(0x1e08, peer)
                try require(board.count >= 17 && board[0] == 0, "无法识别平台。")
                let platform = try textField(board[1..<17])
                let code = try await read(0x0a00, peer, key: 0xfb02)
                try require(platform == "ab157x_evk" && code == [5, 0] + Array("A3065".utf8),
                            "这款耳机暂时没有可用的弹窗固件。")
            }
            return PairProfile(sdk: "", build: "", peer: route)
        }
        let other = try await model(route)
        try require(local == other, "两耳的构建信息不一致，请停止操作。")
        return PairProfile(sdk: local.0, build: local.1, peer: route)
    }

    func charge(session: Bool = false) async throws -> [Int] {
        var levels = [Int]()
        for role: UInt8 in [0, 1] {
            let r = try await control(0xcd6, [role], session: session, role: Int(role))
            try require(r.count == 2 && r[0] == role && r[1] <= 100, "无法确认双耳电量。")
            levels.append(Int(r[1]))
            support.ears[Int(role)].level = Int(r[1])
        }
        return levels
    }

    func states(session: Bool = false) async throws -> [Int] {
        let r = try await control(0x1c12, session: session)
        try require(r.count == 4, "双耳升级状态缺失。")
        support.ears[0].state = r.le(0)
        support.ears[1].state = r.le(2)
        return [r.le(0), r.le(2)]
    }

    func liveState(online: Bool = false) async throws -> LiveState {
        let c = try await control(0xcd4, ack: true)
        try require(c.count == 1 && c[0] <= 1, "连接声道未知。")
        let levels = try await charge()
        var versions = [String]()
        for role: UInt8 in [0, 1] {
            let v = try await control(0x1c07, [role], role: Int(role))
            try require(
                (3...66).contains(v.count) && v[0] == role && Int(v[1]) == v.count - 2
                    && v.dropFirst(2).allSatisfy { (32...126).contains($0) }, "无法读取固件版本。")
            versions.append(String(decoding: v.dropFirst(2), as: UTF8.self))
        }
        try require(
            online || (versions[0] == versions[1] && !versions[0].trimmingCharacters(in: .whitespaces).isEmpty),
            "双耳固件版本不一致。")
        support.recordVersion(versions[0])
        let s = try await states()
        let p = try await control(0x1c14, [0])
        try require(p.count == 19 && p[0] == 0, "双耳升级分区不匹配。")
        for i in [1, 10] {
            try require(
                p[i] == 0 && p.le(i + 1, 4) == Flash.storage.lowerBound
                    && (0x241000...0x33f000).contains(p.le(i + 5, 4)), "升级分区大小或位置不符。")
        }
        return LiveState(channel: c[0], levels: levels, version: versions[0], states: s, versions: versions)
    }

    func region(_ role: UInt8, _ range: Range<Int>, session: Bool = false, proof: Bool = false) async throws
        -> String
    {
        try require(
            role <= 1 && range.lowerBound >= 0 && range.upperBound <= Flash.size && !range.isEmpty
                && range.lowerBound % 4096 == 0 && range.count % 4096 == 0, "无效的分区范围。")
        let args: [UInt8] = [0, role] + little(range.lowerBound) + little(range.count)
        let b = try await control(
            0x431, args, session: session, proof: proof, role: Int(role), offset: range.lowerBound)
        try require(b.count == 42 && b.starts(with: args), "设备返回的校验范围或连接耳错误。")
        let hash = b.suffix(32)
        try require(!hash.allSatisfy { $0 == 0 } && !hash.allSatisfy { $0 == 255 }, "设备返回了无效的校验值。")
        let sum = hexString(hash)
        support.region(Int(role), range: range, sum: sum)
        return sum
    }

    private func stableProgram(_ role: UInt8, _ range: Range<Int>, _ expected: String) async throws -> String {
        let first = try await region(role, range)
        if first != expected {
            let second = try await region(role, range)
            try require(second == first, "同一区域两次程序校验值不一致。")
        }
        return first
    }

    func inspect(_ progress: OperationProgress = { _, _ in }, online: Bool = false) async throws -> Inspection {
        progress("检查双耳型号与分区", 0.05)
        let p = try await profile(online: online)
        support.recordProfile(p)
        progress("读取两耳版本和电量", 0.24)
        let state = try await liveState(online: online)
        progress("核对双耳主控", 0.42)
        let hash = try await region(0, Flash.mcu)
        let peerHash = try await region(1, Flash.mcu)
        if online {
            return Inspection(sdk: p.sdk, build: p.build, version: state.version, levels: state.levels,
                states: state.states, hash: hash, channel: state.channel, peer: p.peer, observed: [],
                versions: state.versions, hashes: [hash, peerHash])
        }
        try require(hash == peerHash, "双耳主控校验值不一致，已停止。")
        var observed = [ProgramPair]()
        for role: UInt8 in [0, 1] {
            progress("检查启动程序和音频程序", role == 0 ? 0.65 : 0.83)
            let boot = try await stableProgram(role, Flash.boot, Flash.bootHash)
            let dsp = try await stableProgram(role, Flash.dsp, Flash.dspHash)
            observed.append(ProgramPair(boot: boot, dsp: dsp))
        }
        return Inspection(
            sdk: p.sdk, build: p.build, version: state.version, levels: state.levels, states: state.states,
            hash: hash, channel: state.channel, peer: p.peer, observed: observed)
    }

    private func orderedBinding(_ route: [UInt8]) async throws -> [String] {
        var proofs = [String]()
        for peer in [nil, Optional(route)] {
            var values = [[UInt8]]()
            for key in [0xf33e, 0xf33f] {
                let v = try await read(0xa00, peer, key: key)
                try require(v.count == 18 && v.le(0) == 16, "双耳未返回完整的识别记录。")
                values.append(Array(v.dropFirst(2)))
            }
            proofs.append(try Settings.bindingHash(values[0], values[1]))
        }
        support.binding = proofs[0] == proofs[1] ? "same" : "distinct"
        try require(proofs[0] != proofs[1], "无法区分这两只耳机。")
        return proofs
    }

    func binding(_ route: [UInt8]) async throws -> [String] {
        let proofs = try await orderedBinding(route)
        return proofs.sorted()
    }

    func verifiedSettings(
        peer: [UInt8], samples: [Data]? = nil, progress: (Int, Double) -> Void
    ) async throws -> [Settings] {
        let range = Flash.configRegion
        var settings = [Settings]()
        for index in 0...1 {
            var area = Data(count: range.count)
            let expected = try await region(UInt8(index), range)
            var count = 0
            try await pages(range, peer: index == 0 ? nil : peer) { pos, bytes in
                let offset = pos - range.lowerBound
                area.replaceSubrange(offset..<(offset + 256), with: bytes)
                count += 256
                if count % 2048 == 0 { progress(index, Double(count) / Double(range.count)) }
            }
            try require(count == range.count && digest(area) == expected, "单耳配置区校验失败。")
            if let samples {
                let at = Flash.sample - range.lowerBound
                try require(area[at..<(at + 256)].elementsEqual(samples[index]), "两耳数据与初始连接不符。")
            }
            let item = try Settings(area: Data(area.suffix(65536)))
            settings.append(item)
            support.ears[index].keys = item.diagnostics.keys
            support.ears[index].offsets = item.diagnostics.offsets
            support.info[index] = item.diagnostics.info
        }
        let keys = settings.compactMap { $0.binding }
        support.binding = keys.count < 2 ? "missing" : keys[0] == keys[1] ? "same" : "distinct"
        return settings
    }

    func continuity(
        _ inspection: Inspection, expected: PairContinuity? = nil, beforeStage: Bool = false,
        snapshotKeys: [String]? = nil,
        verification: (Int, Double) -> Void = { _, _ in }
    ) async throws -> PairContinuity {
        let p = try await profile()
        try require(
            p.sdk == inspection.sdk && p.build == inspection.build && p.peer == inspection.peer,
            "耳机或连接角色发生变化。")
        let pair = [try await sample(nil), try await sample(p.peer)]
        support.compareSamples(pair)
        if let expected { try require(expected.samples == pair, "两耳数据与初始连接不符。") }
        var ordered = [String]()
        if pair[0] == pair[1] {
            try require(inspection.canVerifyEqualSamples, "两耳抽样相同，当前设备无法完成独立核验。")
            var checked: [String]?
            if expected == nil || beforeStage {
                let settings = try await verifiedSettings(peer: p.peer, samples: pair, progress: verification)
                let keys = settings.compactMap { $0.binding }
                try require(keys.count == 2 && keys[0] != keys[1], "双耳识别记录相同或缺失。")
                let after = try await profile()
                try require(after == p, "耳机或连接角色发生变化。")
                checked = keys
            }
            ordered = try await orderedBinding(p.peer)
            if let checked { try require(ordered == checked, "配置与实时识别记录顺序不符。") }
        } else if beforeStage, let snapshotKeys {
            let live = try await orderedBinding(p.peer)
            try require(live == snapshotKeys, "双耳识别记录或连接顺序发生变化。")
        }
        let proof = PairContinuity(samples: pair, ordered: ordered)
        if let expected { try require(proof == expected, "两耳识别记录或连接顺序发生变化。") }
        return proof
    }
}
