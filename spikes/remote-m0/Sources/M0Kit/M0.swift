import Foundation
import IrohLib

/// Wire format for the M0 trial. Each request is one bidirectional stream:
/// the client writes one JSON `M0Request` and finishes its side; the host
/// answers on the same stream and finishes. Nothing here is meant to ship.
public enum M0 {
    public static let alpn = Data("moongate-m0/1".utf8)
    public static let chunk: UInt32 = 256 * 1024
    public static let maxRequestBytes: UInt32 = 64 * 1024
}

public struct M0Request: Codable, Sendable {
    public var op: String          // info | ping | speed | read | report
    public var token: String
    public var file: Int?
    public var offset: UInt64?
    public var length: UInt64?
    public var text: String?

    public init(op: String, token: String, file: Int? = nil, offset: UInt64? = nil, length: UInt64? = nil, text: String? = nil) {
        self.op = op; self.token = token; self.file = file; self.offset = offset; self.length = length; self.text = text
    }
}

public struct M0File: Codable, Sendable, Identifiable, Hashable {
    public var id: Int
    public var name: String
    public var size: UInt64
    public init(id: Int, name: String, size: UInt64) { self.id = id; self.name = name; self.size = size }
}

public struct M0Info: Codable, Sendable {
    public var host: String
    public var files: [M0File]
    public init(host: String, files: [M0File]) { self.host = host; self.files = files }
}

/// What the QR code carries. `token` is a shared secret for the trial only;
/// the real design replaces it with a one-time pairing code and device keys.
public struct M0Pairing: Codable, Sendable, Equatable {
    public var ticket: String
    public var token: String
    public var host: String

    public init(ticket: String, token: String, host: String) { self.ticket = ticket; self.token = token; self.host = host }

    public var url: String {
        let data = (try? JSONEncoder().encode(self)) ?? Data()
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "moongate-m0://pair?d=" + b64
    }

    public init?(url text: String) {
        guard let comps = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              comps.scheme == "moongate-m0",
              var b64 = comps.queryItems?.first(where: { $0.name == "d" })?.value else { return nil }
        b64 = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let p = try? JSONDecoder().decode(M0Pairing.self, from: data) else { return nil }
        self = p
    }
}

public enum M0Error: Error, CustomStringConvertible {
    case badPairing, shortRead(expected: UInt64, got: UInt64), host(String), timeout(String)
    public var description: String {
        switch self {
        case .badPairing: return "配对信息无法识别"
        case let .shortRead(e, g): return "读到 \(g) 字节，应为 \(e)"
        case let .host(m): return "Mac 端：\(m)"
        case let .timeout(what): return "\(what)超时"
        }
    }
}

/// Summary of the connection's current route, for display and logs.
public struct M0Route: Sendable, CustomStringConvertible {
    public var kind: String   // 直连 | 中转 | 未知
    public var rttMs: UInt64
    public var remote: String
    public var description: String { "\(kind) \(rttMs)ms \(remote)" }

    public static func of(_ conn: Connection) -> M0Route {
        let paths = conn.paths()
        guard let p = paths.first(where: { $0.isSelected }) ?? paths.first else {
            return M0Route(kind: "未知", rttMs: conn.rtt() ?? 0, remote: "")
        }
        return M0Route(kind: p.isIp ? "直连" : (p.isRelay ? "中转" : "未知"), rttMs: p.rttMs, remote: p.remoteAddr)
    }
}

/// Runs `body` with a deadline.
public func m0WithTimeout<T: Sendable>(_ seconds: Double, _ what: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw M0Error.timeout(what)
        }
        let first = try await group.next()!
        group.cancelAll()
        return first
    }
}

/// Client side, shared by the iPhone app and the Mac probe.
public final class M0Client: @unchecked Sendable {
    public let endpoint: Endpoint
    public let connection: Connection
    public let pairing: M0Pairing

    private init(endpoint: Endpoint, connection: Connection, pairing: M0Pairing) {
        self.endpoint = endpoint; self.connection = connection; self.pairing = pairing
    }

    /// `relayOnly` drops the direct addresses from the ticket, so the
    /// connection starts on the relay (hole punching may still upgrade it).
    public static func connect(_ pairing: M0Pairing, secretKey: Data, relayOnly: Bool = false) async throws -> M0Client {
        let full = try EndpointTicket.fromString(str: pairing.ticket).endpointAddr()
        let addr = relayOnly ? EndpointAddr(id: full.id(), relayUrl: full.relayUrl(), addresses: []) : full
        let ep = try await Endpoint.bind(options: EndpointOptions(secretKey: secretKey, alpns: [M0.alpn]))
        do {
            let conn = try await m0WithTimeout(20, "连接") { try await ep.connect(addr: addr, alpn: M0.alpn) }
            return M0Client(endpoint: ep, connection: conn, pairing: pairing)
        } catch {
            try? await ep.close()
            throw error
        }
    }

    public var route: M0Route { M0Route.of(connection) }

    public func close() async {
        try? connection.close(errorCode: 0, reason: Data("bye".utf8))
        try? await endpoint.close()
    }

    /// Opens a stream, sends the request and returns the receiving side.
    public func open(_ req: M0Request) async throws -> RecvStream {
        let bi = try await connection.openBi()
        let send = bi.send()
        try await send.writeAll(buf: try JSONEncoder().encode(req))
        try await send.finish()
        return bi.recv()
    }

    public func request(_ op: String, text: String? = nil, limit: UInt32 = 8 * 1024 * 1024) async throws -> Data {
        let recv = try await open(M0Request(op: op, token: pairing.token, text: text))
        let data = try await recv.readToEnd(sizeLimit: limit)
        if data.starts(with: Data("ERR ".utf8)) { throw M0Error.host(String(decoding: data.dropFirst(4), as: UTF8.self)) }
        return data
    }

    public func info() async throws -> M0Info {
        try JSONDecoder().decode(M0Info.self, from: try await request("info"))
    }

    /// Round trip time of one small request, in milliseconds.
    public func ping() async throws -> Double {
        let t = Date()
        _ = try await request("ping")
        return Date().timeIntervalSince(t) * 1000
    }

    public func report(_ text: String) async throws {
        _ = try await request("report", text: text)
    }

    /// Downloads `bytes` of filler and returns megabytes per second.
    public func speed(bytes: UInt64) async throws -> Double {
        let t = Date()
        let recv = try await open(M0Request(op: "speed", token: pairing.token, length: bytes))
        var got: UInt64 = 0
        while true {
            let d = try await recv.read(sizeLimit: M0.chunk)
            if d.isEmpty { break }
            got += UInt64(d.count)
        }
        guard got == bytes else { throw M0Error.shortRead(expected: bytes, got: got) }
        return Double(bytes) / 1_048_576 / max(Date().timeIntervalSince(t), 0.001)
    }

    /// Streams a byte range of a file; `sink` returns false to stop early.
    /// Returns the number of bytes delivered to `sink`.
    @discardableResult
    public func read(file: Int, offset: UInt64, length: UInt64, sink: (Data) async -> Bool) async throws -> UInt64 {
        let recv = try await open(M0Request(op: "read", token: pairing.token, file: file, offset: offset, length: length))
        var got: UInt64 = 0
        while got < length {
            let d = try await recv.read(sizeLimit: M0.chunk)
            if d.isEmpty { break }
            if got == 0, d.starts(with: Data("ERR ".utf8)) {
                throw M0Error.host(String(decoding: d.dropFirst(4), as: UTF8.self))
            }
            got += UInt64(d.count)
            if !(await sink(d)) { try? await recv.stop(errorCode: 1); break }
        }
        return got
    }
}
