import Foundation

/// A frame is a 4-byte big-endian length followed by that many bytes of JSON.
public enum Frame {
    public static func encode(_ payload: Data) -> Data {
        var out = Data(capacity: payload.count + 4)
        let n = UInt32(payload.count)
        out.append(contentsOf: [UInt8(n >> 24 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)])
        out.append(payload)
        return out
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        encode(try RemoteJSON.encoder.encode(value))
    }
}

/// Collects bytes as they arrive and hands out whole frames. Bytes after the
/// last frame (the raw body of a read) stay in `remainder`.
public struct FrameBuffer: Sendable {
    public enum Problem: Error, Equatable {
        case tooLarge(Int)
    }

    private var buffer = Data()
    public let limit: Int

    public init(limit: Int = RemoteProtocol.maxFrameBytes) {
        self.limit = limit
    }

    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    /// The next whole frame, or nil when more bytes are needed.
    public mutating func next() throws -> Data? {
        guard buffer.count >= 4 else { return nil }
        let b = [UInt8](buffer.prefix(4))
        let n = Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
        guard n <= limit else { throw Problem.tooLarge(n) }
        guard buffer.count >= 4 + n else { return nil }
        let start = buffer.startIndex
        let frame = buffer.subdata(in: (start + 4)..<(start + 4 + n))
        buffer.removeSubrange(start..<(start + 4 + n))
        return frame
    }

    /// Whatever followed the frames read so far; empties the buffer.
    public mutating func takeRemainder() -> Data {
        defer { buffer = Data() }
        return buffer
    }

    public var isEmpty: Bool { buffer.isEmpty }
}

public enum RemoteJSON {
    public static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }

    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }
}
