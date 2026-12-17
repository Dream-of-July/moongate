import Foundation

/// Which lines of each cue of a subtitle file are the translation and which the
/// original, read from the subtitle document written with the file.
///
/// Without it a burned cue is told apart by script: a simplified-Chinese line is
/// the translation, anything else the original (`SubtitleLayout.burnedLines`). A
/// Japanese line written only in kanji (「転」, 「史上最長」) then reads as a
/// translation and is drawn at the translation's size, sometimes above the real
/// one. The document stores each cue's translation and original, so a file cue
/// that says exactly what its document cue says is laid out by those roles. Any
/// other cue (an external file, or one edited outside the app) keeps the script
/// rule.
public enum SubtitleCueRoles {
    public struct Lines: Sendable, Equatable {
        public var translation: [String]
        public var original: [String]

        public init(translation: [String], original: [String]) {
            self.translation = translation
            self.original = original
        }
    }

    /// For each of `fileCues`, its lines by role, or nil where the script rule
    /// stays. A file cue is the document cue that starts at the same millisecond
    /// (in order, for equal starts), as glosses are matched (`BurnOverlay`). Its
    /// lines must be the translation above the original, the translation alone,
    /// or the original alone, as the document has them (a correction where there
    /// is one). A document without a single translation (a source subtitle) has
    /// nothing to tell apart, and all its cues keep the script rule.
    public static func match(_ fileCues: [SubtitleCue], document: SubtitleDocument?) -> [Lines?] {
        let unmatched = [Lines?](repeating: nil, count: fileCues.count)
        guard let document,
              document.cues.contains(where: { !SubtitleLayout.splitLines($0.shownTranslation ?? "").isEmpty }) else {
            return unmatched
        }
        var byStart: [Int: [SubtitleDocument.Cue]] = [:]
        for (index, cue) in document.cues.enumerated() {
            byStart[SubtitleDocument.CueKey(index: index, start: cue.start).startMilliseconds, default: []].append(cue)
        }
        var seen: [Int: Int] = [:]
        return fileCues.map { fileCue in
            guard let start = srtTimeToSeconds(fileCue.start) else { return nil }
            let key = Int((start * 1000).rounded())
            let occurrence = seen[key, default: 0]
            seen[key] = occurrence + 1
            guard let candidates = byStart[key], occurrence < candidates.count else { return nil }
            return lines(SubtitleLayout.splitLines(fileCue.text), of: candidates[occurrence])
        }
    }

    /// `fileLines` by role when they are what `cue` shows; nil otherwise. When the
    /// translation and the original read the same, a single line is the translation.
    static func lines(_ fileLines: [String], of cue: SubtitleDocument.Cue) -> Lines? {
        guard !fileLines.isEmpty else { return nil }
        let translation = SubtitleLayout.splitLines(cue.shownTranslation ?? "")
        let original = SubtitleLayout.splitLines(cue.shownOriginal)
        if !translation.isEmpty, !original.isEmpty, fileLines == translation + original {
            return Lines(translation: translation, original: original)
        }
        if !translation.isEmpty, fileLines == translation {
            return Lines(translation: translation, original: [])
        }
        if fileLines == original {
            return Lines(translation: [], original: original)
        }
        return nil
    }

    /// `roles` after glosses were written into the translations of `cues`
    /// (`BurnOverlay.applyingGlosses`, which replaces the leading translation
    /// lines and keeps the rest). A changed cue keeps its original lines at the
    /// end; anything else falls back to the script rule.
    static func afterGlosses(_ roles: [Lines?], before: [SubtitleCue], after: [SubtitleCue]) -> [Lines?] {
        guard roles.count == before.count, before.count == after.count else {
            return [Lines?](repeating: nil, count: after.count)
        }
        return roles.indices.map { index in
            guard var role = roles[index] else { return nil }
            guard before[index].text != after[index].text else { return role }
            let lines = SubtitleLayout.splitLines(after[index].text)
            guard lines.count > role.original.count,
                  Array(lines.suffix(role.original.count)) == role.original else { return nil }
            role.translation = Array(lines.dropLast(role.original.count))
            return role
        }
    }
}
