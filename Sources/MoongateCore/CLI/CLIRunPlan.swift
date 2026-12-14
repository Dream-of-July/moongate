import Foundation

/// Everything `moongate-cli run` keeps lives under `--state-dir`: its settings (optional,
/// read only), the job records, the managed components and the files it makes. Nothing is
/// written anywhere else, so the app's own support directory is only touched when the
/// state directory points there.
public struct CLIStateLayout: Equatable, Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    /// Optional; the app's settings format. Read, never written.
    public var settingsFile: URL { root.appendingPathComponent("settings.json") }
    /// The job records (`JobStore`), as the app keeps them beside its library.
    public var jobsFile: URL { root.appendingPathComponent("jobs.json") }
    /// yt-dlp and deno, installed here when a link needs them.
    public var componentsDirectory: URL { root.appendingPathComponent("components", isDirectory: true) }
    /// Site sign-ins for links (`<site>.txt`, the app's cookie-jar format), read only from
    /// here: a run never uses the app's own saved sign-ins.
    public var cookiesDirectory: URL { root.appendingPathComponent("cookies", isDirectory: true) }
    /// What `--screen-text` read off each video's picture, so another language does not
    /// read it again. Kept here, not in the user's caches folder.
    public var screenTextCacheDirectory: URL {
        root.appendingPathComponent("cache", isDirectory: true).appendingPathComponent("ScreenText", isDirectory: true)
    }
    /// LRCLIB's answers for `--lyrics-reference`, kept here like everything else a run writes.
    public var lyricsCacheDirectory: URL {
        root.appendingPathComponent("cache", isDirectory: true).appendingPathComponent("Lyrics", isDirectory: true)
    }
    /// One folder per video.
    public var outputDirectory: URL { root.appendingPathComponent("downloads", isDirectory: true) }

    /// The folder of one video, named after its title like the app's download folders.
    public func folder(forTitle title: String) -> URL {
        outputDirectory.appendingPathComponent(Self.folderName(title), isDirectory: true)
    }

    static func folderName(_ title: String) -> String {
        var name = title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:\0").union(.newlines))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count > 80 {
            name = String(name.prefix(80)).trimmingCharacters(in: .whitespaces)
        }
        while name.hasSuffix(".") { name.removeLast() }
        return name.isEmpty ? "video" : name
    }
}

extension AppSettings {
    /// The settings of a CLI state directory: `settings.json` there when it exists, else the
    /// defaults. Read only: nothing is migrated, backed up or rewritten, and credentials are
    /// never taken from the file (see `withStoredCredentials()`).
    public static func cliRunSettings(in layout: CLIStateLayout) throws -> AppSettings {
        let url = layout.settingsFile
        guard FileManager.default.fileExists(atPath: url.path) else { return AppSettings() }
        let data = try Data(contentsOf: url)
        do {
            return try JSONDecoder().decode(AppSettings.self, from: data).withClearedTokens()
        } catch {
            throw CLIRunOptions.UsageError("状态目录里的 settings.json 无法读取：\(url.path)。修好它或换一个 --state-dir。")
        }
    }

    /// These settings with the four API tokens from the credential store (the Keychain in
    /// the CLI). Nothing is written: a token is only read.
    public func withStoredCredentials(_ store: CredentialStore = AppSettings.credentialStore) -> AppSettings {
        var copy = self
        copy.translationAuthToken = store.get(Self.translationTokenKey) ?? ""
        copy.aiAuthToken = store.get(Self.aiTokenKey) ?? ""
        copy.summaryAuthToken = store.get(Self.summaryTokenKey) ?? ""
        copy.cloudASRAuthToken = store.get(Self.cloudASRTokenKey) ?? ""
        return copy
    }
}

/// What a run will do, worked out before anything runs. `--dry-run` prints it; a real run
/// stops here when `blocker` is set.
public struct CLIRunPlan: Codable, Equatable, Sendable {
    public enum Blocker: String, Codable, Sendable {
        /// A paid stage is needed and `--allow-paid` was not given.
        case paidStageNotAllowed
        /// The video needs subtitles and neither local nor cloud recognition is set up.
        case recognitionUnavailable
    }

