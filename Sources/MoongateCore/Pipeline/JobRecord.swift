import Foundation

/// What `jobs.json` keeps about one started, unfinished pipeline task, so a force quit,
/// a crash or a power loss can carry on where the task was.
///
/// Never holds a credential: no API key or token (the per-run settings keep an allow-list
/// of keys, none of them a service address or token), no cookie contents or cookie paths
/// (cookies are rebuilt per run from the cookie jar), and no `user:pass@` in a URL (see
/// `JobURLSanitizer`). A resumed task reads the current service setup and credentials
/// through the runner's `retrySettingsRefresher`, the same way a retry does.
public struct JobRecord: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public enum Kind: String, Codable, Sendable {
        /// Fetches the video itself.
        case download
        /// Started from files that already exist (a reprocess).
        case reprocess
    }

    /// Where the task was. `awaitingConfirmation` is a resumed task that stopped right
    /// before a stage that costs money and waits for the person to say Continue.
    public enum Stage: String, Codable, Sendable {
        case queued
        case downloading
        case translating
        case burning
        case awaitingConfirmation
    }

    /// A stage that calls a paid service.
    public enum PaidStage: String, Codable, Sendable, Equatable, Hashable {
        case cloudRecognition
        case translation
    }

    public struct Artifact: Codable, Equatable, Sendable {
        public enum Role: String, Codable, Sendable {
            case video
            case subtitle
            case other
        }

        public var role: Role
        /// Absolute path. Artifacts may sit outside the destination folder (imported
        /// subtitles, the files a reprocess started from).
        public var path: String
        public var size: Int64?

        public init(role: Role, path: String, size: Int64?) {
            self.role = role
            self.path = path
            self.size = size
        }
    }

    public struct Track: Codable, Equatable, Sendable {
        public var languageCode: String
        public var label: String
        public var sourceKind: SubtitleSourceKind
        public var provider: String
        public var variant: String?
        public var qualityHint: String?
        public var metadata: [String: String]

        init(_ choice: SubtitleChoice) {
            languageCode = choice.languageCode
            label = choice.label
            sourceKind = choice.sourceKind
            provider = choice.provider
            variant = choice.variant
            qualityHint = choice.qualityHint
            // A track's metadata may hold a manifest or page URL; it gets the same URL rule.
            metadata = choice.metadata.mapValues { value in
                JobURLSanitizer.looksLikeWebURL(value) ? JobURLSanitizer.sanitize(value).url : value
            }
        }

        var choice: SubtitleChoice {
            SubtitleChoice(
                languageCode: languageCode,
                label: label,
                sourceKind: sourceKind,
                provider: provider,
                variant: variant,
                qualityHint: qualityHint,
                metadata: metadata
            )
        }
    }

    /// `DownloadRequest`, with its URL sanitized.
    public struct Request: Codable, Equatable, Sendable {
        public var url: String
        public var videoID: String
        public var formatID: String
        public var subtitleLangs: [String]
        public var autoSubtitleLangs: [String]
        public var subtitleTracks: [Track]
        public var primarySubtitleTrackID: String?
        public var preferredSubtitleLanguageCode: String?
        public var sourceLanguageIntent: SourceLanguageIntent
        public var subtitleSourcePolicy: SubtitleSourcePolicy
        public var importedSubtitleFile: String?
        /// The same folder and title give the same yt-dlp output name, so yt-dlp finds
        /// and continues its own `.part` file.
        public var destinationDirectory: String
        public var preferredTitle: String?
        public var preferHDR: Bool
        public var outputFormat: OutputFormat

        init(_ request: DownloadRequest, sanitizedURL: String) {
            url = sanitizedURL
            videoID = request.videoID
            formatID = request.formatID
            subtitleLangs = request.subtitleLangs
            autoSubtitleLangs = request.autoSubtitleLangs
            subtitleTracks = request.subtitleTracks.map(Track.init)
            primarySubtitleTrackID = request.primarySubtitleTrackID
            preferredSubtitleLanguageCode = request.preferredSubtitleLanguageCode
            sourceLanguageIntent = request.sourceLanguageIntent
            subtitleSourcePolicy = request.subtitleSourcePolicy
            importedSubtitleFile = request.importedSubtitleFileURL?.path
            destinationDirectory = request.destinationDirectory.path
            preferredTitle = request.preferredTitle
            preferHDR = request.preferHDR
            outputFormat = request.outputFormat
        }

        public var downloadRequest: DownloadRequest {
            DownloadRequest(
                url: url,
                videoID: videoID,
                formatID: formatID,
                subtitleLangs: subtitleLangs,
                autoSubtitleLangs: autoSubtitleLangs,
                subtitleTracks: subtitleTracks.map(\.choice),
                primarySubtitleTrackID: primarySubtitleTrackID,
                preferredSubtitleLanguageCode: preferredSubtitleLanguageCode,
                sourceLanguageIntent: sourceLanguageIntent,
                subtitleSourcePolicy: subtitleSourcePolicy,
                importedSubtitleFileURL: importedSubtitleFile.map { URL(fileURLWithPath: $0) },
                destinationDirectory: URL(fileURLWithPath: destinationDirectory, isDirectory: true),
                preferredTitle: preferredTitle,
                preferHDR: preferHDR,
                outputFormat: outputFormat
            )
        }
    }

    /// What the pipeline reads from `VideoInfo`. Only the chosen format is kept (its
    /// size drives the disk check); the subtitle list is not used after the start.
    public struct Info: Codable, Equatable, Sendable {
        public struct Format: Codable, Equatable, Sendable {
            public var id: String
            public var label: String
            public var detail: String?
            public var isAudioOnly: Bool
            public var hdrAvailable: Bool
            public var sourceVCodec: String?
            public var sourceContainer: String?
            public var estimatedBytes: Int64?
        }

        public var sourceURL: String
        public var videoID: String
        public var title: String
        public var durationText: String?
        public var thumbnailURL: String?
        public var uploader: String?
        public var detectedLanguageCode: String?
        public var format: Format?

        init(_ info: VideoInfo, formatID: String) {
            sourceURL = JobURLSanitizer.sanitize(info.sourceURL).url
            videoID = info.videoID
            title = info.title
            durationText = info.durationText
            thumbnailURL = info.thumbnailURL.map { JobURLSanitizer.sanitize($0.absoluteString).url }
            uploader = info.uploader
            detectedLanguageCode = info.detectedLanguageCode
            format = info.formats.first(where: { $0.id == formatID }).map {
                Format(
                    id: $0.id,
                    label: $0.label,
                    detail: $0.detail,
                    isAudioOnly: $0.isAudioOnly,
                    hdrAvailable: $0.hdrAvailable,
                    sourceVCodec: $0.sourceVCodec,
                    sourceContainer: $0.sourceContainer,
                    estimatedBytes: $0.estimatedBytes
                )
            }
        }

        public var videoInfo: VideoInfo {
            let formats = format.map {
                [FormatChoice(
                    id: $0.id,
                    label: $0.label,
                    detail: $0.detail,
                    isAudioOnly: $0.isAudioOnly,
                    hdrAvailable: $0.hdrAvailable,
                    sourceVCodec: $0.sourceVCodec,
                    sourceContainer: $0.sourceContainer,
                    estimatedBytes: $0.estimatedBytes
                )]
            } ?? []
            return VideoInfo(
                sourceURL: sourceURL,
                videoID: videoID,
                title: title,
                durationText: durationText,
                thumbnailURL: thumbnailURL.flatMap(URL.init(string:)),
                uploader: uploader,
                detectedLanguageCode: detectedLanguageCode,
                formats: formats,
                subtitles: []
            )
        }
    }

    public var id: UUID
    public var libraryItemID: UUID
    public var libraryVersionID: UUID
    public var kind: Kind
    public var title: String
    /// False when sanitizing changed what the link points at (a dropped query item or
    /// `user:pass@`). The download stage is then not resumed from this record.
    public var sourceURLIsReplayable: Bool
    public var request: Request
    public var info: Info
    public var subtitleMode: ChineseSubtitleMode
    /// The per-run settings, limited to `JobRecord.keptSettingsKeys`.
    public var settings: [String: JobJSONValue]
    public var stage: Stage
    public var phase: String?
    public var isPaused: Bool
    public var isConversionPending: Bool
    /// True when the 2K/4K playback conversion failed and the original was kept, so a
    /// resumed task still says so. Only `true` or nil; nil is left out of the file, and
    /// builds that predate the key ignore it.
    public var playbackConversionKeptOriginal: Bool?
    public var artifacts: [Artifact]
    public var downloadedVideo: String?
    /// The H.265 file a playback conversion that ran in the background finished, while
    /// the task had not taken it into its files yet. A resumed task takes it (when it is
    /// still there and is H.265) instead of converting again. nil (left out of the file)
    /// otherwise; builds that predate the key ignore it.
    public var conversionOutput: String?
    /// The cloud-recognition subtitle this task already paid for.
    public var cloudRecognitionSubtitle: String?
    /// The translated subtitle this task already paid for.
    public var translatedSubtitle: String?
    /// Paid stages this task had started (running, finished or failed) when the record was
    /// written. A resumed task asks before such a stage only; a paid stage that never
    /// started runs on the consent the person gave when they started the task.
    public var paidStagesStarted: [PaidStage]
    /// Set while the task waits for Continue before a paid stage.
    public var awaitingConfirmation: PaidStage?
    public var executedModels: LibraryActualModels
    /// The recognition model behind the recognized subtitle the task started from
    /// (see `PipelineItem.inheritedTranscriptionModel`). nil is left out of the file,
    /// and builds that predate the key ignore it.
    public var inheritedTranscriptionModel: String?
    /// The task translates without public lyrics on purpose (see
    /// `PipelineItem.declinesLyricsReference`). Only `true` or nil; nil is left out of
    /// the file, and builds that predate the key ignore it.
    public var declinesLyricsReference: Bool?
    /// The classified failure, without its detail line.
    public var failure: Failure?
    /// The runner's generation (retries) when the record was written.
    public var attempt: Int
    public var updatedAt: Date

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, libraryItemID, libraryVersionID, kind, title, sourceURLIsReplayable
        case request, info, subtitleMode, settings, stage, phase, isPaused, isConversionPending
        case playbackConversionKeptOriginal
        case artifacts, downloadedVideo, conversionOutput, cloudRecognitionSubtitle, translatedSubtitle
        case paidStagesStarted, awaitingConfirmation, executedModels, inheritedTranscriptionModel
        case declinesLyricsReference
        case failure, attempt, updatedAt
    }

    /// Settings a resumed run keeps from its own start. Service addresses, models'
    /// endpoints and every token are left out: the resumed run takes the current service
    /// setup, like a retry.
    public static let keptSettingsKeys: Set<String> = [
        "translationProvider", "translationEngine", "translationModel", "translationFollowsDefault",
        "localSubtitleSelection", "deferredSubtitlePlanning",
        "aiEngine", "aiModel", "summaryFollowsDefault", "summaryEngine", "summaryModel",
        "subtitleStyle", "subtitleFontScale", "subtitlePosition", "subtitleColor", "maxBurnHeight",
        "encodeBackend", "burnAlwaysH264",
        "appLanguage", "translationTargetLanguage", "preferredSourceLanguage",
        "subtitleRecognitionMode", "localRecognitionQuality", "smartTranslationPromptsEnabled",
        "localASREnabled", "localASRRuntimePath", "localASRModelPath", "localASRModelID",
        "localASRPreciseModeEnabled", "localASRSidecarRuntimePath", "localASRSidecarModelPath",
        "localASRVADModelPath",
        "cloudASREnabled", "cloudASRConsentAccepted", "cloudASRModel",
        // 画面翻译：只记这个任务开没开。发不发截图、有没有同意上传不记在任务里，
        // 续跑时按现在的设置来：之后改成“只发文字”的人，旧任务也不能再发截图。
        "screenTextEnabled",
        // 名词注释：同样只记开没开。
        "glossesEnabled",
        // 参考公开歌词：只记开没开，续跑时照这个任务的选择来。
        "lyricsReferenceEnabled",
        // 视频自带目标语言字幕时怎么办（每个任务的实际选择记在目标字幕轨的 metadata 里）。
        "platformTargetSubtitleChoice",
    ]

    /// The record of a task worth resuming, or nil: a draft that never started, a task
    /// being cancelled, or one that ended.
    public init?(item: PipelineItem, now: Date = Date(), fileManager: FileManager = .default) {
        guard let stage = Self.recordedStage(of: item) else { return nil }
        let url = JobURLSanitizer.sanitize(item.request.url)
        id = item.id
        libraryItemID = item.libraryItemID
        libraryVersionID = item.libraryVersionID
        kind = item.skipDownloadWhenStarted ? .reprocess : .download
        title = item.title
        sourceURLIsReplayable = url.isReplayable
        request = Request(item.request, sanitizedURL: url.url)
        info = Info(item.info, formatID: item.request.formatID)
        subtitleMode = item.chineseMode
        settings = Self.keptSettings(item.settings)
        self.stage = stage
        phase = item.progressPhase?.rawValue
        isPaused = item.isPaused
        isConversionPending = item.isConversionPending
        playbackConversionKeptOriginal = item.playbackConversionNote != nil ? true : nil
        artifacts = item.resultFiles.map { file in
            let size = (try? fileManager.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
            let ext = file.pathExtension.lowercased()
            let role: Artifact.Role = PipelineRunner.videoExtensions.contains(ext)
                ? .video
                : (["srt", "vtt", "ass"].contains(ext) ? .subtitle : .other)
            return Artifact(role: role, path: file.path, size: size)
        }
        downloadedVideo = item.downloadedVideo?.path
        conversionOutput = item.conversionOutput?.path
        cloudRecognitionSubtitle = item.cloudRecognitionSubtitle?.path
        translatedSubtitle = item.translatedSubtitle?.path
        var started = item.paidStagesStarted
        switch item.stage {
        // The video's own subtitle was the translation: no translation service ran.
        case .translating where !item.usedPlatformTranslation:
            started.insert(.translation)
        case .downloading where item.request.subtitleSourcePolicy == .cloudASR
            && item.progressPhase == .speechRecognition:
            started.insert(.cloudRecognition)
        default:
            break
        }
        if item.cloudRecognitionSubtitle != nil { started.insert(.cloudRecognition) }
        if item.translatedSubtitle != nil { started.insert(.translation) }
        paidStagesStarted = started.sorted { $0.rawValue < $1.rawValue }
        awaitingConfirmation = item.awaitingPaidConfirmation
        executedModels = item.executedModels
        inheritedTranscriptionModel = item.inheritedTranscriptionModel
        declinesLyricsReference = item.declinesLyricsReference ? true : nil
        failure = item.failure?.persisted
        attempt = item.generation
        // Whole seconds: the value survives the file exactly.
        updatedAt = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
    }

    /// The stage a record names for this item, or nil when the item is not recorded.
    public static func recordedStage(of item: PipelineItem) -> Stage? {
        switch item.stage {
        case .queued: return item.task != nil ? .queued : nil
        case .downloading: return .downloading
        case .translating: return .translating
        case .burning: return .burning
        case .failed:
            // Waiting for Continue before a paid stage, or for the person to pick the
            // subtitle source (then `awaitingConfirmation` stays nil and a resumed task
            // runs up to the same question again).
            return item.awaitingPaidConfirmation != nil || item.awaitingSubtitleSourceChoice
                ? .awaitingConfirmation : nil
        case .cancelling, .done, .cancelled: return nil
        }
    }

    static func keptSettings(_ settings: AppSettings) -> [String: JobJSONValue] {
        guard let data = try? JSONEncoder().encode(settings),
              let object = try? JSONDecoder().decode([String: JobJSONValue].self, from: data) else {
            return [:]
        }
        return object.filter { keptSettingsKeys.contains($0.key) }
    }

    /// The per-run settings this record kept, on top of defaults. Service addresses and
    /// tokens are empty here; the runner refreshes them before it runs anything.
    public var runSettings: AppSettings? {
        guard let data = try? JSONEncoder().encode(settings) else { return nil }
        return try? JSONDecoder().decode(AppSettings.self, from: data)
    }
}

