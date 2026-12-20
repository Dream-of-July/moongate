import Foundation
import MoongateCore

/// Words the main window and its inspector share, in the agreed terms:
/// 字幕压进画面, 字幕文件, 本机识别, 云端识别, 下载组件.
enum BrowseWording {
    /// How a video's subtitles came out, as the inspector names it.
    static func subtitleOutcomeKey(_ mode: ChineseSubtitleMode) -> String {
        switch mode {
        case .off: return L.Library.subtitleOutcomeNone
        case .burnOriginal: return L.Library.subtitleOutcomeBurnOriginal
        case .srtOnly: return L.Library.subtitleOutcomeTranslatedFile
        case .burnIn: return L.Library.subtitleOutcomeBurnTranslation
        }
    }

    /// `namesLyrics`: false where a row of its own already says the lyrics were used.
    @MainActor
    static func subtitleOutcome(
        _ configuration: LibraryProcessingConfiguration?, namesLyrics: Bool = true, localizer: Localizer
    ) -> String? {
        guard let raw = configuration?.subtitleMode, let mode = ChineseSubtitleMode(rawValue: raw) else { return nil }
        // No subtitle processing, yet a subtitle source: the original-language subtitle file.
        if mode == .off, configuration?.subtitleSource?.isEmpty == false {
            return localizer.t(L.Files.subtitleOutcomeOriginalFile)
        }
        let outcome = localizer.t(subtitleOutcomeKey(mode))
        // The translation is the video's own subtitle, not an AI translation.
        if configuration?.usesPlatformTranslation == true, mode.requiresTranslation {
            return outcome + " · " + localizer.t(L.PlatformSubtitles.sourceLabel)
        }
        // The translation was checked against the song's public lyrics.
        if namesLyrics, configuration?.usedLyricsReference == true, mode.requiresTranslation {
            return outcome + " · " + localizer.t(L.Lyrics.sourceLabel)
        }
        return outcome
    }
}

/// The line under the library's title. The title already says where you
/// are, so the line says only what is not on screen otherwise: how many are
/// selected, or how many a search found. Most of the time it is empty.
enum LibrarySubtitleWording {
    @MainActor
    static func subtitle(selectionCount: Int, isSearching: Bool, resultCount: Int, localizer: Localizer) -> String {
        if selectionCount > 1 { return localizer.t(L.Library.selectedCount, selectionCount) }
        return isSearching ? localizer.t(L.Library.itemCount, resultCount) : ""
    }
}

/// How the inspector names a translation that was checked against public lyrics.
enum LyricsReferenceWording {
    /// "参考了公开歌词 · 改了 N 句", and on a line of its own "参考的歌词版本可能不同"
    /// when the lyrics' length is far from the video's. Without the record (the
    /// file could not be read) only the source.
    @MainActor
    static func inspectorLine(_ reference: SubtitleDocument.LyricsReference?, localizer: Localizer) -> String {
        guard let reference else { return localizer.t(L.Lyrics.sourceLabel) }
        let line = localizer.t(L.Lyrics.inspectorChanged, reference.changedCueCount)
        return reference.versionMismatch ? line + "\n" + localizer.t(L.Lyrics.versionMayDiffer) : line
    }
}

/// What VoiceOver says about a video and about the activity button. Covers
/// are drawn by SwiftUI inside an AppKit grid, so the grid's items carry
/// these themselves.
enum BrowseAccessibility {
    static func coverLabel(_ card: ItemCard) -> String { card.title }

    /// Where the video stands, how far a task has got, and whether it is pinned.
    /// It follows the line under the cover: a finished video says its site and
    /// date, any other one its status word, then what went wrong.
    @MainActor
    static func coverValue(_ card: ItemCard, localizer: Localizer) -> String {
        var parts: [String]
        if card.status.isComplete {
            let date = card.addedAt.formatted(date: .abbreviated, time: .omitted)
            parts = [card.site, date]
        } else {
            parts = [card.status.text]
        }
        if let message = card.failure?.message { parts.append(message) }
        if let activity = card.activity {
            if let progress = activity.shownProgress, !activity.isPaused {
                parts.append(percent(progress))
            }
            parts.append(activity.detail)
        }
        // A finished video's note is in the inspector, as on screen; a waiting one's is read.
        if card.failure == nil, !card.status.isComplete, let note = card.note { parts.append(note) }
        if card.showsWatchedProgress, let watched = card.watched {
            parts.append(localizer.t(
                L.Library.watchedProgress,
                Transcript.timeLabel(watched.seconds), Transcript.timeLabel(watched.duration)
            ))
        }
        if card.isPinned { parts.append(localizer.t(L.Library.alreadyPinned)) }
        var seen = Set<String>()
        return parts
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .joined(separator: ", ")
    }

    /// The count of running tasks and, when it is known, how far they are
    /// together. Empty while nothing runs.
    @MainActor
    static func activityValue(running: Int, progress: Double?, localizer: Localizer) -> String {
        guard running > 0 else { return "" }
        let count = localizer.t(L.Library.activityRunning, running)
        guard let progress else { return count }
        return "\(count), \(percent(progress))"
    }

    /// The same description is used for hover Help and VoiceOver.
    @MainActor
    static func activityValue(_ badge: ToolbarTaskBadge, localizer: Localizer) -> String {
        var parts: [String] = []
        if badge.running > 0 {
            parts.append(activityValue(running: badge.running, progress: badge.progress, localizer: localizer))
        }
        if badge.paused > 0 { parts.append(localizer.t(L.Library.activityPaused, badge.paused)) }
        if badge.waiting > 0 { parts.append(localizer.t(L.Library.activityWaiting, badge.waiting)) }
        return parts.joined(separator: ", ")
    }

    static func percent(_ fraction: Double) -> String {
        "\(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
    }
}
