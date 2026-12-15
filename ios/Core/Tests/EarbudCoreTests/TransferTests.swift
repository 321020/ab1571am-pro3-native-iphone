import Foundation
import XCTest

@testable import EarbudCore

private enum Fault: Error { case invalidPacket, empty, rejected }
private func check(_ ok: Bool) throws { if !ok { throw Fault.invalidPacket } }

/// In-memory only. The synthetic profile is sufficient for negative tests on
/// public CI. End-to-end tests also compare every programmed byte with the
/// private, previously verified fixtures on the owner's workstation.
@MainActor private final class Pair: EarbudLink {
    var connected = true
    var activeRole = 0
    var frames = [Data]()
    var inbox = GATTFramer()
    var calls = [Int: Int]()
    var roleState = [257, 257]
    var charge = [82, 79]
    var staged = [
        Data(repeating: 255, count: Firmware.fileSize), Data(repeating: 255, count: Firmware.fileSize),
    ]
    var confirmed = [Set<Int>(), Set<Int>()]
    var archiveImages: [Data]?
    var targetBytes: Data?
    var fault = ""
    var limit = 182
    var splitTests = 0
    var packets = 0
    var modes = [UInt8]()
    var sent = 0, peak = 0
    var switching = false
    var committed = false
    var incompatible = false
    var interfaceVersion = Flash.version
    var peerVersion: String?
    var configDigests = 0
    var dspReads = 0

    func close() { connected = false }
    func nextFrame(timeout: TimeInterval) async throws -> Data {
        guard !frames.isEmpty else { throw Fault.empty }
        let result = frames.removeFirst()
        if result.le(4) == 0x402 { sent -= 1 }
        return result
    }
    func key(_ image: Data, _ id: Int) throws -> [UInt8] {
        let b = Array(image.suffix(65536))
        for sector in stride(from: 0, to: 65536, by: 4096) where b[sector + 8] == 224 {
            var i = sector + 12
            while i + 20 <= sector + 4096 && [248, 252, 254].contains(b[i]) {
                let name = i + 20 + Int(b[i + 6])
                let value = name + Int(b[i + 7])
                let end = value + b.le(i + 8)
                if b[i] == 252
                    && String(decoding: b[name..<(value - 1)], as: UTF8.self)
                        == String(id, radix: 16, uppercase: true)
                {
                    return Array(b[value..<end])
                }
                i = end + 2
            }
        }
        throw Fault.invalidPacket
    }
    static func reflected(_ n: UInt8) -> UInt8 {
        var x: UInt8 = 0
        for i in 0..<8 { x |= ((n >> i) & 1) << (7 - i) }
        return x
    }
    static func crc(_ bytes: ArraySlice<UInt8>) -> UInt8 {
        var v: UInt8 = 0
        for b in bytes {
            v ^= reflected(b)
            for _ in 0..<8 { v = (v >> 1) ^ (v & 1 == 1 ? 0x8c : 0) }
        }
        return v
    }
    static func blankHeader() -> Data {
        var data = Data(count: 768)
        for (i, part) in Flash.layout.enumerated() {
            let base = i * 48
            data.replaceSubrange((base + 12)..<(base + 16), with: little(Flash.base + part.0))
            data.replaceSubrange((base + 20)..<(base + 24), with: little(part.1))
            data[base + 48] = UInt8(part.2)
        }
        data.replaceSubrange(528..<536, with: Array("DUMMYEND".utf8))
        return data
    }

