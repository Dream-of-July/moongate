import Foundation
import MoongateCore

/// `pending-adds.json`, next to `jobs.json`: the links the add queue has not turned into
/// library items yet, so quitting before a link is read does not lose it.
///
/// Only what the person asked for is kept: the link and the choice made in the add
/// popover. No cookies, tokens or settings; those are read again when the link is.
///
/// - Written to a temporary file and moved into place, readable by the owner only.
/// - A file that cannot be read is ignored and replaced by the next save.
/// - A file with a newer `schemaVersion` is ignored and never written.
/// - A request this version cannot decode is skipped; the others are kept.
struct PendingAddStore {
    static let fileName = "pending-adds.json"
    static let currentSchemaVersion = 1

    /// One link waiting to be added, with the choice it was added with.
    struct Request: Codable, Equatable {
        var id: UUID
        var link: String
        var addedAt: Date
        var configuration: Configuration
    }

    /// `QueuedProcessingConfiguration`, field by field, so its stored form is this file's own.
    struct Configuration: Codable, Equatable {
        var quality: String
        var outputFormat: OutputFormat
        var subtitleMode: ChineseSubtitleMode
        var subtitleSourcePolicy: SubtitleSourcePolicy
        var targetLanguage: String
        var transcriptionModel: String?
        var translationModel: String?
        var subtitleStyle: SubtitleStyle
        var keepsSourceSubtitle: Bool
        /// 画面翻译. Missing in files written before it existed: off.
        var screenText: Bool?
        /// 名词注释. Missing in files written before it existed: off.
        var glosses: Bool?

        init(_ configuration: QueuedProcessingConfiguration) {
            quality = configuration.quality
            outputFormat = configuration.outputFormat
            subtitleMode = configuration.subtitleMode
            subtitleSourcePolicy = configuration.subtitleSourcePolicy
            targetLanguage = configuration.targetLanguage
            transcriptionModel = configuration.transcriptionModel
            translationModel = configuration.translationModel
            subtitleStyle = configuration.subtitleStyle
            keepsSourceSubtitle = configuration.keepsSourceSubtitle
            // Only written when on, so a file without it stays as it was.
            screenText = configuration.screenText ? true : nil
            glosses = configuration.glosses ? true : nil
        }

        var queued: QueuedProcessingConfiguration {
            QueuedProcessingConfiguration(
                quality: quality,
                outputFormat: outputFormat,
                subtitleMode: subtitleMode,
                subtitleSourcePolicy: subtitleSourcePolicy,
                targetLanguage: targetLanguage,
                transcriptionModel: transcriptionModel,
                translationModel: translationModel,
                subtitleStyle: subtitleStyle,
                keepsSourceSubtitle: keepsSourceSubtitle,
                screenText: screenText ?? false,
                glosses: glosses ?? false
            )
        }
    }

    struct Contents: Equatable {
        var requests: [Request] = []
        /// Written by a newer version: left as it is, nothing is read from it or saved over it.
        var isReadOnly = false
    }

    let fileURL: URL

    /// `directory` is the folder that holds `library.json` and `jobs.json`.
    init(directory: URL) {
        fileURL = directory.appendingPathComponent(Self.fileName)
    }

    private static let schemaKey = "schemaVersion"
    private static let requestsKey = "requests"

    func load() -> Contents {
        guard let data = try? Data(contentsOf: fileURL) else { return Contents() }
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let schema = top[Self.schemaKey] as? Int,
              let stored = top[Self.requestsKey] as? [Any] else {
            DiagnosticLog.shared.error("\(Self.fileName) could not be read; ignoring it", category: "add")
            return Contents()
        }
        guard schema <= Self.currentSchemaVersion else { return Contents(isReadOnly: true) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let requests = stored.compactMap { element -> Request? in
            guard JSONSerialization.isValidJSONObject(element),
                  let data = try? JSONSerialization.data(withJSONObject: element) else { return nil }
            return try? decoder.decode(Request.self, from: data)
        }
        return Contents(requests: requests)
    }

    /// Replaces the file with these requests; with none left the file is removed.
    func save(_ requests: [Request]) throws {
        let fileManager = FileManager.default
        guard !requests.isEmpty else {
            if fileManager.fileExists(atPath: fileURL.path) { try fileManager.removeItem(at: fileURL) }
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let stored = try requests.map { try JSONSerialization.jsonObject(with: encoder.encode($0)) }
        let data = try JSONSerialization.data(
            withJSONObject: [Self.schemaKey: Self.currentSchemaVersion, Self.requestsKey: stored] as [String: Any],
            options: [.prettyPrinted, .sortedKeys]
        )
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporaryURL = directory.appendingPathComponent(".pending-adds-\(UUID().uuidString).tmp")
        guard fileManager.createFile(
            atPath: temporaryURL.path, contents: data, attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            if fileManager.fileExists(atPath: fileURL.path) {
                _ = try fileManager.replaceItemAt(fileURL, withItemAt: temporaryURL)
            } else {
                try fileManager.moveItem(at: temporaryURL, to: fileURL)
            }
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
    }
}
