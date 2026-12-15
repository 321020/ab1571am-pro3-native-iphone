import Foundation
import XCTest

@testable import EarbudCore

final class ArchiveTests: XCTestCase {
    #if os(macOS) || os(Linux)
        func testPinnedDownloadsUsingAppTransport() async throws {
            guard ProcessInfo.processInfo.environment["EARBUD_VERIFY_DOWNLOADS"] == "1" else {
                throw XCTSkip("Network checks run on an explicitly requested release rehearsal.")
            }
            for item in Firmware.allCases {
                let result = try await PackageDownload.fetch(item)
                try item.verify(result)
                XCTAssertEqual(result.count, 2_355_200)
                print(
                    "HTTPS pinned package checked: " + item.fileName + " (" + String(result.count) + " bytes)")
            }
        }
    #endif
    func testDigestAndZIPChecksums() throws {
        XCTAssertEqual(
            digest(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(LocalArchive.crc32(Data("123456789".utf8)), 0xcbf4_3926)
        XCTAssertThrowsError(try BackupReference.read(Data("not a ZIP".utf8)))
        XCTAssertThrowsError(try BackupReference.read(Data(repeating: 0, count: 2 * Flash.size + 16385)))
        XCTAssertThrowsError(try BackupReference.read(Data(repeating: 0xff, count: 2 * Flash.size + 2000)))
        for target in Firmware.allCases {
            XCTAssertEqual(target.url.host, "www.helious.xyz")
            XCTAssertThrowsError(try target.verify(Data(repeating: 0, count: Firmware.fileSize)))
        }
    }

    func testLocalWebArchivesAndFixedPackages() throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["EARBUD_FIXTURES"], let out = env["EARBUD_EXPORTS"] else {
            throw XCTSkip("Private backups stay on the owner's machine.")
        }
        for name in ["original", "native", "fast-original", "fast-native", "popup"] {
            let expected = try XCTUnwrap(Firmware(rawValue: name.replacingOccurrences(of: "fast-", with: "")))
            let archive = try Data(contentsOf: URL(fileURLWithPath: root + "/" + name + ".zip"))
            let data = try LocalArchive.decode(archive)
            let reference = try BackupReference.read(archive)
            XCTAssertEqual(reference.target, expected)
            let summary = try PairDiagnostic.checkZIP(archive)
            XCTAssertEqual(summary.version, expected.title)
            XCTAssertTrue(summary.distinct && summary.hardwareMatches)
            XCTAssertEqual(summary.infoComplete.count, 2)
            XCTAssertEqual(reference.bindings.count, 2)
            XCTAssertEqual(reference.isFast, name.hasPrefix("fast-"))
            let snap = try Snapshot(data.images, hash: expected.runningHash, coverage: data.coverage)
            if name == "original" {
                XCTAssertEqual(snap.programDifferences, [])
                var changed = data.images
                changed[0][Flash.boot.lowerBound + 38128] ^= 1
                changed[1][Flash.dsp.lowerBound + 767419] ^= 1
                let variant = try Snapshot(changed, hash: expected.runningHash, coverage: nil)
                XCTAssertThrowsError(try variant.checkHardware())
                let zip = try LocalArchive.encode(variant)
                let diagnostic = try PairDiagnostic.checkZIP(zip)
                XCTAssertFalse(diagnostic.hardwareMatches)
                XCTAssertEqual(diagnostic.programDifferences, [
                    "连接耳启动程序仅在参考机的尾部空白范围内有差异",
                    "另一耳音频程序在参考机尾部空白范围之前已有差异"
                ])
                XCTAssertThrowsError(try BackupReference.read(zip))
            }
            XCTAssertFalse(try snap.staged(expected))
            let exported = try LocalArchive.encode(snap)
            let decoded = try LocalArchive.decode(exported)
            XCTAssertTrue(decoded.images == data.images)
            try exported.write(to: URL(fileURLWithPath: out + "/ios-" + name + ".zip"), options: .atomic)
            let binary = try Data(contentsOf: URL(fileURLWithPath: root + "/" + expected.fileName))
            try expected.verify(binary)
            for other in Firmware.allCases where other != expected {
                XCTAssertThrowsError(try other.verify(binary))
            }
            XCTAssertTrue(data.images.allSatisfy { $0[Flash.mcu].elementsEqual(binary.dropFirst(4096)) })
            if name == "original" {
                for pos in [0, 8, 18, 41, 2_097_152, exported.count - 1] {
                    var corrupt = exported
                    corrupt[pos] ^= 1
                    XCTAssertThrowsError(try BackupReference.read(corrupt))
                    XCTAssertThrowsError(try PairDiagnostic.checkZIP(corrupt))
                }
                XCTAssertThrowsError(try BackupReference.read(exported + Data([1])))
            }
        }
    }
}
