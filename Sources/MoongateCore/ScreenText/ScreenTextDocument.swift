import Foundation

/// The on-screen text of one item version and the term glosses of its
/// subtitles: what was recognised in the picture, what is shown translated
/// beside it, and which terms get a short explanation.
///
/// Written beside the translated SRT as `<stem>.<target>.screen.json`. Unlike
/// `SubtitleDocument`, a file read by `decode` keeps everything this build does
/// not understand when it is written again (unknown keys at the top level, in
/// items, glosses and stage markers, and unknown enum values), because later
/// versions add fields to this file.
public struct ScreenTextDocument: Sendable, Equatable {
    /// Bumped only for a change older readers cannot ignore. A file with a
    /// newer version is treated as unreadable.
    public static let currentSchemaVersion = 1
    public static let fileSuffix = ".screen.json"

    public enum Decision: String, Codable, Sendable, Equatable {
        case shown
        case hidden
    }

    /// Why an item is shown or hidden. Open-ended: a reason a later version
    /// wrote is kept as it is.
    public struct Reason: RawRepresentable, Codable, Sendable, Hashable {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        public init(from decoder: Decoder) throws {
            rawValue = try decoder.singleValueContainer().decode(String.self)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        public static let important = Reason(rawValue: "important")
        public static let decorative = Reason(rawValue: "decorative")
        public static let duplicateOfSpeech = Reason(rawValue: "duplicateOfSpeech")
        public static let watermark = Reason(rawValue: "watermark")
        public static let tooShort = Reason(rawValue: "tooShort")
        public static let tooSmall = Reason(rawValue: "tooSmall")
        /// Numbers, punctuation, a link, an account name or a hashtag.
        public static let notWords = Reason(rawValue: "notWords")
        public static let moving = Reason(rawValue: "moving")
        public static let noRoom = Reason(rawValue: "noRoom")
        public static let alreadyTargetLanguage = Reason(rawValue: "alreadyTargetLanguage")
        public static let userHidden = Reason(rawValue: "userHidden")
        public static let userShown = Reason(rawValue: "userShown")
        public static let capExceeded = Reason(rawValue: "capExceeded")

        public static let known: Set<Reason> = [
            .important, .decorative, .duplicateOfSpeech, .watermark, .tooShort, .tooSmall, .notWords,
            .moving, .noRoom, .alreadyTargetLanguage, .userHidden, .userShown, .capExceeded,
        ]

        public var isKnown: Bool { Self.known.contains(self) }
    }

    /// The side of the source text its translation is drawn on.
    public enum Placement: String, Codable, Sendable, Equatable, CaseIterable {
        case right
        case left
        case below
        case above
    }

    public struct Item: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        /// Seconds.
        public var start: Double
        public var end: Double
        public var box: ScreenTextBox
        public var original: String
        public var translation: String?
        public var decision: Decision
        public var reason: Reason
        /// 1–3, 3 being what a viewer most needs; nil before the choice was made.
        public var importance: Int?
        public var placement: Placement?
        /// The person changed this item.
        public var userEdited: Bool
        /// Vertical writing: the label is sized from the box width.
        public var vertical: Bool

        public init(
            id: String,
            start: Double,
            end: Double,
            box: ScreenTextBox,
            original: String,
            translation: String? = nil,
            decision: Decision,
            reason: Reason,
            importance: Int? = nil,
            placement: Placement? = nil,
            userEdited: Bool = false,
            vertical: Bool = false
        ) {
            self.id = id
            self.start = start
            self.end = end
            self.box = box
            self.original = original
            self.translation = translation
            self.decision = decision
            self.reason = reason
            self.importance = importance
            self.placement = placement
            self.userEdited = userEdited
            self.vertical = vertical
        }

        public var isShown: Bool { decision == .shown }
        public var duration: Double { max(0, end - start) }

        private enum CodingKeys: String, CodingKey {
            case id, start, end, box, original, translation, decision, reason, importance, placement
            case userEdited, vertical
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            start = try container.decode(Double.self, forKey: .start)
            end = try container.decode(Double.self, forKey: .end)
            box = try container.decode(ScreenTextBox.self, forKey: .box)
            original = try container.decode(String.self, forKey: .original)
            translation = try container.decodeIfPresent(String.self, forKey: .translation)
            // A decision this build does not know is not shown; the stored
            // value survives a rewrite (see `encodedData`).
            decision = Decision(rawValue: try container.decode(String.self, forKey: .decision)) ?? .hidden
            reason = try container.decode(Reason.self, forKey: .reason)
            importance = try container.decodeIfPresent(Int.self, forKey: .importance)
            placement = try container.decodeIfPresent(String.self, forKey: .placement)
                .flatMap(Placement.init(rawValue:))
            userEdited = try container.decodeIfPresent(Bool.self, forKey: .userEdited) ?? false
            vertical = try container.decodeIfPresent(Bool.self, forKey: .vertical) ?? false
        }
    }

