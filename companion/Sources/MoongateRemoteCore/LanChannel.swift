import CryptoKit
import Foundation

// MARK: - Local network channel
//
// On the same network, file bytes skip iroh: the phone opens a plain TCP
// connection to the Mac's local address and reads there. The iroh link,
// already paired and encrypted, hands the phone a ticket: a fresh key and
// where to knock. Every frame on the TCP connection is sealed with a key
// derived from that ticket key and a salt the phone picks per connection,
// so nothing on the network can read, change, reorder or replay a video.

/// What the Mac gives a paired phone over iroh: where its local channel
/// listens and the key for it. Valid while that iroh connection lives.
public struct LanTicket: Codable, Equatable, Sendable {
    public var id: Data
    public var key: Data
    public var port: UInt16
    /// The Mac's local IPv4 addresses, Wi-Fi or Ethernet.
    public var addresses: [String]

    public init(id: Data, key: Data, port: UInt16, addresses: [String]) {
        self.id = id
        self.key = key
        self.port = port
        self.addresses = addresses
    }

    public static func fresh(port: UInt16, addresses: [String]) -> LanTicket {
        LanTicket(id: Self.random(16), key: Self.random(32), port: port, addresses: addresses)
    }

    static func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

/// The one request a local connection carries.
public struct LanRead: Codable, Equatable, Sendable {
    public var fileID: String
    public var offset: Int64
    public var length: Int64

    public init(fileID: String, offset: Int64, length: Int64) {
        self.fileID = fileID
        self.offset = offset
        self.length = length
    }
}

public enum LanProtocol {
    public static let magic = Data("MGL1".utf8)
    public static let saltBytes = 32
    /// Magic, ticket id, salt: what the phone sends before its sealed request.
    public static let openingBytes = 4 + 16 + saltBytes
    /// Plain bytes in one sealed frame of a file.
    public static let chunkSize = 1 << 20
    /// The most a sealed frame may claim, so a bad length cannot make
    /// either side allocate without bound.
    public static let maxFrameBytes = chunkSize + 64 * 1024
}

public enum LanError: Error, Equatable {
    case badFrame, badOpening, unknownTicket
}

/// One end of one local connection. Each side seals with its own counter
/// in the nonce; the key comes from the ticket's key and the connection's
/// salt, so counters never repeat under one key.
public struct LanSession: Sendable {
    private let key: SymmetricKey
    private let sendsAs: UInt8
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    /// `isPhone` picks the direction byte in the nonce: 0 for what the
    /// phone sends, 1 for what the Mac sends.
    public init(ticketKey: Data, salt: Data, isPhone: Bool) {
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ticketKey), salt: salt,
            info: Data("moongate-lan-1".utf8), outputByteCount: 32
        )
        sendsAs = isPhone ? 0 : 1
    }

    /// A frame: its sealed length (4 bytes, big-endian), then the sealed bytes.
    public mutating func seal(_ plain: Data) throws -> Data {
        let box = try ChaChaPoly.seal(plain, using: key, nonce: Self.nonce(sendsAs, sent))
        sent += 1
        let body = box.ciphertext + box.tag
        var length = UInt32(body.count).bigEndian
        return Data(bytes: &length, count: 4) + body
    }

    /// The sealed bytes of one frame (without its length) back to plain.
    public mutating func open(_ body: Data) throws -> Data {
        guard body.count >= 16 else { throw LanError.badFrame }
        let box = try ChaChaPoly.SealedBox(
            nonce: Self.nonce(sendsAs ^ 1, received),
            ciphertext: body.prefix(body.count - 16), tag: body.suffix(16)
        )
        received += 1
        return try ChaChaPoly.open(box, using: key)
    }

    /// The length a frame's first four bytes give.
    public static func frameLength(_ head: Data) throws -> Int {
        guard head.count == 4 else { throw LanError.badFrame }
        let length = head.reduce(0) { $0 << 8 | Int($1) }
        guard length >= 16, length <= LanProtocol.maxFrameBytes else { throw LanError.badFrame }
        return length
    }

    private static func nonce(_ direction: UInt8, _ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data([direction, 0, 0, 0])
        var big = counter.bigEndian
        bytes.append(Data(bytes: &big, count: 8))
        return try ChaChaPoly.Nonce(data: bytes)
    }

    /// What the phone sends first: magic, the ticket id and a fresh salt.
    public static func opening(ticketID: Data, salt: Data) -> Data {
        LanProtocol.magic + ticketID + salt
    }

    /// The ticket id and salt of an opening.
    public static func parseOpening(_ data: Data) throws -> (ticketID: Data, salt: Data) {
        guard data.count == LanProtocol.openingBytes, data.prefix(4) == LanProtocol.magic else { throw LanError.badOpening }
        let bytes = Data(data)
        return (bytes.subdata(in: 4..<20), bytes.subdata(in: 20..<LanProtocol.openingBytes))
    }

    public static func salt() -> Data { LanTicket.random(LanProtocol.saltBytes) }
}

/// The Mac's local IPv4 addresses on Wi-Fi and Ethernet ("en" interfaces).
public enum LocalAddresses {
    public static func current() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  String(cString: entry.pointee.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if !text.hasPrefix("169.254.") { result.append(text) }
            }
        }
        return result
    }
}
