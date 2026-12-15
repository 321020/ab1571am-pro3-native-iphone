import XCTest
import EarbudCore

final class ProbeTests: XCTestCase {
    private func bytes(_ text: String) -> Data {
        let hex = Array(text.utf8)
        precondition(hex.count.isMultiple(of: 2))
        return Data(stride(from: 0, to: hex.count, by: 2).map { i in
            UInt8(String(decoding: hex[i..<(i + 2)], as: UTF8.self), radix: 16)!
        })
    }

    // Explicit wire fixtures keep the test independent of the app's encoder.
    private let requests = [
        "055a02000103", "055a0200081e", "055a0200000d",
        "055a0a00010d0506055a02000103", "055a0a00010d0506055a0200081e",
        "055a0200d40c", "055a0300d60c00", "055a0300d60c01",
        "055a0300071c00", "055a0300071c01", "055a0200121c", "055a0300141c00",
        "055a0c003104000000a01c0000e02300", "055a0c003104000100a01c0000e02300"
    ]

    private func responses(hash: String = ProbeResult.originalHash) -> [Data] {
        let sdk = Data("IoT_SDK_for_BT_Audio_V3.10.0.c43sp_YFY_1".utf8)
        let first = bytes("055b2c00010329") + sdk + Data([0])
        var build = bytes("055b7300081e00")
        build += Data("ab157x_evk".utf8) + Data(count: 6)
        build += sdk + Data(count: 8)
        build += Data("2026/10/12 15:44:12 GMT +08:00".utf8) + Data(count: 18)
        return [
            first, build, bytes("055b0400000d0506"),
            bytes("055b0300010d00055d3400010d0506") + first,
            bytes("055b0300010d00055d7b00010d0506") + build,
            bytes("055b0400d40c0000"),
            bytes("055b0300d60c00055d0500d60c000063"),
            bytes("055b0300d60c00055d0500d60c000164"),
            bytes("055b0300071c00055d1200071c00000d563331302e312e3836352e3131"),
            bytes("055b0300071c00055d1200071c00010d563331302e312e3836352e3131"),
            bytes("055b0300121c00055d0700121c00ffffffff"),
            bytes("055b0300141c00055d1600141c00000000104b0000e033000000104b0000e03300"),
            bytes("055b0300310400055d2d00310400000000a01c0000e02300" + hash),
            bytes("155b0300310400155d2d00310400000100a01c0000e02300" + hash)
        ]
    }

    private func before(_ index: Int) throws -> Probe {
        var probe = Probe()
        for data in responses().prefix(index) { XCTAssertTrue(try probe.receive(data)) }
        return probe
    }

    private func rejects(_ bad: Data, at index: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        var probe = try before(index)
        XCTAssertThrowsError(try probe.receive(bad), file: file, line: line) { error in
            XCTAssertTrue(error is LocalizedError, file: file, line: line)
        }
        XCTAssertNil(probe.result, file: file, line: line)
        XCTAssertNil(probe.outgoing, file: file, line: line)
        XCTAssertThrowsError(try probe.receive(responses()[index]), file: file, line: line)
    }

    func testOnlyKnownReadRequestsInOrderAndNoEarlyResult() throws {
        for hash in [ProbeResult.originalHash, ProbeResult.patchedHash, ProbeResult.popupHash] {
            var probe = Probe()
            for (index, response) in responses(hash: hash).enumerated() {
                XCTAssertNil(probe.result)
                XCTAssertEqual(probe.progress, Double(index) / Double(requests.count))
                XCTAssertEqual(probe.outgoing, bytes(requests[index]))
                XCTAssertEqual(probe.outgoing, bytes(requests[index]))
                XCTAssertFalse(probe.step.isEmpty)
                XCTAssertTrue(try probe.receive(response))
            }
            XCTAssertNil(probe.outgoing)
            XCTAssertEqual(probe.progress, 1)
            XCTAssertEqual(probe.result?.levels, [99, 100])
            XCTAssertEqual(probe.result?.version, "V310.1.865.11")
            XCTAssertEqual(probe.result?.states, [65535, 65535])
            XCTAssertEqual(probe.result?.hashes, [hash, hash])
            XCTAssertThrowsError(try probe.receive(Data()))
        }
    }

