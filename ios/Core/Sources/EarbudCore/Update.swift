import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// This directory can withhold a release. It cannot specify download URLs
/// or authorize bytes other than the embedded popup release.
public struct UpdateOffer: Equatable, Sendable {
    public let lookupVersion: String
    public let label: String
    public let notes: String
    public let current: Bool

    private struct Catalog: Decodable {
        struct Row: Decodable {
            let model, platform, family, target, package, mcu, label, notes: String
        }
        let format: Int
        let releases: [Row]
    }

    static func lookup(_ versions: [String]) -> String? {
        guard versions.count == 2 else { return nil }
        let suffix = versions.compactMap { s -> Int? in
            guard s.range(of: #"^V310\.1\.865\.[0-9]{1,4}\z"#, options: .regularExpression) != nil else { return nil }
            return Int(s.split(separator: ".").last ?? "")
        }
        guard suffix.count == 2 else { return nil }
        return versions[suffix[1] < suffix[0] ? 1 : 0]
    }

    static func select(_ data: Data, versions: [String], hashes: [String]) throws -> UpdateOffer? {
        guard data.count <= 16384, let directory = try? JSONDecoder().decode(Catalog.self, from: data),
              directory.format == 1, hashes.count == 2 else { throw WorkflowError("更新目录格式无效。") }
        guard let version = lookup(versions) else { return nil }
        let family = version.split(separator: ".").dropLast().joined(separator: ".")
        let rows = directory.releases.filter {
            $0.model == "A3065" && $0.platform == "AB157x" && $0.family == family
        }
        guard let row = rows.first else { return nil }
        try require(rows.count == 1 && row.target == "popup" && row.package == Firmware.popup.packageHash
            && row.mcu == Firmware.popup.runningHash && [row.label, row.notes].allSatisfy {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf16.count <= 160 &&
                $0.rangeOfCharacter(from: .controlCharacters) == nil
            }, "更新目录与弹窗版成品不符。")
        return UpdateOffer(lookupVersion: version, label: row.label, notes: row.notes,
                           current: hashes.allSatisfy { $0 == Firmware.popup.runningHash })
    }

    public static func query(for info: Inspection) async throws -> UpdateOffer? {
        let url = URL(string: "https://www.helious.xyz/pro3/packages/updates.json")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 20
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: NoCatalogRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.data(from: url)
        try require((response as? HTTPURLResponse)?.statusCode == 200 && response.url == url,
                    "更新目录暂时不可用。")
        return try select(bytes, versions: info.versions, hashes: info.hashes)
    }
}

private final class NoCatalogRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
