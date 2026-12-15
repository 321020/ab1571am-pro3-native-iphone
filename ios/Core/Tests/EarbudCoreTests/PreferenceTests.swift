import Foundation
import XCTest

@testable import EarbudCore

// All settings are manufactured locally. No fixture is read from a real earbud.
func syntheticSettings(_ marker: UInt8, _ flags: [UInt8?], complete: Bool = true) -> Data {
    var data = Data(repeating: 255, count: 65536)
    for b in stride(from: 0, to: 65536, by: 4096) {
        data.replaceSubrange(b..<(b + 4), with: "NVDM".utf8)
        data[b + 8] = b == 0 ? 224 : 254
        data[b + 10] = 1
    }
    var p = 12
    func record(_ key: String, _ bytes: [UInt8]) {
        let labels = Array("AB15\0".utf8) + Array(key.utf8) + [UInt8(0)]
        data[p] = 252
        data[p + 1] = 0
        data[p + 4] = UInt8(truncatingIfNeeded: p - 12)
        data[p + 5] = UInt8((p - 12) >> 8)
        data[p + 6] = 5
        data[p + 7] = 5
        data[p + 8] = UInt8(bytes.count)
        data[p + 9] = 0
        let start = p + 20
        let value = start + labels.count
        let end = value + bytes.count
        data.replaceSubrange(start..<value, with: labels)
        data.replaceSubrange(value..<end, with: bytes)
        var crc = [UInt8(0), UInt8(0)]
        for range in [(p + 1)..<start, start..<value, value..<end] {
            for i in range { crc[(i - range.lowerBound) % 2] &+= data[i] }
        }
        data[end] = crc[0]
        data[end + 1] = crc[1]
        p = end + 2
    }
    record("FB02", Array("A3065".utf8))
    record("F33E", [UInt8](repeating: marker, count: 16))
    record("F33F", [UInt8](repeating: marker + 1, count: 16))
    for (i, key) in ["FC04", "FB03", "FB00"].enumerated() {
        if let n = flags[i] { record(key, [n]) }
    }
    if complete {
        for name in ["FB01", "FB17", "FB18", "FB07", "FB19", "FB24"] { record(name, [1]) }
    }
    return data
}

final class PreferenceTests: XCTestCase {
    func testDistinctEarsWithIdenticalSampleAndOptionalDifferences() throws {
        var image = Data(repeating: 255, count: Flash.size)
        func read(_ n: UInt8, _ values: [UInt8?], _ complete: Bool = true) throws -> Settings {
            image.replaceSubrange(0x7f0000..<Flash.size, with: syntheticSettings(n, values, complete: complete))
            return try Settings(image)
        }
        let a = try read(11, [0, 1, 0])
        let b = try read(33, [nil, 0, 1])
        XCTAssertNotNil(a.binding)
        XCTAssertNotNil(b.binding)
        XCTAssertNotEqual(a.binding, b.binding)
        XCTAssertTrue(FeaturePreferences.advice([a.features, b.features]).contains("差异"))
        let incomplete = try read(44, [1, 2, 1], false)
        XCTAssertFalse(incomplete.features.groupComplete)
        XCTAssertTrue(FeaturePreferences.advice([b.features, incomplete.features]).contains("未能完整确认"))
        let c = try read(55, [nil, nil, nil])
        XCTAssertNotNil(c.binding)
        let d = try read(66, [255, 2, 1])
        XCTAssertTrue(FeaturePreferences.advice([d.features, d.features]).contains("连接状态"))
        XCTAssertTrue(FeaturePreferences.advice([a.features, b.features], for: .popup).contains("一副样机"))
        XCTAssertTrue(FeaturePreferences.advice([a.features, d.features], for: .popup).contains("连接状态"))
        XCTAssertTrue(FeaturePreferences.advice([incomplete.features, b.features], for: .popup).contains("未能确认"))
        XCTAssertTrue(FeaturePreferences.advice([c.features, b.features], for: .popup).contains("未能确认"))
        image[0x7f0000 + 45] ^= 1
        XCTAssertThrowsError(try Settings(image))
    }
}
