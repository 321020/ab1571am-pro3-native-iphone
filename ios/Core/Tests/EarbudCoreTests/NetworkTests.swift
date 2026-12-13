import Foundation
import XCTest

@testable import EarbudCore

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

func responseStream(
    _ request: URLRequest, _ status: Int = 200, _ body: Data = Data(),
    headers: [String: String] = [:], error: Error? = nil, redirect: Bool = false
) -> HTTPStream {
    let (events, sink) = HTTPStream.Events.makeStream()
    let url = redirect ? URL(string: "https://example.invalid/")! : request.url!
    if status > 0 {
        var fields = headers
        fields["Content-Type"] = fields["Content-Type"] ?? "application/json"
        fields["Content-Length"] = fields["Content-Length"] ?? String(body.count)
        let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
        sink.yield(.response(http))
        if !body.isEmpty { sink.yield(.data(body)) }
    }
    sink.finish(throwing: error)
    return HTTPStream(events: events, cancel: {})
}

final class NetworkTests: XCTestCase {
    private let full = String(Firmware.fileSize)
    @MainActor private func expectFailure(_ loader: PackageDownload, _ reason: String) async {
        do {
            _ = try await loader.fetch()
            XCTFail("unexpected valid package")
        } catch {
            XCTAssertEqual(loader.progress.reason, reason)
            XCTAssertFalse(loader.progress.verified)
            XCTAssertLessThan(loader.progress.fraction, 1)
        }
    }

    @MainActor func testTransientOnlyAndDelayBudget() async throws {
        let config = HTTPStream.configuration(idle: 180, total: nil)
        XCTAssertEqual(config.timeoutIntervalForRequest, 180)
        XCTAssertGreaterThan(config.timeoutIntervalForResource, 1200)
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        for code in [408, 425, 429, 500, 502, 503, 504, 0] {
            var calls = 0
            var waits = [Int]()
            let loader = PackageDownload(
                .original,
                open: { request, total, limit in
                    calls += 1
                    XCTAssertNil(total)
                    XCTAssertEqual(request.url, Firmware.original.url)
                    XCTAssertEqual(request.httpMethod, "GET")
                    XCTAssertNil(request.httpBody)
                    XCTAssertEqual(request.timeoutInterval, 180)
                    XCTAssertEqual(limit, Firmware.fileSize)
                    return responseStream(
                        request, code, headers: code == 429 ? ["Retry-After": "7"] : [:],
                        error: code == 0 ? URLError(.timedOut) : nil)
                }, pause: { waits.append($0) })
            await expectFailure(loader, code == 0 ? "idle" : "http")
            XCTAssertEqual(calls, 4)
            XCTAssertEqual(waits, code == 429 ? [7, 7, 10] : [2, 5, 10])
            XCTAssertEqual(loader.progress.tries, 4)
        }
        for code in [301, 403, 404, 429, 503, 0] {
            let loader = PackageDownload(
                .native,
                open: { request, _, _ in
                    responseStream(
                        request, code, headers: ["Retry-After": "500"],
                        error: code == 0 ? URLError(.serverCertificateUntrusted) : nil)
                }, pause: { _ in XCTFail("no retry") })
            await expectFailure(loader, code == 0 ? "network" : "http")
            XCTAssertEqual(loader.progress.tries, 1)
        }
    }

    @MainActor func testRejectRedirectWrongLengthEncodingRangeAndBadDigest() async {
        for reason in ["url", "length", "range", "encoding", "overflow", "content"] {
            let loader = PackageDownload(
                .native,
                open: { request, _, _ in
                    switch reason {
                    case "url": return responseStream(request, redirect: true)
                    case "length": return responseStream(request, 200, Data([1]))
                    case "range": return responseStream(request, 206)
                    case "encoding":
                        return responseStream(
                            request, headers: ["Content-Encoding": "gzip", "Content-Length": self.full])
                    default:
                        return responseStream(
                            request, 200,
                            Data(repeating: 1, count: Firmware.fileSize + (reason == "overflow" ? 1 : 0)),
                            headers: ["Content-Length": self.full])
                    }
                }, pause: { _ in XCTFail("unsafe retry") })
            await expectFailure(loader, ["encoding", "overflow"].contains(reason) ? "length" : reason)
            XCTAssertEqual(loader.retainedBytes, 0)
        }
    }

