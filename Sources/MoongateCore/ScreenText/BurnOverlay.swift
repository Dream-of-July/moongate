import Foundation

/// What a burned video carries besides its subtitles: the translations of
/// on-screen text, and the term glosses that go into the subtitle lines.
///
/// It holds what was decided for the video, not where things end up: places
/// and line fits depend on the picture's shape and the subtitle look, which
/// the burner only knows once it has probed the video. `resolved(layout:)`
/// works them out with the same rules the player uses.
public struct BurnOverlay: Sendable, Equatable {
    /// The texts found in the picture, all of them: the shown ones with a
    /// translation are drawn, the others only keep labels off their text.
    /// Empty when on-screen text is not burned.
    public var screenItems: [ScreenTextDocument.Item]
    /// The glosses that may be shown. Empty when glosses are not burned.
    public var glosses: [ScreenTextDocument.Gloss]
    /// The cues the glosses are placed in, as the subtitle document has them.
    public var cues: [GlossInjector.Cue]

    public init(
        screenItems: [ScreenTextDocument.Item] = [],
        glosses: [ScreenTextDocument.Gloss] = [],
        cues: [GlossInjector.Cue] = []
    ) {
        self.screenItems = screenItems
        self.glosses = glosses
        self.cues = cues
    }

    public var hasScreenText: Bool { !screenItems.isEmpty }
    public var hasGlosses: Bool { !glosses.isEmpty && !cues.isEmpty }
    /// Nothing to add to the picture.
    public var isEmpty: Bool { !hasScreenText && !hasGlosses }

    // MARK: Building

    /// The overlay of one video, from its on-screen text document and the
    /// cues of its subtitles, following the two switches. Nil when there is
    /// nothing to add, so the burn is exactly what it is without the feature.
    public static func make(
        document: ScreenTextDocument?,
        cues: [GlossInjector.Cue],
        includeScreenText: Bool,
        includeGlosses: Bool
    ) -> BurnOverlay? {
        guard let document else { return nil }
        var overlay = BurnOverlay()
        if includeScreenText {
            // A box far outside the picture is a damaged file, not a text.
            let items = document.items.filter(isPlaceable)
            if items.contains(where: isDrawable) { overlay.screenItems = items }
        }
        if includeGlosses {
            let glosses = document.glosses.filter(isUsable)
            if !glosses.isEmpty, cues.contains(where: { !$0.translation.isEmpty }) {
                overlay.glosses = glosses
                overlay.cues = cues
            }
        }
        return overlay.isEmpty ? nil : overlay
    }

    /// The cues of a subtitle document as glosses are placed in them: each
    /// with the translation the person sees (a correction where there is one).
    public static func cues(of document: SubtitleDocument) -> [GlossInjector.Cue] {
        document.cues.enumerated().map { index, cue in
            GlossInjector.Cue(
                key: SubtitleDocument.CueKey(index: index, start: cue.start),
                start: cue.start,
                end: cue.end,
                translation: cue.shownTranslation ?? ""
            )
        }
    }