    public var command: String
    public var sourceKind: String?
    /// The link without `user:pass@`, fragment or unknown query items; or the file path.
    public var source: String?
    public var jobID: String?
    public var choice: CLIRunChoice?
    public var subtitleMode: String?
    public var translateTo: String?
    /// How the subtitles are found: `none`, `platformOrLocal`, `local`, `cloud`.
    public var recognition: String
    public var steps: [String]
    /// The paid stages this run needs.
    public var paidStages: [String]
    public var allowPaid: Bool
    public var blocker: Blocker?
    public var blockerMessage: String?
    public var stateDirectory: String
    public var jobsFile: String
    public var outputDirectory: String
    public var componentsDirectory: String?

    public var isBlocked: Bool { blocker != nil }
}

extension CLIRunChoice {
    /// The subtitle mode of the pipeline, and whether an off-mode run still keeps the
    /// source subtitle as its result (the app's "subtitle file, no translation").
    func pipelineMode(translating: Bool) -> (mode: ChineseSubtitleMode, keepsSourceSubtitle: Bool) {
        switch (self, translating) {
        case (.video, _): return (.off, false)
        case (.subtitles, true): return (.srtOnly, false)
        case (.subtitles, false): return (.off, true)
        case (.burn, true): return (.burnIn, false)
        case (.burn, false): return (.burnOriginal, false)
        }
    }

    var needsSubtitles: Bool { self != .video }
}

extension SubtitleRecognitionMode {
    /// The source policy of a new task, as the app derives it from Settings.
    var sourcePolicy: SubtitleSourcePolicy {
        switch self {
        case .alwaysLocal: return .forceLocalASR
        case .platformOnly: return .forcePlatform
        case .automatic: return .autoBest
        }
    }
}

/// Works out the plan. Pure apart from the recognition probes the caller passes in.
public enum CLIRunPlanner {
    /// The format `run` downloads. At 2K/4K (a top tier of at least 1440), when the
    /// person's default download format is "Automatic" (as in the app), the tier's
    /// exact size becomes the same automatic choice the app makes for it: that size,
    /// H.265 first, converted after downloading when only AV1/VP9 exist. Below 1440,
    /// for any other default, or a format that names no height, the exact tier stays
    /// as it is, so smaller downloads are unchanged.
    public static func downloadFormatID(
        forTopFormat formatID: String,
        settings: AppSettings,
        playableCodecs: [VideoCodecFamily] = VideoCodecFamily.playableOnThisMac
    ) -> String {
        guard settings.downloadPrefersPlayableFormat,
              (settings.lastOutputFormat ?? .original) == .original,
              !playableCodecs.isEmpty,
              let height = DownloadResolution.height(inExactFormat: formatID),
              height >= PlaybackConversion.minimumShortSide,
              let limit = DownloadResolution.limit(forExactFormat: formatID) else {
            return formatID
        }
        return limit.identifier(preferring: playableCodecs)
    }

    /// The probed formats, plus the automatic choice `run` downloads when
    /// `downloadFormatID` swapped the top tier for one. The runner checks disk space
    /// with the size of the format a task downloads, found by its id; the automatic
    /// choice gets the top tier's estimate (that size's largest stream plus the best
    /// audio, from yt-dlp's filesize/filesize_approx), the same number the exact
    /// tier was checked with. No estimate, no check, as before. Appended last, so
    /// the probed list and its first entry are unchanged.
    public static func formats(
        _ formats: [FormatChoice],
        downloading formatID: String
    ) -> [FormatChoice] {
        guard let top = formats.first, top.id != formatID,
              !formats.contains(where: { $0.id == formatID }) else {
            return formats
        }
        return formats + [FormatChoice(
            id: formatID,
            label: top.label,
            detail: top.detail,
            isAudioOnly: top.isAudioOnly,
            hdrAvailable: top.hdrAvailable,
            // The automatic choice may pick another codec than the tier's largest stream.
            sourceVCodec: nil,
            sourceContainer: nil,
            estimatedBytes: top.estimatedBytes
        )]
    }

