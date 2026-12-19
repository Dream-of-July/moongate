/// Checks the advertised bounds of a .read reply before delivering any bytes.
/// A partial range can only be continued with both the same file/range and
/// the same total size, as reported by the host on each transport.
public struct RemoteReadProgress: Sendable {
    public enum Problem: Error, Equatable {
        case invalidHeader
        case invalidChunk
    }

    public struct Suffix: Equatable, Sendable {
        public let offset: Int64
        public let length: Int64
        public let totalSize: Int64
    }

    public let totalSize: Int64
    public let byteCount: Int64
    public private(set) var delivered: Int64 = 0
    private let confirmedRange: ReplyHeader.FileRange?

    public init(fileID: String, offset: Int64, length: Int64, header: ReplyHeader, continuingTotal: Int64? = nil) throws {
        guard header.ok, header.failure == nil, offset >= 0, length >= 0,
              let total = header.totalSize, offset <= total,
              let count = header.byteCount, count == min(length, total - offset) else {
            throw Problem.invalidHeader
        }
        let requested = ReplyHeader.FileRange(fileID: fileID, offset: offset)
        if let range = header.fileRange, range != requested { throw Problem.invalidHeader }
        if let continuingTotal, total != continuingTotal || header.fileRange == nil {
            throw Problem.invalidHeader
        }
        totalSize = total
        byteCount = count
        confirmedRange = header.fileRange
    }

    public var remaining: Int64 { byteCount - delivered }

    public mutating func accept(_ count: Int) throws {
        guard count > 0, Int64(count) <= remaining else { throw Problem.invalidChunk }
        delivered += Int64(count)
    }

    public var suffix: Suffix? {
        guard let confirmedRange, delivered > 0, remaining > 0 else { return nil }
        return Suffix(offset: confirmedRange.offset + delivered, length: remaining, totalSize: totalSize)
    }
}
