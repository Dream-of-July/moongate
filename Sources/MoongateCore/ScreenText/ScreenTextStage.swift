import Foundation
import MoongateMobileCore

/// The on-screen text step of a task: read the picture (on this Mac, cached),
/// link the readings into texts, drop what the rules can decide, ask the
/// translation model about the rest, plan where the labels go, and write
/// `<stem>.<target>.screen.json` beside the translated subtitle.
///
/// The pipeline calls the two halves separately, because reading the picture
/// and asking the model wait for different slots.
public struct ScreenTextStage: Sendable {
    public struct Input: Sendable {
        public var video: URL
        public var translatedSubtitle: URL
        /// The subtitle in the video's own language, for telling which texts
        /// only repeat what is said.
        public var sourceSubtitle: URL?
        /// The task's own settings.
        public var settings: AppSettings
        public var sourceLanguage: String?
        public var title: String?

        public init(
            video: URL,
            translatedSubtitle: URL,
            sourceSubtitle: URL?,
            settings: AppSettings,
            sourceLanguage: String?,
            title: String?
        ) {
            self.video = video
            self.translatedSubtitle = translatedSubtitle
            self.sourceSubtitle = sourceSubtitle
            self.settings = settings
            self.sourceLanguage = sourceLanguage
            self.title = title
        }
    }

    public struct Output: Sendable, Equatable {
        public var sidecar: URL
        /// Texts that will be drawn.
        public var shownCount: Int
        /// The service refused pictures, so the texts were judged without them.
        public var imagesRejected: Bool
    }

    typealias Recognise = @Sendable (
        _ video: URL,
        _ sourceLanguage: String?,
        _ control: TaskControlToken?,
        _ onEvent: @escaping @Sendable (ScreenTextRecognitionEvent) -> Void
    ) async throws -> ScreenTextRecognition

    var recognise: Recognise
    var cachedRecognition: @Sendable (_ video: URL, _ sourceLanguage: String?) -> ScreenTextRecognition?
    var sender: MultimodalModelSender
    /// The pictures of one video's texts; nil when none can be made.
    var crops: @Sendable (_ video: URL) -> ScreenTextSelector.CropProvider?
    var now: @Sendable () -> Date

    init(
        recognise: @escaping Recognise,
        cachedRecognition: @escaping @Sendable (URL, String?) -> ScreenTextRecognition?,
        sender: @escaping MultimodalModelSender,
        crops: @escaping @Sendable (URL) -> ScreenTextSelector.CropProvider? = { _ in nil },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.recognise = recognise
        self.cachedRecognition = cachedRecognition
        self.sender = sender
        self.crops = crops
        self.now = now
    }

    /// The stage the app runs: Vision on this Mac, the configured translation service.
    ///
    /// `cacheDirectory` is where the readings of a video are kept; nil is the app's
    /// own caches folder. The command line passes a folder inside its state directory,
    /// so a run leaves nothing of a video's on-screen text outside it.
    public init(cacheDirectory: URL? = nil) {
        let sender: MultimodalModelSender = { settings, system, parts, maxTokens in
            try await sendMultimodalModelMessage(settings: settings, system: system, parts: parts, maxTokens: maxTokens)
        }
        #if canImport(Vision) && canImport(AVFoundation) && !os(Windows)
        let recogniser = ScreenTextRecogniser(
            cache: ScreenTextRecognitionCache(
                directory: cacheDirectory ?? ScreenTextRecognitionCache.defaultDirectory()
            )
        )
        self.init(
            recognise: { video, language, control, onEvent in
                try await recogniser.recognise(video: video, sourceLanguage: language, control: control, onEvent: onEvent)
            },
            cachedRecognition: { video, language in
                recogniser.cachedRecognition(video: video, sourceLanguage: language)
            },
            sender: sender,
            crops: { video in
                let grabber = ScreenTextFrameGrabber(video: video)
                return { candidate in
                    await grabber.jpegCrop(time: (candidate.start + candidate.end) / 2, box: candidate.box)
                }
            }
        )
        #else
        self.init(
            recognise: { _, _, _, _ in throw ScreenTextRecognitionError.cannotReadFrames(nil) },
            cachedRecognition: { _, _ in nil },
            sender: sender
        )
        #endif
    }

    // MARK: What is already there

