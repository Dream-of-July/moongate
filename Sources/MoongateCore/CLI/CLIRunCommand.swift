import Foundation

/// The JSON a run prints last: what came out, or why nothing did.
public struct CLIRunSummary: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case done
        /// Some files came out, a later stage failed (`failureKind` says which way).
        case partial
        case failed
        case cancelled
        /// The task could not start (recognition not set up, a job that cannot be resumed).
        case notStarted
        /// A paid stage was needed without `--allow-paid`; nothing ran.
        case refused
        /// A resumed task stops before a paid stage it had started earlier; run again with
        /// `--resume <id> --allow-paid` to let it pay again.
        case awaitingConfirmation
    }

    public var status: Status
    public var jobID: String?
    public var title: String?
    public var files: [String]
    public var failureKind: String?
    public var failureStage: String?
    public var message: String?
    public var paidStages: [String]?

    public init(
        status: Status,
        jobID: String? = nil,
        title: String? = nil,
        files: [String] = [],
        failureKind: String? = nil,
        failureStage: String? = nil,
        message: String? = nil,
        paidStages: [String]? = nil
    ) {
        self.status = status
        self.jobID = jobID
        self.title = title
        self.files = files
        self.failureKind = failureKind
        self.failureStage = failureStage
        self.message = message
        self.paidStages = paidStages
    }

    /// 0: files came out. 1: failed or not started. 3: needs `--allow-paid`.
    /// 130: stopped by Ctrl-C (or SIGTERM), the shell's code for an interrupted command.
    public var exitCode: Int32 {
        switch status {
        case .done, .partial: return 0
        case .failed, .notStarted: return 1
        case .refused, .awaitingConfirmation: return 3
        case .cancelled: return 130
        }
    }
}

/// What `run` printed last: the plan of a dry run, or the summary of a run.
public enum CLIRunOutcome: Equatable, Sendable {
    case plan(CLIRunPlan)
    case summary(CLIRunSummary)

    public var exitCode: Int32 {
        switch self {
        case .plan: return 0
        case .summary(let summary): return summary.exitCode
        }
    }

    /// One JSON object (sorted keys, no secrets: tokens never enter a plan or a summary).
    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data: Data?
        switch self {
        case .plan(let plan): data = try? encoder.encode(plan)
        case .summary(let summary): data = try? encoder.encode(summary)
        }
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

/// The real machine for `run`, or test doubles.
@MainActor
public struct CLIRunEnvironment {
    /// nil: yt-dlp, with sign-ins read only from `<state>/cookies` (never the app's own).
    public var engine: (any DownloadEngine)?
    public var needsHEVCRelabel: (URL) async -> Bool
    /// Where the four API tokens are read from for a paid run (the Keychain in the CLI).
    public var credentialStore: CredentialStore
    /// yt-dlp and deno for a link; nil: the run does not prepare components (tests).
    public var makeComponents: @MainActor (CLIStateLayout, @escaping @Sendable (String) -> Void) -> (any DownloadComponentPreparing)?
    public var makeTranslator: (AppSettings) -> any SubtitleTranslator
    public var makeBurner: () -> any SubtitleBurner
    /// The on-screen text step for `--screen-text` (tests pass one built from fakes).
    /// nil: the real one, keeping what it read under the state directory.
    public var screenTextStage: ScreenTextStage?
    /// The term gloss step for `--glosses` (tests pass one built from fakes). nil: the real one.
    public var glossStage: GlossStage?
    /// The lyrics reference step (tests pass one built from fakes). nil: the real one,
    /// caching in the state directory.
    public var lyricsReferenceStage: LyricsReferenceStage?
    /// One progress line (stderr in the CLI).
    public var progress: @Sendable (String) -> Void
    /// How often the run looks at its task.
    public var pollNanoseconds: UInt64
    /// Hands the run the action for Ctrl-C (SIGINT/SIGTERM in the CLI): the action cancels
    /// the task, which stops its child processes, and the run ends with a cancelled summary.
    public var installInterruptHandler: @MainActor (@escaping @MainActor () -> Void) -> Void

