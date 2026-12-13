import Foundation
import MoongateMobileCore

/// The term gloss step of a task (名词注释): pick the names a viewer probably
/// does not know from the translated subtitles, have each looked up on the
/// web, keep what the video has room for, and write the result into
/// `<stem>.<target>.screen.json` beside the translated subtitle.
///
/// The file is shared with the on-screen text step. This step replaces only
/// the glosses and its own stage marker; `ScreenTextStage` does the mirror of
/// that, so either can run alone or after the other.
public struct GlossStage: Sendable {
    public struct Input: Sendable {
        public var translatedSubtitle: URL
        /// The task's own settings.
        public var settings: AppSettings
        public var title: String?

        public init(translatedSubtitle: URL, settings: AppSettings, title: String?) {
            self.translatedSubtitle = translatedSubtitle
            self.settings = settings
            self.title = title
        }
    }

    public struct Output: Sendable, Equatable {
        public var sidecar: URL
        /// Terms the model picked.
        public var candidateCount: Int
        /// Glosses that may be shown: checked, with a source, and with room in the video.
        public var shownCount: Int
        /// Explanations that came back without a source the service itself cited. Never shown.
        public var unverifiedCount: Int

        /// Terms were explained, but not one explanation could be backed by a source.
        public var foundNoSources: Bool { shownCount == 0 && unverifiedCount > 0 }
    }

    public enum Event: Sendable, Equatable {
        /// Picking terms, 0–1.
        case picking(Double)
        /// Looking them up, 0–1.
        case verifying(Double)
    }

    public enum Failure: Error, Equatable, LocalizedError {
        /// The translated subtitle has no cue-by-cue document to anchor glosses in.
        case noSubtitleDocument
        /// The sidecar is there but this build cannot read it (a newer version, or
        /// damaged). Writing glosses would replace whatever is in it.
        case unreadableSidecar
        case unavailable(GlossAvailability.Reason)

        public var errorDescription: String? {
            switch self {
            case .noSubtitleDocument: return CoreL10n.t(L.Glosses.reasonNoSubtitleDocument)
            case .unreadableSidecar: return CoreL10n.t(L.Glosses.reasonUnreadableSidecar)
            case .unavailable(let reason): return reason.text
            }
        }
    }

    var pickSender: GlossTextSender
    var searchSender: WebSearchModelSender
    var now: @Sendable () -> Date

    init(
        pickSender: @escaping GlossTextSender,
        searchSender: @escaping WebSearchModelSender,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.pickSender = pickSender
        self.searchSender = searchSender
        self.now = now
    }

    /// The stage the app runs: the configured translation model picks, DeepSeek's
    /// web search checks.
    public init() {
        self.init(
            pickSender: { settings, system, user, maxTokens in
                try await sendConfiguredMessage(settings: settings, system: system, userContent: user, maxTokens: maxTokens)
            },
            searchSender: { settings, system, input, maxTokens in
                try await sendDeepSeekWebSearchMessage(settings: settings, system: system, input: input, maxTokens: maxTokens)
            }
        )
    }

    // MARK: What is already there