    func testEveryByteSeparateIncludesACKAndRelayEnvelope() throws {
        var probe = Probe()
        for data in responses() {
            let request = probe.outgoing
            for (i, byte) in data.enumerated() {
                XCTAssertEqual(probe.outgoing, request)
                XCTAssertEqual(try probe.receive(Data([byte])), i == data.count - 1)
            }
        }
        XCTAssertNotNil(probe.result)
    }

    func testStatusNoiseCannotAdvanceAndRelayUsesDiscoveredDestination() throws {
        var probe = try before(2)
        let noise = bytes("055b080000210d0000000000")
        XCTAssertFalse(try probe.receive(noise))
        XCTAssertTrue(try probe.receive(noise + bytes("055b0600000d04010509") + noise))
        XCTAssertEqual(probe.outgoing, bytes("055a0a00010d0509055a02000103"))
        XCTAssertFalse(try probe.receive(bytes("055b0300010d00")))
        var reply = responses()[3]
        reply[14] = 9
        XCTAssertTrue(try probe.receive(reply.dropFirst(7)))
    }

    func testNoPeerAmbiguousPeerAndWrongNestedReplyStop() throws {
        for bad in ["055b0200000d", "055b0400000d0406", "055b0500000d050601", "055b0600000d05060507"] {
            try rejects(bytes(bad), at: 2)
        }
        try rejects(bytes("055b0300010d01"), at: 3)
        for index in [3, 4] {
            for offset in [14, 15, 16, 17, 19, 24] {
                var bad = responses()[index]
                bad[offset] ^= 1
                try rejects(bad, at: index)
            }
        }
    }

    func testRejectMalformedFramesUnexpectedResultsAndChangedRole() throws {
        for bad in ["055b0100", "055bffff", "095b02000103", "050002000103",
                    "055b0200081e", "055a0600000914000001", "055a0200031c"] {
            try rejects(bytes(bad), at: 0)
        }
        try rejects(Data(count: 4097), at: 0)
        try rejects(responses()[0] + responses()[1], at: 0)
        try rejects(bytes("055b0300d60c00055b0300d60c00"), at: 6)
        for index in [0, 1, 8, 9] {
            var bad = responses()[index]
            bad[bad.count - 1] ^= 1
            try rejects(bad, at: index)
        }
    }

    func testBatteryRoleVersionPartitionsAndSHAValidation() throws {
        try rejects(bytes("055b0400d40c0002"), at: 5)
        try rejects(bytes("055d0500d60c000065"), at: 6)
        try rejects(bytes("055d0500d60c000030"), at: 7)
        try rejects(bytes("055d0600121c00ffffff"), at: 10)
        for offset in [13, 14, 15, 17, 21, 24, 26, 30] {
            var bad = responses()[11]
            bad[offset] = 0xff
            try rejects(bad, at: 11)
        }
        for offset in [13, 14, 15, 16, 20, 24, 55] {
            var bad = responses()[12]
            bad[offset] ^= 1
            try rejects(bad, at: 12)
        }
        try rejects(responses()[12], at: 13)
        try rejects(responses(hash: ProbeResult.patchedHash)[13], at: 13)
    }

    func testDiagnosticCapturesLowBatteryAndActualStateWithoutGrantingWriteAccess() throws {
        var probe = Probe()
        var frames = responses(hash: ProbeResult.patchedHash)
        frames[6] = bytes("055d0500d60c000015")
        frames[10] = bytes("055d0700121c0001010101")
        for data in frames { XCTAssertTrue(try probe.receive(data)) }
        XCTAssertEqual(probe.result?.levels, [21, 100])
        XCTAssertEqual(probe.result?.states, [257, 257])
        XCTAssertNil(probe.outgoing)
    }
}