    /// The on-screen text document that belongs to `subtitle`: the file
    /// `<stem>.<target>.screen.json` beside it, when the version lists it.
    public static func screenTextDocument(
        in version: LibraryVersion,
        subtitle: URL,
        resolve: (LibraryArtifact) -> URL?,
        load: (URL) -> ScreenTextDocument? = ScreenTextDocument.load
    ) -> ScreenTextDocument? {
        let expected = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: subtitle).standardizedFileURL
        return version.artifacts
            .filter { $0.role == .screenText }
            .compactMap(resolve)
            .first { $0.standardizedFileURL == expected }
            .flatMap(load)
    }

    /// A text the placement would consider: shown (or left out only by the
    /// placement, which depends on the layout and the other texts) and translated.
    private static func isDrawable(_ item: ScreenTextDocument.Item) -> Bool {
        ScreenTextPlacement.isWanted(item) && ScreenTextPlacement.hasDrawableTranslation(item)
    }

    /// A box the placement can work with: every value near the picture
    /// (recognition gives 0...1; the file may say anything).
    private static func isPlaceable(_ item: ScreenTextDocument.Item) -> Bool {
        [item.box.x, item.box.y, item.box.width, item.box.height].allSatisfy { $0.isFinite && (-1...2).contains($0) }
    }

    /// Checked, with a source to show for it, not removed by the person, and
    /// plain text of one line: a gloss is written by a model, and a line break
    /// or control character in it would end the subtitle line it is put in.
    private static func isUsable(_ gloss: ScreenTextDocument.Gloss) -> Bool {
        let term = gloss.term.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = gloss.gloss.trimmingCharacters(in: .whitespacesAndNewlines)
        return gloss.isInjectable
            && gloss.sources.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && !term.isEmpty && !explanation.isEmpty
            && GlossInjector.isSingleLine(term) && GlossInjector.isSingleLine(explanation)
    }

    // MARK: Resolving

    /// Where everything goes for one layout.
    public struct Resolved: Sendable, Equatable {
        /// One label per on-screen text that is drawn, by start time.
        public var labels: [ScreenTextLabel]
        /// Which cue shows which gloss.
        public var glossPlan: GlossInjector.Plan
    }

    /// `subtitles` are the cues burned with the labels (nil when not known:
    /// the labels then keep off the whole subtitle band).
    public func resolved(
        layout: SubtitleLayout,
        subtitles: [ScreenTextPlacement.Subtitle]? = nil,
        constants: ScreenTextConstants = .standard
    ) -> Resolved {
        Resolved(
            labels: labels(layout: layout, subtitles: subtitles, constants: constants),
            glossPlan: glossPlan(layout: layout, constants: constants)
        )
    }

    public func labels(
        layout: SubtitleLayout,
        subtitles: [ScreenTextPlacement.Subtitle]?,
        constants: ScreenTextConstants = .standard
    ) -> [ScreenTextLabel] {
        guard hasScreenText else { return [] }
        return ScreenTextPlacement.plan(items: screenItems, layout: layout, subtitles: subtitles, constants: constants).labels
    }

    public func glossPlan(layout: SubtitleLayout, constants: ScreenTextConstants = .standard) -> GlossInjector.Plan {
        hasGlosses
            ? GlossInjector.plan(cues: cues, glosses: glosses, layout: layout, constants: constants)
            : GlossInjector.Plan(assignments: [:], unplaced: [:])
    }

    /// The cues of a subtitle file as labels keep clear of them; cues whose
    /// times cannot be read are left out. A cue with known `roles` (same order
    /// as `cues`, see `SubtitleCueRoles`) is laid out by them, the others by script.
    public static func subtitles(
        of cues: [SubtitleCue],
        roles: [SubtitleCueRoles.Lines?] = []
    ) -> [ScreenTextPlacement.Subtitle] {
        cues.enumerated().compactMap { index, cue in
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end), end > start else {
                return nil
            }
            let role = index < roles.count ? roles[index] : nil
            let text: ScreenTextPlacement.Subtitle.Text = role.map {
                .roles(translation: $0.translation.joined(separator: "\n"), original: $0.original.joined(separator: "\n"))
            } ?? .burned(cue.text)
            return ScreenTextPlacement.Subtitle(start: start, end: end, text: text)
        }
    }

    /// `cues` (of the subtitle file being burned) with the planned glosses in
    /// their translations.
    ///
    /// A file cue is the document cue that starts at the same millisecond (in
    /// order, for equal starts). It only gets its gloss when its text begins
    /// with that cue's translation, line for line: a file that says something
    /// else is left as it is rather than half-matched.
    public func applyingGlosses(_ plan: GlossInjector.Plan, to cues: [SubtitleCue]) -> [SubtitleCue] {
        guard !plan.assignments.isEmpty else { return cues }
        var byStart: [Int: [GlossInjector.Cue]] = [:]
        for cue in self.cues { byStart[cue.key.startMilliseconds, default: []].append(cue) }
        var seen: [Int: Int] = [:]
        return cues.map { fileCue in
            guard let start = srtTimeToSeconds(fileCue.start) else { return fileCue }
            let key = Int((start * 1000).rounded())
            let occurrence = seen[key, default: 0]
            seen[key] = occurrence + 1
            guard let candidates = byStart[key], occurrence < candidates.count,
                  let glossed = plan.text(for: candidates[occurrence].key) else { return fileCue }
            let translation = SubtitleLayout.splitLines(candidates[occurrence].translation)
            let lines = SubtitleLayout.splitLines(fileCue.text)
            guard !translation.isEmpty, lines.starts(with: translation) else { return fileCue }
            var result = fileCue
            result.text = (SubtitleLayout.splitLines(glossed) + lines.dropFirst(translation.count))
                .joined(separator: "\n")
            return result
        }
    }
}