    /// The sidecar of this translated subtitle when its glosses are done: with
    /// it, nothing is asked (or paid for) again.
    public static func completedSidecar(forTranslatedSubtitle subtitle: URL) -> URL? {
        let url = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: subtitle)
        guard let document = ScreenTextDocument.load(from: url), document.stages.glossed.isComplete else {
            return nil
        }
        return url
    }

    /// Forgets the glosses of this translated subtitle, for when the subtitle was
    /// translated anew: they were made from the wording of the old translation,
    /// and a term the new one writes differently would silently go missing.
    /// The on-screen text in the file, which does not depend on the wording,
    /// stays. A file this build cannot read is left alone.
    public static func discardGlosses(forTranslatedSubtitle subtitle: URL) {
        let url = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: subtitle)
        guard var document = ScreenTextDocument.load(from: url),
              document.stages.glossed.isComplete || !document.glosses.isEmpty else { return }
        document.glosses = []
        document.stages.glossed = ScreenTextDocument.Stage()
        try? document.write(to: url)
    }

    // MARK: Running

    public func run(
        _ input: Input,
        control: TaskControlToken?,
        onEvent: @escaping @Sendable (Event) -> Void = { _ in }
    ) async throws -> Output {
        let settings = input.settings
        // Asked again here, not only by the caller: the search request carries the
        // translation credential and must never go to another service.
        if case .unavailable(let reason) = GlossAvailability.of(settings) { throw Failure.unavailable(reason) }
        let target = settings.translationTargetLanguage
        guard let subtitles = Self.subtitleDocument(forTranslatedSubtitle: input.translatedSubtitle) else {
            throw Failure.noSubtitleDocument
        }
        // Before anything is asked (and paid for): only the glosses of the file are
        // this step's to replace. One that cannot be read is not written over.
        let sidecar = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: input.translatedSubtitle)
        let existing = ScreenTextDocument.load(from: sidecar)
        if existing == nil, FileManager.default.fileExists(atPath: sidecar.path) {
            throw Failure.unreadableSidecar
        }
        let lines = subtitles.cues.enumerated().map { index, cue in
            GlossPicker.Line(
                number: index + 1,
                key: SubtitleDocument.CueKey(index: index, start: cue.start),
                start: cue.start,
                end: cue.end,
                translation: cue.shownTranslation ?? "",
                original: cue.shownOriginal
            )
        }

        let candidates = try await GlossPicker(settings: settings, sender: pickSender).pick(
            lines: lines,
            targetLanguage: target,
            videoContext: input.title,
            control: control,
            onProgress: { onEvent(.picking($0)) }
        )
        let queries = candidates.map { candidate in
            GlossVerifier.Query(
                term: candidate.term,
                kind: candidate.kind,
                context: Self.context(of: lines[candidate.lineIndex])
            )
        }
        let findings = try await GlossVerifier(settings: settings, sender: searchSender).verify(
            queries,
            targetLanguage: target,
            videoContext: input.title,
            control: control,
            onProgress: { onEvent(.verifying($0)) }
        )

        var lineOfTerm: [String: Int] = [:]
        for candidate in candidates { lineOfTerm[candidate.term] = candidate.lineIndex }
        let glosses = findings.enumerated().compactMap { index, finding -> ScreenTextDocument.Gloss? in
            guard let line = lineOfTerm[finding.term] else { return nil }
            return ScreenTextDocument.Gloss(
                id: "g\(index + 1)",
                term: finding.term,
                gloss: finding.gloss,
                sources: finding.sources,
                cueKey: lines[line].key,
                verified: finding.isVerified
            )
        }
        let kept = Self.keptGlosses(glosses, lines: lines, settings: settings)

        // Whatever the on-screen text step put in the file stays.
        var document = existing ?? ScreenTextDocument(targetLanguage: target)
        if document.targetLanguage == nil { document.targetLanguage = target }
        document.glosses = kept
        document.stages.glossed = ScreenTextDocument.Stage(completedAt: now())
        try document.write(to: sidecar)
        return Output(
            sidecar: sidecar,
            candidateCount: candidates.count,
            shownCount: kept.filter(\.isInjectable).count,
            unverifiedCount: kept.filter { !$0.verified }.count
        )
    }

    /// The glosses that are stored. The checked ones go through the rules they
    /// are shown by (`GlossInjector.plan`: one per term, spaced apart, at most
    /// `maximumGlossesPerVideo`, only where the line still fits) and those
    /// without a place are dropped. The unchecked ones are kept, marked as such:
    /// they are never shown, and tell the person what could not be confirmed.
    ///
    /// The picture's shape is not known here, so the fit is judged for 16:9 with
    /// the task's subtitle size; the player and the burner plan again for the
    /// real picture.
    static func keptGlosses(
        _ glosses: [ScreenTextDocument.Gloss],
        lines: [GlossPicker.Line],
        settings: AppSettings,
        constants: ScreenTextConstants = .standard
    ) -> [ScreenTextDocument.Gloss] {
        let plan = GlossInjector.plan(
            cues: lines.map { GlossInjector.Cue(key: $0.key, start: $0.start, end: $0.end, translation: $0.translation) },
            glosses: glosses.filter(\.isInjectable),
            layout: SubtitleLayout(
                aspect: 16.0 / 9.0,
                fontScale: settings.subtitleFontScale.multiplier,
                alignment: settings.subtitlePosition.assAlignment,
                primaryColorBGRHex: settings.subtitleColor.assBGRHex
            ),
            constants: constants
        )
        let placed = Set(plan.assignments.values.map(\.glossID))
        return glosses.filter { !$0.isInjectable || placed.contains($0.id) }
    }

    /// The cue as the model is told about it: what is shown, and what was said.
    static func context(of line: GlossPicker.Line) -> String {
        let translation = ScreenTextSelector.flattened(line.translation, limit: 90)
        let original = ScreenTextSelector.flattened(line.original, limit: 90)
        return original.isEmpty || original == translation ? translation : "\(translation)（原文：\(original)）"
    }

    /// The cue-by-cue document written with the translated subtitle.
    static func subtitleDocument(forTranslatedSubtitle subtitle: URL) -> SubtitleDocument? {
        (try? Data(contentsOf: SubtitleDocument.sidecarURL(forTranslatedSubtitle: subtitle)))
            .flatMap(SubtitleDocument.decode)
    }
}