    /// The name of the on-screen text step among a plan's paid stages. It is not a
    /// `JobRecord.PaidStage` (a new case there would make older builds unable to read the
    /// job record): the runner keeps this step under translation.
    public static let screenTextPaidStage = "screenText"

    /// The on-screen text of this translated subtitle is already written.
    static func screenTextIsDone(translatedSubtitle path: String?) -> Bool {
        guard let path, FileManager.default.fileExists(atPath: path) else { return false }
        return ScreenTextStage.completedSidecar(forTranslatedSubtitle: URL(fileURLWithPath: path)) != nil
    }

    /// The name of the term gloss step among a plan's paid stages. Like the on-screen
    /// text step it is not a `JobRecord.PaidStage`.
    public static let glossesPaidStage = "glosses"

    /// The glosses of this translated subtitle are already written.
    static func glossesAreDone(translatedSubtitle path: String?) -> Bool {
        guard let path, FileManager.default.fileExists(atPath: path) else { return false }
        return GlossStage.completedSidecar(forTranslatedSubtitle: URL(fileURLWithPath: path)) != nil
    }

    /// The step of the term glosses, and its paid stage when it will run. Glosses need
    /// DeepSeek's own service (which costs money); with any other, the step is skipped.
    private static func planGlosses(_ plan: inout CLIRunPlan, settings: AppSettings) {
        if GlossAvailability.of(settings).isAvailable {
            plan.steps.append("pick the terms to gloss and check them on the web with DeepSeek (paid)")
            plan.paidStages.append(glossesPaidStage)
        } else {
            plan.steps.append("skip the term glosses: they need DeepSeek's official service")
        }
    }

    /// - Parameters:
    ///   - localRecognitionReady: local whisper is set up in these settings.
    ///   - cloudRecognitionConfigured: cloud recognition is switched on and agreed to in these
    ///     settings (its token is not checked: it is only read for a paid run).
    public static func plan(
        options: CLIRunOptions,
        settings: AppSettings,
        localRecognitionReady: Bool,
        cloudRecognitionConfigured: Bool,
        resumedRecord: JobRecord? = nil
    ) -> CLIRunPlan {
        let layout = CLIStateLayout(root: options.stateDirectory)
        var plan = CLIRunPlan(
            command: options.resumeJobID == nil ? "run" : "resume",
            sourceKind: nil,
            source: nil,
            jobID: options.resumeJobID?.uuidString,
            choice: options.resumeJobID == nil ? options.choice : nil,
            subtitleMode: nil,
            translateTo: nil,
            recognition: "none",
            steps: [],
            paidStages: [],
            allowPaid: options.allowPaid,
            blocker: nil,
            blockerMessage: nil,
            stateDirectory: layout.root.path,
            jobsFile: layout.jobsFile.path,
            outputDirectory: layout.outputDirectory.path,
            componentsDirectory: nil
        )
        if options.resumeJobID != nil {
            planResume(&plan, record: resumedRecord, settings: settings, layout: layout, allowPaid: options.allowPaid)
        } else {
            planNewRun(
                &plan,
                options: options,
                settings: settings,
                layout: layout,
                localRecognitionReady: localRecognitionReady,
                cloudRecognitionConfigured: cloudRecognitionConfigured
            )
        }
        if !plan.paidStages.isEmpty, !options.allowPaid, plan.blocker == nil {
            plan.blocker = .paidStageNotAllowed
            plan.blockerMessage = "这次需要付费服务（\(plan.paidStages.joined(separator: "、"))），没有加 --allow-paid，所以不运行。"
        }
        return plan
    }

    /// The target language of a new run, nil when it does not translate.
    public static func targetLanguage(options: CLIRunOptions, settings: AppSettings) -> String? {
        guard options.choice.needsSubtitles else { return nil }
        switch options.translation {
        case .none: return nil
        case .target(let language): return language
        case .settingsDefault:
            let language = settings.translationTargetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
            return language.isEmpty ? nil : language
        }
    }

    /// The dry-run line of the lyrics reference: it sends only the song title and channel name.
    static func lyricsReferenceStep(enabled: Bool) -> String {
        enabled
            ? "for a recognized song, check it against public lyrics from LRCLIB (sends only the song title and channel name)"
            : "do not check songs against public lyrics"
    }