    /// A short explanation of a term, shown in brackets after the term the
    /// first time it is said.
    public struct Gloss: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var term: String
        public var gloss: String
        /// Where the explanation was checked, as URL strings.
        public var sources: [String]
        /// The cue the term is first said in.
        public var cueKey: SubtitleDocument.CueKey
        /// Checked against a source. An unverified gloss is never shown.
        public var verified: Bool
        public var userRemoved: Bool

        public init(
            id: String,
            term: String,
            gloss: String,
            sources: [String] = [],
            cueKey: SubtitleDocument.CueKey,
            verified: Bool = false,
            userRemoved: Bool = false
        ) {
            self.id = id
            self.term = term
            self.gloss = gloss
            self.sources = sources
            self.cueKey = cueKey
            self.verified = verified
            self.userRemoved = userRemoved
        }

        public var isInjectable: Bool { verified && !userRemoved }

        private enum CodingKeys: String, CodingKey {
            case id, term, gloss, sources, cueKey, verified, userRemoved
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            term = try container.decode(String.self, forKey: .term)
            gloss = try container.decode(String.self, forKey: .gloss)
            sources = try container.decodeIfPresent([String].self, forKey: .sources) ?? []
            cueKey = try container.decode(SubtitleDocument.CueKey.self, forKey: .cueKey)
            verified = try container.decodeIfPresent(Bool.self, forKey: .verified) ?? false
            userRemoved = try container.decodeIfPresent(Bool.self, forKey: .userRemoved) ?? false
        }
    }

    /// One step of the work. `completedAt` is set when it finished, so a
    /// resumed task does not pay for it again.
    public struct Stage: Codable, Sendable, Equatable {
        public var completedAt: Date?

        public init(completedAt: Date? = nil) {
            self.completedAt = completedAt
        }

        public var isComplete: Bool { completedAt != nil }
    }

    public struct Stages: Codable, Sendable, Equatable {
        /// Text was recognised in the picture and filtered.
        public var recognised: Stage
        /// The important texts were chosen and translated.
        public var selected: Stage
        /// Terms were picked and checked.
        public var glossed: Stage

        public init(recognised: Stage = Stage(), selected: Stage = Stage(), glossed: Stage = Stage()) {
            self.recognised = recognised
            self.selected = selected
            self.glossed = glossed
        }

        private enum CodingKeys: String, CodingKey {
            case recognised, selected, glossed
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            recognised = try container.decodeIfPresent(Stage.self, forKey: .recognised) ?? Stage()
            selected = try container.decodeIfPresent(Stage.self, forKey: .selected) ?? Stage()
            glossed = try container.decodeIfPresent(Stage.self, forKey: .glossed) ?? Stage()
        }
    }

    public var schemaVersion: Int
    public var targetLanguage: String?
    public var items: [Item]
    public var glosses: [Gloss]
    public var stages: Stages

    /// The file this document was read from, for `encodedData`.
    private var stored = StoredForm()

    public init(
        targetLanguage: String?,
        items: [Item] = [],
        glosses: [Gloss] = [],
        stages: Stages = Stages(),
        schemaVersion: Int = ScreenTextDocument.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.targetLanguage = targetLanguage
        self.items = items
        self.glosses = glosses
        self.stages = stages
    }

    // MARK: Lookup

    /// Shown items on screen at `time`, in stored order.
    public func shownItems(at time: Double) -> [Item] {
        guard time.isFinite else { return [] }
        return items.filter { $0.isShown && $0.start <= time && time < $0.end }
    }

    // MARK: Reading and writing

    /// Reads a sidecar; nil for anything this build cannot trust (broken JSON
    /// or a newer schema).
    public static func decode(_ data: Data) -> ScreenTextDocument? {
        guard var document = try? JSONDecoder().decode(Model.self, from: data).document else { return nil }
        document.stored = StoredForm(data: data)
        return document
    }

    /// Pretty-printed with sorted keys. For a document read from a file, only
    /// what changed since is written over the stored JSON; everything else,
    /// known or not, stays as it was.
    public func encodedData() throws -> Data {
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let current = try Self.jsonObject(Model(self))
        guard let data = stored.data,
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let base = try? Self.jsonObject(JSONDecoder().decode(Model.self, from: data)) else {
            return try JSONSerialization.data(withJSONObject: current, options: options)
        }
        let merged = Self.merged(raw: raw, base: base, current: current)
        return try JSONSerialization.data(withJSONObject: merged, options: options)
    }

    public static func load(from url: URL) -> ScreenTextDocument? {
        (try? Data(contentsOf: url)).flatMap(decode)
    }

    public func write(to url: URL) throws {
        try encodedData().write(to: url, options: .atomic)
    }

    // MARK: Sidecar naming

    /// `<stem>.<target>.srt` → `<stem>.<target>.screen.json` (same folder).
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

    // MARK: Stored form

    /// The bytes a document was read from. They are not part of its value:
    /// two documents with the same content are equal wherever they came from.
    private struct StoredForm: Sendable, Equatable {
        var data: Data?

        static func == (lhs: StoredForm, rhs: StoredForm) -> Bool { true }
    }

    public enum DecodingFailure: Error, Equatable {
        case unsupportedSchemaVersion(Int)
    }

    /// What this build reads and writes of the file.
    private struct Model: Codable {
        var schemaVersion: Int
        var targetLanguage: String?
        var items: [Item]
        var glosses: [Gloss]
        var stages: Stages

        init(_ document: ScreenTextDocument) {
            schemaVersion = document.schemaVersion
            targetLanguage = document.targetLanguage
            items = document.items
            glosses = document.glosses
            stages = document.stages
        }

        var document: ScreenTextDocument {
            ScreenTextDocument(
                targetLanguage: targetLanguage,
                items: items,
                glosses: glosses,
                stages: stages,
                schemaVersion: schemaVersion
            )
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion, targetLanguage, items, glosses, stages
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            guard schemaVersion >= 1, schemaVersion <= ScreenTextDocument.currentSchemaVersion else {
                throw DecodingFailure.unsupportedSchemaVersion(schemaVersion)
            }
            targetLanguage = try container.decodeIfPresent(String.self, forKey: .targetLanguage)
            items = try container.decodeIfPresent([Item].self, forKey: .items) ?? []
            glosses = try container.decodeIfPresent([Gloss].self, forKey: .glosses) ?? []
            stages = try container.decodeIfPresent(Stages.self, forKey: .stages) ?? Stages()
        }
    }

    private static func jsonObject(_ model: Model) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(model)) as? [String: Any] else {
            throw CocoaError(.coderInvalidValue)
        }
        return object
    }

    // MARK: Three-way merge

    /// `raw` with the changes from `base` to `current` applied. `base` is what
    /// this build understood of `raw`, so a key or value that only `raw` has
    /// was written by another version and is kept.
    private static func merged(raw: [String: Any], base: [String: Any], current: [String: Any]) -> [String: Any] {
        var result = raw
        for key in Set(base.keys).union(current.keys) {
            guard let value = current[key] else {
                // A known field that was cleared.
                result[key] = nil
                continue
            }
            result[key] = mergedValue(raw: raw[key], base: base[key], current: value)
        }
        return result
    }

    private static func mergedValue(raw: Any?, base: Any?, current: Any) -> Any {
        if let current = current as? [String: Any] {
            guard let raw = raw as? [String: Any] else { return current }
            return merged(raw: raw, base: base as? [String: Any] ?? [:], current: current)
        }
        if let current = current as? [[String: Any]], current.allSatisfy({ $0["id"] is String }) {
            let rawRecords = records(raw)
            let baseRecords = records(base)
            return current.map { record -> [String: Any] in
                guard let id = record["id"] as? String, let stored = rawRecords[id] else { return record }
                return merged(raw: stored, base: baseRecords[id] ?? [:], current: record)
            }
        }
        // Unchanged since it was read: the stored form stays, which keeps a
        // value this build reads as something else (an unknown decision).
        if let raw, let base, isEqual(base, current) { return raw }
        return current
    }

    /// The records of an array by their `id`; the first one wins.
    private static func records(_ value: Any?) -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        for case let record as [String: Any] in value as? [Any] ?? [] {
            if let id = record["id"] as? String, result[id] == nil { result[id] = record }
        }
        return result
    }

    private static func isEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        (lhs as? NSObject)?.isEqual(rhs) ?? false
    }
}

// The key is stored as it is: both parts are needed to find the cue again.
extension SubtitleDocument.CueKey: Codable {
    private enum CodingKeys: String, CodingKey {
        case index, startMilliseconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let milliseconds = try container.decode(Int.self, forKey: .startMilliseconds)
        self.init(index: try container.decode(Int.self, forKey: .index), start: Double(milliseconds) / 1000)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(index, forKey: .index)
        try container.encode(startMilliseconds, forKey: .startMilliseconds)
    }
}
