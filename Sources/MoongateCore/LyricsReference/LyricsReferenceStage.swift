import Foundation

/// Why the lyrics reference did nothing for a task. Logged as is: no song, no query.
public enum LyricsReferenceSkipReason: String, Sendable, Equatable {
    case notRecognized
    case notSong
    case noSongTitle
    case unreadableSubtitle
    case unsupportedPlatform
    /// Records came back but none was the song.
    case noMatch
    /// One was probably the song, but not surely enough to use (the weak tier).
    case weakMatch
}

public enum LyricsReferenceStageResult: Sendable, Equatable {
    case accepted(AcceptedLyricsReference)
    case skipped(LyricsReferenceSkipReason)
    /// LRCLIB could not be asked (offline, limited, too slow). Translation goes on as usual.
    case unavailable(LRCLIBFailure)

    public var accepted: AcceptedLyricsReference? {
        if case .accepted(let reference) = self { return reference }
        return nil
    }
}

#if !canImport(Darwin)
public enum LRCLIBFailure: String, Sendable, Equatable, Error {
    case network, timeout, rateLimited, server, badResponse, tooLarge, cancelled, outOfTime
}
#endif

/// Looks up the public lyrics of a recognized song before it is translated. Never
/// throws and never stops a task: anything that goes wrong is `.unavailable` or
/// `.skipped`, and the translation then runs exactly as without the feature.
///
/// Sends only the song title and channel name the query builder cleaned from the
/// video title. Runs off the main actor; the pipeline awaits it before taking a
/// translation slot.
public struct LyricsReferenceStage: Sendable {
    public struct Input: Sendable {
        public var sourceSubtitle: URL
        public var title: String
        public var uploader: String?
        public var mediaDurationSeconds: Double?
        public var languageCode: String?
        /// The timing profile the subtitle was planned with, when known; nil: detected from it.
        public var timingProfile: SubtitleTimingProfile?

        public init(
            sourceSubtitle: URL,
            title: String,
            uploader: String?,
            mediaDurationSeconds: Double?,
            languageCode: String?,
            timingProfile: SubtitleTimingProfile? = nil
        ) {
            self.sourceSubtitle = sourceSubtitle
            self.title = title
            self.uploader = uploader
            self.mediaDurationSeconds = mediaDurationSeconds
            self.languageCode = languageCode
            self.timingProfile = timingProfile
        }
    }

    /// All lookups of one task together.
    public static let budget: TimeInterval = 20

    #if canImport(Darwin)
    typealias Search = @Sendable (LyricsQuery.Request, TaskControlToken?, Date) async -> LRCLIBSearchOutcome
    let search: Search
    let markUnaccepted: @Sendable (LyricsQuery.Request) async -> Void
    let normalizer: any LyricsReadingNormalizing
    #endif
    let thresholds: LyricsReferenceThresholds
    let log: @Sendable (String) -> Void
    let now: @Sendable () -> Date

    /// The stage the app and the CLI run. `cacheDirectory` nil is the app's own
    /// `lyrics-cache` folder; the CLI passes one inside its state directory.
    public init(cacheDirectory: URL? = nil, version: String = MoongateBuildInfo.bundleOrBuildVersion) {
        let log: @Sendable (String) -> Void = { DiagnosticLog.shared.info($0, category: "lyrics") }
        #if canImport(Darwin)
        let client = LRCLIBClient(
            userAgent: LRCLIBClient.userAgent(version: version),
            configuration: LRCLIBClientConfiguration(
                cacheDirectory: cacheDirectory ?? Self.defaultCacheDirectory
            ),
            log: log
        )
        self.init(client: client, normalizer: TokenizerLyricsReadingNormalizer(), log: log)
        #else
        self.thresholds = .standard
        self.log = log
        self.now = Date.init
        #endif
    }

    /// `<support>/lyrics-cache`.
    public static var defaultCacheDirectory: URL {
        AppSettings.supportDirectory.appendingPathComponent(cacheFolderName, isDirectory: true)
    }

    public static let cacheFolderName = "lyrics-cache"

    #if canImport(Darwin)
    init(
        client: LRCLIBClient,
        normalizer: any LyricsReadingNormalizing,
        thresholds: LyricsReferenceThresholds = .standard,
        log: @escaping @Sendable (String) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.init(
            search: { request, control, deadline in await client.search(request, control: control, deadline: deadline) },
            markUnaccepted: { request in await client.markUnaccepted(request) },
            normalizer: normalizer,
            thresholds: thresholds,
            log: log,
            now: now
        )
    }

    init(
        search: @escaping Search,
        markUnaccepted: @escaping @Sendable (LyricsQuery.Request) async -> Void = { _ in },
        normalizer: any LyricsReadingNormalizing,
        thresholds: LyricsReferenceThresholds = .standard,
        log: @escaping @Sendable (String) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.search = search
        self.markUnaccepted = markUnaccepted
        self.normalizer = normalizer
        self.thresholds = thresholds
        self.log = log
        self.now = now
    }
    #endif

    /// The subtitle sources the lyrics may check: this Mac's or the cloud's recognition.
    public static func isRecognizedSubtitle(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.contains(".local-asr.") || name.contains(".cloud-asr.")
    }

    /// - Parameter willLookUp: called once, just before the first lookup (after the
    ///   local checks found a song with a title), so the task can say it is looking.
    public func run(
        _ input: Input,
        control: TaskControlToken?,
        willLookUp: (@Sendable () async -> Void)? = nil
    ) async -> LyricsReferenceStageResult {
        let result = await evaluate(input, control: control, willLookUp: willLookUp)
        switch result {
        case .accepted(let reference):
            log("lyrics: reference used (coverage \(CLILyricsCheck.fixed(reference.coverage)))")
        case .skipped(let reason):
            log("lyrics: skipped (\(reason.rawValue))")
        case .unavailable(let failure):
            log("lyrics: unavailable (\(failure.rawValue))")
        }
        return result
    }

