import AppKit
import Foundation
import MoongateCore
import SwiftUI

/// One cue as the transcript lists it.
struct TranscriptRow: Identifiable, Equatable {
    /// The cue's index in the document.
    let id: Int
    let start: Double
    let time: String
    /// The upper line: the translation, or the only language shown.
    let primary: String
    /// The original under a translation, when both are shown.
    let secondary: String?
    /// The person corrected this cue (M3c). Putting back the text before a lyrics
    /// correction, and nothing else, does not count: the line reads as recognized.
    var isRevised = false
    /// The cue has a correction to revert (还原), shown as edited or not.
    var hasRevision = false
    /// The original line was taken from the song's public lyrics (参考公开歌词).
    var isFromLyrics = false

    var lines: [String] { [primary] + (secondary.map { [$0] } ?? []) }
}

/// The fields of one cue while it is being corrected.
struct TranscriptEditDraft: Equatable {
    let id = UUID()
    let row: Int
    let key: SubtitleDocument.CueKey
    let scope: TranscriptFileReads.DraftScope?
    private let baseline: SubtitleDocument.Cue

    func isCurrent(in document: SubtitleDocument?, scope: TranscriptFileReads.DraftScope?) -> Bool {
        guard self.scope == scope, let document, document.key(at: row) == key else { return false }
        return document.cues[row] == baseline
    }

    /// nil when the cue has no translation (the translator kept the original).
    var translation: String?
    /// nil when the cue has no original to show beside its translation.
    var original: String?

    /// The cue's text as shown now, corrections included.
    init?(document: SubtitleDocument?, row: Int, scope: TranscriptFileReads.DraftScope? = nil) {
        guard let document, let key = document.key(at: row) else { return nil }
        let cue = document.cues[row]
        self.row = row
        self.key = key
        self.scope = scope
        baseline = cue
        translation = cue.shownTranslation
        original = cue.translation == nil || !cue.original.isEmpty ? cue.shownOriginal : nil
    }

    /// Set when Return found an emptied field: the editor stays open and says why.
    var showsBlankHint = false

    var change: SubtitleRevisionChange {
        .edit(key, original: original, translation: translation)
    }

    /// A field was emptied. Blank is never saved: it would read as "no
    /// correction" and quietly undo an earlier one.
    var hasBlankField: Bool {
        SubtitleRevisionSave.isBlank(translation) || SubtitleRevisionSave.isBlank(original)
    }
}

/// What ends an open editor, and what becomes of its text. Like a rename in
/// Finder, leaving the field keeps what was typed; only Esc in the field
/// throws it away.
enum TranscriptEditorEnd: Equatable {
    /// Return in the field.
    case submit
    /// Focus went elsewhere: another row, the video, another window.
    case leave

    enum Outcome: Equatable {
        case save(SubtitleRevisionChange)
        /// Return on an emptied field: stay open with the hint.
        case keepOpen(TranscriptEditDraft)
        /// Left with an emptied field: nothing is saved, earlier corrections stay.
        case discard
    }

    func outcome(for draft: TranscriptEditDraft) -> Outcome {
        guard draft.hasBlankField else { return .save(draft.change) }
        switch self {
        case .submit:
            var kept = draft
            kept.showsBlankHint = true
            return .keepOpen(kept)
        case .leave:
            return .discard
        }
    }

    /// Opening `row` for editing while `existing` is open: the same row keeps
    /// what was typed; another row first ends the open one as a leave.
    static func opening(
        row: Int,
        in document: SubtitleDocument?,
        over existing: TranscriptEditDraft?,
        scope: TranscriptFileReads.DraftScope? = nil
    ) -> (ended: Outcome?, draft: TranscriptEditDraft?) {
        let current = existing.flatMap { $0.isCurrent(in: document, scope: scope) ? $0 : nil }
        if let current, current.row == row { return (nil, current) }
        return (current.map { TranscriptEditorEnd.leave.outcome(for: $0) },
                TranscriptEditDraft(document: document, row: row, scope: scope))
    }
}

/// The transcript's rows, search and copy. Pure, so the inspector's logic is
/// tested without a window.
enum Transcript {
    /// The rows in `mode`. With soft subtitles off the transcript still lists
    /// everything there is.
    static func rows(_ document: SubtitleDocument?, mode: SubtitleDisplayMode) -> [TranscriptRow] {
        guard let document else { return [] }
        let shown: SubtitleDisplayMode = mode == .off ? .bilingual : mode
        return document.cues.enumerated().compactMap { index, cue in
            let text = shown.text(for: cue)
            let lines = [text.translation, text.original].compactMap { $0 }.filter { !$0.isEmpty }
            guard let primary = lines.first else { return nil }
            return TranscriptRow(
                id: index,
                start: cue.start,
                time: timeLabel(cue.start),
                primary: primary,
                secondary: lines.count > 1 ? lines[1] : nil,
                isRevised: cue.isRevised && !cue.isRestoredFromLyrics,
                hasRevision: cue.isRevised,
                isFromLyrics: cue.isFromLyrics
            )
        }
    }