    public init(
        engine: (any DownloadEngine)? = nil,
        needsHEVCRelabel: @escaping (URL) async -> Bool,
        credentialStore: CredentialStore = AppSettings.credentialStore,
        makeComponents: @escaping @MainActor (CLIStateLayout, @escaping @Sendable (String) -> Void) -> (any DownloadComponentPreparing)? = { layout, progress in
            #if os(Windows)
            // Windows has no managed components: yt-dlp and deno come from PATH, as before.
            return nil
            #else
            return CLIDownloadComponents(rootDirectory: layout.componentsDirectory, progress: progress)
            #endif
        },
        makeTranslator: @escaping (AppSettings) -> any SubtitleTranslator = { MoongateCore.makeTranslator(settings: $0) },
        makeBurner: @escaping () -> any SubtitleBurner = { MoongateCore.makeBurner() },
        screenTextStage: ScreenTextStage? = nil,
        glossStage: GlossStage? = nil,
        lyricsReferenceStage: LyricsReferenceStage? = nil,
        progress: @escaping @Sendable (String) -> Void,
        pollNanoseconds: UInt64 = 100_000_000,
        installInterruptHandler: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { _ in }
    ) {
        self.engine = engine
        self.needsHEVCRelabel = needsHEVCRelabel
        self.credentialStore = credentialStore
        self.makeComponents = makeComponents
        self.makeTranslator = makeTranslator
        self.makeBurner = makeBurner
        self.screenTextStage = screenTextStage
        self.glossStage = glossStage
        self.lyricsReferenceStage = lyricsReferenceStage
        self.progress = progress
        self.pollNanoseconds = pollNanoseconds
        self.installInterruptHandler = installInterruptHandler
    }
}

/// `moongate-cli run`: one link or local video through the same `PipelineRunner` the app
/// uses, with job records in the state directory, so a force-quit run continues with
/// `--resume <id>`. No completion notices are sent and no library is written.
@MainActor
public enum CLIRunCommand {
    public static func execute(_ options: CLIRunOptions, environment: CLIRunEnvironment) async -> CLIRunOutcome {
        let layout = CLIStateLayout(root: options.stateDirectory)
        let settings: AppSettings
        do {
            settings = try AppSettings.cliRunSettings(in: layout)
        } catch {
            return .summary(CLIRunSummary(status: .failed, message: error.localizedDescription))
        }

        var record: JobRecord?
        if let id = options.resumeJobID {
            let records = CLIJobFile.readRecords(at: layout.jobsFile)
            guard let found = records.first(where: { $0.id == id }) else {
                let known = records.map(\.id.uuidString)
                return .summary(CLIRunSummary(
                    status: .notStarted,
                    jobID: id.uuidString,
                    message: known.isEmpty
                        ? "这个状态目录里没有未完成的任务记录。"
                        : "这个状态目录里没有这个任务。未完成的任务：\(known.joined(separator: ", "))"
                ))
            }
            record = found
        }

        let planSettings = record?.runSettings ?? settings
        let localReady = LocalASRGeneratorFactory.make(settings: planSettings, supportDirectoryURL: layout.root) != nil
        let cloudConfigured = planSettings.cloudASREnabled && planSettings.cloudASRConsentAccepted
        let plan = CLIRunPlanner.plan(
            options: options,
            settings: settings,
            localRecognitionReady: localReady,
            cloudRecognitionConfigured: cloudConfigured,
            resumedRecord: record
        )
        if options.dryRun { return .plan(plan) }
        if let blocker = plan.blocker {
            return .summary(CLIRunSummary(
                status: blocker == .paidStageNotAllowed ? .refused : .notStarted,
                jobID: plan.jobID,
                message: plan.blockerMessage,
                paidStages: plan.paidStages.isEmpty ? nil : plan.paidStages
            ))
        }

        let session = CLIRunSession(options: options, layout: layout, settings: settings, environment: environment)
        return .summary(await session.run(record: record))
    }
}

/// Reads job records without changing the file (a dry run must not move a damaged file aside).
enum CLIJobFile {
    static func readRecords(at url: URL) -> [JobRecord] {
        guard let data = try? Data(contentsOf: url),
              let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let jobs = top["jobs"] as? [Any] else { return [] }
        let decoder = JobStore.decoder()
        return jobs.compactMap { raw in
            guard let object = raw as? [String: Any], JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
            return try? decoder.decode(JobRecord.self, from: data)
        }
    }
}

/// One real run.
@MainActor
final class CLIRunSession {
    private let options: CLIRunOptions
    private let layout: CLIStateLayout
    private let environment: CLIRunEnvironment
    /// The state directory's settings; with the stored tokens only for a paid run.
    private let settings: AppSettings
    private let engine: any DownloadEngine
    private var lastLine: String?
    /// Ctrl-C arrived; the task (once there is one) is cancelled.
    private var interrupted = false
    private var activeRunner: PipelineRunner?
    private var activeJobID: UUID?