    private func evaluate(
        _ input: Input,
        control: TaskControlToken?,
        willLookUp: (@Sendable () async -> Void)?
    ) async -> LyricsReferenceStageResult {
        #if canImport(Darwin)
        return await lookUp(input, control: control, willLookUp: willLookUp).result
        #else
        guard Self.isRecognizedSubtitle(input.sourceSubtitle) else { return .skipped(.notRecognized) }
        return .skipped(.unsupportedPlatform)
        #endif
    }

    /// The language the lyrics are read in: the task's source language when it names
    /// one, else the one recognition wrote into the file name (`.local-asr.ja.srt`).
    /// "auto" and the like name none, so a song recognized with the language on
    /// automatic is still read as the language recognition detected.
    public static func readingLanguage(sourceLanguage: String?, sourceSubtitle: URL) -> String? {
        known(sourceLanguage) ?? known(TranslationContext.sourceLanguageIdentifier(fromSubtitleFile: sourceSubtitle))
    }

    private static func known(_ code: String?) -> String? {
        guard let code = code?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty,
              !["auto", "unknown", "und", "none"].contains(code.lowercased()) else { return nil }
        return code
    }

    /// Whether a video's title may go to LRCLIB: only for a video from a public web
    /// link. An imported file's "title" is the person's own file name, never sent.
    public static func isPublicSource(_ sourceURL: String) -> Bool {
        guard let url = URL(string: sourceURL), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return false }
        return true
    }

    #if canImport(Darwin)
    /// Everything one lookup saw. A task uses only `result`; `moongate-cli lyrics-check`
    /// prints the rest, so the calibration sees the same requests, stops and scoring
    /// as a task.
    struct Lookup: Sendable {
        var result: LyricsReferenceStageResult
        var query: LyricsQuery?
        var cues: [SubtitleCue] = []
        var languageCode: String?
        /// Every record collected, in the order they came.
        var collected: [LyricsCandidate] = []
        /// The scoring after the last request that brought new records.
        var report: LyricsScoringReport?
    }

    func lookUp(
        _ input: Input,
        control: TaskControlToken?,
        willLookUp: (@Sendable () async -> Void)? = nil
    ) async -> Lookup {
        let languageCode = Self.readingLanguage(sourceLanguage: input.languageCode, sourceSubtitle: input.sourceSubtitle)
        var lookup = Lookup(result: .skipped(.notRecognized), languageCode: languageCode)
        guard Self.isRecognizedSubtitle(input.sourceSubtitle) else { return lookup }
        guard let raw = try? String(contentsOf: input.sourceSubtitle, encoding: .utf8) else {
            lookup.result = .skipped(.unreadableSubtitle)
            return lookup
        }
        let cues = parseSubtitleCues(raw, fileName: input.sourceSubtitle.lastPathComponent)
        lookup.cues = cues
        guard !cues.isEmpty else {
            lookup.result = .skipped(.unreadableSubtitle)
            return lookup
        }
        let profile = input.timingProfile ?? SubtitleTimingProfileDetector.detect(
            fileName: input.sourceSubtitle.lastPathComponent, cues: cues, languageCode: languageCode
        )
        guard profile == .lyrics || profile == .japaneseLyrics else {
            lookup.result = .skipped(.notSong)
            return lookup
        }
        guard let query = LyricsQueryBuilder.build(title: input.title, uploader: input.uploader) else {
            lookup.result = .skipped(.noSongTitle)
            return lookup
        }
        lookup.query = query

        await willLookUp?()
        let deadline = now().addingTimeInterval(Self.budget)
        let scorer = LyricsCandidateScorer(normalizer: normalizer, thresholds: thresholds)
        let cueTexts = cues.map(\.text)
        var seen = Set<Int>()
        var asked: [LyricsQuery.Request] = []
        var lastFailure: LRCLIBFailure?
        var sawWeak = false
        requests: for request in query.requests {
            // The free-text search only when the structured ones found nothing at all.
            if request.freeText != nil, !lookup.collected.isEmpty { break }
            if control?.isCancelled == true {
                lookup.result = .unavailable(.cancelled)
                return lookup
            }
            let outcome = await search(request, control, deadline)
            switch outcome {
            case .failed(let failure):
                lastFailure = failure
                switch failure {
                case .cancelled:
                    lookup.result = .unavailable(.cancelled)
                    return lookup
                // Out of time, or LRCLIB asked to wait: no more requests for this task.
                case .outOfTime, .rateLimited: break requests
                default: continue requests
                }
            case .records(let records, _):
                asked.append(request)
                let fresh = records.filter { seen.insert($0.id).inserted }
                guard !fresh.isEmpty else { continue requests }
                lookup.collected += fresh
                let candidates = lookup.collected
                let report = await Task.detached(priority: .utility) {
                    scorer.evaluate(
                        cueTexts: cueTexts,
                        candidates: candidates,
                        query: query,
                        languageCode: languageCode,
                        mediaDurationSeconds: input.mediaDurationSeconds
                    )
                }.value
                lookup.report = report
                if let best = report.best, best.tier == .strong {
                    lookup.result = .accepted(best)
                    return lookup
                }
                if report.best != nil { sawWeak = true }
            }
        }
        // Nothing usable: keep those answers only briefly, the record may be fixed.
        for request in asked { await markUnaccepted(request) }
        if lookup.collected.isEmpty, let lastFailure {
            lookup.result = .unavailable(lastFailure)
        } else {
            lookup.result = .skipped(sawWeak ? .weakMatch : .noMatch)
        }
        return lookup
    }
    #endif

}
