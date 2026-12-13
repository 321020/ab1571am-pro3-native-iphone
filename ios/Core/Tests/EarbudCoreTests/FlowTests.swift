import Foundation
import XCTest

@testable import EarbudCore

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class FlowTests: XCTestCase {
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
        first.record(.connect)
        XCTAssertNil(saved)
        XCTAssertTrue(events.isEmpty)
        first.allow(true)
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
        XCTAssertNil(saved)
        let count = events.count
        user.record(.connect)
        XCTAssertEqual(events.count, count)
        user.allow(true)
        now += 7 * 86400
        user.record(.connect)
        XCTAssertEqual(events.count, count + 1)
        XCTAssertNil(saved)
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
