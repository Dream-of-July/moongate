import CryptoKit
import Foundation

/// A link owns one resumable translation. Never write its URL, source track,
/// service address, credentials, or permission to make requests.
actor CaptionCheckpoint {
    private struct Record: Codable {
        var key: String
        var translations: [String]
    }

    private let file: URL
    private var discarded = false

    init(directory: URL, id: String) {
        file = directory.appendingPathComponent(Self.digest(Data(id.utf8)) + ".json")
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Called off the main actor alongside parsing. Hash the actual text and
    /// clock, not a site's expiring track URL or incidental JSON metadata.
    static func key(entry: StreamEntry, language: String?, rows: [LiveCue], endpoint: SubtitleEndpoint?) -> String? {
        guard !rows.isEmpty, entry.translation.isCloud, let endpoint, endpoint.service == entry.translation else { return nil }
        var hash = SHA256()
        let encoder = JSONEncoder()
        let context = ["v1", entry.id, String(entry.added.timeIntervalSinceReferenceDate.bitPattern),
                       entry.translation.rawValue, endpoint.address, endpoint.model, language ?? "", "zh-Hans"]
        guard let header = try? encoder.encode(context) else { return nil }
        hash.update(data: header)
        for row in rows {
            guard row.start.isFinite, row.end.isFinite,
                  let line = try? encoder.encode([String(row.start), String(row.end), row.original]) else { return nil }
            hash.update(data: line)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func read(key: String) -> [String] {
        guard !discarded, let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 12_000_000, let bytes = try? Data(contentsOf: file),
              let record = try? JSONDecoder().decode(Record.self, from: bytes), record.key == key else { return [] }
        return record.translations
    }

    func resume(key: String, count: Int) -> [String] {
        let saved = read(key: key)
        guard saved.count <= count, saved.allSatisfy({ !$0.isEmpty && $0.count <= 1_200 }) else { return [] }
        return saved
    }

    /// Replace a shorter snapshot with the full validated prefix so a
    /// transient write failure (e.g. device lock) heals with the next batch.
    func save(_ prefix: [String], key: String) {
        guard !discarded, !prefix.isEmpty, read(key: key).count < prefix.count else { return }
        guard let bytes = try? JSONEncoder().encode(Record(key: key, translations: prefix)),
              bytes.count <= 12_000_000 else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            #if os(iOS)
            try bytes.write(to: file, options: [.atomic, .completeFileProtection])
            #else
            try bytes.write(to: file, options: .atomic)
            #endif
        } catch { /* A full disk must not discard live playback results. */ }
    }

    func discard() {
        discarded = true
        try? FileManager.default.removeItem(at: file)
    }
}
