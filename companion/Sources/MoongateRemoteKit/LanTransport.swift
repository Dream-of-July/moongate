import Foundation
import MoongateRemoteCore
import Network

// The two ends of the local channel (`LanChannel.swift` has the format).

// MARK: - Mac

/// Listens on the local network and serves file reads to phones holding a
/// ticket. Each connection carries one read; who may read what is decided
/// by the same handler as over iroh.
final class LanServer: @unchecked Sendable {
    private let handler: RemoteRequestHandler
    private let log: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "moongate.lan.server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var tickets: [Data: (peer: String, key: Data, tally: ReadTally)] = [:]

    init(handler: RemoteRequestHandler, log: @escaping @Sendable (String) -> Void) {
        self.handler = handler
        self.log = log
    }

    func start() {
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        guard let listener = try? NWListener(using: params) else { return log("局域网通道开不了") }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.withLock { self.port = listener?.port?.rawValue ?? 0 }
            case let .failed(error):
                self.log("局域网通道停了：\(error)")
                self.lock.withLock { self.port = 0 }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return conn.cancel() }
            Task { await self.serve(conn) }
        }
        lock.withLock { self.listener = listener }
        listener.start(queue: queue)
    }

    func stop() {
        let old = lock.withLock { () -> NWListener? in
            defer { listener = nil; port = 0; tickets = [:] }
            return listener
        }
        old?.cancel()
    }

    /// A ticket for a paired phone, or nil when the channel is not up or
    /// the Mac has no local address.
    func issue(for peer: String) -> LanTicket? {
        let addresses = LocalAddresses.current()
        return lock.withLock {
            guard port != 0, !addresses.isEmpty else { return nil }
            let ticket = LanTicket.fresh(port: port, addresses: addresses)
            tickets[ticket.id] = (peer, ticket.key, ReadTally())
            return ticket
        }
    }

    /// The tickets of a connection that closed; says what they carried.
    func revoke(_ ids: [Data], short: String) {
        let gone = lock.withLock { ids.compactMap { tickets.removeValue(forKey: $0) } }
        for entry in gone where !entry.tally.summary.isEmpty {
            log("\(short) 局域网\(entry.tally.summary)")
        }
    }

    private func serve(_ conn: NWConnection) async {
        conn.start(queue: queue)
        defer { conn.cancel() }
        do {
            try await conn.ready(within: 5)
            let (id, salt) = try LanSession.parseOpening(try await conn.receive(exactly: LanProtocol.openingBytes, within: 5))
            guard let ticket = lock.withLock({ tickets[id] }) else { throw LanError.unknownTicket }
            var session = LanSession(ticketKey: ticket.key, salt: salt, isPhone: false)
            let request = try RemoteJSON.decoder.decode(LanRead.self, from: try await conn.receiveFrame(&session, within: 5))
            let reply = await handler.handle(.read(fileID: request.fileID, offset: request.offset, length: request.length), from: ticket.peer)
            guard case let .file(file, offset, length) = reply else {
                let failure: RemoteFailure = if case let .failure(failure) = reply { failure } else { RemoteFailure(.badRequest, "请求格式不对") }
                try await conn.send(try session.seal(try RemoteJSON.encoder.encode(ReplyHeader.failed(failure))))
                return
            }
            let header = ReplyHeader(ok: true, byteCount: length, totalSize: file.size,
                                     fileRange: .init(fileID: request.fileID, offset: offset))
            try await conn.send(try session.seal(try RemoteJSON.encoder.encode(header)))
            let began = Date()
            let sent = try await stream(file, offset: offset, length: length, to: conn, session: &session, peer: ticket.peer)
            ticket.tally.add(bytes: sent, seconds: Date().timeIntervalSince(began), whole: sent >= length)
        } catch {
            // A stranger, a phone that moved on, or a dropped link: nothing to say.
        }
    }

    private func stream(_ file: ServedFile, offset: Int64, length: Int64, to conn: NWConnection, session: inout LanSession, peer: String) async throws -> Int64 {
        guard length > 0 else { return 0 }
        let handle = try FileHandle(forReadingFrom: file.url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        var left = length, sent: Int64 = 0
        while left > 0, handler.gate.isPaired(peer) {
            let n = Int(min(left, Int64(LanProtocol.chunkSize)))
            guard let chunk = try handle.read(upToCount: n), !chunk.isEmpty else { break }
            do {
                try await conn.send(try session.seal(chunk))
            } catch {
                return sent
            }
            sent += Int64(chunk.count)
            left -= Int64(chunk.count)
        }
        return sent
    }
}

// MARK: - Phone

/// The phone's way to one Mac's local channel, once a ticket's address
/// answered. Each read is its own TCP connection.
public final class LanLink: Sendable {
    public let ticket: LanTicket
    public let host: String

    init(ticket: LanTicket, host: String) {
        self.ticket = ticket
        self.host = host
    }

    /// The first of the ticket's addresses that takes a connection within
    /// `seconds`, or nil: another network, or the Mac's channel is not reachable.
    static func reach(_ ticket: LanTicket, within seconds: Double = 1.5) async -> LanLink? {
        guard let port = NWEndpoint.Port(rawValue: ticket.port) else { return nil }
        return await withTaskGroup(of: String?.self) { group in
            for address in ticket.addresses {
                group.addTask {
                    let conn = NWConnection(host: NWEndpoint.Host(address), port: port, using: Self.parameters)
                    conn.start(queue: DispatchQueue(label: "moongate.lan.probe"))
                    defer { conn.cancel() }
                    return (try? await conn.ready(within: seconds)) != nil ? address : nil
                }
            }
            for await found in group {
                if let found {
                    group.cancelAll()
                    return LanLink(ticket: ticket, host: found)
                }
            }
            return nil
        }
    }