    init(options: CLIRunOptions, layout: CLIStateLayout, settings: AppSettings, environment: CLIRunEnvironment) {
        self.options = options
        self.layout = layout
        self.environment = environment
        self.settings = options.allowPaid ? settings.withStoredCredentials(environment.credentialStore) : settings
        self.engine = environment.engine ?? Self.defaultEngine(layout: layout)
    }

    /// yt-dlp with sign-ins from `<state>/cookies` only: a link run never sends the app's
    /// saved YouTube or Bilibili session.
    static func defaultEngine(layout: CLIStateLayout) -> YtDlpEngine {
        YtDlpEngine(cookieJars: .directory(layout.cookiesDirectory))
    }

    /// Ctrl-C: cancel the task, so the runner stops yt-dlp, ffmpeg and whisper (SIGINT,
    /// then SIGKILL) and removes its temporary files, instead of leaving them running.
    private func interrupt() {
        guard !interrupted else { return }
        interrupted = true
        environment.progress("interrupted: cancelling")
        if let runner = activeRunner, let id = activeJobID { runner.cancel(id) }
    }

    private func interruptedSummary(jobID: UUID? = nil) -> CLIRunSummary {
        CLIRunSummary(status: .cancelled, jobID: jobID?.uuidString, message: "已取消。")
    }