    func send(_ packet: Data, splitProof: Bool) async throws {
        try check(connected)
        let parts = try GATTFramer.fragments(packet, limit: limit, splitProof: splitProof)
        if splitProof {
            splitTests += 1
            if fault == "cannot-split" { throw Fault.rejected }
            try check(parts.map(\.count) == [8, 8])
        }
        packets += parts.count
        let b = parts.flatMap { Array($0) }
        try check(b.elementsEqual(packet))
        let relay = b.le(4) == 0xd01
        let q = relay ? Array(b.dropFirst(8)) : b
        let id = q.le(4)
        let p = Array(q.dropFirst(6))
        let role = activeRole ^ (relay ? 1 : 0)
        calls[id, default: 0] += 1
        func reply(_ type: UInt8, _ payload: [UInt8], cmd: Int? = nil, pipe: UInt8? = nil) -> Data {
            var data = Frame.make(cmd ?? id, payload)
            data[0] = pipe ?? q[0]
            data[1] = type
            return data
        }
        func emit(_ bytes: Data) throws {
            for pos in stride(from: 0, to: bytes.count, by: limit) {
                let part = bytes.subdata(in: pos..<min(pos + limit, bytes.count))
                frames += try inbox.feed(part)
            }
        }
        func raw(_ payload: [UInt8]) throws {
            let result = reply(91, payload)
            if relay {
                try check(Array(b[6..<8]) == [5, 6])
                let nested = reply(93, [5, 6] + Array(result), cmd: 0xd01)
                try emit(reply(91, [0], cmd: 0xd01) + nested)
            } else {
                try emit(result)
            }
        }
        func done(_ data: [UInt8]) throws { try emit(reply(91, [0]) + reply(93, [0] + data)) }
        func field(_ s: String, _ n: Int) -> [UInt8] {
            Array(s.utf8) + [UInt8](repeating: 0, count: n - s.utf8.count)
        }
        let sdk = Flash.sdk
        switch id {
        case 0x301: try raw([UInt8(sdk.utf8.count + 1)] + Array(sdk.utf8) + [0])
        case 0x1e08:
            var body: [UInt8] = [0]
            body += field("ab157x_evk", 16)
            body += field(sdk, 48)
            body += field(incompatible ? "2026/11/05 08:00:00" : Flash.build, 48)
            try raw(body)
        case 0xd00: try raw([5, 6])
        case 0xa00:
            let k = p.le(0)
            if k == 0xfb02 {
                try raw([5, 0] + Array((fault == "wrong-model" && relay ? "A3049" : "A3065").utf8))
            } else {
                guard let img = archiveImages?[role] else { throw Fault.invalidPacket }
                var bytes = try key(img, k)
                if fault == "wrong-pair" { bytes[0] ^= 2 }
                try raw([16, 0] + bytes)
            }
        case 0x403:
            let offset = p.le(2, 4) - Flash.base
            let input = archiveImages?[role] ?? Self.blankHeader()
            try check(offset >= 0 && offset + 256 <= input.count)
            var bytes = [UInt8](input[offset..<(offset + 256)])
            if fault == "corrupt" && offset == 0x5400 { bytes[3] ^= 1 }
            if fault == "config-corrupt" && offset == 0x7ef000 { bytes[0] ^= 1 }
            try raw([0, 0, 0, 0] + little(Flash.base + offset + (fault == "address" ? 256 : 0)) + bytes)
        case 0xcd4: try raw([0, UInt8(activeRole)])
        case 0xcd6: try done([p[0], UInt8(charge[Int(p[0]) ^ activeRole])])
        case 0x1c07:
            let side = activeRole ^ Int(p[0])
            let ver = Array((incompatible ? "V310.1.865.12" : side == 1 ? peerVersion ?? interfaceVersion : interfaceVersion).utf8)
            try done([p[0], UInt8(ver.count)] + ver)
        case 0x1c12: try done(little(roleState[activeRole], 2) + little(roleState[activeRole ^ 1], 2))
        case 0x1c14:
            let part: [UInt8] = [0] + little(0x4b1000) + little(0x33e000)
            try done([0] + part + part)
        case 0x431:
            let start = p.le(2, 4)
            let n = p.le(6, 4)
            let index = activeRole ^ Int(p[1])
            let result: String
            if q[0] == 21 {
                try check(start == Flash.storage.lowerBound && n == Firmware.fileSize)
                result = digest(staged[index])
            } else if let image = archiveImages?[index] {
                result = digest(image[start..<(start + n)])
            } else if start == Flash.mcu.lowerBound {
                result = fault == "unequal" && index == 1 ? ProbeResult.patchedHash : ProbeResult.originalHash
            } else {
                result = start == Flash.boot.lowerBound ? Flash.bootHash : Flash.dspHash
            }
            var hash = [UInt8]()
            var a = result.startIndex
            while a != result.endIndex {
                let end = result.index(a, offsetBy: 2)
                hash.append(UInt8(result[a..<end], radix: 16)!)
                a = end
            }
            if fault == "bad-digest" && q[0] == 21 { hash[0] ^= 2 }
            if start == Flash.dsp.lowerBound && index == 1 {
                dspReads += 1
                if fault == "empty-dsp" { hash = Array(repeating: 0xff, count: 32) }
                if fault == "unstable-dsp" && dspReads == 1 { hash[0] ^= 1 }
                if fault == "different-dsp" { hash[0] ^= 1 }
            }
            if start == 0x7ef000 {
                configDigests += 1
                if fault == "late-config" && configDigests == 4 { hash[0] ^= 1 }
            }
            try done(p + hash)
        case 0x1c08:
            try check(splitTests == 4 && p.count == 2 && p[0] == 3)
            modes.append(p[1])
            if fault == "refused" { try raw([15]) } else { try done(fault == "mode" ? [3, 0] : p) }
        case 0x1c1c: try done([1, 0, 200, 0])
        case 0x433:
            let off = p.le(2, 4) - Flash.storage.lowerBound
            let n = p.le(6, 4)
            let slot = activeRole ^ Int(p[1])
            var bitmap = [UInt8](repeating: 0, count: (n + 32767) / 32768)
            for bit in 0..<(n / 4096) {
                let pos = off + bit * 4096
                if staged[slot][pos..<(pos + 4096)].allSatisfy({ $0 == 255 }) {
                    bitmap[bit >> 3] |= 128 >> (bit & 7)
                }
            }
            if fault == "nonblank" { bitmap[0] ^= 128 }
            try done(p + little(bitmap.count, 2) + bitmap)
        case 0x1c0a: try raw([0])
        case 0x1c06:
            roleState[activeRole] = p.le(0)
            try raw([0] + p)
        case 0x402:
            guard let targetBytes else { throw Fault.rejected }
            try check(q.count == 530 && p[0] == 0 && p[1] == 2 && roleState[activeRole] == 0x310)
            var addresses: [UInt8] = [0, 0, 2]
            for i in [2, 263] {
                let position = p.le(i + 1, 4) - Flash.storage.lowerBound
                let bytes = p[(i + 5)..<(i + 261)]
                try check(position >= 0 && position + 256 <= targetBytes.count && position % 256 == 0)
                try check(confirmed[activeRole].insert(position).inserted)
                try check(
                    targetBytes[position..<(position + 256)].elementsEqual(bytes) && Self.crc(bytes) == p[i])
                addresses += little(Flash.storage.lowerBound + position)
                staged[activeRole].replaceSubrange(position..<(position + 256), with: bytes)
            }
            sent += 1
            peak = max(peak, sent)
            if fault == "lost-ack" { return }
            if fault == "wrong-ack" { addresses[3] ^= 1 }
            if fault == "busy" { addresses[0] = 128 }
            try raw(addresses)
            if fault == "reordered" && sent == 4 { frames.reverse() }
        case 0x1c01:
            try check(staged[activeRole] == targetBytes)
            try done(p)
        case 0xcd7:
            try check(activeRole == 0 && roleState[0] == 0x311)
            activeRole = 1
            try done([])
            try emit(reply(90, [20, 0, 0, fault == "switch" ? 0 : 1], cmd: 0x900, pipe: 5))
        case 0x1c1b: try done([1, 1])
        case 0x1c11:
            try check(!committed && roleState == [0x311, 0x311])
            committed = true
            if fault == "commit-lost" { throw Fault.empty }
            try raw([0])
        default: throw Fault.invalidPacket
        }
    }
}

