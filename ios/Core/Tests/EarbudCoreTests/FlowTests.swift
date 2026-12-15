import Foundation
import XCTest

@testable import EarbudCore

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class FlowTests: XCTestCase {
    @MainActor func testFlowAndSupportUseTheSameWebTarget() async throws {
        var events = [URLRequest]()
        let flow = OperationFlow(saved: nil, reviewing: false, store: { _ in }, now: { 0 },
                                 deliver: { events.append($0) })
        flow.allow(true)
        for item in Firmware.allCases {
            flow.record(.choose, .ok, target: item)
            let body = try XCTUnwrap(events.last?.httpBody)
            let event = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(event["target"] as? String, item.webTarget)
            let report = SupportCase(stage: .inspect, message: "", evidence: .init(), target: item,
                                     fraction: 0, seconds: 1, fast: nil)
            XCTAssertEqual(report.report.target, item.webTarget)
        }
    }

    @MainActor func testExplicitOptInReviewAndRevocation() async throws {
        var saved: Data?
        var now: TimeInterval = 100
        var events = [URLRequest]()
        func flow(_ reviewing: Bool) -> OperationFlow {
            OperationFlow(
                saved: saved, reviewing: reviewing, store: { saved = $0 }, now: { now },
                deliver: { events.append($0) })
        }
        let first = flow(false)
        XCTAssertTrue(first.selected)
        XCTAssertTrue(first.needsConfirmation)
        XCTAssertNil(first.runID)
        first.record(.connect)
        first.record(.staging)
        first.leave()
        XCTAssertNil(saved)
        XCTAssertTrue(events.isEmpty)
        first.allow(true)
        XCTAssertFalse(first.needsConfirmation)
        XCTAssertTrue(first.selected)
        let run = try XCTUnwrap(first.runID)
        first.record(.connect, target: .native)
        first.record(.backup)
        for n in 0...100 { first.progress(n) }
        first.record(.download)
        first.fail(syntheticFailure(.init()))
        first.record(.sent, .wait)
        now += 27
        let user = flow(true)
        XCTAssertEqual(user.runID, run)
        user.record(.reboot)
        user.record(.complete, .ok)
        let list = try events.map { req -> [String: Any] in
            XCTAssertEqual(req.url?.absoluteString, "https://www.helious.xyz/pro3/api/flow")
            XCTAssertEqual(req.httpMethod, "POST")
            XCTAssertEqual(
                req.value(forHTTPHeaderField: "Content-Type"), "application/vnd.helious.pro3.ios-v1.flow+json")
            let body = try XCTUnwrap(req.httpBody)
            XCTAssertLessThanOrEqual(body.count, 512)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        }
        for (i, row) in list.enumerated() {
            XCTAssertEqual(
                row.keys.sorted(),
                ["actor", "client", "code", "ms", "percent", "result", "run", "seq", "step", "target", "v"])
            XCTAssertEqual(row["run"] as? String, run)
            XCTAssertEqual(row["seq"] as? Int, i + 1)
        }
        XCTAssertEqual(list.filter { $0["result"] as? String == "progress" }.count, 3)
        XCTAssertEqual(list.filter { $0["code"] as? String == "D304" }.count, 1)
        user.record(.choose, .ok, target: .original)
        XCTAssertNotEqual(user.runID, run)
        user.allow(false)
        XCTAssertNotNil(saved)
        XCTAssertFalse(user.selected)
        XCTAssertFalse(user.needsConfirmation)
        let count = events.count
        user.record(.connect)
        now += 8 * 86400
        let reopened = flow(true)
        XCTAssertFalse(reopened.selected)
        XCTAssertFalse(reopened.needsConfirmation)
        reopened.record(.connect)
        XCTAssertEqual(events.count, count)
        reopened.allow(true)
        let fresh = reopened.runID
        XCTAssertNotEqual(fresh, run)
        now += 7 * 86400
        reopened.record(.connect)
        XCTAssertEqual(events.count, count + 3)
        XCTAssertNotEqual(reopened.runID, fresh)
        XCTAssertNotNil(saved)
        let previous = reopened.runID
        now += 8 * 86400
        let rotated = flow(false)
        XCTAssertTrue(rotated.selected)
        XCTAssertFalse(rotated.needsConfirmation)
        XCTAssertNotEqual(rotated.runID, previous)
        XCTAssertEqual(events.count, count + 4)
    }
    @MainActor func testOptOutBeforeFirstReportSurvivesRelaunchAndFailsClosedOnCorruption() async {
        var saved: Data?
        func make() -> OperationFlow {
            OperationFlow(
                saved: saved, reviewing: false, store: { saved = $0 },
                now: { 7 }, deliver: { _ in XCTFail("unexpected network request") })
        }
        make().allow(false)
        XCTAssertFalse(make().selected)
        XCTAssertFalse(make().needsConfirmation)
        saved = Data("bad".utf8)
        let damaged = make()
        XCTAssertFalse(damaged.selected)
        XCTAssertNil(damaged.runID)
        damaged.record(.open)
    }

    @MainActor func testNoTelemetryIfPreferenceCannotBeSaved() async {
        let flow = OperationFlow(
            saved: nil, reviewing: false, store: { _ in throw URLError(.cannotWriteToFile) },
            now: { 3 }, deliver: { _ in XCTFail() })
        flow.allow(true)
        flow.record(.committing)
        XCTAssertNil(flow.runID)
    }
}