    func run(record: JobRecord?) async -> CLIRunSummary {
        environment.installInterruptHandler { [weak self] in self?.interrupt() }
        do {
            try FileManager.default.createDirectory(at: layout.root, withIntermediateDirectories: true)
        } catch {
            return CLIRunSummary(status: .failed, failureKind: FailureKind.folderNotWritable.rawValue,
                                 message: "无法创建状态目录：\(layout.root.path)")
        }
        let store = JobStore(directory: layout.root)
        guard await store.claimOwnership() else {
            return CLIRunSummary(status: .notStarted, message: "另一个 moongate-cli 或月之门正在使用这个状态目录。")
        }
        defer { Task { await store.releaseOwnership() } }
        let snapshot = await store.load()
        if snapshot.isReadOnly {
            return CLIRunSummary(status: .notStarted, message: "jobs.json 来自更新版本的月之门，这个版本不改动它。")
        }
        if record == nil, !snapshot.records.isEmpty {
            let ids = snapshot.records.map(\.id.uuidString).joined(separator: ", ")
            return CLIRunSummary(
                status: .notStarted,
                message: "这个状态目录里还有未完成的任务（\(ids)）。用 --resume <id> 继续，或换一个 --state-dir。"
            )
        }

        let runner = makeRunner()
        activeRunner = runner
        let recorder = PipelineJobRecorder(store: store, startsRecording: false)
        runner.jobRecorder = recorder
        // Every change of the (only) task, as it happens; the same line is never printed twice.
        runner.onChange = { [weak self] items in
            if let item = items.last { self?.report(item) }
        }

        let jobID: UUID
        let needsComponents: Bool
        if let record {
            guard let resumed = snapshot.records.first(where: { $0.id == record.id }) else {
                return CLIRunSummary(status: .notStarted, jobID: record.id.uuidString, message: "任务记录已经不在了。")
            }
            let hasVideo = resumed.artifacts.contains {
                PipelineRunner.videoExtensions.contains(URL(fileURLWithPath: $0.path).pathExtension.lowercased())
                    && FileManager.default.fileExists(atPath: $0.path)
            }
            needsComponents = !hasVideo && resumed.kind == .download
            if needsComponents, let failure = await prepareComponents(for: runner) { return failure }
            if interrupted { return interruptedSummary(jobID: resumed.id) }
            let lock = await store.readLock(for: resumed.id)
            guard runner.resume(record: resumed, writerLock: lock) else {
                return CLIRunSummary(status: .notStarted, jobID: resumed.id.uuidString,
                                     message: "这个任务无法继续（视频不在了，或链接没能完整记下）。")
            }
            jobID = resumed.id
            if let item = runner.items.first(where: { $0.id == jobID }), item.isDeferredDraft {
                // The runner refused to start it (recognition not ready). Recording has not
                // begun, so jobs.json keeps the record and the same --resume works later.
                return Self.notStartedKeepingRecord(item)
            }
            recorder.startRecording()
        } else {
            recorder.startRecording()
            do {
                switch options.source {
                case .link(let link)?:
                    if let failure = await prepareComponents(for: runner) { return failure }
                    if interrupted { return interruptedSummary() }
                    jobID = try await enqueueLink(link, runner: runner)
                case .localFile(let file)?:
                    jobID = try await enqueueLocalFile(file, runner: runner)
                case nil:
                    return CLIRunSummary(status: .notStarted, message: "没有要处理的链接或文件。")
                }
            } catch let missing as PlatformSubtitlesUnavailable {
                return CLIRunSummary(
                    status: .refused,
                    message: "这个视频没有上传者提供的 \(missing.language) 字幕，要翻译得用付费服务。加 --allow-paid 再试，或改用 --platform-subtitles ai --allow-paid。",
                    paidStages: [JobRecord.PaidStage.translation.rawValue]
                )
            } catch {
                if interrupted { return interruptedSummary() }
                return Self.summary(forStartError: error)
            }
        }
        activeJobID = jobID
        if interrupted { runner.cancel(jobID) }

        if let item = runner.items.first(where: { $0.id == jobID }), item.isDeferredDraft {
            // A new task the runner refused to start (recognition not ready): say why, keep nothing.
            runner.remove(jobID)
            await recorder.flush()
            return CLIRunSummary(status: .notStarted, jobID: jobID.uuidString, title: item.title,
                                 message: item.statusText)
        }

        var continued = false
        while true {
            guard let item = runner.items.first(where: { $0.id == jobID }) else {
                return CLIRunSummary(status: .failed, jobID: jobID.uuidString, message: "任务意外消失。")
            }
            report(item)
            if Self.isTerminal(item) {
                if item.awaitingPaidConfirmation != nil, options.allowPaid, !continued, !interrupted {
                    continued = true
                    // jobs.json holds the waiting record before the task is put back in the
                    // queue; if the runner then refuses to start it (no cloud token, local
                    // recognition missing), nothing more is written and the record stays.
                    await recorder.flush()
                    recorder.stopRecording()
                    guard runner.continueAfterConfirmation(jobID) else {
                        let refused = runner.items.first(where: { $0.id == jobID }) ?? item
                        return Self.notStartedKeepingRecord(refused)
                    }
                    recorder.startRecording()
                    continue
                }
                await recorder.flush()
                return Self.summary(for: item)
            }
            try? await Task.sleep(nanoseconds: environment.pollNanoseconds)
        }
    }

    /// The task stays in jobs.json: once the reason is fixed, the same --resume continues it.
    static func notStartedKeepingRecord(_ item: PipelineItem) -> CLIRunSummary {
        let reason = item.statusText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hint = "任务记录保留着，解决后用 --resume \(item.id.uuidString) 继续。"
        return CLIRunSummary(status: .notStarted, jobID: item.id.uuidString, title: item.title,
                             message: reason.isEmpty ? hint : reason + " " + hint)
    }

    // MARK: Runner

