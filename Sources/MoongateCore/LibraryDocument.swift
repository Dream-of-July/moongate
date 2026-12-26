import Foundation

/// The stored library as raw JSON next to what this version understands of it.
///
/// Writing is a three-way merge: the raw JSON, the same JSON read and encoded
/// again by this version (the base), and the new model. Only differences
/// between the base and the new model are applied to the raw JSON. Everything
/// this version cannot read never appears in the base, so it stays as it is,
/// while a known field the app cleared is in the base and gets removed.
struct LibraryDocument {
    typealias Object = [String: Any]

    enum ParseError: Error {
        /// Not JSON, or JSON that is not a library.
        case damaged
    }

    let raw: Object
    let schemaVersion: Int
    let envelope: LibraryEnvelope

    /// A library that has no file yet.
    init() {
        raw = [:]
        schemaVersion = LibraryEnvelope.currentSchemaVersion
        envelope = LibraryEnvelope()
    }

    /// Throws `LibraryStoreError.unsupportedSchemaVersion` before looking at
    /// anything else, because a newer file may have any shape.
    init(data: Data) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? Object else {
            throw ParseError.damaged
        }
        if let version = object["schemaVersion"] as? NSNumber,
           version.doubleValue > Double(LibraryEnvelope.currentSchemaVersion) {
            throw LibraryStoreError.unsupportedSchemaVersion(Int(exactly: version.doubleValue) ?? Int.max)
        }
        guard let decoded = try? JSONDecoder().decode(LibraryEnvelope.self, from: data) else {
            throw ParseError.damaged
        }
        guard decoded.schemaVersion >= 0 else {
            throw LibraryStoreError.unsupportedSchemaVersion(decoded.schemaVersion)
        }
        raw = object
        schemaVersion = decoded.schemaVersion
        envelope = decoded
    }

    var rawItems: [Any] { raw["items"] as? [Any] ?? [] }

    var unreadableItemCount: Int { rawItems.count - envelope.items.count }

    /// Ids and paths of every stored record, including those this version
    /// cannot read, so nothing is imported a second time.
    var itemIDs: Set<UUID> {
        Set(rawItems.compactMap { Self.identifier(of: $0) })
    }

    var artifactPaths: Set<String> {
        var paths = Set(envelope.items.flatMap { $0.versions.flatMap(\.artifacts).map(\.relativePath) })
        for item in rawItems {
            for version in (item as? Object)?["versions"] as? [Any] ?? [] {
                for artifact in (version as? Object)?["artifacts"] as? [Any] ?? [] {
                    if let path = (artifact as? Object)?["relativePath"] as? String {
                        paths.insert(path)
                    }
                }
            }
        }
        return paths
    }

    /// `artifactPaths` with each path's folder: the version's `rootPath`
    /// (empty for the default downloads folder), records this version cannot
    /// read included.
    var artifactLocations: Set<String> {
        var locations = Set(envelope.items.flatMap { item in
            item.versions.flatMap { version in
                version.artifacts.map { Self.locationKey(rootPath: version.rootPath, relativePath: $0.relativePath) }
            }
        })
        for item in rawItems {
            for version in (item as? Object)?["versions"] as? [Any] ?? [] {
                let rootPath = LibraryVersion.normalizedRootPath((version as? Object)?["rootPath"] as? String)
                for artifact in (version as? Object)?["artifacts"] as? [Any] ?? [] {
                    if let path = (artifact as? Object)?["relativePath"] as? String {
                        locations.insert(Self.locationKey(rootPath: rootPath, relativePath: path))
                    }
                }
            }
        }
        return locations
    }

    /// One file of the library: its folder and its path in it. The default
    /// folder is the empty string, so its keys are just the paths.
    public static func locationKey(rootPath: String?, relativePath: String) -> String {
        guard let rootPath else { return relativePath }
        return rootPath + "\u{0}" + relativePath
    }

    /// Raw records by id, for carrying their unknown fields to another write.
    func rawRecords(inArray key: String) -> [UUID: Object] {
        var records: [UUID: Object] = [:]
        for element in raw[key] as? [Any] ?? [] {
            if let id = Self.identifier(of: element), let object = element as? Object, records[id] == nil {
                records[id] = object
            }
        }
        return records
    }

    /// Whether any stored item has this tag, including items this version
    /// cannot read.
    func isTagUsed(_ name: String, ignoringItems ignoredIDs: Set<UUID>) -> Bool {
        rawItems.contains { element in
            guard let item = element as? Object else { return false }
            let usesTag = (item["tags"] as? [Any] ?? []).contains {
                guard let tag = $0 as? String else { return false }
                return LibraryTag.isSameName(tag, name)
            }
            guard usesTag else { return false }
            // An unreadable record is retained even if it shares an id with a
            // readable one being removed.
            return !(Self.identifier(of: item).map(ignoredIDs.contains) ?? false)
                || Self.reencoded(item, as: LibraryItem.self) == nil
        }
    }

    /// Whether this version understands everything stored in the item, so that
    /// dropping it loses nothing it cannot show.
    static func isFullyUnderstood(_ rawItem: Object) -> Bool {
        guard let known = reencoded(rawItem, as: LibraryItem.self) else { return false }
        return hasSameStructure(rawItem, within: known)
    }

    private static func hasSameStructure(_ stored: Any, within known: Any) -> Bool {
        if let stored = stored as? Object {
            guard let known = known as? Object else { return false }
            return stored.allSatisfy { key, value in
                known[key].map { hasSameStructure(value, within: $0) } ?? false
            }
        }
        if let stored = stored as? [Any] {
            guard let known = known as? [Any], known.count == stored.count else { return false }
            return zip(stored, known).allSatisfy { hasSameStructure($0, within: $1) }
        }
        return isEqual(stored, known)
    }

    /// - Parameter carried: raw records that are not in this document but may
    ///   come back, such as a removed item restored by undo.
    func merging(_ updated: LibraryEnvelope, carried: [UUID: Object]) throws -> Object {
        let base: Object = raw.isEmpty ? [:] : try Self.encodedObject(envelope)
        return Self.scrubbed(try Self.mergeObject(
            raw: raw,
            base: base,
            updated: try Self.encodedObject(updated),
            shape: .envelope,
            carried: carried
        ))
    }

    static func serialized(_ object: Object) throws -> Data {
        // `data(withJSONObject:)` raises an Objective-C exception for an
        // invalid object, which would take the app down.
        guard JSONSerialization.isValidJSONObject(object) else { throw CocoaError(.fileWriteUnknown) }
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    static func encodedObject<Value: Encodable>(_ value: Value) throws -> Object {
        let data = try JSONEncoder().encode(value)
        guard let object = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw CocoaError(.fileWriteUnknown)
        }
        return object
    }

    private static func identifier(of element: Any) -> UUID? {
        ((element as? Object)?["id"] as? String).flatMap(UUID.init(uuidString:))
    }

    // MARK: - Privacy

    /// Reading cleans a few values that may hold private text (see
    /// `LibrarySourceDescriptor` and `ProcessingAttention`). An unchanged value
    /// keeps its stored form in the merge, so the same cleaning is applied to
    /// every write here. Unknown fields and unreadable records stay as they are.
    private static func scrubbed(_ library: Object) -> Object {
        var library = library
        library["items"] = scrubbedRecords(library["items"], as: LibraryItem.self) { item in
            for key in ["source", "thumbnail"] {
                if let address = item[key] as? String {
                    item[key] = LibrarySourceDescriptor(urlString: address)?.urlString ?? address
                } else if var keyed = item[key] as? Object, let address = keyed["urlString"] as? String {
                    keyed["urlString"] = LibrarySourceDescriptor(urlString: address)?.urlString ?? address
                    item[key] = keyed
                }
            }
            item["versions"] = scrubbedRecords(item["versions"], as: LibraryVersion.self) { version in
                guard var processing = version["processing"] as? Object,
                      var attention = processing["attention"] as? Object,
                      let data = try? serialized(attention),
                      let known = try? JSONDecoder().decode(ProcessingAttention.self, from: data) else { return }
                if attention["title"] is String { attention["title"] = known.title }
                if attention["summary"] is String { attention["summary"] = known.summary }
                processing["attention"] = attention
                version["processing"] = processing
            }
        }
        return library
    }

    private static func scrubbedRecords<Value: Codable>(
        _ stored: Any?,
        as type: Value.Type,
        scrub: (inout Object) -> Void
    ) -> Any? {
        guard let records = stored as? [Any] else { return stored }
        return records.map { element -> Any in
            guard let original = element as? Object else { return element }
            var cleaned = original
            scrub(&cleaned)
            guard !isEqual(original, cleaned), reencoded(original, as: type) != nil else { return element }
            return cleaned
        }
    }

    // MARK: - Merge

    /// Which arrays hold records with an id. Every other array is one value.
    private struct Shape {
        var records: [String: RecordShape] = [:]

        static let plain = Shape()
        static let envelope = Shape(records: [
            "tags": RecordShape(shape: .plain) { reencoded($0, as: LibraryTag.self) },
            "items": RecordShape(shape: item) { reencoded($0, as: LibraryItem.self) },
        ])
        static let item = Shape(records: [
            "versions": RecordShape(shape: version) { reencoded($0, as: LibraryVersion.self) },
        ])
        static let version = Shape(records: [
            "artifacts": RecordShape(shape: .plain) { reencoded($0, as: LibraryArtifact.self) },
        ])
    }

    private struct RecordShape {
        let shape: Shape
        /// The record as this version reads it, or nil when it cannot.
        let base: (Any) -> Object?
    }

    private static func reencoded<Value: Codable>(_ element: Any, as type: Value.Type) -> Object? {
        guard let object = element as? Object,
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let value = try? JSONDecoder().decode(type, from: data) else {
            return nil
        }
        return try? encodedObject(value)
    }

    private static func mergeObject(
        raw: Object,
        base: Object,
        updated: Object,
        shape: Shape,
        carried: [UUID: Object]
    ) throws -> Object {
        var result = raw
        for key in Set(base.keys).union(updated.keys) {
            guard let updatedValue = updated[key] else {
                result[key] = nil
                continue
            }
            if let baseValue = base[key], isEqual(baseValue, updatedValue) {
                // Not changed by the app: keep what is stored, including the
                // absence of a key that only has a default in memory.
                continue
            }
            if let recordShape = shape.records[key] {
                result[key] = try mergeRecords(
                    raw: raw[key] as? [Any] ?? [],
                    base: base[key] as? [Any] ?? [],
                    updated: updatedValue as? [Any] ?? [],
                    recordShape: recordShape,
                    carried: carried
                )
            } else if let rawObject = raw[key] as? Object,
                      let baseObject = base[key] as? Object,
                      let updatedObject = updatedValue as? Object {
                result[key] = try mergeObject(
                    raw: rawObject,
                    base: baseObject,
                    updated: updatedObject,
                    shape: .plain,
                    carried: [:]
                )
            } else {
                result[key] = updatedValue
            }
        }
        return result
    }

    private static func mergeRecords(
        raw: [Any],
        base: [Any],
        updated: [Any],
        recordShape: RecordShape,
        carried: [UUID: Object]
    ) throws -> [Any] {
        // The base holds the readable records in file order.
        let bases: [Object?] = raw.count == base.count
            ? base.map { $0 as? Object }
            : raw.map(recordShape.base)
        guard bases.compactMap({ $0 }).count == base.count else { throw CocoaError(.fileWriteUnknown) }

        var positionsByID: [UUID: [Int]] = [:]
        for (position, element) in raw.enumerated() where bases[position] != nil {
            if let id = identifier(of: element) {
                positionsByID[id, default: []].append(position)
            }
        }

        var merged: [(position: Int?, value: Any)] = []
        for element in updated {
            guard let updatedObject = element as? Object, let id = identifier(of: element) else {
                merged.append((nil, element))
                continue
            }
            var position: Int?
            var source: (raw: Object, base: Object)?
            if let first = positionsByID[id]?.first,
               let rawObject = raw[first] as? Object, let baseObject = bases[first] {
                positionsByID[id]?.removeFirst()
                position = first
                source = (rawObject, baseObject)
            } else if let carriedObject = carried[id], let baseObject = recordShape.base(carriedObject) {
                source = (carriedObject, baseObject)
            }
            guard let source else {
                merged.append((nil, updatedObject))
                continue
            }
            merged.append((position, try mergeObject(
                raw: source.raw,
                base: source.base,
                updated: updatedObject,
                shape: recordShape.shape,
                carried: [:]
            )))
        }

        guard bases.contains(where: { $0 == nil }) else { return merged.map(\.value) }

        // Put each unreadable record back behind the record it followed.
        var insertionIndex = 0
        for (position, element) in raw.enumerated() {
            if bases[position] == nil {
                merged.insert((position, element), at: insertionIndex)
                insertionIndex += 1
            } else if let index = merged.firstIndex(where: { $0.position == position }) {
                insertionIndex = index + 1
            }
        }
        return merged.map(\.value)
    }

    private static func isEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        if let lhs = lhs as? Object, let rhs = rhs as? Object {
            return lhs.count == rhs.count && lhs.allSatisfy { key, value in
                rhs[key].map { isEqual(value, $0) } ?? false
            }
        }
        if let lhs = lhs as? [Any], let rhs = rhs as? [Any] {
            return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { isEqual($0, $1) }
        }
        if let lhs = lhs as? String, let rhs = rhs as? String {
            // Compare code points: `==` treats composed and decomposed forms
            // of the same text as equal and would drop such an edit.
            return lhs.unicodeScalars.elementsEqual(rhs.unicodeScalars)
        }
        if let lhs = lhs as? NSNumber, let rhs = rhs as? NSNumber {
            return lhs == rhs
        }
        return lhs is NSNull && rhs is NSNull
    }
}