/// A JSON value, for the settings a record keeps verbatim.
public enum JobJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JobJSONValue])
    case object([String: JobJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JobJSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JobJSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// The URL rule for job records: `user:pass@` is always dropped, and a query survives
/// only through a per-host allow-list (a query can carry a signed token). Unlike
/// `LibrarySourceDescriptor`, YouTube's `v` is kept, otherwise `/watch` links could not
/// be resumed. Known share and tracking items (YouTube's `si`, Bilibili's `spm_id_from`
/// and `vd_source`, …) are dropped too, but they never say which video to fetch, so the
/// link stays replayable without them.
public enum JobURLSanitizer {
    /// Host suffix → query items that only say which video (and part) to fetch.
    public static let allowedQueryItems: [String: Set<String>] = [
        "youtube.com": ["v", "list", "index", "t"],
        "youtu.be": ["list", "index", "t"],
        "bilibili.com": ["p", "t"],
    ]

    /// Host suffix → share and tracking query items. They are dropped, and dropping them
    /// does not change which video the link fetches.
    public static let trackingQueryItems: [String: Set<String>] = [
        "youtube.com": ["si", "pp", "feature", "ab_channel"],
        "youtu.be": ["si", "feature"],
        "bilibili.com": bilibiliTracking,
        "b23.tv": bilibiliTracking,
    ]

    private static let bilibiliTracking: Set<String> = [
        "spm_id_from", "vd_source", "from_spmid", "from", "seid", "bbid", "buvid", "unique_k",
        "share_source", "share_medium", "share_plat", "share_session_id", "share_tag", "share_from",
        "share_times", "plat_id", "is_story_h5", "up_id", "mid", "ts", "timestamp",
    ]

    public struct Result: Equatable, Sendable {
        public let url: String
        /// False when the sanitized link may point at something else (a query item or
        /// a login was dropped).
        public let isReplayable: Bool
    }

    public static func sanitize(_ raw: String) -> Result {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed), components.scheme != nil else {
            return Result(url: "", isReplayable: false)
        }
        var replayable = true
        if components.user != nil || components.password != nil {
            components.user = nil
            components.password = nil
            replayable = false
        }
        components.fragment = nil
        if let items = components.queryItems, !items.isEmpty {
            let allowed = queryItemNames(in: allowedQueryItems, forHost: components.host)
            let tracking = queryItemNames(in: trackingQueryItems, forHost: components.host)
            let kept = items.filter { allowed.contains($0.name) }
            if items.contains(where: { !allowed.contains($0.name) && !tracking.contains($0.name) }) {
                replayable = false
            }
            components.queryItems = kept.isEmpty ? nil : kept
        } else if components.query != nil {
            // A bare "?" or a query that does not parse into items.
            if components.query?.isEmpty == false { replayable = false }
            components.query = nil
        }
        guard let url = components.string else { return Result(url: "", isReplayable: false) }
        return Result(url: url, isReplayable: replayable)
    }

    static func looksLikeWebURL(_ value: String) -> Bool {
        let lowered = value.lowercased()
        return lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
    }

    private static func queryItemNames(in table: [String: Set<String>], forHost host: String?) -> Set<String> {
        guard let host = host?.lowercased() else { return [] }
        for (suffix, items) in table where host == suffix || host.hasSuffix("." + suffix) {
            return items
        }
        return []
    }
}
