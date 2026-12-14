import Foundation
import MoongateRemoteCore
import MoongateRemoteKit
import Network

/// Serves the Mac's files to AVPlayer as plain HTTP on 127.0.0.1. Each HTTP
/// request becomes one read over iroh; when AVPlayer drops a request (a seek,
/// a closed player) the read is stopped on both ends.
final class LoopbackBridge: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "moongate.bridge")
    private let lock = NSLock()
    private var client: RemoteClient?
    private var files: [String: RemoteFile] = [:]
    private(set) var port: UInt16 = 0

    func update(client: RemoteClient?) {
        lock.withLock { self.client = client }
    }

    func update(files: [RemoteFile]) {
        lock.withLock { self.files = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }
    }

    func start() async throws {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        self.listener = listener
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.port = listener.port?.rawValue ?? 0
                    once.run { cont.resume() }
                case let .failed(e):
                    once.run { cont.resume(throwing: e) }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            listener.start(queue: queue)
        }
    }

    /// Called when the app comes back to the foreground: the system may have
    /// reclaimed the listening socket while suspended (TN2277).
    func restartIfNeeded() {
    }

    func url(for file: RemoteFile) -> URL {
        URL(string: "http://127.0.0.1:\(port)/f/\(file.id).\(file.container)")!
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
        let (client, files) = lock.withLock { (self.client, self.files) }
        guard path.hasPrefix("/f/"),
              let id = path.dropFirst(3).split(separator: ".").first.map(String.init),
              let file = files[id] else { return await finish(conn, status: "404 Not Found") }
        guard let client else { return await finish(conn, status: "503 Service Unavailable") }

        let size = file.size
        guard let range = ByteRange.parse(lines.first(where: { $0.lowercased().hasPrefix("range:") }), size: size) else {
            return await finish(conn, status: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(size)\r\n")
        }
        let type = file.container == "mov" ? "video/quicktime" : "video/mp4"
        var header = "HTTP/1.1 \(range.partial ? "206 Partial Content" : "200 OK")\r\n"
        header += "Content-Type: \(type)\r\nAccept-Ranges: bytes\r\nContent-Length: \(range.length)\r\nConnection: close\r\n"
        if range.partial { header += "Content-Range: bytes \(range.start)-\(range.end)/\(size)\r\n" }
        header += "\r\n"
        guard await send(conn, Data(header.utf8)) else { return conn.cancel() }
        if method == "HEAD" || range.length == 0 { return await close(conn) }

        do {
            var sent: Int64 = 0
            try await client.read(fileID: id, offset: range.start, length: range.length) { [weak self] chunk in
                guard let self, await self.send(conn, chunk) else { return false }
                sent += Int64(chunk.count)
                return true
            }
            if sent < range.length {
                conn.cancel()
                return
            }
            await close(conn)
        } catch {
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

/// An HTTP Range header resolved against a file size.
struct ByteRange: Equatable {
    var start: Int64
    var end: Int64
    var partial: Bool
    var length: Int64 { size == 0 ? 0 : end - start + 1 }
    private var size: Int64

    /// nil means 416. A missing or unreadable header means the whole file.
    static func parse(_ headerLine: String?, size: Int64) -> ByteRange? {
        guard let headerLine else { return ByteRange(start: 0, end: max(size - 1, 0), partial: false, size: size) }
        let spec = headerLine.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
        let ab = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard ab.count == 2, size > 0 else { return ByteRange(start: 0, end: max(size - 1, 0), partial: false, size: size) }
        var start: Int64, end = size - 1
        if ab[0].isEmpty, let n = Int64(ab[1]) {
            start = size - min(n, size)
        } else if let a = Int64(ab[0]) {
            start = a
            if let b = Int64(ab[1]) { end = min(b, end) }
        } else {
            return ByteRange(start: 0, end: size - 1, partial: false, size: size)
        }
        guard start <= end, start < size else { return nil }
        return ByteRange(start: start, end: end, partial: true, size: size)
    }

    init(start: Int64, end: Int64, partial: Bool, size: Int64) {
        self.start = start
        self.end = end
        self.partial = partial
        self.size = size
    }
}

/// Runs its closure once, from any thread.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}
