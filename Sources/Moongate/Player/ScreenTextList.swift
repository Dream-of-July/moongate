import Foundation
import MoongateCore

/// A row of the screen text list: its place in the document. Ids from the
/// file may repeat, so rows are told apart by position.
enum ScreenTextRowID: Hashable, Sendable {
    case item(Int)
    case gloss(Int)
}

/// One on-screen text as the list shows it.
struct ScreenTextItemRow: Identifiable, Equatable {
    let id: ScreenTextRowID
    let itemID: String
    let start: Double
    let time: String
    let original: String
    /// Empty when the text has no translation.
    let translation: String
    /// The row's switch: the translation is meant to be shown.
    let isOn: Bool
    /// The translation is on the picture.
    let isDrawn: Bool
    /// Why it is not on the picture, as a string table key; nil when it is.
    let whyKey: String?
    /// The person changed this item.
    let isEdited: Bool
}

/// One term gloss as the list shows it.
struct ScreenTextGlossRow: Identifiable, Equatable {
    enum State: Equatable {
        /// May appear in the subtitles.
        case shown
        /// The person took it out.
        case removed
        /// Not checked against a source: never shown.
        case unverified
    }

    let id: ScreenTextRowID
    let glossID: String
    /// Where the term is first said.
    let start: Double
    let time: String
    let term: String
    let gloss: String
    /// The first source that is a web address.
    let source: URL?
    let state: State
}

/// The screen text list: what is listed, in which order, and how each row
/// reads. Pure, so the panel's logic is tested without a window.
struct ScreenTextList: Equatable {
    var items: [ScreenTextItemRow]
    var glosses: [ScreenTextGlossRow]

    var isEmpty: Bool { items.isEmpty && glosses.isEmpty }

    static let empty = ScreenTextList(items: [], glosses: [])

    /// The inspector offers the list only for a video that has something of
    /// the kind: a document with at least one text or one gloss.
    static func isAvailable(_ document: ScreenTextDocument?) -> Bool {
        guard let document else { return false }
        return !document.items.isEmpty || !document.glosses.isEmpty
    }

    /// The rows by time. By default only what is shown and what the person
    /// touched; `showsAll` lists everything that was recognised. `planned`
    /// are the items as the player's placement left them (see
    /// `PlaybackSession.plannedScreenItems`); without them the document's own
    /// decisions are used.
    static func make(
        document: ScreenTextDocument?,
        planned: [ScreenTextDocument.Item] = [],
        showsAll: Bool
    ) -> ScreenTextList {
        guard let document else { return .empty }
        // A plan for another document says nothing about this one.
        let plan = planned.count == document.items.count
            && zip(planned, document.items).allSatisfy({ $0.id == $1.id }) ? planned : nil

        let items = document.items.enumerated().compactMap { index, item -> ScreenTextItemRow? in
            let translation = ScreenTextEdit.displayLine(item.translation ?? "")
            let isOn = isWanted(item)
            guard showsAll || isOn || item.reason == .userHidden || item.userEdited else { return nil }
            let outcome = plan?[index] ?? item
            let isDrawn = isOn && outcome.isShown && !translation.isEmpty
            return ScreenTextItemRow(
                id: .item(index),
                itemID: item.id,
                start: item.start.isFinite ? max(0, item.start) : 0,
                time: Transcript.timeLabel(item.start),
                original: ScreenTextEdit.displayLine(item.original),
                translation: translation,
                isOn: isOn,
                isDrawn: isDrawn,
                whyKey: isDrawn ? nil : whyKey(item: item, outcome: outcome, hasTranslation: !translation.isEmpty),
                isEdited: item.userEdited
            )
        }

        let glosses = document.glosses.enumerated().compactMap { index, gloss -> ScreenTextGlossRow? in
            var kept = gloss
            kept.userRemoved = false
            let state: ScreenTextGlossRow.State = PlayerGlosses.shown([kept]).isEmpty
                ? .unverified : gloss.userRemoved ? .removed : .shown
            guard showsAll || state != .unverified else { return nil }
            let start = max(0, Double(gloss.cueKey.startMilliseconds) / 1000)
            return ScreenTextGlossRow(
                id: .gloss(index),
                glossID: gloss.id,
                start: start,
                time: Transcript.timeLabel(start),
                term: ScreenTextEdit.displayLine(gloss.term),
                gloss: ScreenTextEdit.displayLine(gloss.gloss),
                source: ScreenTextEdit.sourceURL(of: gloss),
                state: state
            )
        }

        return ScreenTextList(
            items: stableSorted(items, by: \.start),
            glosses: stableSorted(glosses, by: \.start)
        )
    }

