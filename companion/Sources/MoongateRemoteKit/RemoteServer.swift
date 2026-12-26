import Foundation
import IrohLib
import MoongateRemoteCore

/// The Mac's side: accepts connections, reads one request per stream, asks
/// the handler, and writes the reply. All rules live in the handler.
public final class RemoteServer: @unchecked Sendable {
    public let handler: RemoteRequestHandler
    private let secretKey: Data
    private let log: @Sendable (String) -> Void
    private let uploadIdleSeconds: Double
    private let handshakeFailures: HandshakeFailureLog
    private var endpoint: Endpoint?
    private var acceptTask: Task<Void, Never>?
    private let activity = ConnectionActivity()
    private var lan: LanServer?

    public convenience init(secretKey: Data, handler: RemoteRequestHandler, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.init(secretKey: secretKey, handler: handler, uploadIdleSeconds: VideoUpload.idleSeconds, log: log)
    }

    init(secretKey: Data, handler: RemoteRequestHandler, uploadIdleSeconds: Double,
         failureLogNow: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         log: @escaping @Sendable (String) -> Void) {
        self.secretKey = secretKey
        self.handler = handler
        self.uploadIdleSeconds = uploadIdleSeconds
        self.handshakeFailures = HandshakeFailureLog(now: failureLogNow)
        self.log = log
    }

    /// Binds, waits until reachable, and starts accepting. Returns the
    /// host's endpoint id.
    @discardableResult
    public func start(onlineTimeout: Double = 15) async throws -> String {
        let ep = try await Endpoint.bind(options: EndpointOptions(secretKey: secretKey, alpns: [RemoteProtocol.alpn]))
        endpoint = ep
        // Offline (no relay reachable) still serves the local network.
        _ = try? await withDeadline(onlineTimeout, "连接中转服务器") { await ep.online() }
        acceptTask = Task { [weak self] in await self?.acceptLoop(ep) }
        let lan = LanServer(handler: handler, log: log)
        lan.start()
        self.lan = lan
        return ep.id().description
    }

    public func stop() async {
        acceptTask?.cancel()
        lan?.stop()
        lan = nil
        try? await endpoint?.close()
        endpoint = nil
    }

    /// A pairing invite with a fresh one-time code. The ticket carries the
    /// current relay and addresses.
    public func invite(hostName: String) throws -> PairingInvite {
        guard let ep = endpoint else { throw RemoteTransportError.closedEarly }
        let ticket = try EndpointTicket.fromAddr(addr: ep.addr()).description
        let window = handler.gate.openWindow()
        return PairingInvite(ticket: ticket, code: window.code, hostName: hostName, expiresAt: window.expiresAt)
    }

    public var relayURL: String? { endpoint?.addr().relayUrl() }

    private func acceptLoop(_ ep: Endpoint) async {
        while !Task.isCancelled, let incoming = await ep.acceptNext() {
            Task { [weak self] in await self?.serve(incoming) }
        }
    }

