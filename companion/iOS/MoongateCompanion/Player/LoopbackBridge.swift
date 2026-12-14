import Foundation
import MoongateRemoteCore
import MoongateRemoteKit
import Network

/// Serves the Mac's files to AVPlayer as plain HTTP on 127.0.0.1. Each HTTP
/// request becomes one read over iroh; when AVPlayer drops a request (a seek,
/// a closed player) the read is stopped on both ends.
final class LoopbackBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "moongate.bridge")
    /// A secret per launch in every address, so only this app's player can
    /// read the files: ids alone are guessable.
    private let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()

    /// Guards everything below it.
    private let lock = NSLock()
    private var listener: NWListener?
    private var starting: Task<Void, Error>?
    private var client: RemoteClient?
    private var files: [String: RemoteFile] = [:]
    private var boundPort: UInt16 = 0

    var port: UInt16 { lock.withLock { boundPort } }

    func update(client: RemoteClient?) {
        lock.withLock { self.client = client }
    }

    func update(files: [RemoteFile]) {
        lock.withLock { self.files = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }
    }

    /// Listens, or returns at once when already listening. Gives up after a
    /// few seconds so no caller hangs; call again to retry.
    func start() async throws {
        let pending: Task<Void, Error>? = lock.withLock {
            if let starting { return starting }
            if let listener, case .ready = listener.state { return nil }
            let task = Task<Void, Error> { try await self.bind() }
            starting = task
            return task
        }
        guard let pending else { return }
        defer { lock.withLock { if starting == pending { starting = nil } } }
        try await pending.value
    }

    /// Called when the app comes back to the foreground: the system may have
    /// reclaimed the listening socket while suspended (TN2277).
    func restartIfNeeded() {
        let healthy = lock.withLock { () -> Bool in
            if starting != nil { return true }
            guard let listener else { return false }
            if case .ready = listener.state { return true }
            return false
        }
        guard !healthy else { return }
        Task { try? await self.start() }
    }

    func url(for file: RemoteFile) -> URL {
        let id = file.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.id
        return URL(string: "http://127.0.0.1:\(port)/t/\(token)/f/\(id).\(file.container)")!
    }

    // MARK: Listening

    private func bind() async throws {
        let (old, previous) = lock.withLock { () -> (NWListener?, UInt16) in
            defer { listener = nil }
            return (listener, boundPort)
        }
        if let old { Self.stop(old) }
        // The same port first, so addresses the player already holds keep working.
        if previous != 0, let port = NWEndpoint.Port(rawValue: previous), (try? await listen(on: port)) != nil { return }
        try await listen(on: .any)
    }

    private func listen(on port: NWEndpoint.Port) async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        do {
            let bound: UInt16 = try await withCheckedThrowingContinuation { cont in
                let once = Once()
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    switch state {
                    case .ready:
                        once.run { cont.resume(returning: listener?.port?.rawValue ?? 0) }
                    case let .failed(error):
                        once.run { cont.resume(throwing: error) }
                        if let listener { self?.lost(listener) }
                    case .cancelled:
                        once.run { cont.resume(throwing: BridgeError.stopped) }
                        if let listener { self?.lost(listener) }
                    case .setup, .waiting:
                        // The deadline below decides; .waiting never resumes on its own.
                        break
                    @unknown default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
                listener.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 5) {
                    once.run { cont.resume(throwing: BridgeError.timeout) }
                }
            }
            lock.withLock {
                self.listener = listener
                boundPort = bound
            }
        } catch {
            Self.stop(listener)
            throw error
        }
    }

    /// The listener stopped after it was serving: listen again, on the same
    /// port when it is free.
    private func lost(_ dead: NWListener) {
        let wasCurrent = lock.withLock { () -> Bool in
            guard listener === dead else { return false }
            listener = nil
            return true
        }
        guard wasCurrent else { return }
        Self.stop(dead)
        Task { try? await self.start() }
    }

    private static func stop(_ listener: NWListener) {
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
    }

    private enum BridgeError: Error {
        case timeout, stopped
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
        guard method == "GET" || method == "HEAD" else { return await finish(conn, status: "405 Method Not Allowed") }
        // Only addresses this launch handed out: /t/<token>/f/<id>.<ext>
        let prefix = "/t/\(token)/f/"
        guard path.hasPrefix(prefix),
              let name = path.dropFirst(prefix.count).split(separator: ".").first,
              let id = String(name).removingPercentEncoding else { return await finish(conn, status: "404 Not Found") }

        let (client, known) = await source(for: id)
        guard let file = known else { return await finish(conn, status: "404 Not Found") }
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

        let watch = StallWatch()
        // The first bytes may take a relay hop; after that, 15 s of silence
        // from the Mac means the read is stuck.
        watch.expect(within: 25)
        let complete = await Self.race(watch) { [weak self] in
            guard let self else { return false }
            var sent: Int64 = 0
            try await client.read(fileID: id, offset: range.start, length: range.length) { chunk in
                // A paused player stops reading; that is not the Mac stalling.
                watch.hold()
                guard await self.send(conn, chunk) else { return false }
                sent += Int64(chunk.count)
                watch.expect(within: 15)
                return true
            }
            return sent >= range.length
        }
        // Closing a short or stalled answer makes AVPlayer ask again.
        if complete { await close(conn) } else { conn.cancel() }
    }

    /// After a reconnect the client is missing for a moment, and on a cold
    /// start the file list comes a little after it: wait rather than fail
    /// the player.
    private func source(for id: String) async -> (RemoteClient?, RemoteFile?) {
        let deadline = Date().addingTimeInterval(10)
        while true {
            let (client, file) = lock.withLock { (self.client, self.files[id]) }
            if (client != nil && file != nil) || Date() >= deadline { return (client, file) }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Runs `body` until it finishes or `watch` runs out. A read stuck inside
    /// iroh cannot be cancelled, so this stops waiting for it instead; when
    /// its next chunk does come, the closed connection ends it.
    private static func race(_ watch: StallWatch, _ body: @escaping @Sendable () async throws -> Bool) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let once = Once()
            let work = Task {
                let ok = (try? await body()) ?? false
                once.run { cont.resume(returning: ok) }
            }
            Task {
                while !once.hasRun {
                    try? await Task.sleep(for: .seconds(1))
                    if watch.isOverdue {
                        work.cancel()
                        once.run { cont.resume(returning: false) }
                    }
                }
            }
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

/// Notices when the Mac stops sending in the middle of a file. Only time
/// spent waiting on the Mac counts.
private final class StallWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var deadline: Date?

    /// The next bytes from the Mac are due within `seconds`.
    func expect(within seconds: TimeInterval) {
        lock.withLock { deadline = Date().addingTimeInterval(seconds) }
    }

    /// Waiting on the player, not the Mac.
    func hold() {
        lock.withLock { deadline = nil }
    }

    var isOverdue: Bool {
        lock.withLock { deadline.map { Date() > $0 } ?? false }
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

    var hasRun: Bool { lock.withLock { done } }

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}