    private static func planNewRun(
        _ plan: inout CLIRunPlan,
        options: CLIRunOptions,
        settings: AppSettings,
        layout: CLIStateLayout,
        localRecognitionReady: Bool,
        cloudRecognitionConfigured: Bool
    ) {
        let target = targetLanguage(options: options, settings: settings)
        let (mode, _) = options.choice.pipelineMode(translating: target != nil)
        plan.subtitleMode = mode.rawValue
        plan.translateTo = target
        var runSettings = settings
        if let target { runSettings.translationTargetLanguage = target }
        if let lyricsReference = options.lyricsReference { runSettings.lyricsReferenceEnabled = lyricsReference }

        switch options.source {
        case .link(let link)?:
            plan.sourceKind = "link"
            plan.source = JobURLSanitizer.sanitize(link).url
            plan.componentsDirectory = layout.componentsDirectory.path
            plan.steps.append("prepare yt-dlp and deno in \(layout.componentsDirectory.path)")
            plan.steps.append("read the link")
            plan.steps.append("download into \(layout.outputDirectory.path)/<title>")
            if options.choice.needsSubtitles {
                // Platform subtitles first, else local recognition; cloud recognition only
                // when it is allowed to cost money.
                plan.recognition = "platformOrLocal"
                plan.steps.append(
                    "pick the subtitle source (platform subtitles\(localRecognitionReady ? " or local recognition" : "")"
                        + "\(options.allowPaid && cloudRecognitionConfigured ? " or cloud recognition" : ""))"
                )
            }
        case .localFile(let file)?:
            plan.sourceKind = "localFile"
            plan.source = file.path
            plan.steps.append("copy the file into \(layout.outputDirectory.path)/<title>")
            if options.choice.needsSubtitles {
                // Like the app's import: on this Mac first, else in the cloud.
                if localRecognitionReady {
                    plan.recognition = "local"
                    plan.steps.append("recognize speech on this Mac")
                } else if cloudRecognitionConfigured {
                    plan.recognition = "cloud"
                    plan.paidStages.append(JobRecord.PaidStage.cloudRecognition.rawValue)
                    plan.steps.append("recognize speech in the cloud (paid)")
                } else {
                    plan.blocker = .recognitionUnavailable
                    plan.blockerMessage = "本地视频要字幕得先识别语音，但这个状态目录的设置里既没有可用的本机识别，也没有开启云端识别。"
                }
            }
        case nil:
            break
        }

        if mode.requiresTranslation, let target {
            let paid = PipelineRunner.translationCostsMoney(runSettings)
            let engine = runSettings.effectiveTranslationConfig.engine
            if options.platformSubtitles == .use, case .link? = options.source {
                // Whether the video has its own subtitle is known only after reading the
                // link; without --allow-paid a video without one stops before anything starts.
                let otherwise: String
                if !paid {
                    otherwise = "translate with \(engine.cliValue)"
                } else if options.allowPaid {
                    otherwise = "translate with \(engine.cliValue) (paid)"
                } else {
                    otherwise = "stop, since translating needs --allow-paid"
                }
                plan.steps.append("use the video's own \(target) subtitles (uploaded, not automatic) as the translation; without them, \(otherwise)")
                // The AI fallback may run, and it is paid.
                if paid, options.allowPaid { plan.paidStages.append(JobRecord.PaidStage.translation.rawValue) }
            } else {
                plan.steps.append("translate into \(target) with \(engine.cliValue)\(paid ? " (paid)" : "")")
                if paid { plan.paidStages.append(JobRecord.PaidStage.translation.rawValue) }
            }
            plan.steps.append(lyricsReferenceStep(enabled: runSettings.lyricsReferenceEnabled))
            if options.screenText {
                // Asking the model about the texts costs what translating costs.
                plan.steps.append("read the text in the picture on this Mac and translate what matters\(paid ? " (paid)" : "")")
                if paid { plan.paidStages.append(screenTextPaidStage) }
            }
            if options.glosses { planGlosses(&plan, settings: runSettings) }
        }
        if mode.requiresBurner {
            plan.steps.append("burn the subtitles into the video")
        }
        plan.steps.append("write a summary")
    }