    func serve(_ incoming: Incoming) async {
        let connection: Connection
        do {
            connection = try await incoming.accept().connect()
        } catch {
            if let message = handshakeFailures.record(error) { log(message) }
            return
        }
        let peer = connection.remoteId().description
        let short = connection.remoteId().fmtShort()
        // No addresses in the log: people share it, and it would carry the
        // phone's home and public IPs.
        log("\(short) 连上：\(RemoteRoute.of(connection).logDescription)")
        activity.opened()
        defer { activity.closed() }
        let watcher = Task { [log] in
            var last = ""
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                let r = RemoteRoute.of(connection)
                if r.kind.rawValue != last { log("\(short) 线路：\(r.logDescription)"); last = r.kind.rawValue }
            }
        }
        defer { watcher.cancel() }
        let reads = ReadTally()
        let tickets = IssuedTickets()
        defer { lan?.revoke(tickets.all, short: short) }
        // Requests end with their connection: an event stream waiting for
        // the next change, or a file read, must not outlive it.
        await withDiscardingTaskGroup { group in
            while true {
                do {
                    let bi = try await connection.acceptBi()
                    group.addTask { [weak self] in await self?.handle(bi, peer: peer, short: short, reads: reads, tickets: tickets) }
                } catch {
                    log("\(short) 断开\(reads.summary)")
                    group.cancelAll()
                    return
                }
            }
        }
    }

    private func handle(_ bi: BiStream, peer: String, short: String, reads: ReadTally, tickets: IssuedTickets) async {
        let send = bi.send()
        let recv = bi.recv()
        let request: RemoteRequest
        do {
            request = try await withHardDeadline(VideoUpload.idleSeconds, "读取请求") {
                try await Self.readRequest(recv)
            }
        } catch {
            await write(send, .failed(RemoteFailure(.badRequest, "请求格式不对")), finish: true)
            Task { try? await recv.stop(errorCode: 1) }
            return
        }
        defer {
            if case .upload = request { Task { try? await recv.stop(errorCode: 1) } }
        }
        let reply: RemoteReply
        if case .lan = request {
            reply = lanTicket(for: peer, tickets: tickets)
        } else if case let .upload(upload) = request {
            reply = await handler.handleUpload(upload, from: peer) {
                try await send.writeAll(buf: Frame.encode(ReplyHeader(ok: true, byteCount: upload.byteCount)))
            } read: { [uploadIdleSeconds] check in
                try await Self.readUpload(recv, check: check, timeout: uploadIdleSeconds)
            }
        } else {
            reply = await handler.handle(request, from: peer)
        }
        do {
            switch reply {
            case let .failure(failure):
                log("\(short) \(label(request)) 被拒：\(failure.code.rawValue)")
                await write(send, .failed(failure), finish: true)

            case let .json(data):
                try await send.writeAll(buf: try Frame.encode(ReplyHeader.success) + Frame.encode(data))
                try await send.finish()

            case let .bytes(data, contentType):
                try await send.writeAll(buf: try Frame.encode(ReplyHeader(ok: true, byteCount: Int64(data.count), contentType: contentType)))
                try await send.writeAll(buf: data)
                try await send.finish()

            case let .file(file, offset, length):
                guard case let .read(fileID, _, _) = request else { throw RemoteTransportError.badReply }
                let header = ReplyHeader(ok: true, byteCount: length, totalSize: file.size,
                                         fileRange: .init(fileID: fileID, offset: offset))
                try await send.writeAll(buf: try Frame.encode(header))
                let began = Date()
                let sent: Int64
                do {
                    sent = try await stream(file, offset: offset, length: length, to: send, peer: peer)
                } catch {
                    log("\(short) read 读文件出错：\(error.localizedDescription)")
                    throw error
                }
                reads.add(bytes: sent, seconds: Date().timeIntervalSince(began), whole: sent >= length)
                if sent < length {
                    // The phone stopped reading: a seek or a closed player.
                    return
                }
                try await send.finish()

            case let .events(events):
                try await send.writeAll(buf: try Frame.encode(ReplyHeader.success))
                for await event in events {
                    try await send.writeAll(buf: try Frame.encode(event))
                }
                try await send.finish()
            }
        } catch {
            try? await send.reset(errorCode: 2)
        }
    }

    /// The high byte of a bounded frame is zero, which cannot start a JSON
    /// request. All earlier RPCs still use their original JSON followed by FIN.
    private static func readRequest(_ recv: RecvStream) async throws -> RemoteRequest {
        let first = try await recv.readExact(size: 1)
        let framed = first.first == 0
        let raw: Data
        if framed {
            let size = try await recv.readExact(size: 3).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard size > 0, size <= RemoteProtocol.maxRequestBytes else { throw RemoteTransportError.badReply }
            raw = try await recv.readExact(size: size)
        } else {
            raw = try await first + recv.readToEnd(sizeLimit: UInt32(RemoteProtocol.maxRequestBytes - 1))
        }
        let request = try RemoteJSON.decoder.decode(RemoteRequest.self, from: raw)
        if case .upload = request {
            guard framed else { throw RemoteTransportError.badReply }
        } else if framed {
            throw RemoteTransportError.badReply
        }
        return request
    }

    /// A revoked pairing must also interrupt a phone that stopped sending.
    /// A hard deadline releases the staging file even if iroh ignores cancel.
    private static func readUpload(_ recv: RecvStream, check: @escaping PairingCheck, timeout: Double) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                do {
                    return try await withHardDeadline(timeout, "接收视频") {
                        try await recv.read(sizeLimit: UInt32(RemoteProtocol.chunkSize))
                    }
                } catch RemoteTransportError.timeout {
                    throw RemoteFailure(.refused, "上传超时，请重新上传")
                }
            }
            group.addTask {
                while true {
                    try await Task.sleep(for: .milliseconds(500))
                    try check()
                }
            }
            defer { group.cancelAll() }
            guard let bytes = try await group.next() else { throw RemoteTransportError.closedEarly }
            return bytes
        }
    }

    /// Returns how many bytes went out; fewer than `length` means the phone
    /// stopped the stream.
    /// Stops early when the connection ended or the phone was removed
    /// on the Mac while the read was going.
    private func stream(_ file: ServedFile, offset: Int64, length: Int64, to send: SendStream, peer: String) async throws -> Int64 {
        guard length > 0 else { return 0 }
        let handle = try FileHandle(forReadingFrom: file.url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        var left = length, sent: Int64 = 0
        while left > 0, !Task.isCancelled, handler.gate.isPaired(peer) {
            let n = Int(min(left, Int64(RemoteProtocol.chunkSize)))
            guard let chunk = try handle.read(upToCount: n), !chunk.isEmpty else { break }
            do {
                try await send.writeAll(buf: chunk)
            } catch {
                return sent
            }
            sent += Int64(chunk.count)
            left -= Int64(chunk.count)
        }
        return sent
    }

    /// A paired phone's ticket to the local channel, kept for this connection.
    private func lanTicket(for peer: String, tickets: IssuedTickets) -> RemoteReply {
        guard handler.gate.isPaired(peer) else { return .failure(RemoteFailure(.notPaired, "这台手机还没和 Mac 配对")) }
        guard let ticket = lan?.issue(for: peer), let data = try? RemoteJSON.encoder.encode(ticket) else {
            return .failure(RemoteFailure(.unsupported, "局域网通道没开"))
        }
        tickets.add(ticket.id)
        return .json(data)
    }

    private func write(_ send: SendStream, _ header: ReplyHeader, finish: Bool) async {
        guard let data = try? Frame.encode(header) else { return }
        try? await send.writeAll(buf: data)
        if finish { try? await send.finish() }
    }

    private func label(_ request: RemoteRequest) -> String {
        switch request {
        case .hello: return "hello"
        case .pair: return "pair"
        case .library: return "library"
        case .summary: return "summary"
        case .minutes: return "minutes"
        case .subtitles: return "subtitles"
        case .cover: return "cover"
        case .read: return "read"
        case .subscribe: return "subscribe"
        case .addOptions: return "addOptions"
        case .previewAdd: return "previewAdd"
        case .add: return "add"
        case .control: return "control"
        case .unpair: return "unpair"
        case .reprocessOptions: return "reprocessOptions"
        case .reprocess: return "reprocess"
        case .lan: return "lan"
        case .removeItem: return "removeItem"
        case .upload: return "upload"
        }
    }
}

