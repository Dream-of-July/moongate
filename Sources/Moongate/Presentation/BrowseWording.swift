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

    @MainActor
    static func subtitleOutcome(_ configuration: LibraryProcessingConfiguration?, localizer: Localizer) -> String? {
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
        return outcome
    }
}

/// What VoiceOver says about a video and about the activity button. Covers
/// are drawn by SwiftUI inside an AppKit grid, so the grid's items carry
/// these themselves.
enum BrowseAccessibility {
    static func coverLabel(_ card: ItemCard) -> String { card.title }

    /// Where the video stands, how far a task has got, and whether it is pinned.
    @MainActor
    static func coverValue(_ card: ItemCard, localizer: Localizer) -> String {
        var parts = [card.failure?.message ?? card.status.text]
        if let activity = card.activity {
            if let progress = activity.shownProgress, !activity.isPaused {
                parts.append(percent(progress))
            }
            parts.append(activity.detail)
        }
        if card.failure == nil, let note = card.note { parts.append(note) }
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

    static func percent(_ fraction: Double) -> String {
        "\(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
    }
}
