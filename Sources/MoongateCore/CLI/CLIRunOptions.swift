import Foundation

/// What `moongate-cli run` produces: the three choices of the app's add popover.
public enum CLIRunChoice: String, CaseIterable, Codable, Sendable {
    /// The video only.
    case video
    /// A subtitle file: translated, or in the source language with `--no-translate`.
    case subtitles
    /// The subtitles burned into the video: translated, or the source subtitle with `--no-translate`.
    case burn
}

/// The arguments of `moongate-cli run`, parsed and checked. Parsing never touches the state
/// directory or the network.
public struct CLIRunOptions: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// An http(s) link; it is read and downloaded.
        case link(String)
        /// A video file on this Mac; it is copied into the state directory and processed there.
        case localFile(URL)
    }

    /// `--platform-subtitles`: what to do when the video has its own (uploaded) subtitle in
    /// the target language.
    public enum PlatformSubtitles: String, Equatable, Sendable {
        /// Use it as the translation: no translation service, nothing to pay.
        case use
        /// Translate with AI as usual (the default).
        case ai
    }

    public enum Translation: Equatable, Sendable {
        /// Neither `--translate` nor `--no-translate`: the target language of the settings.
        case settingsDefault
        case target(String)
        case none
    }

    /// nil only for `--resume`: the resumed job keeps its own source.
    public var source: Source?
    public var stateDirectory: URL
    public var choice: CLIRunChoice
    public var translation: Translation
    public var resumeJobID: UUID?
    /// `--screen-text`: also translate the important text in the picture (画面翻译).
    /// Only with a choice that translates.
    public var screenText: Bool
    /// `--glosses`: also add short, web-checked explanations of names (名词注释).
    /// Only with a choice that translates.
    public var glosses: Bool
    /// `--platform-subtitles use|ai`. Only with a link and a choice that translates.
    public var platformSubtitles: PlatformSubtitles
    /// `--lyrics-reference on|off`: check a recognized song against public lyrics
    /// (LRCLIB). nil: as the settings say. Only with a choice that translates.
    public var lyricsReference: Bool?
    public var allowPaid: Bool
    public var dryRun: Bool

    public init(
        source: Source?,
        stateDirectory: URL,
        choice: CLIRunChoice = .video,
        translation: Translation = .settingsDefault,
        resumeJobID: UUID? = nil,
        screenText: Bool = false,
        glosses: Bool = false,
        platformSubtitles: PlatformSubtitles = .ai,
        lyricsReference: Bool? = nil,
        allowPaid: Bool = false,
        dryRun: Bool = false
    ) {
        self.source = source
        self.stateDirectory = stateDirectory
        self.choice = choice
        self.translation = translation
        self.resumeJobID = resumeJobID
        self.screenText = screenText
        self.glosses = glosses
        self.platformSubtitles = platformSubtitles
        self.lyricsReference = lyricsReference
        self.allowPaid = allowPaid
        self.dryRun = dryRun
    }

    /// A mistake in the arguments. The message says what to change.
    public struct UsageError: Error, Equatable, CustomStringConvertible, LocalizedError {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
        public var errorDescription: String? { message }
    }

    /// Parses the arguments after `run`. Relative paths are taken from `currentDirectory`.
    public static func parse(
        _ arguments: [String],
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        isRegularFile: (URL) -> Bool = { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
    ) throws -> CLIRunOptions {
        var positional: [String] = []
        var stateDirectory: URL?
        var choice: CLIRunChoice?
        var translateTarget: String?
        var noTranslate = false
        var resumeJobID: UUID?
        var screenText = false
        var glosses = false
        var platformSubtitles: PlatformSubtitles?
        var lyricsReference: Bool?
        var allowPaid = false
        var dryRun = false
        var seen = Set<String>()

        var index = 0
        func value(for flag: String) throws -> String {
            guard index + 1 < arguments.count else { throw UsageError("\(flag) 缺少取值。") }
            let value = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.hasPrefix("--") else { throw UsageError("\(flag) 缺少取值。") }
            index += 1
            return value
        }

        while index < arguments.count {
            let argument = arguments[index]
            if argument.hasPrefix("--") {
                guard seen.insert(argument).inserted else { throw UsageError("\(argument) 只能写一次。") }
            }
            switch argument {
            case "--state-dir":
                stateDirectory = absoluteURL(try value(for: argument), relativeTo: currentDirectory, isDirectory: true)
            case "--choice":
                let raw = try value(for: argument)
                guard let parsed = CLIRunChoice(rawValue: raw) else {
                    throw UsageError("未知的 --choice：\(raw)（支持 video / subtitles / burn）")
                }
                choice = parsed
            case "--translate":
                translateTarget = try value(for: argument)
            case "--no-translate":
                noTranslate = true
            case "--resume":
                let raw = try value(for: argument)
                guard let id = UUID(uuidString: raw) else { throw UsageError("--resume 需要任务 ID（UUID），收到：\(raw)") }
                resumeJobID = id
            case "--screen-text":
                screenText = true
            case "--glosses":
                glosses = true
            case "--platform-subtitles":
                let raw = try value(for: argument)
                guard let parsed = PlatformSubtitles(rawValue: raw) else {
                    throw UsageError("未知的 --platform-subtitles：\(raw)（支持 use / ai）")
                }
                platformSubtitles = parsed
            case "--lyrics-reference":
                let raw = try value(for: argument)
                switch raw {
                case "on": lyricsReference = true
                case "off": lyricsReference = false
                default: throw UsageError("未知的 --lyrics-reference：\(raw)（支持 on / off）")
                }
            case "--allow-paid":
                allowPaid = true
            case "--dry-run":
                dryRun = true
            default:
                if argument.hasPrefix("--") { throw UsageError("未知选项：\(argument)") }
                positional.append(argument)
            }
            index += 1
        }

        guard let stateDirectory else {
            throw UsageError("run 需要 --state-dir <目录>：任务记录和产出都放在这里。")
        }
        if translateTarget != nil, noTranslate {
            throw UsageError("--translate 与 --no-translate 只能选一个。")
        }
        guard positional.count <= 1 else {
            throw UsageError("run 一次只处理一个链接或文件，收到 \(positional.count) 个。")
        }

        if let resumeJobID {
            guard positional.isEmpty else { throw UsageError("--resume 继续的是已记录的任务，不要再写链接或文件。") }
            guard choice == nil, translateTarget == nil, !noTranslate, !screenText, !glosses, platformSubtitles == nil,
                  lyricsReference == nil else {
                throw UsageError("--resume 沿用任务原来的选择，不能再改 --choice / --translate / --no-translate / --screen-text / --glosses / --platform-subtitles / --lyrics-reference。")
            }
            return CLIRunOptions(
                source: nil,
                stateDirectory: stateDirectory,
                resumeJobID: resumeJobID,
                allowPaid: allowPaid,
                dryRun: dryRun
            )
        }

        guard let raw = positional.first else { throw UsageError("run 需要一个链接或本地视频文件。") }
        let source = try parseSource(raw, currentDirectory: currentDirectory, isRegularFile: isRegularFile)
        let resolvedChoice = choice ?? .video
        if resolvedChoice == .video, translateTarget != nil {
            throw UsageError("--choice video 只要视频，没有字幕可翻译；要字幕请用 --choice subtitles 或 burn。")
        }
        let translation: Translation = translateTarget.map { .target($0) } ?? (noTranslate ? .none : .settingsDefault)
        if screenText, resolvedChoice == .video || noTranslate {
            throw UsageError("--screen-text 是把画面里的文字也翻译出来，要和翻译一起用：--choice subtitles 或 burn，且不能加 --no-translate。")
        }
        if glosses, resolvedChoice == .video || noTranslate {
            throw UsageError("--glosses 是给译文里的专名加注释，要和翻译一起用：--choice subtitles 或 burn，且不能加 --no-translate。")
        }
        if lyricsReference != nil, resolvedChoice == .video || noTranslate {
            throw UsageError("--lyrics-reference 是翻译歌曲时参考公开歌词，要和翻译一起用：--choice subtitles 或 burn，且不能加 --no-translate。")
        }
        if platformSubtitles != nil {
            guard resolvedChoice != .video, !noTranslate else {
                throw UsageError("--platform-subtitles 决定要不要用视频自带的译文语言字幕，要和翻译一起用：--choice subtitles 或 burn，且不能加 --no-translate。")
            }
            guard case .link = source else {
                throw UsageError("--platform-subtitles 只对链接有用：本地视频没有平台自带的字幕。")
            }
        }
        return CLIRunOptions(
            source: source,
            stateDirectory: stateDirectory,
            choice: resolvedChoice,
            translation: resolvedChoice == .video ? .none : translation,
            screenText: screenText,
            glosses: glosses,
            platformSubtitles: platformSubtitles ?? .ai,
            lyricsReference: lyricsReference,
            allowPaid: allowPaid,
            dryRun: dryRun
        )
    }

    static func parseSource(
        _ raw: String,
        currentDirectory: URL,
        isRegularFile: (URL) -> Bool
    ) throws -> Source {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") {
            guard let components = URLComponents(string: trimmed), components.host?.isEmpty == false else {
                throw UsageError("链接无法识别：\(JobURLSanitizer.sanitize(trimmed).url)")
            }
            return .link(trimmed)
        }
        let fileURL: URL
        if lowered.hasPrefix("file://") {
            guard let url = URL(string: trimmed), url.isFileURL else { throw UsageError("文件地址无法识别：\(trimmed)") }
            fileURL = url.standardizedFileURL
        } else if trimmed.contains("://") {
            throw UsageError("只支持 http(s) 链接或本地视频文件：\(JobURLSanitizer.sanitize(trimmed).url)")
        } else {
            fileURL = absoluteURL(trimmed, relativeTo: currentDirectory, isDirectory: false)
        }
        guard PipelineRunner.videoExtensions.contains(fileURL.pathExtension.lowercased()) else {
            let supported = PipelineRunner.videoExtensions.sorted().joined(separator: " / ")
            throw UsageError("不是支持的视频文件：\(fileURL.lastPathComponent)（支持 \(supported)）")
        }
        guard isRegularFile(fileURL) else { throw UsageError("找不到这个视频文件：\(fileURL.path)") }
        return .localFile(fileURL)
    }

    static func absoluteURL(_ path: String, relativeTo base: URL, isDirectory: Bool) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded, isDirectory: isDirectory).standardizedFileURL }
        return URL(fileURLWithPath: expanded, isDirectory: isDirectory, relativeTo: base).standardizedFileURL
    }
}
