import XCTest

@testable import EarbudCore

final class ReportTests: XCTestCase {
    func testSharedProgramCatalogRequiresMatchingPairs() throws {
        let input = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
            .appendingPathComponent("web/tests/a3065-catalog.json")
        let fixture = try JSONDecoder().decode([[String:String]].self, from: Data(contentsOf: input))
        XCTAssertEqual(fixture, ProgramPair.catalog.map {
            ["id": $0.id, "boot": $0.programs.boot, "dsp": $0.programs.dsp]
        })
        for item in ProgramPair.catalog {
            let pair = item.programs
            let other = ProgramPair(boot: pair.boot, dsp: String(repeating: "ab", count: 32))
            XCTAssertEqual(ProgramPair.profile([pair, pair]), item.id)
            XCTAssertNil(ProgramPair.profile([pair]))
            XCTAssertNil(ProgramPair.profile([pair, other]))
            XCTAssertNil(ProgramPair.profile([other, other]))
        }
    }

    func testSharedA3065Compatibility() throws {
        struct Row: Decodable {
            let version: String
            let `case`: String
            let pair, fast, install: Bool
        }
        let input = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
            .appendingPathComponent("web/tests/a3065-policy.json")
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: input))
        XCTAssertGreaterThanOrEqual(rows.count, 10)
        for row in rows {
            let kind = row.case
            let boot = !["boot", "both"].contains(kind)
            let dsp = !["dsp", "both"].contains(kind)
            let mismatch = String(repeating: "ab", count: 32)
            let info = Inspection(
                sdk: Flash.sdk, build: Flash.build, version: row.version,
                levels: [100, kind == "low" ? 59 : 100],
                states: kind == "mixed" ? [65535,257] : (kind == "busy" ? [785,785] : [65535,65535]),
                hash: Firmware.original.runningHash,
                channel: 1, peer: [5,6], observed: [
                    ProgramPair(boot: Flash.bootHash, dsp: Flash.dspHash),
                    ProgramPair(boot: boot ? Flash.bootHash : mismatch, dsp: dsp ? Flash.dspHash : mismatch)
                ])
            XCTAssertEqual(info.canVerifyEqualSamples, row.pair, kind)
            XCTAssertEqual(info.fast, row.fast, kind)
            XCTAssertEqual(info.installationIssue == nil, row.install, kind)
        }
    }

    func testWebsiteDownloadContract() throws {
        let path = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
            .appendingPathComponent("web/tests/firmware.contract.json")
        let catalog = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: path))
        XCTAssertEqual(catalog.first?["target"], Firmware.defaultTarget.webTarget)
        XCTAssertEqual(catalog, Firmware.allCases.map {
            ["target": $0.webTarget, "url": $0.url.absoluteString, "file": $0.packageHash, "mcu": $0.runningHash]
        })
    }

    func testAllWebsiteTargetsAreDistinctAndPopupIsTheDefault() throws {
        let observed = Inspection(
            sdk: Flash.sdk, build: Flash.build, version: Flash.version,
            levels: [81, 80], states: [257, 257], hash: ProbeResult.popupHash, channel: 0, peer: [5, 6],
            observed: Array(repeating: ProgramPair(boot: Flash.bootHash, dsp: Flash.dspHash), count: 2))
        XCTAssertEqual(observed.report.variant, "原生控制弹窗版")
        XCTAssertTrue(observed.fast)
        XCTAssertEqual(observed.current, .popup)
        XCTAssertEqual(Firmware.defaultTarget, .popup)
        XCTAssertThrowsError(try observed.eligible(for: .popup))
        XCTAssertNoThrow(try observed.eligible(for: .native))
        XCTAssertNoThrow(try observed.eligible(for: .original))
        XCTAssertEqual(Firmware.allCases.map(\.webTarget), ["popup", "upgrade", "rollback"])
        XCTAssertEqual(Set(Firmware.allCases.map(\.packageHash)).count, 3)
        for item in Firmware.allCases {
            XCTAssertEqual(Firmware.matching(item.runningHash), item)
            XCTAssertNil(Firmware.matching(item.packageHash))
            let record = PendingInstallation(target: item, bindings: ["first", "second"])
            XCTAssertEqual(try JSONDecoder().decode(PendingInstallation.self, from: JSONEncoder().encode(record)), record)
        }
        XCTAssertNil(Firmware.matching(String(repeating: "0", count: 64)))
    }
    private func make(_ states: [Int], _ levels: [Int] = [86, 78]) -> Report {
        let hash = ProbeResult.patchedHash
        return Report(
            checked: ProbeResult(
                levels: levels, version: "V310.1.865.11", states: states, hashes: [hash, hash]))
    }
    func testExampleIsClearlyLabeled() {
        let sample = Report.sample
        XCTAssertTrue(sample.isDemo)
        XCTAssertTrue(sample.exportText().contains("演示数据"))
        XCTAssertTrue(sample.exportText().contains("5 个百分点"))
        XCTAssertEqual(sample.variant, "原版主控")
    }
    func testReportIncludesBothRolesAndBatteryWarning() {
        let selected = make([0x0101, 0x0101], [88, 58])
        XCTAssertFalse(selected.isDemo)
        XCTAssertTrue(selected.batteryNote.contains("低于"))
        XCTAssertTrue(selected.stateNote.contains("安装已完成"))
        let report = selected.exportText()
        for component in ["连接耳", "另一耳", "原生控制版", "0x0101 / 0x0101", "30 个百分点", "只读检测"] {
            XCTAssertTrue(report.contains(component))
        }
    }
    func testPendingOrMixedStatesDoNotSuggestWriting() {
        XCTAssertTrue(make([0x0311, 0x0311]).stateNote.contains("请勿重复"))
        XCTAssertTrue(make([0x0101, 0x0311]).stateNote.contains("停止"))
        XCTAssertTrue(make([0xffff, 0xffff], [60, 60]).batteryNote.contains("达到"))
    }
}