    private func makeRunner() -> PipelineRunner {
        let allowPaid = options.allowPaid
        let supportDirectory = layout.root
        let runner = PipelineRunner(
            engine: engine,
            localASRRunProvider: { settings in
                LocalASRGeneratorFactory.make(settings: settings, supportDirectoryURL: supportDirectory)
            },
            // Cloud recognition costs money: without --allow-paid there is none.
            cloudASRRunProvider: { settings, local in
                allowPaid ? CloudASRGeneratorFactory.make(settings: settings, localASRGenerator: local) : nil
            },
            completionNotifier: nil,
            makeTranslator: environment.makeTranslator,
            makeBurner: environment.makeBurner,
            needsHEVCRelabel: environment.needsHEVCRelabel,
            concurrencySettings: settings
        )
        // What was read off a video's picture stays inside the state directory, like
        // everything else a run writes.
        runner.screenTextStage = environment.screenTextStage
            ?? ScreenTextStage(cacheDirectory: layout.screenTextCacheDirectory)
        if let glossStage = environment.glossStage { runner.glossStage = glossStage }
        runner.lyricsReferenceStage = environment.lyricsReferenceStage
            ?? LyricsReferenceStage(cacheDirectory: layout.lyricsCacheDirectory, version: MoongateBuildInfo.version)
        // `--resume --allow-paid` is the consent to pay for the on-screen text and the
        // term glosses again.
        runner.confirmsScreenTextOnResume = allowPaid
        // A resumed job keeps its own choices but takes the current service setup (the
        // record keeps no addresses or tokens), like a retry in the app.
        let current = settings
        runner.retrySettingsRefresher = { task in Self.resumedSettings(task, current: current) }
        runner.syncLocalASRGenerator(from: settings)
        return runner
    }

    /// The settings a resumed job runs with: its own choices, today's service setup.
    static func resumedSettings(_ task: AppSettings, current: AppSettings) -> AppSettings {
        var refreshed = task
        refreshed.translationBaseURL = current.translationBaseURL
        refreshed.aiBaseURL = current.aiBaseURL
        refreshed.summaryBaseURL = current.summaryBaseURL
        refreshed.cloudASRBaseURL = current.cloudASRBaseURL
        refreshed.translationAuthToken = current.translationAuthToken
        refreshed.aiAuthToken = current.aiAuthToken
        refreshed.summaryAuthToken = current.summaryAuthToken
        refreshed.cloudASRAuthToken = current.cloudASRAuthToken
        // Whether screenshots may be uploaded is today's answer, not the record's.
        refreshed.screenTextJudgement = current.screenTextJudgement
        refreshed.screenTextScreenshotConsentAccepted = current.screenTextScreenshotConsentAccepted
        // Looking up public lyrics sends the title and channel name to LRCLIB. Turned off in
        // the state directory, it stays off for a resumed job too, also one recorded by a
        // build without the setting (it reads as on), as in the app. A job's own "off" stays.
        if !current.lyricsReferenceEnabled { refreshed.lyricsReferenceEnabled = false }
        return refreshed
    }

    /// Prepares yt-dlp and deno under the state directory. A failure is the summary.
    private func prepareComponents(for runner: PipelineRunner) async -> CLIRunSummary? {
        guard let components = environment.makeComponents(layout, environment.progress) else { return nil }
        runner.components = components
        do {
            try await components.prepareForDownload(onActivity: nil)
            return nil
        } catch {
            let reason = (error as? ComponentPreparationFailed)?.shownReason ?? error.localizedDescription
            return CLIRunSummary(
                status: .failed,
                failureKind: FailureKind.componentMissing.rawValue,
                failureStage: FailureStage.prepareComponents.rawValue,
                message: reason
            )
        }
    }