final class TransferTests: XCTestCase {
    private func directory() throws -> Data {
        let path = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        return try Data(contentsOf: path.appendingPathComponent("web/dist/updates.json"))
    }

    @MainActor func testCatalogIgnoresReferenceProgramsAndVersionTail() async throws {
        let dir = try directory()
        for versions in [["V310.1.865.12", "V310.1.865.9"], ["V310.1.865.9", "V310.1.865.137"]] {
            let link = Pair()
            link.interfaceVersion = versions[0]
            link.peerVersion = versions[1]
            link.fault = "unequal"
            link.charge = [21, 42]
            let session = EarbudSession(link: link)
            let info = try await session.inspect(online: true)
            XCTAssertEqual(info.versions, versions)
            XCTAssertNotEqual(info.hashes[0], info.hashes[1])
            XCTAssertEqual(link.dspReads, 0)
            XCTAssertNil(link.calls[0x403])
            XCTAssertNil(session.archive)
            XCTAssertNoThrow(try info.updateReady())
            let offer = try XCTUnwrap(UpdateOffer.select(dir, versions: info.versions, hashes: info.hashes))
            XCTAssertEqual(offer.lookupVersion, "V310.1.865.9")
            XCTAssertFalse(offer.current)
            XCTAssertTrue(link.modes.isEmpty)
            XCTAssertFalse(link.committed)
            let current = [String](repeating: Firmware.popup.runningHash, count: 2)
            XCTAssertEqual(try UpdateOffer.select(dir, versions: versions, hashes: current)?.current, true)
            XCTAssertNil(try UpdateOffer.select(dir, versions: [versions[0], "V310.1.866.9"], hashes: current))
            let bad = String(decoding: dir, as: UTF8.self).replacingOccurrences(of: "popup", with: "rollback")
            XCTAssertThrowsError(try UpdateOffer.select(Data(bad.utf8), versions: versions, hashes: current))
        }
    }

