import Foundation
import Network

/**
 * Tiny HTTP server on 127.0.0.1 for the on-device torrent engine (mirrors
 * Android's NanoHTTPD `Server.serve`: `GET /t/<infoHash>` with Range support,
 * which is all mpv needs). Only serves what [source] can provide; while pieces
 * are still downloading the connection is held open until [source] times out.
 */
final class LocalHTTPServer {

    /// What serves a request's bytes. `read` waits for the data (piece
    /// download) and returns nil on timeout/end; `size` is the chosen file's
    /// length once metadata is in.
    protocol Source: AnyObject {
        func streamSize(infoHash: String) -> Int64?
        func read(infoHash: String, offset: Int64, length: Int) async -> Data?
        func mimeType(infoHash: String) -> String
    }

    var port: Int? { listener?.port.flatMap { Int(exactly: $0.rawValue) } }

    private var listener: NWListener?
    private weak var source: Source?

    func start(source: Source) throws {
        self.source = source
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: NWEndpoint.Port(0))
        listener.service = nil
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: .global(qos: .userInitiated))
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connections

    private func handle(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: buffer[..<end.upperBound], encoding: .utf8) ?? ""
                self.serve(head: head, on: connection)
            } else if complete || error != nil || buffer.count > 65536 {
                connection.cancel()
            } else {
                self.receiveRequest(on: connection, buffer: buffer)
            }
        }
    }

    private func serve(head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines.first?.components(separatedBy: " ") ?? []
        let method = request.first ?? "GET"
        let target = request.count > 1 ? request[1] : "/"
        guard method == "GET" || method == "HEAD",
              let hash = Self.infoHash(from: target),
              let source else {
            send(status: "404 Not Found", headers: ["Content-Length": "0"], body: nil, on: connection, close: true)
            return
        }
        var range: Range<Int64>?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                range = Self.parseRange(String(line.dropFirst(6)), size: source.streamSize(infoHash: hash))
            }
        }
        Task {
            await self.stream(infoHash: hash, range: range, headOnly: method == "HEAD", on: connection)
        }
    }

    private func stream(infoHash: String, range: Range<Int64>?, headOnly: Bool, on connection: NWConnection) async {
        guard let source, let size = source.streamSize(infoHash: infoHash), size > 0 else {
            send(status: "404 Not Found", headers: ["Content-Length": "0"], body: nil, on: connection, close: true)
            return
        }
        let start = range?.lowerBound ?? 0
        let end = range.map { min($0.upperBound, size) } ?? size
        guard start < size, start <= end else {
            send(status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(size)"], body: nil, on: connection, close: true)
            return
        }
        let length = end - start
        var headers = [
            "Content-Type": source.mimeType(infoHash: infoHash),
            "Accept-Ranges": "bytes",
            "Content-Length": "\(length)",
        ]
        var status = "200 OK"
        if range != nil {
            status = "206 Partial Content"
            headers["Content-Range"] = "bytes \(start)-\(end - 1)/\(size)"
        }
        send(status: status, headers: headers, body: nil, on: connection, close: headOnly)
        guard !headOnly else { return }
        // Stream in chunks, waiting for pieces as needed (like Android's PieceStream)
        var offset = start
        while offset < end {
            let want = Int(min(262144, end - offset))
            guard let chunk = await source.read(infoHash: infoHash, offset: offset, length: want),
                  !chunk.isEmpty else { break } // timeout or torrent gone: end the stream
            let ok = await send(chunk, on: connection)
            if !ok { break }
            offset += Int64(chunk.count)
        }
        connection.cancel()
    }

    // MARK: - Helpers

    /// /t/<40 hex> (query strings ignored)
    static func infoHash(from target: String) -> String? {
        let path = target.split(separator: "?").first.map(String.init) ?? target
        let parts = path.split(separator: "/")
        guard parts.count == 2, parts[0] == "t", parts[1].count == 40,
              parts[1].allSatisfy({ $0.isHexDigit }) else { return nil }
        return String(parts[1]).lowercased()
    }

    /// bytes=<start>-<end?>, suffix ranges (bytes=-N) and open ends supported
    static func parseRange(_ value: String, size: Int64?) -> Range<Int64>? {
        let v = value.trimmingCharacters(in: .whitespaces).lowercased()
        guard v.hasPrefix("bytes=") else { return nil }
        let spec = String(v.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let ends = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard ends.count == 2 else { return nil }
        if ends[0].isEmpty {
            guard let n = Int64(ends[1]), let size, n > 0 else { return nil }
            return max(0, size - n)..<size
        }
        guard let start = Int64(ends[0]) else { return nil }
        if ends[1].isEmpty { return start..<(size ?? Int64.max) }
        guard let end = Int64(ends[1]) else { return nil }
        return start..<(end + 1)
    }

    @discardableResult
    private func send(status: String, headers: [String: String], body: Data?, on connection: NWConnection, close: Bool) -> Bool {
        var text = "HTTP/1.1 \(status)\r\nConnection: close\r\n"
        for (k, v) in headers { text += "\(k): \(v)\r\n" }
        text += "\r\n"
        var out = Data(text.utf8)
        if let body { out.append(body) }
        let done = DispatchSemaphore(value: 0)
        var ok = true
        connection.send(content: out, completion: .contentProcessed { error in
            ok = error == nil
            done.signal()
        })
        done.wait()
        if close { connection.cancel() }
        return ok
    }

    private func send(_ data: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }
}
