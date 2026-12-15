import XCTest

@testable import EarbudCore

final class ReportTests: XCTestCase {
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
            levels: [81, 80], states: [257, 257], hash: ProbeResult.popupHash, bootMatches: true,
            dspMatches: true, channel: 0, peer: [5, 6])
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
