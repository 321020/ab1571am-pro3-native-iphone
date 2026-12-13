import Foundation
import XCTest

@testable import EarbudCore

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Entirely synthetic flash. Bytes in the gaps, settings and storage are canaries.
func syntheticPair() throws -> (SupportEvidence, Snapshot, Data) {
    var ears = [Data]()
    var evidence = SupportEvidence()
    evidence.recordProfile(PairProfile(sdk: Flash.sdk, build: Flash.build, peer: [5, 4]))
    evidence.recordVersion(Flash.version)
    evidence.routes = 1
    for i in 0..<2 {
        var image = Data(repeating: 0xbd, count: Flash.size)
        for (n, entry) in Flash.layout.enumerated() {
            let at = n * 48
            image.replaceSubrange((at + 12)..<(at + 16), with: little(Flash.base + entry.0))
            image.replaceSubrange((at + 20)..<(at + 24), with: little(entry.1))
            image[at + 48] = UInt8(entry.2)
        }
        image.replaceSubrange(0x210..<0x218, with: "DUMMYEND".utf8)
        image.replaceSubrange(
            0x7f0000..<Flash.size,
            with:
                syntheticSettings(UInt8(20 + i), i == 0 ? [0, 1, 0] : [nil, 0, 1]))
        for (index, range) in [Flash.boot, Flash.dsp, Flash.mcu].enumerated() {
            let block = Data(repeating: UInt8(index + 1), count: range.count)
            image.replaceSubrange(range, with: block)
            evidence.region(i, range: range, sum: digest(block))
        }
        evidence.ears[i].level = 93 - i
        evidence.ears[i].state = 257
        ears.append(image)
    }
    let snapshot = try Snapshot(ears, hash: evidence.ears[0].mcu, coverage: nil)
    evidence.command(0x431, role: 1, offset: Flash.dsp.lowerBound)
    evidence.capture(snapshot)
    let wanted = [Flash.boot, Flash.dsp, Flash.mcu].reduce(into: Data()) { $0.append(ears[0].subdata(in: $1)) }
    return (evidence, snapshot, wanted)
}

func syntheticFailure(_ sample: SupportEvidence) -> SupportCase {
    var progress = DownloadProgress()
    progress.tries = 4
    progress.resumes = 2
    progress.bytes = 1_570_134
    progress.reason = "network"
    progress.ms = 107_800
    progress.idle = 5_000
    progress.status = 206
    return SupportCase(
        stage: .download, message: "private text, MAC, raw name",
        evidence: sample, target: .native, fraction: progress.fraction, seconds: 277,
        fast: true, transfer: progress)
}

final class SupportTests: XCTestCase {
    func testExactAllowlistAndSnapshotInvalidation() throws {
        let (observed, snapshot, expected) = try syntheticPair()
        var sample = observed
        XCTAssertEqual(expected.count, 0x404000)
        XCTAssertEqual(sample.attachment, expected)
        XCTAssertFalse(expected.contains(0xbd))
        XCTAssertEqual(sample.info, ["11111111", "11111111"])
        XCTAssertEqual(sample.ears[0].keys, ["00", "01", "00"])
        XCTAssertEqual(sample.ears[1].keys, ["--", "00", "01"])
        XCTAssertEqual(sample.ears[1].offsets[0], -1)
        XCTAssertEqual(sample.sample, "ff")
        XCTAssertEqual(sample.binding, "distinct")
        XCTAssertEqual(sample.sdk, "V3.10.0")
        sample.match = "changed"
        XCTAssertNil(sample.attachment)
        sample.match = "-"
        sample.ears[1].dsp = Flash.dspHash
        XCTAssertNil(sample.attachment)
        sample.capture(snapshot)
        XCTAssertNil(sample.attachment)
        XCTAssertTrue(SupportCase.validContact("  Support_Test1 "))
        XCTAssertTrue(SupportCase.validContact("+12025550123"))
        XCTAssertTrue(SupportCase.validContact("test+support@example.invalid"))
        for value in [
            "", "123", "foo bar", "a @foo.com", "a@b", "a\nabcde",
            String(repeating: "a", count: 65) + "@example.invalid",
        ] {
            XCTAssertFalse(SupportCase.validContact(value))
        }
    }