    private static func planResume(
        _ plan: inout CLIRunPlan,
        record: JobRecord?,
        settings: AppSettings,
        layout: CLIStateLayout,
        allowPaid: Bool
    ) {
        guard let record else { return }
        plan.sourceKind = record.kind == .download ? "link" : "localFile"
        plan.source = record.request.url
        plan.subtitleMode = record.subtitleMode.rawValue
        let runSettings = record.runSettings ?? settings
        plan.translateTo = record.subtitleMode.requiresTranslation ? runSettings.translationTargetLanguage : nil
        let request = record.request.downloadRequest
        let hasVideo = record.artifacts.contains {
            PipelineRunner.videoExtensions.contains(URL(fileURLWithPath: $0.path).pathExtension.lowercased())
                && FileManager.default.fileExists(atPath: $0.path)
        }
        if !hasVideo, record.kind == .download {
            plan.componentsDirectory = layout.componentsDirectory.path
            plan.steps.append("prepare yt-dlp and deno in \(layout.componentsDirectory.path)")
            plan.steps.append("continue the download")
        }
        func exists(_ path: String?) -> Bool { path.map { FileManager.default.fileExists(atPath: $0) } ?? false }
        if request.subtitleSourcePolicy == .cloudASR, !exists(record.cloudRecognitionSubtitle) {
            plan.recognition = "cloud"
            plan.paidStages.append(JobRecord.PaidStage.cloudRecognition.rawValue)
            plan.steps.append("recognize speech in the cloud (paid)")
        } else if request.primarySubtitleTrack?.sourceKind == .localASR {
            plan.recognition = "local"
        } else if request.primarySubtitleTrack != nil {
            plan.recognition = "platformOrLocal"
        }
        if record.subtitleMode.requiresTranslation, !exists(record.translatedSubtitle) {
            let paid = PipelineRunner.translationCostsMoney(runSettings)
            if request.platformTargetUse == .platform {
                // The video's own subtitle is the translation. Only a task allowed to fall
                // back to AI, without that file on disk any more, may pay.
                let fileKept = request.platformTargetTrack.map { track in
                    record.artifacts.contains { artifact in
                        let url = URL(fileURLWithPath: artifact.path)
                        return !TranslationLanguage.isTranslatedSubtitleFileName(url.lastPathComponent)
                            && ["srt", "vtt"].contains(url.pathExtension.lowercased())
                            && PipelineRunner.langCode(of: url) == track.languageCode.lowercased()
                            && FileManager.default.fileExists(atPath: url.path)
                    }
                } ?? false
                let mayPay = paid && request.platformTargetAllowsAIFallback && !fileKept
                plan.steps.append("use the video's own subtitles as the translation\(mayPay ? "; without them, translate (paid)" : "")")
                if mayPay { plan.paidStages.append(JobRecord.PaidStage.translation.rawValue) }
            } else {
                plan.steps.append("translate\(paid ? " (paid)" : "")")
                if paid { plan.paidStages.append(JobRecord.PaidStage.translation.rawValue) }
            }
        }
        if record.subtitleMode.requiresTranslation, runSettings.screenTextEnabled,
           !screenTextIsDone(translatedSubtitle: record.translatedSubtitle) {
            let paid = PipelineRunner.translationCostsMoney(runSettings)
            plan.steps.append("read the text in the picture on this Mac and translate what matters\(paid ? " (paid)" : "")")
            if paid { plan.paidStages.append(screenTextPaidStage) }
        }
        if record.subtitleMode.requiresTranslation, runSettings.glossesEnabled,
           !glossesAreDone(translatedSubtitle: record.translatedSubtitle) {
            // The record keeps no service address: whether DeepSeek is set up is today's answer.
            var current = runSettings
            current.translationBaseURL = settings.translationBaseURL
            current.aiBaseURL = settings.aiBaseURL
            planGlosses(&plan, settings: current)
        }
        if record.subtitleMode.requiresBurner { plan.steps.append("burn the subtitles into the video") }
        plan.steps.append("write a summary")
    }
}