    /// Not hidden by a filter, the model or the person: shown, or left out
    /// only by the placement (no room, too many, too much to read in the
    /// time), which it decides again each time.
    static func isWanted(_ item: ScreenTextDocument.Item) -> Bool {
        ScreenTextPlacement.isWanted(item)
    }

    private static func whyKey(
        item: ScreenTextDocument.Item, outcome: ScreenTextDocument.Item, hasTranslation: Bool
    ) -> String {
        guard isWanted(item) else {
            // Hidden with a reason for showing (a decision a later version
            // wrote): there is nothing truer to say than "not shown".
            let showing: Set<ScreenTextDocument.Reason> = [.important, .userShown]
            return showing.contains(item.reason) ? L.ScreenText.whyUnknown : ScreenTextReasonLabel.key(for: item.reason)
        }
        guard hasTranslation else { return L.ScreenText.whyNoTranslation }
        // Wanted, yet not placed: the placement's reason.
        return ScreenTextReasonLabel.key(for: outcome.isShown ? item.reason : outcome.reason)
    }

    private static func stableSorted<Row>(_ rows: [Row], by start: KeyPath<Row, Double>) -> [Row] {
        rows.enumerated()
            .sorted { $0.element[keyPath: start] != $1.element[keyPath: start]
                ? $0.element[keyPath: start] < $1.element[keyPath: start] : $0.offset < $1.offset }
            .map(\.element)
    }
}

/// A layer of the picture that is switched off in the player while the video
/// has something for it: the list's rows say what is meant to be shown, and
/// the list says once, above them, that the layer itself is off.
enum ScreenTextLayerNotice: Hashable, CaseIterable {
    case screenText
    case glosses

    /// The layer's name, as a string table key.
    var nameKey: String { self == .screenText ? L.Subtitles.screenTextLayer : L.Subtitles.glossLayer }

    /// `has…`: the video has something the layer would draw
    /// (`PlaybackSession.hasScreenText`, `hasGlosses`).
    static func notices(
        hasScreenText: Bool, showsScreenText: Bool, hasGlosses: Bool, showsGlosses: Bool
    ) -> [ScreenTextLayerNotice] {
        (hasScreenText && !showsScreenText ? [.screenText] : []) + (hasGlosses && !showsGlosses ? [.glosses] : [])
    }
}

/// Why a text is shown or not, in plain words.
enum ScreenTextReasonLabel {
    /// Every reason this build knows, the model's `notSelected` included.
    static let keys: [ScreenTextDocument.Reason: String] = [
        .important: L.ScreenText.whyImportant,
        .decorative: L.ScreenText.whyDecorative,
        .duplicateOfSpeech: L.ScreenText.whyDuplicateOfSpeech,
        .watermark: L.ScreenText.whyWatermark,
        .tooShort: L.ScreenText.whyTooShort,
        .tooSmall: L.ScreenText.whyTooSmall,
        .notWords: L.ScreenText.whyNotWords,
        .moving: L.ScreenText.whyMoving,
        .noRoom: L.ScreenText.whyNoRoom,
        .alreadyTargetLanguage: L.ScreenText.whyAlreadyTargetLanguage,
        .userHidden: L.ScreenText.whyUserHidden,
        .userShown: L.ScreenText.whyUserShown,
        .capExceeded: L.ScreenText.whyCapExceeded,
        .notSelected: L.ScreenText.whyNotSelected,
    ]

    /// The string table key for `reason`; a reason a later version wrote
    /// reads "not shown".
    static func key(for reason: ScreenTextDocument.Reason) -> String {
        keys[reason] ?? L.ScreenText.whyUnknown
    }
}

/// The translation of one row while it is being edited.
struct ScreenTextEditDraft: Equatable {
    let row: ScreenTextRowID
    let itemID: String
    /// The translation when the editor opened.
    let translation: String
    /// The editor was opened by turning on a text that had no translation:
    /// saving one also shows it.
    var showsAfterSave = false
}

/// What ends an open editor, and what becomes of its text. Return saves and
/// an emptied field hides the text; leaving the field keeps what was typed,
/// but never hides anything; Esc is handled by the editor and saves nothing.
enum ScreenTextEditorEnd: Equatable {
    case submit
    case leave

    func edit(for draft: ScreenTextEditDraft, text: String) -> ScreenTextEdit? {
        let typed = ScreenTextEdit.normalisedTranslation(text)
        if typed.isEmpty {
            // Nothing to hide when there was no translation to begin with.
            guard self == .submit, !draft.translation.isEmpty else { return nil }
            return .setItemTranslation(id: draft.itemID, text: "", show: false)
        }
        guard typed != draft.translation || draft.showsAfterSave else { return nil }
        return .setItemTranslation(id: draft.itemID, text: typed, show: draft.showsAfterSave)
    }
}