    private func enqueueLink(_ link: String, runner: PipelineRunner) async throws -> UUID {
        environment.progress("reading the link")
        guard let candidate = try await engine.resolveCandidates(for: link).first else {
            throw MoongateError.sniffFailed("")
        }
        var info = try await engine.analyze(url: candidate.url)
        if candidate.kind == .pageMain || candidate.kind == .directFile,
           !candidate.title.isEmpty, candidate.title != info.title {
            info = VideoInfo(
                sourceURL: info.sourceURL, videoID: info.videoID, title: candidate.title,
                durationText: info.durationText, thumbnailURL: info.thumbnailURL,
                uploader: info.uploader, detectedLanguageCode: info.detectedLanguageCode,
                description: info.description,
                formats: info.formats, subtitles: info.subtitles,
                platformSubtitleHint: info.platformSubtitleHint
            )
        }
        guard let topFormatID = info.formats.first?.id else {
            throw MoongateError.analyzeFailed(CoreL10n.t(L.Main.noAvailableFormat))
        }
        let formatID = CLIRunPlanner.downloadFormatID(forTopFormat: topFormatID, settings: settings)
        if formatID != topFormatID {
            // Keep the disk-space check: the runner looks the size up by the downloaded id.
            info = VideoInfo(
                sourceURL: info.sourceURL, videoID: info.videoID, title: info.title,
                durationText: info.durationText, thumbnailURL: info.thumbnailURL,
                uploader: info.uploader, detectedLanguageCode: info.detectedLanguageCode,
                description: info.description,
                formats: CLIRunPlanner.formats(info.formats, downloading: formatID),
                subtitles: info.subtitles,
                platformSubtitleHint: info.platformSubtitleHint
            )
        }
        let target = CLIRunPlanner.targetLanguage(options: options, settings: settings)
        var runSettings = settings
        if let target { runSettings.translationTargetLanguage = target }
        let (mode, keepsSourceSubtitle) = options.choice.pipelineMode(translating: target != nil)
        runSettings.screenTextEnabled = options.screenText && mode.requiresTranslation
        runSettings.glossesEnabled = options.glosses && mode.requiresTranslation
        if let lyricsReference = options.lyricsReference { runSettings.lyricsReferenceEnabled = lyricsReference }
        let sourcePolicy = runSettings.subtitleRecognitionMode.sourcePolicy

        var subtitleLangs: [String] = []
        var autoSubtitleLangs: [String] = []
        var tracks: [SubtitleChoice] = []
        if mode != .off || keepsSourceSubtitle {
            var choices = info.subtitles
            let local = LocalASRGeneratorFactory.make(settings: runSettings, supportDirectoryURL: layout.root)
            if local != nil {
                let language = info.detectedLanguageCode ?? "auto"
                choices.append(SubtitleChoice(
                    languageCode: language,
                    label: TranslationLanguage.sourceDisplayName(for: language)
                        ?? CoreL10n.t(L.Ready.localASRAutoDetectLabel),
                    sourceKind: .localASR,
                    provider: "whisper.cpp",
                    variant: "local"
                ))
            }
            let cloudAvailable = options.allowPaid
                && CloudASRGeneratorFactory.make(settings: runSettings, localASRGenerator: local) != nil
            let decision = SubtitleSourceDecision.decide(
                videoTitle: info.title,
                detectedLanguageCode: info.detectedLanguageCode,
                targetLanguageCode: runSettings.translationTargetLanguage,
                preferredSourceLanguageCode: runSettings.preferredSourceLanguage,
                sourcePolicy: sourcePolicy,
                choices: choices,
                localASRAvailable: local != nil,
                cloudASRAvailable: cloudAvailable
            )
            // `--platform-subtitles use`: the video's own target-language subtitle comes
            // with the source and is the translation. Without `--allow-paid` the task may
            // not fall back to a paid translation when that file does not arrive.
            let translationCostsMoney = PipelineRunner.translationCostsMoney(runSettings)
            let planned = PlatformTargetSubtitle.requestedTracks(
                source: decision.selectedTrack,
                choices: choices,
                targetLanguageCode: runSettings.translationTargetLanguage,
                mode: mode,
                preference: options.platformSubtitles == .use ? .usePlatform : .aiTranslate,
                aiFallbackAllowed: options.allowPaid || !translationCostsMoney
            )
            tracks = planned.tracks
            subtitleLangs = planned.subtitleLangs
            autoSubtitleLangs = planned.autoSubtitleLangs
            if options.platformSubtitles == .use, translationCostsMoney, !options.allowPaid,
               Self.wouldPayToTranslate(mode: mode, tracks: tracks, targetLanguage: runSettings.translationTargetLanguage) {
                throw PlatformSubtitlesUnavailable(language: runSettings.translationTargetLanguage)
            }
        }
        let request = DownloadRequest(
            url: info.sourceURL,
            videoID: info.videoID,
            formatID: formatID,
            subtitleLangs: subtitleLangs,
            autoSubtitleLangs: autoSubtitleLangs,
            subtitleTracks: tracks,
            primarySubtitleTrackID: tracks.first?.id,
            preferredSubtitleLanguageCode: tracks.first.map { LanguageCatalog.normalize($0.languageCode) },
            sourceLanguageIntent: .automatic,
            subtitleSourcePolicy: sourcePolicy,
            destinationDirectory: layout.folder(forTitle: info.title),
            preferredTitle: (candidate.kind == .pageMain || candidate.kind == .directFile) ? info.title : nil,
            outputFormat: .original
        )
        return runner.enqueue(info: info, request: request, chineseMode: mode, settings: runSettings)
    }