    @MainActor func testCatalogTransferNoArchiveAndOneCommit() async throws {
        for mode in ["mixed", "other", "low", "lost"] {
            let (link, _) = try fixture(.popup, from: .original)
            link.peerVersion = "V310.1.865.12"
            link.charge = [mode == "low" ? 20 : 21, 47]
            link.archiveImages?[1][Flash.boot.lowerBound] ^= 1
            link.archiveImages?[0][Flash.dsp.upperBound-1] ^= 1
            if mode == "other" { link.archiveImages?[0][Flash.mcu.lowerBound+32] ^= 1 }
            let session = EarbudSession(testLink: link, pause: { _ in })
            let source = try await session.inspect(online: true)
            let offer = try XCTUnwrap(UpdateOffer.select(try directory(), versions: source.versions, hashes: source.hashes))
            let file = try XCTUnwrap(link.targetBytes)
            if mode == "low" {
                do { try await session.prepareUpdate(file, offer: offer); XCTFail() } catch {}
                XCTAssertTrue(link.modes.isEmpty)
                continue
            }
            try await session.prepareUpdate(file, offer: offer)
            XCTAssertNil(session.archive)
            XCTAssertEqual(link.dspReads, 0)
            XCTAssertNil(link.calls[0x403])
            XCTAssertTrue(link.modes.isEmpty)
            try await session.stage(confirmed: .popup, foreground: { true })
            XCTAssertEqual(link.confirmed.map(\.count), [6608, 6608])
            var receipt: PendingInstallation?
            if mode == "lost" { link.fault = "commit-lost" }
            do { try await session.install(confirmed: .popup) { receipt = $0 }; XCTAssertNotEqual(mode, "lost") }
            catch { XCTAssertEqual(mode, "lost") }
            do { try await session.install(confirmed: .popup) { _ in XCTFail() }; XCTFail() } catch {}
            XCTAssertEqual(link.calls[0x1c11], 1)
            let (after, _) = try fixture(.original, from: .popup)
            after.roleState = [0x101, 0x101]
            after.peerVersion = "V310.1.865.12"
            let next = EarbudSession(link: after)
            try await next.inspect(online: true)
            try await next.verify(try XCTUnwrap(receipt))
            XCTAssertEqual(next.step, .verified)
        }
    }

    func testGATTBoundariesAndFragmentedNotifications() throws {
        for n in [20, 23, 64, 128, 182, 244, 512, 800] {
            let data = Frame.make(0x402, Array(repeating: 170, count: 524), session: true)
            let packets = try GATTFramer.fragments(data, limit: n, splitProof: false)
            XCTAssertTrue(packets.allSatisfy { $0.count <= n && $0.count <= 512 })
            XCTAssertEqual(packets.reduce(Data(), +), data)
            var parser = GATTFramer()
            var result = [Data]()
            for item in packets { result += try parser.feed(item) }
            XCTAssertEqual(result, [data])
        }
        let proof = Frame.make(0x431, Array(repeating: 0, count: 10))
        XCTAssertEqual(try GATTFramer.fragments(proof, limit: 182, splitProof: true).map(\.count), [8, 8])
        XCTAssertThrowsError(try GATTFramer.fragments(proof, limit: 19, splitProof: false))
        XCTAssertThrowsError(try GATTFramer.fragments(Frame.make(0x402), limit: 185, splitProof: true))
        var parser = GATTFramer()
        XCTAssertThrowsError(try parser.feed(Data([0, 90, 0, 0])))
        var cancel = GATTFramer()
        XCTAssertThrowsError(try cancel.feed(Frame.make(0x1c15)))
    }

