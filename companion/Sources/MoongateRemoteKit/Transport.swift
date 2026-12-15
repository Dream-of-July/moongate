import Foundation
import IrohLib
import MoongateRemoteCore

public enum RemoteTransportError: Error, CustomStringConvertible {
    case timeout(String)
    case closedEarly
    case badReply

    public var description: String {
        switch self {
        case let .timeout(what): return "\(what)超时"
        case .closedEarly: return "连接提前断开"
        case .badReply: return "Mac 的回复无法识别"
        }
    }
}

/// The path a connection uses now.
public struct RemoteRoute: Sendable, Equatable, CustomStringConvertible {
    public enum Kind: String, Sendable {
        case direct, relay, unknown
    }

    public var kind: Kind
    public var rttMs: UInt64
    /// "192.168.31.116:53167" for a direct path, the relay's URL otherwise.
    public var remote: String

    public init(kind: Kind, rttMs: UInt64, remote: String) {
        self.kind = kind
        self.rttMs = rttMs
        self.remote = remote
    }

    public static func of(_ connection: Connection) -> RemoteRoute {
        let paths = connection.paths()
        guard let p = paths.first(where: { $0.isSelected }) ?? paths.first else {
            return RemoteRoute(kind: .unknown, rttMs: connection.rtt() ?? 0, remote: "")
        }
        return RemoteRoute(kind: p.isIp ? .direct : (p.isRelay ? .relay : .unknown), rttMs: p.rttMs, remote: p.remoteAddr)
    }

    public var description: String { "\(kind.rawValue) \(rttMs)ms \(remote)" }
    /// For the Mac's diagnostic log: the kind of path and its delay, never
    /// the phone's address.
    public var logDescription: String { "\(kind.rawValue) \(rttMs)ms" }
}

/// Runs `body` with a deadline.
public func withDeadline<T: Sendable>(_ seconds: Double, _ what: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw RemoteTransportError.timeout(what)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw RemoteTransportError.closedEarly }
        return first
    }
}

/// Reads frames and the raw body that may follow them from one stream.
final class FrameReader: @unchecked Sendable {
    let stream: RecvStream
    private var buffer = FrameBuffer()
    private(set) var ended = false

    init(_ stream: RecvStream) {
        self.stream = stream
    }

    func nextFrame() async throws -> Data? {
        while true {
            if let frame = try buffer.next() { return frame }
            if ended { return nil }
            let chunk = try await stream.read(sizeLimit: UInt32(RemoteProtocol.chunkSize))
            if chunk.isEmpty { ended = true } else { buffer.append(chunk) }
        }
    }

    func header() async throws -> ReplyHeader {
        guard let frame = try await nextFrame() else { throw RemoteTransportError.closedEarly }
        guard let header = try? RemoteJSON.decoder.decode(ReplyHeader.self, from: frame) else { throw RemoteTransportError.badReply }
        if !header.ok { throw header.failure ?? RemoteFailure(.hostError, "Mac 端出错") }
        return header
    }

    /// Raw bytes after the frames: first whatever was buffered, then the
    /// stream. Empty at the end.
    func nextRaw() async throws -> Data {
        if !buffer.isEmpty { return buffer.takeRemainder() }
        if ended { return Data() }
        let chunk = try await stream.read(sizeLimit: UInt32(RemoteProtocol.chunkSize))
        if chunk.isEmpty { ended = true }
        return chunk
    }

    func stop() async {
        try? await stream.stop(errorCode: 1)
    }
}
