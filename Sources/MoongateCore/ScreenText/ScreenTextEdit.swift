import Foundation

/// One change the person makes to the on-screen translations or the term
/// glosses of a video, in the player's list.
///
/// Items and glosses are found by their id. Ids come from a file; should one
/// repeat, every record that carries it changes together.
public enum ScreenTextEdit: Sendable, Equatable {
    /// Show or hide the translation of one on-screen text.
    case setItemShown(id: String, shown: Bool)
    /// Replace an item's translation. `show` also turns the item on: the
    /// person typed a translation for a text that had none in order to see it.
    case setItemTranslation(id: String, text: String, show: Bool)
    /// Take a term's explanation out of the subtitles, or put it back.
    case setGlossRemoved(id: String, removed: Bool)

    /// `document` after the edit; nil when the edit changes nothing (the
    /// record is gone, or already is what was asked for).
    public func applied(to document: ScreenTextDocument) -> ScreenTextDocument? {
        switch self {
        case .setItemShown(let id, let shown):
            return document.settingItem(id, shown: shown)
        case .setItemTranslation(let id, let text, let show):
            guard let translated = document.settingTranslation(ofItem: id, to: text) else {
                return show ? document.settingItem(id, shown: true) : nil
            }
            guard show else { return translated }
            return translated.settingItem(id, shown: true) ?? translated
        case .setGlossRemoved(let id, let removed):
            return document.settingGloss(id, removed: removed)
        }
    }

    // MARK: Text from the person, the model and the web

    /// As long as a translation the model may give.
    public static let maximumTranslationLength = ScreenTextSelector.maximumTranslationLength
    /// What a list shows of one stored text.
    public static let maximumDisplayLength = 200
    public static let maximumSourceLength = 2048

    /// A translation as it is stored: one line of printable characters, runs
    /// of white space as one space, at most `maximumTranslationLength`
    /// characters. Empty when nothing printable is left.
    public static func normalisedTranslation(_ raw: String) -> String {
        ScreenTextSelector.sanitisedTranslation(raw)
    }

    /// A stored text (recognised, from the model or from the web) as a list
    /// may show it: one line of printable characters, not endlessly long.
    public static func displayLine(_ raw: String, limit: Int = maximumDisplayLength) -> String {
        ScreenTextSelector.flattened(raw, limit: max(0, limit))
    }

    /// The first source of `gloss` that is a web address: `http` or `https`
    /// with a host, and nothing else. The sources come from a model's answer.
    public static func sourceURL(of gloss: ScreenTextDocument.Gloss) -> URL? {
        gloss.sources.lazy.compactMap(webURL).first
    }

    /// `raw` as a web address, or nil for anything else (a file, a script, an
    /// app link, an address with a control character or white space in it).
    public static func webURL(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= maximumSourceLength,
              !text.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.value < 0x20 || $0.value == 0x7F }),
              let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = components.url else { return nil }
        return url
    }
}

extension ScreenTextDocument {
    /// Shows or hides the translation of item `id` as the person asked:
    /// `userShown` or `userHidden`, and `userEdited`. An item without a
    /// translation cannot be shown (there is nothing to draw). Nil when
    /// nothing changes.
    public func settingItem(_ id: String, shown: Bool) -> ScreenTextDocument? {
        changingItems(id) { item in
            if shown {
                guard !ScreenTextEdit.normalisedTranslation(item.translation ?? "").isEmpty else { return }
                // Already shown, whoever decided it: nothing to record.
                guard !item.isShown else { return }
                item.decision = .shown
                item.reason = .userShown
            } else {
                guard item.isShown || item.reason != .userHidden else { return }
                item.decision = .hidden
                item.reason = .userHidden
            }
            item.userEdited = true
        }
    }

    /// Replaces the translation of item `id` with `text`, normalised (see
    /// `ScreenTextEdit.normalisedTranslation`). An emptied translation hides
    /// the item and keeps the text it had, so showing it again brings the
    /// text back. Nil when nothing changes.
    public func settingTranslation(ofItem id: String, to text: String) -> ScreenTextDocument? {
        let translation = ScreenTextEdit.normalisedTranslation(text)
        guard !translation.isEmpty else { return settingItem(id, shown: false) }
        return changingItems(id) { item in
            guard item.translation != translation else { return }
            item.translation = translation
            item.userEdited = true
        }
    }

    /// Removes the gloss `id` from the subtitles, or puts it back. Nil when
    /// nothing changes.
    public func settingGloss(_ id: String, removed: Bool) -> ScreenTextDocument? {
        var result = self
        var changed = false
        for index in result.glosses.indices where result.glosses[index].id == id {
            guard result.glosses[index].userRemoved != removed else { continue }
            result.glosses[index].userRemoved = removed
            changed = true
        }
        return changed ? result : nil
    }

    /// The person changed something that is still in the document: an item
    /// they showed, hid or retranslated, or a gloss they took out. A gloss
    /// put back leaves no trace, and reads as produced again.
    public var hasUserEdits: Bool {
        items.contains(where: \.userEdited) || glosses.contains(where: \.userRemoved)
    }

    private func changingItems(_ id: String, _ change: (inout Item) -> Void) -> ScreenTextDocument? {
        var result = self
        var changed = false
        for index in result.items.indices where result.items[index].id == id {
            let before = result.items[index]
            change(&result.items[index])
            if result.items[index] != before { changed = true }
        }
        return changed ? result : nil
    }
}

/// Saving an edited screen text document: the file, then the record.
public enum ScreenTextEditSave {
    /// Writes `document` over its file in one step (a reader sees the old
    /// file or the new one, never half of it). Everything in the file this
    /// build does not understand is kept, see `ScreenTextDocument.encodedData`.
    public static func write(
        _ document: ScreenTextDocument,
        to url: URL,
        write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) throws {
        try write(try document.encodedData(), url)
    }

    /// When the screen text file at `url` was last written, if it carries
    /// edits by the person; nil when it is as produced or cannot be read. A
    /// burned video made before this date lacks those edits, whatever becomes
    /// of the subtitle corrections (`SubtitleRevisionMark.revisedAt`).
    public static func outstandingEditDate(
        at url: URL,
        load: (URL) -> ScreenTextDocument? = ScreenTextDocument.load(from:),
        modificationDate: (URL) -> Date? = SubtitleDocument.modificationDate
    ) -> Date? {
        guard let date = modificationDate(url), let document = load(url), document.hasUserEdits else { return nil }
        return date
    }

    /// `item` after the screen text of version `versionID` was saved at
    /// `now`: a burned video made before then is marked as lacking the latest
    /// changes (`SubtitleRevisionMark.burnIsStale`). Nil when the version is gone.
    public static func record(
        in item: LibraryItem,
        versionID: UUID,
        at now: Date = Date()
    ) -> LibraryItem? {
        SubtitleRevisionMark.recordingScreenTextEdit(in: item, versionID: versionID, at: now)
    }
}