    @MainActor func testPreflightAndRefusalWithoutDevice() async throws {
        for fault in ["", "wrong-model", "unequal", "address"] {
            let link = Pair()
            link.fault = fault
            let session = EarbudSession(link: link)
            do {
                let info = try await session.inspect()
                XCTAssertEqual(fault, "")
                XCTAssertEqual(info.current, .original)
                XCTAssertTrue(info.fast)
                do {
                    try await session.stage(confirmed: .native, foreground: { true })
                    XCTFail()
                } catch {}
                do {
                    try await session.install(confirmed: .native) { _ in XCTFail() }
                    XCTFail()
                } catch {}
            } catch {
                XCTAssertFalse(fault.isEmpty)
                XCTAssertEqual(session.step, .closed)
            }
            XCTAssertTrue(link.modes.isEmpty)
            XCTAssertFalse(link.committed)
        }
        let link = Pair()
        link.charge = [59, 90]
        let session = EarbudSession(link: link)
        let live = try await session.inspect()
        XCTAssertFalse(live.fast)
        XCTAssertThrowsError(try live.eligible(for: .native))
        XCTAssertThrowsError(try session.confirmExport(of: Data()))
        XCTAssertTrue(link.modes.isEmpty)
    }

    @MainActor private func fixture(_ target: Firmware, from starting: Firmware? = nil) throws -> (Pair, BackupReference) {
        guard let root = ProcessInfo.processInfo.environment["EARBUD_FIXTURES"] else {
            throw XCTSkip("Workstation integration uses local, never published images.")
        }
        func file(_ name: String) throws -> Data {
            try Data(contentsOf: URL(fileURLWithPath: root + "/" + name))
        }
        let pair = Pair()
        let current = starting ?? (target == .native ? .original : .native)
        let input = try file(current.rawValue + ".zip")
        let restore = try BackupReference.read(file(target.rawValue + ".zip"))
        pair.archiveImages = try LocalArchive.decode(input).images
        pair.targetBytes = try file(target.fileName)
        return (pair, restore)
    }

    // Public regression. Only the preflight is mocked as a pinned program.
    // The readbacks and digests below use two independent synthetic NVDM areas.
    @MainActor func testFullBackupEqualSampleGuard() async throws {
        let images = try syntheticPair().1.images
        for scenario in ["ok", "copies", "config-corrupt", "wrong-pair", "unknown", "late-config"] {
            let link = Pair()
            link.interfaceVersion = "V310.1.865.12"
            link.incompatible = scenario == "unknown"
            let wire = Wire(link, pause: { _ in })
            var info = try await wire.inspect()
            XCTAssertFalse(info.fast)
            link.archiveImages = scenario == "copies" ? [images[0],images[0]] : images
            link.fault = scenario
            do {
                if scenario == "late-config" {
                    // The synthetic program blocks used here must pass the
                    // independent readback comparison before the late fault.
                    info.observed = images.map { ProgramPair(boot: digest($0[Flash.boot]), dsp: digest($0[Flash.dsp])) }
                    _ = try await wire.capture(info) { _, _ in }
                    XCTFail("Changed configuration digest must stop capture")
                } else {
                    let proof = try await wire.continuity(info)
                    XCTAssertEqual(scenario, "ok")
                    XCTAssertEqual(proof.ordered.count, 2)
                    XCTAssertEqual(wire.support.sample, "ff")
                    XCTAssertEqual(wire.support.binding, "distinct")
                    link.archiveImages = Array(images.reversed())
                    do {
                        _ = try await wire.continuity(info, expected: proof)
                        XCTFail("Reversed roles must stop capture")
                    } catch {
                        XCTAssertTrue(error.localizedDescription.contains("顺序"))
                    }
                }
            } catch {
                switch scenario {
                case "unknown":
                    XCTAssertEqual(link.configDigests, 0)
                    XCTAssertTrue(error.localizedDescription.contains("抽样相同"))
                case "config-corrupt", "late-config":
                    XCTAssertTrue(error.localizedDescription.contains("配置区校验失败"))
                    if scenario == "late-config" { XCTAssertEqual(link.configDigests, 4) }
                case "copies", "wrong-pair":
                    XCTAssertTrue(error.localizedDescription.contains("识别记录"))
                default: throw error
                }
            }
            XCTAssertNil(link.calls[0x1c08])
            XCTAssertNil(link.calls[0x402])
            XCTAssertNil(link.calls[0x1c11])
        }
    }