/// One first failure and then at most one counted entry every ten minutes
/// per failure type. No peer-supplied text is used as a key or logged.
private final class HandshakeFailureLog: @unchecked Sendable {
    private struct Entry {
        var lastLogged: TimeInterval = -.infinity
        var count = 0
    }

    private let lock = NSLock()
    private let now: @Sendable () -> TimeInterval
    private var entries: [String: Entry] = [:]

    init(now: @escaping @Sendable () -> TimeInterval) {
        self.now = now
    }

    func record(_ error: Error) -> String? {
        let kind = Self.kind(of: error)
        return lock.withLock {
            let time = now()
            var entry = entries[kind] ?? Entry()
            defer { entries[kind] = entry }
            entry.count += 1
            guard time - entry.lastLogged >= 10 * 60 else { return nil }
            let count = entry.count
            entry.count = 0
            entry.lastLogged = time
            return "连接失败：\(kind)（\(count) 次）"
        }
    }

    private static func kind(of error: Error) -> String {
        guard let error = error as? IrohError else {
            return error is CancellationError ? "cancelled" : "unknown"
        }
        // iroh-ffi 1.2.0 flattens Accepting.connect() errors into an
        // Internal error with Rust's debug text. Recognize fixed QUIC
        // categories for diagnostics only; never return the raw reason.
        let detail = error.message()
        if detail.contains("PROTOCOL_VIOLATION"), detail.contains("authentication failed") {
            return "PROTOCOL_VIOLATION (authentication failed)"
        }
        let transportKinds = [
            "PROTOCOL_VIOLATION", "CONNECTION_REFUSED", "CRYPTO_ERROR",
            "FLOW_CONTROL_ERROR", "STREAM_LIMIT_ERROR", "STREAM_STATE_ERROR",
            "FINAL_SIZE_ERROR", "FRAME_ENCODING_ERROR", "TRANSPORT_PARAMETER_ERROR",
            "CONNECTION_ID_LIMIT_ERROR", "INVALID_TOKEN", "KEY_UPDATE_ERROR",
            "AEAD_LIMIT_REACHED", "NO_VIABLE_PATH",
            "TimedOut", "ConnectionClosed", "ApplicationClosed", "LocallyClosed",
            "Reset", "VersionMismatch", "CidsExhausted", "TransportError",
        ]
        if let kind = transportKinds.first(where: { detail.contains($0) }) { return kind }
        return "iroh.\(error.kind())"
    }
}

/// The video one connection carried, said once when it closes: how much,
/// how fast, and how many reads stopped early (a seek, or a stall).
final class ReadTally: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var early = 0
    private var bytes: Int64 = 0
    private var seconds: Double = 0

    func add(bytes sent: Int64, seconds took: Double, whole: Bool) {
        lock.withLock {
            count += 1
            if !whole { early += 1 }
            bytes += sent
            seconds += took
        }
    }

    /// Empty when nothing was read; otherwise "（读 12 次，84 MB，3.1 MB/s，2 次中途停）".
    var summary: String {
        lock.withLock {
            guard count > 0 else { return "" }
            let megabytes = Double(bytes) / 1_000_000
            let rate = seconds > 0 ? megabytes / seconds : 0
            var text = "（读 \(count) 次，\(String(format: "%.0f", megabytes)) MB，\(String(format: "%.1f", rate)) MB/s"
            if early > 0 { text += "，\(early) 次中途停" }
            return text + "）"
        }
    }
}

/// The local-channel tickets one iroh connection was given; they end with it.
private final class IssuedTickets: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [Data] = []
    func add(_ id: Data) { lock.withLock { ids.append(id) } }
    var all: [Data] { lock.withLock { ids } }
}