    /// Rows whose shown text contains `query`, ignoring case and accents.
    static func filter(_ rows: [TranscriptRow], query: String) -> [TranscriptRow] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        return rows.filter { row in
            row.lines.contains { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    /// Text for the pasteboard: one cue per line, or a blank line between
    /// cues that have two lines each.
    static func copyText(_ rows: [TranscriptRow]) -> String {
        let separator = rows.contains { $0.secondary != nil } ? "\n\n" : "\n"
        return rows.map { $0.lines.joined(separator: "\n") }.joined(separator: separator)
    }

    /// The change that puts a line back as it read before `change`, for
    /// Undo. nil when `change` is no correction of a line that is there, or
    /// changes nothing it shows.
    static func undoing(_ change: SubtitleRevisionChange, in document: SubtitleDocument?) -> SubtitleRevisionChange? {
        guard case .edit(let key, let original, let translation) = change,
              let document, let index = document.index(of: key) else { return nil }
        let cue = document.cues[index]
        func same(_ typed: String?, _ shown: String?) -> Bool {
            guard let typed else { return true }
            return typed.trimmingCharacters(in: .whitespacesAndNewlines)
                == (shown ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if same(original, cue.shownOriginal), cue.translation == nil || same(translation, cue.shownTranslation) {
            return nil
        }
        guard let previous = cue.revision else { return .restore(key) }
        return .edit(key, original: previous.original ?? cue.original, translation: previous.translation ?? cue.translation)
    }

    /// A row's marks on one line: "已修改 · 歌词".
    static func marks(edited: String?, fromLyrics: String?) -> String {
        [edited, fromLyrics].compactMap { $0 }.joined(separator: " · ")
    }

    /// "1:05", or "1:02:05" past an hour.
    static func timeLabel(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds)) : 0
        let hours = total / 3600
        let minutes = total / 60 % 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

/// Whether the list keeps the current cue in view. Scrolling by hand stops
/// it until the person asks to go back or picks a cue.
struct TranscriptFollow: Equatable {
    private(set) var isFollowing = true

    mutating func userScrolled() { isFollowing = false }
    mutating func resume() { isFollowing = true }

    /// The row to scroll to when the current cue changes, if any. None while
    /// a line is being corrected: scrolling would carry its field away.
    func scrollTarget(current: Int?, visible: [TranscriptRow], isEditing: Bool = false) -> Int? {
        guard isFollowing, !isEditing, let current, visible.contains(where: { $0.id == current }) else { return nil }
        return current
    }

    func showsReturnButton(current: Int?, visible: [TranscriptRow]) -> Bool {
        guard !isFollowing, let current else { return false }
        return visible.contains { $0.id == current }
    }

    /// The current line was scrolled off the top, so going back to it goes
    /// up. Below, or not known, it goes down.
    static func currentIsAbove(current: Int?, shown: Set<Int>) -> Bool {
        guard let current, let first = shown.min() else { return false }
        return current < first
    }
}

/// The rows a list has on screen, as they appear and go. A reference, so a
/// scroll does not redraw the list that holds it.
@MainActor
final class TranscriptShownRows {
    private(set) var ids: Set<Int> = []

    func appeared(_ id: Int) { ids.insert(id) }
    func disappeared(_ id: Int) { ids.remove(id) }
}

/// How the transcript answers the person, kept pure for tests.
enum TranscriptInteraction {
    /// What Esc does in the search field.
    enum Escape: Equatable {
        /// Empty the query; the field keeps focus.
        case clearQuery
        /// Nothing to clear: give up focus, so the next Esc reaches the page
        /// (which goes back to the library).
        case leaveField
    }

    static func escape(query: String) -> Escape {
        query.isEmpty ? .leaveField : .clearQuery
    }

    /// A plain click on a row plays from it, even when the row is already
    /// selected (selection then does not change, so the selection handler
    /// alone would miss it). ⌘- and ⇧-clicks only extend the selection.
    static func clickPlays(modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.intersection([.command, .shift]).isEmpty
    }

    /// The scroll that keeps the current cue in view. None with Reduce Motion:
    /// the list jumps instead of gliding at every cue.
    static func scrollAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.25)
    }
}