    private static var parameters: NWParameters {
        let params = NWParameters.tcp
        // Only the local network: never a path out through cellular.
        params.prohibitedInterfaceTypes = [.cellular]
        return params
    }

    /// Streams a byte range as `RemoteClient.read` does. Returns the file's size.
    func read(fileID: String, offset: Int64, length: Int64, sink: (Data) async -> Bool) async throws -> Int64 {
        guard let port = NWEndpoint.Port(rawValue: ticket.port) else { throw RemoteTransportError.badReply }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: Self.parameters)
        conn.start(queue: DispatchQueue(label: "moongate.lan.read"))
        defer { conn.cancel() }
        var progress: RemoteReadProgress?
        do {
            return try await withTaskCancellationHandler {
                try await conn.ready(within: 3)
                let salt = LanSession.salt()
                var session = LanSession(ticketKey: ticket.key, salt: salt, isPhone: true)
                try await conn.send(LanSession.opening(ticketID: ticket.id, salt: salt))
                try await conn.send(try session.seal(try RemoteJSON.encoder.encode(LanRead(fileID: fileID, offset: offset, length: length))))
                let headerData = try await conn.receiveFrame(&session, within: 10)
                try Task.checkCancellation()
                guard let header = try? RemoteJSON.decoder.decode(ReplyHeader.self, from: headerData) else {
                    throw RemoteTransportError.badReply
                }
                guard header.ok else { throw header.failure ?? RemoteFailure(.hostError, "Mac 端出错") }
                guard var read = try? RemoteReadProgress(fileID: fileID, offset: offset, length: length, header: header) else {
                    throw RemoteTransportError.badReply
                }
                progress = read
                while read.remaining > 0 {
                    try Task.checkCancellation()
                    let chunk = try await conn.receiveFrame(&session, within: nil)
                    try Task.checkCancellation()
                    do { try read.accept(chunk.count) } catch { throw RemoteTransportError.badReply }
                    progress = read
                    if !(await sink(chunk)) { return read.totalSize }
                }
                return read.totalSize
            } onCancel: {
                conn.cancel()
            }
        } catch {
            try Task.checkCancellation()
            guard Self.canFallback(after: error) else { throw error }
            throw LanReadInterruption(cause: error, progress: progress)
        }
    }

    private static func canFallback(after error: Error) -> Bool {
        if let error = error as? RemoteTransportError {
            switch error {
            case .closedEarly, .timeout: return true
            default: return false
            }
        }
        guard let netError = error as? NWError, case let .posix(code) = netError else { return false }
        switch code {
        case .ECONNABORTED, .ECONNREFUSED, .ECONNRESET, .EHOSTDOWN, .EHOSTUNREACH,
             .ENETDOWN, .ENETUNREACH, .ENOTCONN, .EPIPE, .ETIMEDOUT:
            return true
        default: return false
        }
    }
}

/// Created only for a transient LAN failure, never cancellation, a refusal
/// from the Mac, or a malformed or unauthenticated reply.
struct LanReadInterruption: Error {
    let cause: Error
    let progress: RemoteReadProgress?
}

// MARK: - Async NWConnection

extension NWConnection {
    /// Waits until connected; throws on failure, refusal or the deadline.
    func ready(within seconds: Double) async throws {
        let once = OnceFlag()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            stateUpdateHandler = { state in
                switch state {
                case .ready: if once.take() { cont.resume() }
                case let .failed(error), let .waiting(error): if once.take() { cont.resume(throwing: error) }
                case .cancelled: if once.take() { cont.resume(throwing: CancellationError()) }
                default: break
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                if once.take() { cont.resume(throwing: RemoteTransportError.timeout("连接局域网")) }
            }
        }
        stateUpdateHandler = nil
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// Exactly `count` bytes, or a throw: the other end closed, or nothing
    /// came within `seconds` (nil waits as long as the connection lives).
    func receive(exactly count: Int, within seconds: Double?) async throws -> Data {
        var data = Data()
        while data.count < count {
            let once = OnceFlag()
            let part: Data = try await withCheckedThrowingContinuation { cont in
                receive(minimumIncompleteLength: 1, maximumLength: count - data.count) { content, _, done, error in
                    guard once.take() else { return }
                    if let content, !content.isEmpty { cont.resume(returning: content) }
                    else if let error { cont.resume(throwing: error) }
                    else if done { cont.resume(throwing: RemoteTransportError.closedEarly) }
                    else { cont.resume(returning: Data()) }
                }
                if let seconds {
                    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
                        if once.take() {
                            self?.cancel()
                            cont.resume(throwing: RemoteTransportError.timeout("读取局域网"))
                        }
                    }
                }
            }
            data.append(part)
        }
        return data
    }

    /// One sealed frame, opened.
    func receiveFrame(_ session: inout LanSession, within seconds: Double?) async throws -> Data {
        let length = try LanSession.frameLength(try await receive(exactly: 4, within: seconds))
        return try session.open(try await receive(exactly: length, within: seconds))
    }
}

/// True once, for whichever callback comes first.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
}