    /// `--platform-subtitles use` without `--allow-paid`, and the video has no uploaded
    /// subtitle in the target language: translating would cost money, so nothing starts.
    struct PlatformSubtitlesUnavailable: Error {
        let language: String
    }

    /// Whether this task would need a translation service: it translates, has no
    /// platform target subtitle to use, and its source is not already in the target
    /// language (then the source is the result and nothing is translated).
    static func wouldPayToTranslate(mode: ChineseSubtitleMode, tracks: [SubtitleChoice], targetLanguage: String) -> Bool {
        guard mode.requiresTranslation else { return false }
        if tracks.contains(where: { $0.metadata[PlatformTargetSubtitle.roleKey] == PlatformTargetSubtitle.roleValue }) {
            return false
        }
        if let source = tracks.first?.languageCode,
           TranslationLanguage.matches(source: LanguageCatalog.normalize(source), target: targetLanguage) {
            return false
        }
        return true
    }

    /// Like the app's import: the file is copied (cloned on APFS) into its own folder, never
    /// moved or changed, and the copy is processed without any download.
    private func enqueueLocalFile(_ file: URL, runner: PipelineRunner) async throws -> UUID {
        let title = file.deletingPathExtension().lastPathComponent
        let folder = layout.folder(forTitle: title)
        let copy = try await Task.detached(priority: .userInitiated) { () throws -> URL in
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = UniqueFilename.url(
                in: folder,
                stem: file.deletingPathExtension().lastPathComponent,
                ext: file.pathExtension
            )
            try fileManager.copyItem(at: file, to: destination)
            return destination
        }.value
        environment.progress("copied \(file.lastPathComponent) to \(copy.path)")

        let itemID = UUID()
        let target = CLIRunPlanner.targetLanguage(options: options, settings: settings)
        var runSettings = settings
        if let target { runSettings.translationTargetLanguage = target }
        let (mode, keepsSourceSubtitle) = options.choice.pipelineMode(translating: target != nil)
        runSettings.screenTextEnabled = options.screenText && mode.requiresTranslation
        runSettings.glossesEnabled = options.glosses && mode.requiresTranslation
        if let lyricsReference = options.lyricsReference { runSettings.lyricsReferenceEnabled = lyricsReference }
        var tracks: [SubtitleChoice] = []
        var policy: SubtitleSourcePolicy = .autoBest
        if mode != .off || keepsSourceSubtitle {
            let localReady = LocalASRGeneratorFactory.make(settings: runSettings, supportDirectoryURL: layout.root) != nil
            let kind: SubtitleSourceKind = localReady ? .localASR : .cloudASR
            tracks = [SubtitleChoice(
                languageCode: "auto",
                label: CoreL10n.t(kind == .cloudASR ? L.Download.cloudRecognitionTrack : L.Download.localRecognitionTrack),
                sourceKind: kind,
                provider: kind == .localASR ? "whisper.cpp" : "library",
                variant: "import"
            )]
            policy = kind == .cloudASR ? .cloudASR : .forceLocalASR
        }
        let source = "moongate-library://\(itemID.uuidString)"
        let request = DownloadRequest(
            url: source,
            videoID: "library-\(itemID.uuidString)",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: tracks,
            primarySubtitleTrackID: tracks.first?.id,
            preferredSubtitleLanguageCode: tracks.first?.languageCode,
            sourceLanguageIntent: .automatic,
            subtitleSourcePolicy: policy,
            destinationDirectory: folder,
            preferredTitle: title,
            outputFormat: .original
        )
        let info = VideoInfo(
            sourceURL: source,
            videoID: request.videoID,
            title: title,
            durationText: nil,
            thumbnailURL: nil,
            uploader: nil,
            formats: [FormatChoice(id: "best", label: CoreL10n.t(L.Download.reprocessFormatLabel))],
            subtitles: tracks
        )
        return runner.enqueueReprocess(
            info: info,
            request: request,
            chineseMode: mode,
            settings: runSettings,
            existingFiles: [copy],
            libraryItemID: itemID,
            libraryVersionID: UUID(),
            reuseExistingArtifacts: true
        )
    }