    @MainActor func testStableMismatchAndReadErrorsStaySeparate() async throws {
        for reason in ["empty-dsp", "unstable-dsp", "different-dsp"] {
            let link = Pair()
            link.fault = reason
            let s = EarbudSession(testLink: link, pause: { _ in })
            do {
                let observed = try await s.inspect()
                XCTAssertEqual(reason, "different-dsp")
                XCTAssertFalse(observed.fast)
                XCTAssertEqual(link.dspReads, 2)
                let warning = try XCTUnwrap(observed.installationIssue)
                XCTAssertTrue(warning.contains("另一耳的音频程序"))
                XCTAssertEqual(FailureStage.hardware.classify(warning).issue, "D112")
                XCTAssertThrowsError(try observed.eligible(for: .native))
            } catch {
                XCTAssertNotEqual(reason, "different-dsp")
                XCTAssertEqual(FailureStage.hardware.classify(error.localizedDescription).issue, "D204")
                XCTAssertEqual(s.step, .closed)
            }
            XCTAssertTrue(link.modes.isEmpty)
            XCTAssertNil(link.calls[0x402])
        }
    }

    @MainActor func testDifferentProgramsPermitOnlyVerifiedDiagnosticBackup() async throws {
        let (link, _) = try fixture(.native)
        var images = try XCTUnwrap(link.archiveImages)
        for i in 0...1 {
            images[i].replaceSubrange(0x7f0000..<Flash.size, with: syntheticSettings(UInt8(11+i*22), [0,1,0]))
        }
        images[1][Flash.dsp.upperBound-1] ^= 1
        for i in 0...1 { images[i][Flash.mcu.lowerBound+1024] ^= 1 }
        link.archiveImages = images
        link.incompatible = true
        let s = EarbudSession(testLink: link, pause: { _ in })
        let info = try await s.inspect()
        XCTAssertTrue(info.canVerifyEqualSamples)
        XCTAssertNil(info.current)
        XCTAssertFalse(info.fast)
        XCTAssertNotNil(info.installationIssue)
        let zip = try await s.backup()
        XCTAssertTrue(try LocalArchive.decode(zip).images == images)
        XCTAssertNotNil(s.support.attachment)
        XCTAssertNil(try BackupReference.read(zip).target)
        try s.confirmExport(of: zip)
        do {
            try await s.prepare(.native, package: XCTUnwrap(link.targetBytes))
            XCTFail("Diagnostic images cannot release a package")
        } catch { XCTAssertTrue(error.localizedDescription.contains("音频程序")) }
        XCTAssertTrue(link.modes.isEmpty)
        XCTAssertNil(link.calls[0x402])
        XCTAssertNil(link.calls[0x1c11])
    }

