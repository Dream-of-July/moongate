import Foundation

/// 存到手机: which file to copy from the Mac and how, in pieces small enough
/// to stop between. Pure, so every rule is tested without a connection.
public enum SaveToPhone {
    /// What one `read` asks for. Several go at once on their own streams:
    /// one stream alone left most of a fast Wi-Fi unused. Small enough that
    /// four still finish well inside a read's deadline over a relay.
    public static let pieceLength: Int64 = 16 * 1024 * 1024
    /// Reads in flight at once.
    public static let concurrentReads = 4

    /// Room left on the phone besides the file itself, so the save never
    /// fills it to the last byte.
    public static let spareBytes: Int64 = 200 * 1024 * 1024

    /// Retiring a save also retires its polling task. A wait may finish just
    /// as a newer save starts; never let that stale result stop its successor.
    @MainActor
    public static func watchLink(
        waitForPoll: @MainActor () async throws -> Void,
        ownsWatch: @MainActor () -> Bool,
        isOnline: @MainActor () -> Bool?,
        onLost: @MainActor () -> Void
    ) async {
        while !Task.isCancelled && ownsWatch() {
            do { try await waitForPoll() } catch { return }
            guard !Task.isCancelled, ownsWatch(), let online = isOnline() else { return }
            guard online else { onLost(); return }
        }
    }

    /// The version to keep: the one the player would pick (the clean
    /// original, else the Mac's playback copy, else the burned copy), so
    /// the kept video plays as it does from the Mac, its subtitles drawn
    /// by the app and 字幕 working. One this phone plays comes first; a file
    /// it cannot play is still offered, for 存储到文件.
    public static func file(in files: [RemoteFile], decoders: Set<VideoCodec>) -> RemoteFile? {
        let order: [RemoteFile.Role] = [.original, .playbackCopy, .burned]
        let ranked = files.enumerated().sorted { a, b in
            let ra = order.firstIndex(of: a.element.role) ?? order.count
            let rb = order.firstIndex(of: b.element.role) ?? order.count
            return ra == rb ? a.offset < b.offset : ra < rb
        }.map(\.element)
        return ranked.first { PlaybackChoice.canPlay($0, decoders: decoders) } ?? ranked.first
    }

    /// An item can be reprocessed or appear on a different Mac. The file ID
    /// includes the host's salt and the file stamp, even for old downloads
    /// whose manifest doesn't yet name their host.
    public static func matches(_ file: RemoteFile, sourceHost: String?, host: String, listing: RemoteItem) -> Bool {
        (sourceHost == nil || sourceHost == host) && listing.files.contains { $0.id == file.id && $0.size == file.size }
    }

    /// Dialogue and picture labels can arrive independently. A local
    /// transcript may even have finished while a request was in flight.
    public static func merging(_ received: RemoteSubtitles, into kept: RemoteSubtitles?, localTranscript: Bool) -> RemoteSubtitles {
        guard let kept else { return received }
        var result = !kept.cues.isEmpty && (localTranscript || received.cues.isEmpty) ? kept : received
        if received.screenLabels?.isEmpty == false || kept.screenLabels == nil {
            result.screenLabels = received.screenLabels
        } else {
            result.screenLabels = kept.screenLabels
        }
        return result
    }

    public static func needsSubtitles(for item: RemoteItem, cached: RemoteSubtitles?) -> Bool {
        (!item.subtitleTracks.isEmpty && cached?.cues.isEmpty != false) ||
            (item.hasScreenText && cached?.screenLabels == nil)
    }

    /// The pieces of a file of `size` bytes, in order.
    public static func pieces(size: Int64, length: Int64 = pieceLength) -> [Piece] {
        guard size > 0, length > 0 else { return [] }
        return stride(from: Int64(0), to: size, by: Int(length)).map { Piece(offset: $0, length: min(length, size - $0)) }
    }

    /// Whether the phone has room for a file of `size` bytes.
    public static func fits(size: Int64, available: Int64) -> Bool {
        available >= size + spareBytes
    }

    /// The name the file gets in Photos or Files: the video's title, made
    /// safe for a file name, with the file's own extension.
    public static func fileName(title: String, file: RemoteFile) -> String {
        let fileExtension = (file.name as NSString).pathExtension.lowercased()
        let ext = fileExtension.isEmpty ? file.container : fileExtension
        let unsafe = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.newlines).union(.controlCharacters)
        var base = title.components(separatedBy: unsafe).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while base.hasPrefix(".") { base.removeFirst() }
        if base.count > 80 { base = String(base.prefix(80)).trimmingCharacters(in: .whitespaces) }
        if base.isEmpty { base = (file.name as NSString).deletingPathExtension }
        if base.isEmpty { base = "视频" }
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    public struct Piece: Equatable, Sendable {
        public var offset: Int64
        public var length: Int64
        public init(offset: Int64, length: Int64) {
            self.offset = offset
            self.length = length
        }
    }

    /// One pairing admission on this launch, independent of the connection
    /// used to receive each byte. Neither archived nor sent over the wire.
    public struct PairingGeneration: Equatable, Sendable {
        private let value: UUID

        public init(_ value: UUID) { self.value = value }

        /// Rejection must not invoke the disk commit or remove a kept copy.
        public func commit(ifCurrent current: Self?, _ keep: () throws -> Void) throws {
            guard self == current else { throw Problem.pairingChanged }
            try keep()
        }
    }

    public enum Problem: Error, Equatable, Sendable {
        /// The pairing that admitted these bytes ended before the copy was kept.
        case pairingChanged
        /// The Mac's file is not the one the save started with.
        case fileChanged
        /// Fewer bytes came than were asked for: the connection ended.
        case incomplete
    }

    /// Keeps count of what arrived and checks it against the file the save
    /// started with: the same size every time, every piece whole. Pieces
    /// arrive side by side, each in its own order.
    public struct Progress: Equatable, Sendable {
        public let size: Int64
        public private(set) var received: Int64 = 0
        /// Bytes so far of each piece, by its offset.
        private var pieceReceived: [Int64: Int64] = [:]

        public init(size: Int64) { self.size = size }

        public var fraction: Double { size > 0 ? Double(received) / Double(size) : 0 }
        public var isComplete: Bool { received == size }

        /// Takes `count` bytes that arrived for `piece` and says where in the
        /// file they go: right after what that piece had, never past its end
        /// or the file's.
        public mutating func accept(_ count: Int, in piece: Piece) throws -> Int64 {
            let done = pieceReceived[piece.offset, default: 0]
            guard piece.offset >= 0, piece.offset + piece.length <= size,
                  done + Int64(count) <= piece.length else { throw Problem.fileChanged }
            pieceReceived[piece.offset] = done + Int64(count)
            received += Int64(count)
            return piece.offset + done
        }

        /// After one read: the Mac named the same size, and the whole piece came.
        public func finish(_ piece: Piece, totalSize: Int64) throws {
            guard totalSize == size else { throw Problem.fileChanged }
            guard pieceReceived[piece.offset, default: 0] == piece.length else { throw Problem.incomplete }
        }
    }
}
