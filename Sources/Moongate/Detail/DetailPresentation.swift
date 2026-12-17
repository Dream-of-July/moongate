import Foundation
import MoongateCore
import MoongateRemoteHost

/// What takes the main button's place on a video's page. There is one main
/// thing to do on the page; everything else is in the round buttons and "…".
enum DetailMainAction: Equatable {
    /// Play, or go on where it was left. `problem`: the subtitles did not
    /// finish, yet the video plays (a partial success).
    case play(problem: String?)
    /// A task is working on it: its progress and its steps. Pause and Cancel are in "…".
    case progress
    /// The task is paused: its progress, and Resume as the main button, so
    /// the way on is not hidden in "…".
    case paused
    /// The task asks which subtitle to use.
    case subtitleQuestion
    /// One sentence and the one fix, when there is one.
    case problem(message: String, fix: LibraryWorkspaceModel.ItemAction?)
    /// Its video file is not where the library expects it.
    case missingFile
    /// Waiting (not started, waiting for a slot): what it waits for, and Start
    /// when starting is the way on.
    case waiting(LibraryStatusLine, text: String, start: LibraryWorkspaceModel.ItemAction?)
    /// Anything else the card's one action is, such as Download Again.
    case action(LibraryWorkspaceModel.ItemAction)
    case none

    /// Decided from the same card, action and question as the grid and the
    /// inspector, so the three never disagree.
    static func decide(
        card: ItemCard, primary: LibraryWorkspaceModel.ItemAction?, asksSubtitleChoice: Bool
    ) -> DetailMainAction {
        // A finished video whose burned-in copy is being made still plays:
        // the export's progress shows above Play instead of replacing it.
        if card.activity != nil, primary != .play { return primary == .resume ? .paused : .progress }
        if asksSubtitleChoice { return .subtitleQuestion }
        if primary == .play { return .play(problem: card.failure?.message) }
        switch InspectorStatusRow.make(card: card, action: primary, asksForSubtitleChoice: false) {
        case .problem(_, let message, let fix):
            return .problem(message: message, fix: fix)
        case .progress(let status, let text):
            let start = primary.flatMap { action -> LibraryWorkspaceModel.ItemAction? in
                switch action {
                // A cancelled task, or one left queued when the app quit,
                // goes on only with Download Again or Retry.
                case .start, .fixRecognition, .resume, .downloadAgain, .retry: return action
                default: return nil
                }
            }
            return .waiting(status, text: text, start: start)
        case .hidden, .note:
            break
        }
        switch primary {
        case .locateFile?: return .missingFile
        case .pause?, .resume?, nil: return .none
        case let action?: return .action(action)
        }
    }

    /// The card action the page already shows as a button, so "…" does not
    /// offer it twice.
    var shownAction: LibraryWorkspaceModel.ItemAction? {
        switch self {
        case .play: return .play
        case .paused: return .resume
        case .problem(_, let fix): return fix
        case .missingFile: return .locateFile
        case .waiting(_, _, let start): return start
        case .action(let action): return action
        case .progress, .subtitleQuestion, .none: return nil
        }
    }
}

/// What the "…" button of a video's page holds: the video's own menu less
/// what the page shows elsewhere. Play (or the fix) is the main button and
/// Share and Show Info are in the toolbar. Play from Beginning and Pin are
/// here, not round buttons beside Play (12-16).
enum DetailMenu {
    static func actions(_ actions: BrowseItemActions, main: DetailMainAction) -> BrowseItemActions {
        var result = actions
        let shown = main.shownAction
        result.task.removeAll { entry in
            switch entry.command {
            case .primary(let action): return action == .play || action == shown
            // Retry is its own command even when it is the card's action.
            case .retry: return shown == .retry
            // The page asks the question with its own two buttons.
            case .useOwnSubtitles, .translateWithAI: return main == .subtitleQuestion
            default: return false
            }
        }
        result.file.removeAll { [.showInfo, .share].contains($0.command) }
        return result
    }
}

/// One step of a running task, as the page lists them.
struct DetailStep: Equatable, Identifiable {
    enum Kind: CaseIterable {
        case download
        case convert
        case recognize
        case translate
        case burn
    }

    enum State: Equatable {
        case done
        case current
        case upcoming
    }

    let kind: Kind
    let state: State

    var id: Kind { kind }
}