    func testNoRawValuesInReportAndNoAttachmentWithoutLiveSnapshot() throws {
        var sample = SupportEvidence()
        sample.recordProfile(PairProfile(sdk: "PRIVATE", build: "PRIVATE", peer: [5, 8]))
        sample.recordVersion("V310.1.865.11\nPRIVATE")
        sample.command(0xffff, role: 22, offset: 7)
        let failure = SupportCase(
            stage: .backup, message: "双耳识别记录无效。PRIVATE", evidence: sample,
            target: nil, fraction: 0.55, seconds: 13, fast: nil)
        XCTAssertEqual(failure.programBytes, 0)
        let raw = try JSONEncoder().encode(failure.report)
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("PRIVATE"))
        XCTAssertEqual(failure.report.command, "-")
        XCTAssertEqual(failure.report.issue, "D203")
        XCTAssertEqual(failure.report.ios.role, -1)
        XCTAssertEqual(failure.report.ios.offset, -1)
    }

    @MainActor func testSmallReportAloneIsDefault() async throws {
        let (sample, snapshot, _) = try syntheticPair()
        let failure = syntheticFailure(sample)
        var calls = 0
        let request = try SupportUpload(failure, contact: "tester@example.invalid", includeProgram: false) {
            req, total, limit in
            calls += 1
            XCTAssertEqual(req.url, SupportUpload.reportURL)
            XCTAssertEqual(req.httpMethod, "POST")
            XCTAssertNil(req.value(forHTTPHeaderField: "Origin"))
            XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), SupportUpload.reportType)
            XCTAssertEqual(total, 90)
            XCTAssertEqual(req.timeoutInterval, 90)
            XCTAssertEqual(limit, 512)
            let body = req.httpBody!
            XCTAssertLessThan(body.count, 2048)
            let text = String(decoding: body, as: UTF8.self)
            XCTAssertTrue(text.contains(#""consent":"none""#))
            XCTAssertTrue(text.contains(#""issue":"D304""#))
            for hidden in snapshot.bindings + ["private text", "F33E", "F33F", "NVDM", "program-v1"] {
                XCTAssertFalse(text.contains(hidden))
            }
            return responseStream(req, 201, Data(#"{"received":true}"#.utf8))
        }
        XCTAssertEqual(calls, 0)
        try await request.send()
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(request.received && request.complete)
        do {
            try await request.send()
            XCTFail()
        } catch {}
        XCTAssertEqual(calls, 1)
        XCTAssertThrowsError(try SupportUpload(failure, contact: "invalid contact!"))
        XCTAssertThrowsError(
            try SupportUpload(
                syntheticFailure(.init()), contact: "tester@example.invalid", includeProgram: true))
    }

    @MainActor func testProgramOnlyAfterReceiptAndRetryUsesSameTicket() async throws {
        let (sample, _, expected) = try syntheticPair()
        let failure = syntheticFailure(sample)
        var calls = [URL]()
        var ticket = ""
        let request = try SupportUpload(failure, contact: "tester@example.invalid", includeProgram: true) {
            req, total, _ in
            let bytes = req.httpBody!
            calls.append(req.url!)
            if calls.count == 1 {
                XCTAssertEqual(req.url, SupportUpload.reportURL)
                let parsed = try! JSONSerialization.jsonObject(with: bytes) as! [String: Any]
                ticket = parsed["ticket"] as! String
                XCTAssertEqual(ticket.count, 64)
                XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(#""consent":"program-v1""#))
                return responseStream(req, 201, Data(#"{"received":true,"firmware":"ready"}"#.utf8))
            }
            XCTAssertEqual(req.url, SupportUpload.programURL)
            XCTAssertEqual(total, 1200)
            XCTAssertEqual(req.timeoutInterval, 1200)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), SupportUpload.programType)
            XCTAssertEqual(bytes, Data(ticket.utf8) + expected)
            if calls.count == 2 { return responseStream(req, 0, error: URLError(.timedOut)) }
            if calls.count == 3 {
                return responseStream(
                    req, 201, Data(#"{"firmware":"verified","bytes":4210688,"sha256":"invalid"}"#.utf8))
            }
            let receipt = #"{"firmware":"verified","bytes":\#(expected.count),"sha256":"\#(digest(expected))"}"#
            return responseStream(req, 201, Data(receipt.utf8))
        }
        for n in 2...3 {
            do {
                try await request.send()
                XCTFail()
            } catch {}
            XCTAssertTrue(request.received)
            XCTAssertFalse(request.complete)
            XCTAssertEqual(calls.count, n)
        }
        try await request.send()
        XCTAssertTrue(request.complete)
        XCTAssertEqual(calls.filter { $0 == SupportUpload.reportURL }.count, 1)
        XCTAssertEqual(calls.count, 4)
    }

    @MainActor func testNoAttachmentAfterMissingOrInvalidAcknowledgment() async throws {
        let (sample, _, _) = try syntheticPair()
        var bodies = [Data]()
        let request = try SupportUpload(
            syntheticFailure(sample), contact: "tester@example.invalid", includeProgram: true
        ) {
            req, _, _ in
            XCTAssertEqual(req.url, SupportUpload.reportURL)
            bodies.append(req.httpBody!)
            let valid = Data(#"{"received":true,"firmware":"ready"}"#.utf8)
            switch bodies.count {
            case 1: return responseStream(req, 0, error: URLError(.timedOut))
            case 2: return responseStream(req, 201, Data(#"{"received":true}"#.utf8))
            case 3: return responseStream(req, 201, valid, redirect: true)
            case 4: return responseStream(req, 503, valid)
            default: return responseStream(req, 201, Data(repeating: 1, count: 513))
            }
        }
        for n in 1...5 {
            do {
                try await request.send()
                XCTFail()
            } catch {}
            XCTAssertFalse(request.received)
            XCTAssertEqual(bodies.count, n)
            XCTAssertEqual(bodies.first, bodies.last)
        }
    }

    @MainActor func testSwiftToGoContract() async throws {
        let (sample, _, _) = try syntheticPair()
        var form = SupportForm(
            contact: "ios-rehearsal@example.invalid", ticket: String(repeating: "a", count: 64),
            report: syntheticFailure(sample).report)
        form.report.extra.consent = "program-v1"
        // Bundle versions differ between the test runner and the application.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(form)
        var object = try JSONSerialization.jsonObject(with: payload) as! [String: Any]
        var report = object["report"] as! [String: Any]
        var ios = report["ios"] as! [String: Any]
        ios["app"] = "0.2.0/1"
        report["ios"] = ios
        object["report"] = report
        let contract = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        let source = URL(fileURLWithPath: #filePath)
        let fixture = (0..<5).reduce(source) { url, _ in url.deletingLastPathComponent() }
            .appendingPathComponent("web/tests/ios-v1.contract.json")
        XCTAssertEqual(try Data(contentsOf: fixture), contract)
    }
}
