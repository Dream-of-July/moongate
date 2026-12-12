import Foundation
import MoongateCore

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

    var lines: [String] { [primary] + (secondary.map { [$0] } ?? []) }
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
                secondary: lines.count > 1 ? lines[1] : nil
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