    @MainActor func testSameWebD201Archive() async throws {
        let (link, _) = try fixture(.popup, from: .original)
        var pair = try XCTUnwrap(link.archiveImages)
        if let path = ProcessInfo.processInfo.environment["EARBUD_D201_ZIP"] {
            let web = try Data(contentsOf: URL(fileURLWithPath: path))
            print("Web full ZIP SHA256 " + digest(web))
            let decoded = try LocalArchive.decode(web)
            XCTAssertNil(decoded.coverage)
            pair = decoded.images
            XCTAssertNoThrow(try BackupReference.read(web))
        } else {
            for i in 0...1 {
                pair[i].replaceSubrange(0x7f0000..<Flash.size, with: syntheticSettings(UInt8(11+i*22), [0,1,0]))
            }
        }
        link.archiveImages = pair
        link.interfaceVersion = "V310.1.865.12"
        link.roleState = [65535,65535]
        link.charge = [100,100]
        let session = EarbudSession(testLink: link, pause: { _ in })
        let info = try await session.inspect()
        XCTAssertEqual(info.current, .original)
        XCTAssertFalse(info.fast)
        let zip = try await session.backup()
        XCTAssertEqual(session.support.sample, "ff")
        XCTAssertEqual(session.support.binding, "distinct")
        XCTAssertEqual(link.configDigests, 4)
        let backup = try LocalArchive.decode(zip)
        XCTAssertNil(backup.coverage)
        XCTAssertTrue(backup.images == pair)
        XCTAssertEqual(try BackupReference.read(zip).target, .original)
        if let path = ProcessInfo.processInfo.environment["EARBUD_EXPORTS"] {
            try zip.write(to: URL(fileURLWithPath: path + "/ios-d201.zip"), options: .atomic)
        }
        try session.confirmExport(of: zip)
        try await session.prepare(.popup, package: XCTUnwrap(link.targetBytes))
        XCTAssertFalse(session.usesActive)
        XCTAssertTrue(link.modes.isEmpty)
        link.archiveImages = Array(pair.reversed())
        do {
            try await session.stage(confirmed: .popup, foreground: { true })
            XCTFail("Wrong role order must stop before staging")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("顺序"))
        }
        XCTAssertTrue(link.modes.isEmpty)
        XCTAssertNil(link.calls[0x402])
        XCTAssertNil(link.calls[0x1c11])
    }

    @MainActor func testPreferencesDoNotBlockAndIdenticalSamplesNeedOrderedProof() async throws {
        let (link, _) = try fixture(.native)
        var pair = try XCTUnwrap(link.archiveImages)
        pair[0].replaceSubrange(0x7f0000..<Flash.size, with: syntheticSettings(11, [nil, 1, 1]))
        pair[1].replaceSubrange(0x7f0000..<Flash.size, with: syntheticSettings(33, [1, 0, 0]))
        link.archiveImages = pair
        let session = EarbudSession(testLink: link, pause: { _ in })
        let info = try await session.inspect()
        XCTAssertTrue(info.fast)
        let zip = try await session.backup()
        XCTAssertTrue(try LocalArchive.decode(zip).images == pair)
        XCTAssertEqual(try BackupReference.read(zip).target, .original)
        try session.confirmExport(of: zip)
        try await session.prepare(.native, package: XCTUnwrap(link.targetBytes))
        XCTAssertTrue(try XCTUnwrap(session.featureAdvice).contains("差异"))
        XCTAssertTrue(link.modes.isEmpty)
        link.archiveImages = Array(pair.reversed())
        do {
            try await session.stage(confirmed: .native, foreground: { true })
            XCTFail("reversed live identity should stop before staging")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("顺序"))
        }
        XCTAssertTrue(link.modes.isEmpty)
        XCTAssertFalse(link.committed)
        XCTAssertNil(session.featureAdvice)
    }

    @MainActor private func prepared(_ pair: Pair, _ target: Firmware, _ restore: BackupReference) async throws
        -> EarbudSession
    {
        let s = EarbudSession(testLink: pair, pause: { _ in })
        let info = try await s.inspect()
        XCTAssertTrue(info.hardwareMatches)
        try await s.match(restore)
        var last = 0.0
        let zip = try await s.backup { _, fraction in
            XCTAssertGreaterThanOrEqual(fraction, last)
            last = fraction
        }
        XCTAssertEqual(last, 1)
        XCTAssertTrue(try LocalArchive.decode(zip).images == pair.archiveImages)
        let bytes = try XCTUnwrap(pair.targetBytes)
        do {
            try await s.prepare(target, package: bytes)
            XCTFail("missing file export")
        } catch {}
        XCTAssertThrowsError(try s.confirmExport(of: Data()))
        try s.confirmExport(of: zip)
        do {
            try await s.prepare(target, package: Data(bytes.dropLast()))
            XCTFail("wrong package")
        } catch {}
        XCTAssertTrue(pair.modes.isEmpty)
        try await s.prepare(target, package: bytes, restoring: restore)
        XCTAssertEqual(s.step, .prepared)
        XCTAssertEqual(pair.splitTests, 2)
        XCTAssertTrue(pair.modes.isEmpty)
        XCTAssertNil(pair.calls[0x402])
        return s
    }

    @MainActor func testReadOnlyDiagnosisChecksBothConfigurationDigests() async throws {
        for fault in ["", "config-corrupt"] {
            let (link, _) = try fixture(.native, from: .popup)
            let s = EarbudSession(testLink: link, pause: { _ in })
            _ = try await s.inspect()
            link.fault = fault
            do {
                let result = try await s.diagnose()
                XCTAssertEqual(fault, "")
                XCTAssertEqual(result.version, Firmware.popup.title)
                XCTAssertTrue(result.distinct && result.hardwareMatches)
                XCTAssertEqual(s.step, .inspected)
            } catch {
                XCTAssertEqual(fault, "config-corrupt")
                XCTAssertTrue(error.localizedDescription.contains("配置区校验失败"))
                XCTAssertEqual(s.step, .closed)
            }
            XCTAssertTrue(link.modes.isEmpty)
            XCTAssertNil(link.calls[0x402])
            XCTAssertNil(link.calls[0x1c11])
            XCTAssertNil(s.archive)
            XCTAssertNil(s.target)
            XCTAssertNil(s.support.attachment)
        }
    }

    @MainActor func testAllTargetDirectionsActiveAndCompatibility() async throws {
        let directions = Firmware.allCases.flatMap { from in
            Firmware.allCases.filter { $0 != from }.map { (from, $0, false) }
        }
        for (from, target, other) in directions + [(.original, .native, true)] {
            let (link, source) = try fixture(target, from: from)
            link.incompatible = other
            link.limit = target == .native ? 182 : 20
            let session = try await prepared(link, target, source)
            XCTAssertEqual(session.usesActive, !other)
            if target == .popup {
                XCTAssertTrue(try XCTUnwrap(session.featureAdvice).contains("运行时"))
            }
            link.fault = "reordered"
            try await session.stage(confirmed: target, foreground: { true })
            XCTAssertEqual(link.modes, other ? [0, 0] : [1, 1])
            XCTAssertEqual(link.peak, other ? 3 : 4)
            XCTAssertEqual(link.confirmed.map(\.count), [6608, 6608])
            XCTAssertEqual(link.calls[0x402], 6608)
            XCTAssertEqual(link.splitTests, 4)
            XCTAssertFalse(link.committed)
            XCTAssertEqual(session.step, .staged)
            try await session.keepAlive()
            var pending: PendingInstallation?
            if !other { link.fault = "commit-lost" }
            do {
                try await session.install(confirmed: target) { pending = $0 }
                XCTAssertTrue(other)
            } catch { XCTAssertFalse(other) }
            XCTAssertTrue(link.committed)
            do {
                try await session.install(confirmed: target) { _ in XCTFail() }
                XCTFail()
            } catch {}
            XCTAssertEqual(link.calls[0x1c11], 1)
            let recovered = try XCTUnwrap(pending)
            let (newLink, _) = try fixture(from, from: target)
            let next = EarbudSession(link: newLink)
            _ = try await next.inspect()
            newLink.fault = "wrong-pair"
            do {
                try await next.verify(recovered)
                XCTFail("mixed device")
            } catch {}
            newLink.fault = ""
            try await next.verify(recovered)
            XCTAssertEqual(next.step, .verified)
            XCTAssertTrue(newLink.modes.isEmpty)
        }
    }

    @MainActor func testFaultsCannotSubmit() async throws {
        for fault in [
            "cannot-split", "refused", "mode", "nonblank", "wrong-ack", "lost-ack", "busy", "switch",
            "bad-digest", "battery", "file-failure",
        ] {
            let (pair, reference) = try fixture(.native)
            let s = try await prepared(pair, .native, reference)
            pair.fault = fault
            var failed = false
            do {
                try await s.stage(confirmed: .native, foreground: { true })
                if fault == "battery" { pair.charge = [80, 59] }
                try await s.install(confirmed: .native) { _ in
                    if fault == "file-failure" { throw Fault.rejected }
                }
            } catch { failed = true }
            XCTAssertTrue(failed, fault)
            XCTAssertFalse(pair.committed, fault)
            XCTAssertNil(pair.calls[0x1c11], fault)
            if ["wrong-ack", "lost-ack", "busy"].contains(fault) { XCTAssertEqual(pair.calls[0x402], 4) }
            if ["cannot-split", "refused", "mode", "nonblank"].contains(fault) {
                XCTAssertNil(pair.calls[0x402])
            }
            if fault == "cannot-split" { XCTAssertTrue(pair.modes.isEmpty) }
            XCTAssertTrue(pair.modes.allSatisfy { $0 == 1 })
        }
    }
}