    // MARK: Reporting

    private func report(_ item: PipelineItem) {
        let line = Self.progressLine(for: item)
        guard line != lastLine else { return }
        lastLine = line
        environment.progress(line)
    }

    static func progressLine(for item: PipelineItem) -> String {
        var parts = [stageName(item.stage)]
        if item.isPaused { parts.append("paused") }
        if let overall = item.overallProgress {
            parts.append("\(Int((min(max(overall, 0), 1) * 100).rounded()))%")
        }
        if let status = item.statusText?.trimmingCharacters(in: .whitespacesAndNewlines), !status.isEmpty {
            parts.append(status)
        }
        return parts.joined(separator: "  ")
    }

    static func stageName(_ stage: PipelineRunner.ItemStage) -> String {
        switch stage {
        case .queued: return "queued"
        case .cancelling: return "cancelling"
        case .downloading: return "downloading"
        case .translating: return "translating"
        case .burning: return "burning"
        case .done: return "done"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    static func isTerminal(_ item: PipelineItem) -> Bool {
        guard item.task == nil else { return false }
        switch item.stage {
        case .done, .failed, .cancelled: return true
        case .queued, .cancelling, .downloading, .translating, .burning: return false
        }
    }

    static func summary(for item: PipelineItem) -> CLIRunSummary {
        let files = item.resultFiles.map(\.path)
        let failure = item.failure
        switch item.stage {
        case .done:
            return CLIRunSummary(
                status: item.partialFailure ? .partial : .done,
                jobID: item.id.uuidString,
                title: item.title,
                files: files,
                failureKind: item.partialFailure ? failure?.kind.rawValue : nil,
                failureStage: item.partialFailure ? failure?.stage?.rawValue : nil,
                message: item.statusText
            )
        case .failed(let reason):
            if let stage = item.awaitingPaidConfirmation {
                return CLIRunSummary(
                    status: .awaitingConfirmation,
                    jobID: item.id.uuidString,
                    title: item.title,
                    files: files,
                    message: reason + " 加 --allow-paid 再用 --resume \(item.id.uuidString) 继续。",
                    paidStages: [stage.rawValue]
                )
            }
            return CLIRunSummary(
                status: .failed,
                jobID: item.id.uuidString,
                title: item.title,
                files: files,
                failureKind: (failure?.kind ?? .other).rawValue,
                failureStage: failure?.stage?.rawValue,
                message: reason
            )
        case .cancelled:
            return CLIRunSummary(status: .cancelled, jobID: item.id.uuidString, title: item.title, files: files,
                                 message: item.statusText)
        case .queued, .cancelling, .downloading, .translating, .burning:
            return CLIRunSummary(status: .failed, jobID: item.id.uuidString, title: item.title, files: files)
        }
    }

    /// Reading the link (or copying the file) failed before any task existed: the failure
    /// the engine classified, and its sanitized sentence, never raw output.
    static func summary(forStartError error: Error) -> CLIRunSummary {
        let failure = error.moongateFailure
        return CLIRunSummary(
            status: .failed,
            failureKind: (failure?.kind ?? .other).rawValue,
            failureStage: failure?.stage?.rawValue,
            message: LinkFailureClassifier.sanitizedReason(error.localizedDescription)
        )
    }
}