    /// The finished sidecar of this translated subtitle: with it, nothing runs again.
    public static func completedSidecar(forTranslatedSubtitle subtitle: URL) -> URL? {
        let url = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: subtitle)
        guard let document = ScreenTextDocument.load(from: url), document.stages.selected.isComplete else {
            return nil
        }
        return url
    }

    /// Whether the configured translation service can judge and translate the texts.
    public static func canSelect(with settings: AppSettings) -> Bool {
        ScreenTextSelector.canRun(with: settings)
    }

    /// The picture of this video was read before (by this task or another).
    public func hasCachedRecognition(_ input: Input) -> Bool {
        cachedRecognition(input.video, input.sourceLanguage) != nil
    }

    // MARK: The two halves

    /// Reads the picture. Free, on this Mac, and cached by video.
    public func recognise(
        _ input: Input,
        control: TaskControlToken?,
        onEvent: @escaping @Sendable (ScreenTextRecognitionEvent) -> Void
    ) async throws -> ScreenTextRecognition {
        try await recognise(input.video, input.sourceLanguage, control, onEvent)
    }

    /// Asks the model, plans the labels and writes the sidecar.
    public func selectAndWrite(
        _ recognition: ScreenTextRecognition,
        input: Input,
        control: TaskControlToken?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        let settings = input.settings
        let target = settings.translationTargetLanguage
        let speech = Self.speechCues(from: input.sourceSubtitle)
        let filtered = ScreenTextFilter.candidates(
            from: recognition.tracks,
            context: ScreenTextFilter.Context(
                videoDuration: recognition.duration,
                aspect: recognition.aspect,
                targetLanguage: target,
                sourceLanguage: input.sourceLanguage,
                speech: speech
            )
        )
        // The ids are ours: the model only ever picks among them.
        let identified = filtered.enumerated().map { (id: "t\($0.offset + 1)", candidate: $0.element) }
        let asked = identified.filter { !$0.candidate.isHidden }.map {
            ScreenTextSelector.Candidate(
                id: $0.id,
                text: $0.candidate.track.text,
                box: $0.candidate.track.box,
                start: $0.candidate.track.start,
                end: $0.candidate.track.end
            )
        }

        var outcome = ScreenTextSelector.Outcome()
        if !asked.isEmpty {
            let selector = ScreenTextSelector(
                settings: settings,
                sender: sender,
                crops: settings.effectiveScreenTextJudgement == .textWithScreenshots ? crops(input.video) : nil
            )
            outcome = try await selector.select(
                candidates: asked,
                speech: speech,
                targetLanguage: target,
                sourceLanguage: input.sourceLanguage,
                videoContext: input.title,
                control: control,
                onProgress: onProgress
            )
        }

        let items = identified.map { entry -> ScreenTextDocument.Item in
            let track = entry.candidate.track
            var item = ScreenTextDocument.Item(
                id: entry.id,
                start: track.start,
                end: track.end,
                box: track.box,
                original: ScreenTextSelector.flattened(track.text, limit: 400),
                decision: .hidden,
                reason: entry.candidate.hiddenReason ?? .notSelected,
                vertical: entry.candidate.vertical
            )
            guard !entry.candidate.isHidden else { return item }
            if outcome.overLimit.contains(entry.id) {
                item.reason = .capExceeded
            } else if let verdict = outcome.verdicts[entry.id] {
                item.importance = verdict.importance
                // The translation the model gave is kept either way (it was paid for);
                // only texts that help understanding are drawn.
                if !verdict.translation.isEmpty { item.translation = verdict.translation }
                if verdict.importance >= ScreenTextSelector.minimumShownImportance, !verdict.translation.isEmpty {
                    item.decision = .shown
                    item.reason = .important
                } else {
                    item.reason = .decorative
                }
            }
            return item
        }
        let plan = ScreenTextPlacement.plan(
            items: items,
            layout: SubtitleLayout(
                aspect: recognition.aspect,
                fontScale: settings.subtitleFontScale.multiplier,
                alignment: settings.subtitlePosition.assAlignment,
                primaryColorBGRHex: settings.subtitleColor.assBGRHex
            ),
            subtitles: Self.subtitles(from: input.translatedSubtitle)
        )

        let sidecar = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: input.translatedSubtitle)
        let finished = now()
        // Whatever another step already put in the file (term glosses) stays.
        var document = ScreenTextDocument.load(from: sidecar) ?? ScreenTextDocument(targetLanguage: target)
        document.targetLanguage = target
        document.items = plan.items
        document.stages.recognised = ScreenTextDocument.Stage(completedAt: finished)
        document.stages.selected = ScreenTextDocument.Stage(completedAt: finished)
        try document.write(to: sidecar)
        return Output(
            sidecar: sidecar,
            shownCount: plan.items.filter(\.isShown).count,
            imagesRejected: outcome.imagesRejected
        )
    }

    /// The cues of the subtitle the labels are drawn with; nil when the file
    /// cannot be read, so the labels keep off the whole subtitle band.
    static func subtitles(from subtitle: URL) -> [ScreenTextPlacement.Subtitle]? {
        guard let raw = try? String(contentsOf: subtitle, encoding: .utf8) else { return nil }
        return BurnOverlay.subtitles(of: parseSubtitleCues(raw, fileName: subtitle.lastPathComponent))
    }

    /// What is said in the video, from its subtitle file; empty when it cannot be read.
    static func speechCues(from subtitle: URL?) -> [ScreenTextFilter.SpeechCue] {
        guard let subtitle, let raw = try? String(contentsOf: subtitle, encoding: .utf8) else { return [] }
        return parseSubtitleCues(raw, fileName: subtitle.lastPathComponent).compactMap { cue in
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end), end > start else {
                return nil
            }
            return ScreenTextFilter.SpeechCue(start: start, end: end, text: cue.text)
        }
    }
}
