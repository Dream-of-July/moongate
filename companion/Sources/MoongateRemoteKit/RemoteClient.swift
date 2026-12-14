import Foundation
import IrohLib
import MoongateRemoteCore

/// The phone's side of one connection to a Mac. Bind one `Endpoint` for the
/// app's lifetime and make a new client whenever the connection drops.
public final class RemoteClient: @unchecked Sendable {
    public let connection: Connection
    public let hostID: String

    private init(connection: Connection, hostID: String) {
        self.connection = connection
        self.hostID = hostID
    }

    public static func bindEndpoint(secretKey: Data) async throws -> Endpoint {
        try await Endpoint.bind(options: EndpointOptions(secretKey: secretKey, alpns: [RemoteProtocol.alpn]))
    }

    /// Tries the stored ticket first (it knows the Mac's last addresses and
    /// relay), then the bare id through discovery, in case those changed.
    public static func connect(endpoint: Endpoint, ticket: String, timeout: Double = 15) async throws -> RemoteClient {
        let addr = try EndpointTicket.fromString(str: ticket).endpointAddr()
        let id = addr.id()
        do {
            let conn = try await withDeadline(timeout, "连接 Mac") {
                try await endpoint.connect(addr: addr, alpn: RemoteProtocol.alpn)
            }
            return RemoteClient(connection: conn, hostID: id.description)
        } catch {
            let bare = EndpointAddr(id: id, relayUrl: nil, addresses: [])
            let conn = try await withDeadline(timeout, "连接 Mac") {
                try await endpoint.connect(addr: bare, alpn: RemoteProtocol.alpn)
            }
            return RemoteClient(connection: conn, hostID: id.description)
        }
    }

    public var route: RemoteRoute { RemoteRoute.of(connection) }

    /// Non-nil once the connection is gone.
    public var closeReason: String? {
        connection.closeReason().map { "\($0)" }
    }

    public func close() {
        try? connection.close(errorCode: 0, reason: Data("bye".utf8))
    }

    // MARK: Requests

    private func open(_ request: RemoteRequest) async throws -> FrameReader {
        let bi = try await connection.openBi()
        let send = bi.send()
        try await send.writeAll(buf: try RemoteJSON.encoder.encode(request))
        try await send.finish()
        return FrameReader(bi.recv())
    }

    /// A request answered with one JSON value.
    public func call<T: Decodable>(_ request: RemoteRequest, as type: T.Type = T.self, timeout: Double = 20) async throws -> T {
        try await withDeadline(timeout, "等待 Mac 回复") {
            let reader = try await self.open(request)
            _ = try await reader.header()
            guard let frame = try await reader.nextFrame() else { throw RemoteTransportError.closedEarly }
            do {
                return try RemoteJSON.decoder.decode(T.self, from: frame)
            } catch {
                throw RemoteTransportError.badReply
            }
        }
    }

    public func hello(_ hello: Hello) async throws -> HelloReply {
        try await call(.hello(hello))
    }

    public func pair(_ request: PairRequest) async throws -> PairReply {
        try await call(.pair(request))
    }

    public func library() async throws -> LibrarySnapshot {
        try await call(.library, timeout: 30)
    }

    public func subtitles(itemID: String) async throws -> RemoteSubtitles {
        try await call(.subtitles(itemID: itemID))
    }

    public func cover(itemID: String, maxPixelWidth: Int) async throws -> Data {
        try await withDeadline(30, "下载封面") {
            let reader = try await self.open(.cover(itemID: itemID, maxPixelWidth: maxPixelWidth))
            let header = try await reader.header()
            var data = Data()
            let expected = Int(header.byteCount ?? 0)
            while true {
                let chunk = try await reader.nextRaw()
                if chunk.isEmpty { break }
                data.append(chunk)
                if data.count > 32 << 20 { throw RemoteTransportError.badReply }
            }
            if expected > 0, data.count != expected { throw RemoteTransportError.closedEarly }
            return data
        }
    }

    /// Streams a byte range of a file. `sink` returns false to stop early
    /// (the player moved on); the host then stops reading too. Returns the
    /// file's total size.
    @discardableResult
    public func read(fileID: String, offset: Int64, length: Int64, sink: (Data) async -> Bool) async throws -> Int64 {
        let (reader, header) = try await withDeadline(20, "开始读取视频") {
            let reader = try await self.open(.read(fileID: fileID, offset: offset, length: length))
            return (reader, try await reader.header())
        }
        // The header came back before the deadline; the body streams at its
        // own pace.
        var delivered: Int64 = 0
        let want = header.byteCount ?? length
        while delivered < want {
            let chunk = try await reader.nextRaw()
            if chunk.isEmpty { break }
            delivered += Int64(chunk.count)
            if !(await sink(chunk)) {
                await reader.stop()
                break
            }
        }
        return header.totalSize ?? 0
    }

    /// A file's size, without reading any of it.
    public func fileSize(fileID: String) async throws -> Int64 {
        try await withDeadline(20, "读取视频信息") {
            let reader = try await self.open(.read(fileID: fileID, offset: 0, length: 0))
            return try await reader.header().totalSize ?? 0
        }
    }

    public func addOptions() async throws -> AddOptions {
        try await call(.addOptions)
    }

    public func previewAdd(_ request: AddRequest) async throws -> AddPreview {
        try await call(.previewAdd(request), timeout: 60)
    }

    public func add(_ request: AddRequest) async throws -> AddReply {
        try await call(.add(request), timeout: 60)
    }

    public func control(_ request: ControlRequest) async throws -> RemoteTask {
        try await call(.control(request))
    }

    public func unpair() async throws {
        _ = try await call(.unpair, as: PairReply.self)
    }

    /// Live events until the connection drops or the task is cancelled.
    public func events() -> AsyncThrowingStream<RemoteEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let reader = try await self.open(.subscribe)
                    _ = try await reader.header()
                    while let frame = try await reader.nextFrame() {
                        if let event = try? RemoteJSON.decoder.decode(RemoteEvent.self, from: frame) {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
