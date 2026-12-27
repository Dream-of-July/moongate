import Foundation
import MoongateRemoteCore
import MoongateStream

/// Videos kept on this phone with 存到手机: each with its subtitles and
/// what the library said about it, so it plays, reads and shows the same
/// with the Mac away. Application Support, left out of backups (it can be
/// copied again from the Mac); the system never clears it on its own.
@MainActor
@Observable
final class DownloadStore {
    struct Download: Codable, Equatable, Sendable {
        var item: RemoteItem
        var file: RemoteFile
        /// The video's name inside its folder.
        var fileName: String
        var subtitles: RemoteSubtitles?
        var savedAt: Date
        var sourceHost: String?
        var localTranscript: Bool?
        var minutesStatus: MinutesStatus?
    }

    private(set) var downloads: [String: Download] = [:]
    private let root: URL

    init(root: URL? = nil) {
        self.root = root ?? Self.defaultRoot()
        PhoneVideoCopy.cleanInterrupted(in: self.root)
        downloads = Self.load(from: self.root)
    }

    func has(_ itemID: String) -> Bool { downloads[itemID] != nil }
    func download(_ itemID: String) -> Download? { downloads[itemID] }

    func canTranscribe(_ id: String) -> Bool {
        guard let saved = download(id), saved.file.role != .burned else { return false }
        return saved.subtitles?.cues.isEmpty != false
    }

    func videoURL(_ itemID: String) -> URL? {
        guard let download = downloads[itemID] else { return nil }
        return folder(for: itemID).appendingPathComponent(download.fileName)
    }

    /// The bytes all saved videos take.
    var totalSize: Int64 { downloads.values.reduce(0) { $0 + $1.file.size } }

    /// A folder for a copy on its way, on the same volume, so keeping it
    /// is a rename.
    func partialFolder() throws -> URL {
        let url = root.appendingPathComponent(".partial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Where a copy can go: what the volume holding the saved videos has.
    var availableCapacity: Int64 {
        (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
    }

    func importVideo(_ source: URL, progress: @MainActor @Sendable (PhoneVideoCopy.Progress) -> Void) async throws -> ImportedVideo {
        try await PhoneVideoCopy.run(source, root: root, available: availableCapacity, progress: progress) { item, file, folder in
            guard !FileManager.default.fileExists(atPath: self.folder(for: item.id).path) else { throw PhoneImportError.save }
            let saved = Download(item: item, file: file, fileName: file.name, savedAt: item.addedAt)
            try self.keep(saved, from: folder)
            return self.folder(for: item.id).appendingPathComponent(file.name)
        }
    }

    /// Keeps a finished copy: `partial` holds the video named `fileName`.
    func keep(_ download: Download, from partial: URL) throws {
        let data = try RemoteJSON.encoder.encode(download)
        try data.write(to: partial.appendingPathComponent(Self.recordName), options: .atomic)
        let target = folder(for: download.item.id)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try FileManager.default.moveItem(at: partial, to: target)
        downloads[download.item.id] = download
    }

    /// The library moved on (a new title, new tags): the kept record follows.
    func refresh(from items: [RemoteItem], hostID: String) {
        for item in items {
            guard var download = downloads[item.id], download.item != item,
                  SaveToPhone.matches(download.file, sourceHost: download.sourceHost, host: hostID, listing: item) else { continue }
            // The files listed are the Mac's; the one kept here stays.
            download.item = item
            downloads[item.id] = download
            let url = folder(for: item.id).appendingPathComponent(Self.recordName)
            if let data = try? RemoteJSON.encoder.encode(download) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// Upgrade old offline copies without touching their media file.
    func refreshSubtitles(_ subtitles: RemoteSubtitles, for id: String, local: Bool = false) {
        guard var download = downloads[id], download.subtitles != subtitles else { return }
        download.subtitles = subtitles
        download.localTranscript = local
        let url = folder(for: id).appendingPathComponent(Self.recordName)
        guard let data = try? RemoteJSON.encoder.encode(download),
              (try? data.write(to: url, options: .atomic)) != nil else { return }
        downloads[id] = download
    }

    func remove(_ itemID: String) {
        downloads[itemID] = nil
        try? FileManager.default.removeItem(at: folder(for: itemID))
    }

    /// Copies left half done by a run that ended before they finished.
    func clearPartials() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.hasPrefix(".partial-") {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }

    private func folder(for itemID: String) -> URL {
        root.appendingPathComponent(Self.folderName(itemID), isDirectory: true)
    }

    private static let recordName = "download.json"

    /// Ids are the Mac's; only letters, digits and dashes reach the disk.
    static func folderName(_ itemID: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safe = String(itemID.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return safe.isEmpty ? "_" : safe
    }

    private static func defaultRoot() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var root = support.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        return root
    }

    private static func load(from root: URL) -> [String: Download] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var found: [String: Download] = [:]
        for name in names where !name.hasPrefix(".") {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(recordName)),
                  let download = try? RemoteJSON.decoder.decode(Download.self, from: data),
                  FileManager.default.fileExists(atPath: folder.appendingPathComponent(download.fileName).path)
            else { continue }
            found[download.item.id] = download
        }
        return found
    }
}

extension DownloadStore {
    enum MinutesStatus: String, Codable, Sendable {
        case pending, synced, conflict, changed, failed, tooLarge, invalid
    }

    struct SavedMinutes: Codable {
        let hostID: String
        let revision: String
        let result: RemoteSummary
    }

    private func minutesURL(_ id: String) -> URL {
        folder(for: id).appendingPathComponent(".offline-minutes.json")
    }

    func minutes(_ id: String) -> SavedMinutes? {
        guard has(id), let data = try? Data(contentsOf: minutesURL(id)) else { return nil }
        return try? JSONDecoder().decode(SavedMinutes.self, from: data)
    }

    func storeMinutes(_ value: SavedMinutes, for id: String) throws {
        guard has(id) else { throw CocoaError(.fileNoSuchFile) }
        try JSONEncoder().encode(value).write(to: minutesURL(id), options: [.atomic, .completeFileProtection])
        try setMinutesStatus(.pending, for: id)
    }

    func setMinutesStatus(_ status: MinutesStatus, for id: String) throws {
        guard var entry = downloads[id] else { throw CocoaError(.fileNoSuchFile) }
        entry.minutesStatus = status
        let url = folder(for: id).appendingPathComponent(Self.recordName)
        try RemoteJSON.encoder.encode(entry).write(to: url, options: .atomic)
        downloads[id] = entry
    }

    // Consult only the already-loaded manifests, never all of the JPEGs.
    func pendingMinutes(for hostID: String) -> [String] {
        downloads.compactMap { id, saved in
            guard saved.sourceHost == nil || saved.sourceHost == hostID,
                  saved.minutesStatus == .pending || saved.minutesStatus == .failed else { return nil }
            return id
        }
    }
}
