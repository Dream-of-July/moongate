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
    /// The person corrected this cue (M3c).
    var isRevised = false

    var lines: [String] { [primary] + (secondary.map { [$0] } ?? []) }
}

/// The fields of one cue while it is being corrected.
struct TranscriptEditDraft: Equatable {
    let row: Int
    let key: SubtitleDocument.CueKey
    /// nil when the cue has no translation (the translator kept the original).
    var translation: String?
    /// nil when the cue has no original to show beside its translation.
    var original: String?

    /// The cue's text as shown now, corrections included.
    init?(document: SubtitleDocument?, row: Int) {
        guard let document, let key = document.key(at: row) else { return nil }
        let cue = document.cues[row]
        self.row = row
        self.key = key
        translation = cue.shownTranslation
        original = cue.translation == nil || !cue.original.isEmpty ? cue.shownOriginal : nil
    }

    var change: SubtitleRevisionChange {
        .edit(key, original: original, translation: translation)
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
                isRevised: cue.isRevised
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

    /// The row to scroll to when the current cue changes, if any.
    func scrollTarget(current: Int?, visible: [TranscriptRow]) -> Int? {
        guard isFollowing, let current, visible.contains(where: { $0.id == current }) else { return nil }
        return current
    }

    func showsReturnButton(current: Int?, visible: [TranscriptRow]) -> Bool {
        guard !isFollowing, let current else { return false }
        return visible.contains { $0.id == current }
    }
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
