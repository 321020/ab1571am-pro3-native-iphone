#if canImport(Darwin)
    import Foundation

    /// Only two immutable HTTPS assets. Never follow CDN redirects or send device information.
    private final class PackageTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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
            let delegate = PackageTransport()
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: target.url)
            request.httpMethod = "GET"
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == target.url,
                http.expectedContentLength == Int64(Firmware.fileSize)
            else {
                throw WorkflowError("固件下载来源或长度不符。请检查网络。")
            }
            var data = Data()
            data.reserveCapacity(Firmware.fileSize)
            for try await byte in bytes {
                guard data.count < Firmware.fileSize else { throw WorkflowError("下载文件超出已知长度。") }
                data.append(byte)
            }
            try target.verify(data)
            return data
        }
    }

    /// The UI can only select an entry in the two-item catalog.
    public enum PackageDownload {
        public static func fetch(_ target: Firmware) async throws -> Data {
            try await PackageTransport.fetch(target)
        }
    }
#endif