    @MainActor func testValidatorMismatchAndShiftedRangesDiscardPrefix() async {
        for scenario in ["tag", "start", "total", "length", "gone"] {
            var calls = 0
            let loader = PackageDownload(
                .native,
                open: { request, _, _ in
                    calls += 1
                    if calls == 1 {
                        return responseStream(
                            request, 200, Data([9, 8, 7]),
                            headers: ["ETag": "\"a\"", "Content-Length": self.full],
                            error: URLError(.networkConnectionLost))
                    }
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=3-")
                    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Range"), "\"a\"")
                    let fields = [
                        "Content-Range":
                            "bytes \(scenario == "start" ? 2 : 3)-2355199/\(scenario == "total" ? "2355201" : self.full)",
                        "Content-Length": scenario == "length" ? self.full : "2355197",
                        "ETag": scenario == "tag" ? "\"b\"" : "\"a\"",
                    ]
                    return responseStream(request, scenario == "gone" ? 416 : 206, headers: fields)
                }, pause: { _ in })
            await expectFailure(loader, scenario == "length" ? "length" : "range")
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(loader.retainedBytes, 0)
        }
    }

    @MainActor func testPauseDuringBackoffAndManualResume() async throws {
        var calls = 0
        let loader = PackageDownload(
            .native,
            open: { request, _, _ in
                calls += 1
                if calls == 1 {
                    return responseStream(
                        request, 200, Data([7, 8]),
                        headers: ["Content-Length": self.full, "ETag": "W/\"weak\""])
                }
                XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=2-")
                XCTAssertNil(request.value(forHTTPHeaderField: "If-Range"))
                return responseStream(request, 403)
            }, pause: { _ in try await Task.sleep(nanoseconds: 60_000_000_000) })
        let task = Task { try await loader.fetch() }
        for _ in 0..<10_000 where loader.progress.retryIn == 0 { await Task.yield() }
        XCTAssertEqual(loader.progress.retryIn, 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail()
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(loader.retainedBytes, 2)
        await expectFailure(loader, "http")
        XCTAssertEqual(calls, 2)
    }

    @MainActor func testRealPinnedPayloadAfterResumeOrFullReplacement() async throws {
        guard let path = ProcessInfo.processInfo.environment["EARBUD_FIXTURES"] else {
            throw XCTSkip("Requires the pinned distribution package, no device.")
        }
        let target = Firmware.native
        let file = try Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent(target.fileName))
        for code in [200, 206] {
            var calls = 0
            let cut = 77009
            let loader = PackageDownload(
                target,
                open: { request, _, _ in
                    calls += 1
                    if calls == 1 {
                        let prefix = code == 200 ? Data(repeating: 4, count: cut) : Data(file.prefix(cut))
                        return responseStream(
                            request, 200, prefix, headers: ["Content-Length": self.full, "ETag": "\"a\""])
                    }
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=\(cut)-")
                    if code == 200 { return responseStream(request, 200, file, headers: ["ETag": "\"b\""]) }
                    return responseStream(
                        request, 206, Data(file.dropFirst(cut)),
                        headers: ["Content-Range": "bytes \(cut)-2355199/2355200", "ETag": "\"a\""])
                }, pause: { _ in })
            let actual = try await loader.fetch()
            XCTAssertEqual(actual, file)
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(loader.progress.resumes, code == 206 ? 1 : 0)
            XCTAssertEqual(loader.progress.fraction, 1)
        }
    }
}
