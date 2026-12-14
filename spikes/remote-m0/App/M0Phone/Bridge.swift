import Foundation
import M0Kit
import Network

/// Serves files from the Mac to AVPlayer as plain HTTP on 127.0.0.1.
/// Each HTTP request becomes one iroh read; when AVPlayer drops the
/// request (seek, close) the iroh stream is stopped.
final class LoopbackBridge: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "m0.bridge")
    private let lock = NSLock()
    private var _client: M0Client?
    private var _files: [Int: M0File] = [:]
    private(set) var port: UInt16 = 0
    var onEvent: (@Sendable (String) -> Void)?

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params)
    }

    func update(client: M0Client?, files: [M0File]) {
        lock.lock()
        _client = client
        _files = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
        lock.unlock()
    }

    private var snapshot: (M0Client?, [Int: M0File]) { lock.lock(); defer { lock.unlock() }; return (_client, _files) }

    func start() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    self?.port = self?.listener.port?.rawValue ?? 0
                    cont.resume()
                case let .failed(e):
                    resumed = true
                    cont.resume(throwing: e)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            listener.start(queue: queue)
        }
    }

    func url(for file: M0File) -> URL {
        let ext = (file.name as NSString).pathExtension.lowercased()
        return URL(string: "http://127.0.0.1:\(port)/f/\(file.id).\(ext.isEmpty ? "mp4" : ext)")!
    }

    // MARK: HTTP

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readHeaders(conn, buffer: Data())
    }

    private func readHeaders(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                Task { await self.respond(conn, head: head) }
            } else if error != nil || done || buf.count > 32 * 1024 {
                conn.cancel()
            } else {
                self.readHeaders(conn, buffer: buf)
            }
        }
    }

    private func respond(_ conn: NWConnection, head: String) async {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return await finish(conn, status: "400 Bad Request") }
        let method = String(parts[0]), path = String(parts[1])
        let (client, files) = snapshot
        guard path.hasPrefix("/f/"),
              let id = Int(path.dropFirst(3).split(separator: ".").first ?? ""),
              let file = files[id] else { return await finish(conn, status: "404 Not Found") }
        guard let client else { return await finish(conn, status: "503 Service Unavailable") }

        var start: UInt64 = 0, end: UInt64 = file.size > 0 ? file.size - 1 : 0
        var partial = false
        if let range = lines.first(where: { $0.lowercased().hasPrefix("range:") }) {
            let spec = range.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
            let ab = spec.split(separator: "-", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
            if ab.count == 2 {
                if ab[0].isEmpty, let n = UInt64(ab[1]) { start = file.size - min(n, file.size) }
                else if let a = UInt64(ab[0]) { start = a; if let b = UInt64(ab[1]) { end = min(b, end) } }
                partial = true
            }
            guard start <= end, start < file.size else {
                return await finish(conn, status: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(file.size)\r\n")
            }
        }
        let length = end - start + 1
        let type = file.name.lowercased().hasSuffix(".mov") ? "video/quicktime" : "video/mp4"
        var header = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\n"
        header += "Content-Type: \(type)\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\nConnection: close\r\n"
        if partial { header += "Content-Range: bytes \(start)-\(end)/\(file.size)\r\n" }
        header += "\r\n"
        guard await send(conn, Data(header.utf8)) else { return conn.cancel() }
        if method == "HEAD" { return await close(conn) }

        let t = Date()
        do {
            let sent = try await client.read(file: id, offset: start, length: length) { [weak self] chunk in
                guard let self else { return false }
                return await self.send(conn, chunk)
            }
            if sent < length {
                // AVPlayer dropped this request (seek or close): normal.
                conn.cancel()
                return
            }
            if length >= 8 << 20 {
                let s = Date().timeIntervalSince(t)
                onEvent?(String(format: "桥接 #%d %.1f MB，%.1f MB/s", id, Double(length) / 1_048_576, Double(length) / 1_048_576 / max(s, 0.001)))
            }
            await close(conn)
        } catch {
            onEvent?("桥接读取出错：\(error)")
            conn.cancel()
        }
    }

    private func send(_ conn: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { cont in
            conn.send(content: data, completion: .contentProcessed { cont.resume(returning: $0 == nil) })
        }
    }

    private func close(_ conn: NWConnection) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in cont.resume() })
        }
        conn.cancel()
    }

    private func finish(_ conn: NWConnection, status: String, extra: String = "") async {
        _ = await send(conn, Data("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\(extra)\r\n".utf8))
        await close(conn)
    }
}
