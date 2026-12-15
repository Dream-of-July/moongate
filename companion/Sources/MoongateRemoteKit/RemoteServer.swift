import Foundation
import IrohLib
import MoongateRemoteCore

/// The Mac's side: accepts connections, reads one request per stream, asks
/// the handler, and writes the reply. All rules live in the handler.
public final class RemoteServer: @unchecked Sendable {
    public let handler: RemoteRequestHandler
    private let secretKey: Data
    private let log: @Sendable (String) -> Void
    private var endpoint: Endpoint?
    private var acceptTask: Task<Void, Never>?

    public init(secretKey: Data, handler: RemoteRequestHandler, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.secretKey = secretKey
        self.handler = handler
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
        return ep.id().description
    }

    public func stop() async {
        acceptTask?.cancel()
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

    private func serve(_ incoming: Incoming) async {
        let connection: Connection
        do {
            connection = try await incoming.accept().connect()
        } catch {
            log("连接失败：\(error)")
            return
        }
        let peer = connection.remoteId().description
        let short = connection.remoteId().fmtShort()
        // No addresses in the log: people share it, and it would carry the
        // phone's home and public IPs.
        log("\(short) 连上：\(RemoteRoute.of(connection).logDescription)")
        let watcher = Task { [log] in
            var last = ""
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                let r = RemoteRoute.of(connection)
                if r.kind.rawValue != last { log("\(short) 线路：\(r.logDescription)"); last = r.kind.rawValue }
            }
        }
        defer { watcher.cancel() }
        // Requests end with their connection: an event stream waiting for
        // the next change, or a file read, must not outlive it.
        await withDiscardingTaskGroup { group in
            while true {
                do {
                    let bi = try await connection.acceptBi()
                    group.addTask { [weak self] in await self?.handle(bi, peer: peer, short: short) }
                } catch {
                    log("\(short) 断开")
                    group.cancelAll()
                    return
                }
            }
        }
    }

    private func handle(_ bi: BiStream, peer: String, short: String) async {
        let send = bi.send()
        let request: RemoteRequest
        do {
            let raw = try await bi.recv().readToEnd(sizeLimit: UInt32(RemoteProtocol.maxRequestBytes))
            request = try RemoteJSON.decoder.decode(RemoteRequest.self, from: raw)
        } catch {
            await write(send, .failed(RemoteFailure(.badRequest, "请求格式不对")), finish: true)
            return
        }
        let reply = await handler.handle(request, from: peer)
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
                try await send.writeAll(buf: try Frame.encode(ReplyHeader(ok: true, byteCount: length, totalSize: file.size)))
                let sent = try await stream(file, offset: offset, length: length, to: send, peer: peer)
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
        case .subtitles: return "subtitles"
        case .cover: return "cover"
        case .read: return "read"
        case .subscribe: return "subscribe"
        case .addOptions: return "addOptions"
        case .previewAdd: return "previewAdd"
        case .add: return "add"
        case .control: return "control"
        case .unpair: return "unpair"
        }
    }
}
