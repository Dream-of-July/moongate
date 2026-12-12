import Foundation
import MoongateMobileCore

/// The aligned subtitle of one item version: per cue the original sentence, its
/// translation (when there is one) and the time it is on screen.
///
/// Written beside the translated SRT as `<stem>.<target>.subtitles.json` by
/// `ConfiguredTranslator.translate` from the arrays it already holds in memory.
/// The SRT stays the file users and burning rely on; this document only lets the
/// app show, switch and export the two languages without guessing.
public struct SubtitleDocument: Codable, Sendable, Equatable {
    /// Bumped only for a change older readers cannot ignore. A file with a newer
    /// version is treated as unreadable and the caller falls back to the SRT.
    public static let currentSchemaVersion = 1
    public static let fileSuffix = ".subtitles.json"

    public enum Style: String, Codable, Sendable, Equatable, CaseIterable {
        case bilingual
        case translationOnly
        case originalOnly
    }

    public struct Cue: Codable, Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var original: String
        /// nil when the translator kept the original for this cue.
        public var translation: String?
        /// The person's correction of this cue. `original` and `translation`
        /// above always stay what recognition and translation produced. Absent
        /// from the JSON when there is none, so an unedited sidecar is byte for
        /// byte what it was; builds before M3c ignore the key.
        public var revision: Revision?

        public init(
            start: Double,
            end: Double,
            original: String,
            translation: String? = nil,
            revision: Revision? = nil
        ) {
            self.start = start
            self.end = end
            self.original = original
            self.translation = translation
            self.revision = revision
        }

