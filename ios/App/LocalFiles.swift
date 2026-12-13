import EarbudCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Standard four-entry ZIP shared with the web tool. File access is user initiated.
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.zip] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw TransportError("无法读取文件。") }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
    static func read(_ url: URL) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let maximum = 16 * 1024 * 1024 + 16384
        var result = Data()
        while result.count <= maximum {
            guard let part = try handle.read(upToCount: min(1_048_576, maximum + 1 - result.count)),
                !part.isEmpty
            else { break }
            result.append(part)
        }
        guard result.count <= maximum else { throw TransportError("文件过大，请选择原始双耳备份。") }
        return result
    }
}

/// Keep the minimum necessary receipt across a reboot or a lost callback.
/// Neither an unreadable receipt nor a write failure may authorize a new submit.
enum ReceiptStore {
    static func location() throws -> URL {
        let fm = FileManager.default
        let base = try fm.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var dir = base.appendingPathComponent("Verification", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try dir.setResourceValues(flags)
        return dir.appendingPathComponent("pending.json")
    }
    static func load() throws -> PendingInstallation? {
        let url = try location()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(PendingInstallation.self, from: Data(contentsOf: url))
    }
    static func reserve(_ pending: PendingInstallation) throws {
        let file = try location()
        guard try load() == nil else { throw TransportError("上次安装仍需复核。") }
        let data = try JSONEncoder().encode(pending)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        guard try load() == pending else { throw TransportError("无法核对安装记录，未提交。") }
    }
    static func verified(_ pending: PendingInstallation) throws {
        guard try load() == pending else { throw TransportError("安装记录发生变化。") }
        try FileManager.default.removeItem(at: location())
    }
}

/// Only two immutable HTTPS assets. Never follow CDN redirects or send device information.
final class PackageDownload: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
    static func fetch(_ target: Firmware) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 120
        config.timeoutIntervalForRequest = 45
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = PackageDownload()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: target.url)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == target.url,
            http.expectedContentLength == Int64(Firmware.fileSize)
        else {
            throw TransportError("固件下载来源或长度不符。请检查网络。")
        }
        var data = Data()
        data.reserveCapacity(Firmware.fileSize)
        for try await byte in bytes {
            guard data.count < Firmware.fileSize else { throw TransportError("下载文件超出已知长度。") }
            data.append(byte)
        }
        try target.verify(data)
        return data
    }
}