/// The steps this task really takes, in the order the pipeline runs them.
/// Not a fixed four: the video's own subtitle skips recognition, the
/// original-language mode has no translation, and converting and burning in
/// happen only for some videos.
enum DetailSteps {
    /// `downloads`: the video comes from a link; an imported file has no download.
    static func make(
        configuration: LibraryProcessingConfiguration, state: LibraryItemState, downloads: Bool
    ) -> [DetailStep] {
        let mode = configuration.subtitleMode.flatMap(ChineseSubtitleMode.init(rawValue:))
        let source = configuration.subtitleSource.flatMap(SubtitleSourceKind.init(rawValue:))
        let current = currentKind(state)
        var kinds: [DetailStep.Kind] = []
        if downloads || current == .download { kinds.append(.download) }
        // Converting for playback is only known once it runs.
        if current == .convert { kinds.append(.convert) }
        if source == .localASR || source == .cloudASR || current == .recognize { kinds.append(.recognize) }
        if (mode?.requiresTranslation == true && !configuration.usesPlatformTranslation) || current == .translate {
            kinds.append(.translate)
        }
        if mode?.requiresBurner == true || current == .burn { kinds.append(.burn) }
        guard let current, let position = kinds.firstIndex(of: current) else { return [] }
        return kinds.enumerated().map { index, kind in
            DetailStep(kind: kind, state: index < position ? .done : index == position ? .current : .upcoming)
        }
    }

    static func currentKind(_ state: LibraryItemState) -> DetailStep.Kind? {
        switch state {
        case .downloading: return .download
        case .transcoding: return .convert
        case .transcribing: return .recognize
        case .translating: return .translate
        case .burning: return .burn
        case .queued, .cancelling, .completed, .partialSuccess, .needsAttention, .interrupted, .failed, .cancelled:
            return nil
        }
    }

    static func titleKey(_ kind: DetailStep.Kind) -> String {
        switch kind {
        case .download: return L.Detail.stepDownload
        case .convert: return L.Detail.stepConvert
        case .recognize: return L.Detail.stepRecognize
        case .translate: return L.Detail.stepTranslate
        case .burn: return L.Detail.stepBurn
        }
    }
}

/// The line under the large picture's title and the few words beside it.
enum DetailWording {
    /// Site · length · subtitles, as the iPhone's line; what is not known is
    /// left out. The date added is on the cards, not here.
    /// `timeLeft`, for a video part way through, takes the length's place.
    @MainActor
    static func infoLine(
        site: String, duration: Double?, timeLeft: String? = nil, subtitles: String?, localizer: Localizer
    ) -> String {
        var parts: [String] = []
        // The card stores a display host. Keep unknown hosts unchanged.
        if !site.isEmpty {
            switch SiteName.of("https://" + site) {
            case "YouTube": parts.append("YouTube")
            case "Bilibili": parts.append(localizer.t(L.Login.siteBilibili))
            default: parts.append(site)
            }
        }
        if let timeLeft {
            parts.append(timeLeft)
        } else if let duration, let length = self.duration(duration, localizer: localizer) {
            parts.append(length)
        }
        if let subtitles, !subtitles.isEmpty { parts.append(subtitles) }
        return parts.joined(separator: " · ")
    }

    /// "简体中文字幕" for subtitles translated into a language, "有字幕" for
    /// the video's own language alone; nil without subtitles. Read from the
    /// library's record only, as the iPhone's line is: no file is opened.
    @MainActor
    static func subtitles(_ item: LibraryItem, localizer: Localizer) -> String? {
        guard let version = item.latestVersion else { return nil }
        let roles = Set(version.artifacts.map(\.role))
        guard !roles.isDisjoint(with: [.subtitleDocument, .translatedSubtitle, .sourceSubtitle]) else { return nil }
        let configuration = version.processing.configuration
        let translates = configuration.subtitleMode.flatMap(ChineseSubtitleMode.init(rawValue:))?.requiresTranslation
            ?? roles.contains(.translatedSubtitle)
        if translates, let target = configuration.targetLanguage, !target.isEmpty {
            return localizer.t(
                L.Detail.subtitlesInLanguage, PlatformSubtitleWording.languageName(target, localizer: localizer)
            )
        }
        return localizer.t(L.Detail.hasSubtitles)
    }

    /// "24 分钟", "1 小时 12 分钟"; nil for an unknown length.
    @MainActor
    static func duration(_ seconds: Double, localizer: Localizer) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let minutes = max(1, Int((seconds / 60).rounded()))
        guard minutes >= 60 else { return localizer.t(L.Detail.minutes, minutes) }
        guard minutes % 60 > 0 else { return localizer.t(L.Detail.hours, minutes / 60) }
        return localizer.t(L.Detail.hoursMinutes, minutes / 60, minutes % 60)
    }

    /// "4K" for a 4K picture. Codec names and lesser sizes say nothing a
    /// person needs before playing.
    static func resolutionBadge(width: Double, height: Double) -> String? {
        let long = max(width, height), short = min(width, height)
        return long >= 3800 || short >= 2100 ? "4K" : nil
    }

    /// "62%", or nil while the amount is unknown.
    static func percent(_ activity: ItemCard.Activity) -> String? {
        guard !activity.isPaused, let progress = activity.shownProgress else { return nil }
        return BrowseAccessibility.percent(progress)
    }
}