        /// What the person sees: the correction where there is one.
        public var shownOriginal: String { revision?.original ?? original }
        public var shownTranslation: String? { revision?.translation ?? translation }
        public var isRevised: Bool { revision != nil }
    }

    /// A correction of one cue. A field is nil when that language is unchanged.
    public struct Revision: Codable, Sendable, Equatable {
        public var original: String?
        public var translation: String?
        /// The last change.
        public var editedAt: Date
        /// The first change since the cue was last as produced; kept when the
        /// cue is corrected again.
        public var firstEditedAt: Date

        public init(original: String? = nil, translation: String? = nil, editedAt: Date, firstEditedAt: Date? = nil) {
            self.original = original
            self.translation = translation
            self.editedAt = editedAt
            self.firstEditedAt = firstEditedAt ?? editedAt
        }
    }

    /// A cue as the person saw it: its position and start, so a correction
    /// never lands on another cue when the file changed meanwhile.
    public struct CueKey: Hashable, Sendable {
        public let index: Int
        public let startMilliseconds: Int

        public init(index: Int, start: Double) {
            self.index = index
            self.startMilliseconds = Int((start * 1000).rounded())
        }
    }

    public var schemaVersion: Int
    public var targetLanguage: String?
    public var style: Style
    /// Sorted by `start` (stable for equal starts).
    public private(set) var cues: [Cue]

    public init(
        targetLanguage: String?,
        style: Style,
        cues: [Cue],
        schemaVersion: Int = SubtitleDocument.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.targetLanguage = targetLanguage
        self.style = style
        self.cues = Self.normalized(cues)
    }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, targetLanguage, style, cues
    }

    public enum DecodingFailure: Error, Equatable {
        case unsupportedSchemaVersion(Int)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version >= 1, version <= Self.currentSchemaVersion else {
            throw DecodingFailure.unsupportedSchemaVersion(version)
        }
        let cues = try container.decode([Cue].self, forKey: .cues)
        let storedStyle = (try? container.decodeIfPresent(String.self, forKey: .style)).flatMap { $0 }
        self.init(
            targetLanguage: try container.decodeIfPresent(String.self, forKey: .targetLanguage),
            style: storedStyle.flatMap(Style.init(rawValue:)) ?? Self.inferredStyle(cues),
            cues: cues,
            schemaVersion: version
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encodeIfPresent(targetLanguage, forKey: .targetLanguage)
        try container.encode(style, forKey: .style)
        try container.encode(cues, forKey: .cues)
    }

    /// Reads a sidecar; nil for anything this build cannot trust (broken JSON,
    /// a newer schema, no cues).
    public static func decode(_ data: Data) -> SubtitleDocument? {
        guard let document = try? JSONDecoder().decode(SubtitleDocument.self, from: data),
              !document.cues.isEmpty else { return nil }
        return document
    }

    public func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    // MARK: Lookup

    /// Index of the cue on screen at `time`, by binary search over the sorted starts.
    /// When cues overlap, the one that started last wins.
    public func cueIndex(at time: Double) -> Int? {
        guard time.isFinite, !cues.isEmpty else { return nil }
        var low = 0
        var high = cues.count - 1
        var candidate: Int?
        while low <= high {
            let mid = (low + high) / 2
            if cues[mid].start <= time {
                candidate = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard let last = candidate else { return nil }
        // A shorter cue that started later may already be over while an earlier,
        // longer one is still showing. Overlaps are short in practice, so a
        // bounded look-back keeps the lookup logarithmic.
        let floor = max(0, last - Self.overlapLookBack)
        for index in stride(from: last, through: floor, by: -1) where time < cues[index].end {
            return index
        }
        return nil
    }

    static let overlapLookBack = 16

    public func cue(at time: Double) -> Cue? {
        cueIndex(at: time).map { cues[$0] }
    }

    // MARK: Search

    /// Every original and translation as shown (corrections included), one
    /// per line, for library search.
    public var searchableText: String {
        var lines: [String] = []
        lines.reserveCapacity(cues.count * 2)
        for cue in cues {
            if let translation = cue.shownTranslation { lines.append(translation) }
            if !cue.shownOriginal.isEmpty { lines.append(cue.shownOriginal) }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Revisions

    public var hasRevisions: Bool { cues.contains { $0.revision != nil } }

    /// The earliest first change among the corrected cues.
    public var earliestRevision: Date? { cues.compactMap { $0.revision?.firstEditedAt }.min() }

    public func key(at index: Int) -> CueKey? {
        cues.indices.contains(index) ? CueKey(index: index, start: cues[index].start) : nil
    }

    /// The index of the cue `key` names, nil when that cue is not there any more.
    public func index(of key: CueKey) -> Int? {
        guard cues.indices.contains(key.index),
              CueKey(index: key.index, start: cues[key.index].start) == key else { return nil }
        return key.index
    }

    /// Corrects one cue. A field that is nil, blank or back to what was
    /// produced is not a correction; when neither is, the cue is restored.
    /// Lines are trimmed and blank lines dropped, so the subtitle file stays
    /// well formed. Returns false when nothing changed or the cue is gone.
    @discardableResult
    public mutating func revise(_ key: CueKey, original: String?, translation: String?, at date: Date = Date()) -> Bool {
        guard let index = index(of: key) else { return false }
        let cue = cues[index]
        let newOriginal = Self.cleanedText(original).flatMap { $0 == Self.cleanedText(cue.original) ? nil : $0 }
        // A cue the translator kept in the original has no translation to correct.
        let newTranslation = cue.translation == nil
            ? nil
            : Self.cleanedText(translation).flatMap { $0 == Self.cleanedText(cue.translation) ? nil : $0 }
        let revision: Revision?
        if newOriginal == nil, newTranslation == nil {
            revision = nil
        } else {
            revision = Revision(
                original: newOriginal,
                translation: newTranslation,
                editedAt: date,
                firstEditedAt: cue.revision?.firstEditedAt ?? date
            )
        }
        guard revision?.original != cue.revision?.original
            || revision?.translation != cue.revision?.translation
            || (revision == nil) != (cue.revision == nil) else { return false }
        cues[index].revision = revision
        return true
    }

    /// Back to what recognition and translation produced, for one cue.
    @discardableResult
    public mutating func restore(_ key: CueKey) -> Bool {
        guard let index = index(of: key), cues[index].revision != nil else { return false }
        cues[index].revision = nil
        return true
    }

    /// Restores every cue; returns the indices that changed.
    @discardableResult
    public mutating func restoreAll() -> Set<Int> {
        var changed = Set<Int>()
        for index in cues.indices where cues[index].revision != nil {
            cues[index].revision = nil
            changed.insert(index)
        }
        return changed
    }

    /// nil for nothing but whitespace.
    static func cleanedText(_ text: String?) -> String? {
        guard let text else { return nil }
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: Sidecar naming

    /// `<stem>.<target>.srt` → `<stem>.<target>.subtitles.json` (same folder).
    public static func sidecarURL(forTranslatedSubtitle url: URL) -> URL {
        let name = url.lastPathComponent
        let stem = name.lowercased().hasSuffix(".srt") || name.lowercased().hasSuffix(".vtt")
            ? String(name.dropLast(4))
            : name
        return url.deletingLastPathComponent().appendingPathComponent(stem + fileSuffix)
    }

    public static func isSidecarFileName(_ name: String) -> Bool {
        name.lowercased().hasSuffix(fileSuffix)
    }

    // MARK: Helpers

    static func normalized(_ cues: [Cue]) -> [Cue] {
        cues.enumerated()
            .filter { $0.element.start.isFinite && $0.element.end.isFinite }
            .sorted { lhs, rhs in
                lhs.element.start == rhs.element.start ? lhs.offset < rhs.offset : lhs.element.start < rhs.element.start
            }
            .map { pair in
                var cue = pair.element
                if let translation = cue.translation,
                   translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    cue.translation = nil
                }
                return cue
            }
    }

    static func inferredStyle(_ cues: [Cue]) -> Style {
        guard cues.contains(where: { $0.translation != nil }) else { return .originalOnly }
        return .bilingual
    }
}
