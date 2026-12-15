import Foundation
import Network

/// Use a loopback secure context so WebKit supports ES modules, fetch and
/// WebCrypto. Each launch gets an unguessable route. There is no write API.
final class LocalSite: @unchecked Sendable {
    let queue = DispatchQueue(label: "xyz.helious.studio.assets")
    let prefix = "/" + UUID().uuidString + "/"
    let root: URL
    private var server: NWListener?
    private let types = ["html":"text/html; charset=utf-8","js":"text/javascript","mjs":"text/javascript",
        "css":"text/css","svg":"image/svg+xml","png":"image/png","ico":"image/x-icon","webp":"image/webp",
        "mp3":"audio/mpeg","json":"application/json","txt":"text/plain; charset=utf-8",
        "bin":"application/octet-stream","up":"application/octet-stream"]
    init(root:URL) { self.root=root }
    func start(_ completion:@escaping (URL?)->Void) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
        let listener = try NWListener(using:params)
        server = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self else{return}
            switch state {
            case .ready:
                guard let port=listener?.port else{return}
                let url=URL(string:"http://127.0.0.1:\(port.rawValue)\(self.prefix)")
                DispatchQueue.main.async { completion(url) }
            case .failed:
                DispatchQueue.main.async {completion(nil)}
            default:break
            }
        }
        listener.newConnectionHandler={ [weak self] conn in
            guard let self else{conn.cancel();return}
            conn.start(queue:self.queue)
            self.queue.asyncAfter(deadline:.now()+25){[weak conn] in conn?.cancel()}
            self.read(conn,Data())
        }
        listener.start(queue:queue)
    }
    func read(_ conn:NWConnection,_ prior:Data) {
        conn.receive(minimumIncompleteLength:1, maximumLength:8192){[weak self] segment,_,complete,error in
            guard let self, let segment, error == nil else{conn.cancel();return}
            var data = prior;data.append(segment)
            guard data.count<=16384 else{conn.cancel();return}
            if data.range(of:Data("\r\n\r\n".utf8))==nil {
                if complete {conn.cancel()}else{self.read(conn,data)}
                return
            }
            let lines=String(decoding:data,as:UTF8.self).components(separatedBy:"\r\n")
            let first=lines[0].split(separator:" ")
            guard first.count==3,first[0]=="GET" || first[0]=="HEAD",let port=self.server?.port,
                  lines.contains(where:{$0.lowercased()=="host: 127.0.0.1:\(port.rawValue)"}),
                  let uri=first[1].split(separator:"?",maxSplits:1).first,
                  let path=String(uri).removingPercentEncoding, path.hasPrefix(self.prefix)
            else{self.missing(conn);return}
            var name=String(path.dropFirst(self.prefix.count))
            if name.isEmpty {name="index.html"}
            guard !name.contains(".."),!name.hasPrefix("/"),name.range(of:"^[a-zA-Z0-9_./-]+$",options:.regularExpression) != nil,
                  let type=self.types[(name as NSString).pathExtension],
                  let bytes=try? Data(contentsOf:self.root.appendingPathComponent(name),options:.mappedIfSafe) else {
                self.missing(conn);return
            }
            var body=bytes, status="200 OK", extra=""
            if let header=lines.first(where:{$0.lowercased().hasPrefix("range: bytes=")}),!bytes.isEmpty {
                let values=header.dropFirst(13).split(separator:"-",omittingEmptySubsequences:false)
                if values.count==2,let start=Int(values[0]),start>=0,start<bytes.count{
                    let end=min(Int(values[1]) ?? (bytes.count-1),bytes.count-1)
                    if end>=start {
                        status="206 Partial Content"
                        extra="Content-Range: bytes \(start)-\(end)/\(bytes.count)\r\n"
                        body=bytes.subdata(in:start..<(end+1))
                    }
                }
            }
            let csp="default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self' blob:; font-src 'self' data:; img-src 'self' data: blob:; media-src 'self' blob:; base-uri 'none'; frame-ancestors 'none'; object-src 'none'"
            var content=Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(extra)Cache-Control: no-store\r\nAccept-Ranges: bytes\r\nX-Content-Type-Options: nosniff\r\nContent-Security-Policy: \(csp)\r\nConnection: close\r\n\r\n".utf8)
            if first[0] == "GET" { content.append(body) }
            conn.send(content:content,completion:.contentProcessed{_ in conn.cancel()})
        }
    }
    private func missing(_ conn:NWConnection) {
        conn.send(content:Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),completion:.contentProcessed{_ in conn.cancel()})
    }
    deinit{server?.cancel()}
}
