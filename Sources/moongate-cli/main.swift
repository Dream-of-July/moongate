#if canImport(MoongateCore)
import MoongateCore
#endif
import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

#if canImport(Security)
AppSettings.credentialStore = KeychainCredentialStore()
#endif

// MARK: - 输出辅助

func printErr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// Kept alive for the whole run: a released source stops delivering its signal.
#if !os(Windows)
var cliSignalSources: [DispatchSourceSignal] = []
#endif

let usageText = """
用法：
  moongate-cli components status|ensure|update|force <yt-dlp|deno>|rollback <yt-dlp|deno> [--root <目录>]
  moongate-cli resolve <url>
  moongate-cli analyze <url>
  moongate-cli download <url> --video-id <id> --format <formatID> \
[--subs en,zh] [--auto-subs en] [--dest 路径]
  moongate-cli translate <srt路径> [--style bilingual|zh] [--provider anthropic|openai] [--engine 引擎] [--base 服务地址] [--model 模型] [--token 凭证]
  moongate-cli clean-srt <srt路径>          （只清洗不翻译，输出 <名>.clean.srt，便于检查清洗效果）
  moongate-cli readability-report <srt路径> [--bilingual]          （离线统计闪现短条、单字条、纯标点条和读不完的条，输出 JSON）
  moongate-cli readability-pass <srt路径> --target <语言> [--bilingual] [--lyrics] -o <输出srt>   （对已有译文字幕跑一遍可读性整理，不调用任何服务）
  moongate-cli local-asr-srt --asr-words <json> --language <lang> --out <srt路径> [--file-name <原视频名>] [--timing-profile speech|lyrics|japaneseLyrics|anime] [--silencedetect-log <ffmpeg日志>]
  moongate-cli burn <视频> <srt> [--max-height N | --keep-resolution]
  moongate-cli \(CLILyricsCheck.usage)   （只看参考歌词会怎么对齐、改哪几句，不写任何文件）
  moongate-cli ping-llm [--provider anthropic|openai] [--engine 引擎] [--base 服务地址] [--model 模型] [--token 凭证]
  moongate-cli run <链接或本地视频> --state-dir <目录> [--choice video|subtitles|burn] [--translate <语言>|--no-translate] [--screen-text] [--glosses] [--lyrics-reference on|off] [--allow-paid] [--dry-run]
  moongate-cli run --resume <任务ID> --state-dir <目录> [--allow-paid] [--dry-run]

run 说明：
  走和 App 相同的处理流程（下载 → 识别 / 选字幕 → 翻译 → 烧录）。设置（可选，只读）、任务记录 jobs.json、
  下载组件和产出都放在 --state-dir 里，不写 App 自己的资料目录（除非 --state-dir 就指向它）。
  链接只用 --state-dir/cookies/<站点>.txt 里的登录信息，不会用 App 里保存的登录。
  --choice 默认 video；字幕默认翻译成设置里的目标语言，--no-translate 保留原文。
  --screen-text 画面翻译：在本机识别画面里的文字，把影响理解的交给翻译服务翻译（要和翻译一起用）。
  --glosses 名词注释：给译文里观众多半不认识的专名加一句联网查证过的说明（要和翻译一起用，需要 DeepSeek 官方服务）。
  云端识别、大模型翻译、画面翻译和名词注释会产生费用，不加 --allow-paid 一律不运行；凭证只从钥匙串读取，不会打印。
  --dry-run 只打印计划，不运行。进度逐行写到标准错误，结束时在标准输出打印一份 JSON 摘要。
  中途被强制结束时，用 --resume <任务ID> 从记录继续。按 Ctrl-C 会取消任务并停掉它启动的子进程。
  退出码：0 有产出，1 失败，2 参数错误，3 需要 --allow-paid，130 被 Ctrl-C 取消。

说明：
  --provider/--engine/--base/--model/--token 缺省读 App 设置；--token 仅供本机调试，输出时只显示前 6 位。
  --engine 支持 \(TranslationEngine.supportedCLIValues.joined(separator: " / "))。
  公司 Claude 网关通常用 --provider anthropic --base "$ANTHROPIC_BASE_URL" --token "$ANTHROPIC_AUTH_TOKEN"。
  burn 默认保持源分辨率；--max-height N 可显式限制高度，--keep-resolution 强制保持源分辨率。
  readability-report / readability-pass 的 --bilingual 表示每条第一行是译文、其余行是原文；--lyrics 表示歌词（不合并相邻条）。
  local-asr-srt 的 --asr-words 支持 Moongate words JSON，也支持 whisper.cpp 原始 JSON。
"""

func splitLangs(_ value: String) -> [String] {
    value.split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
}

struct ASRWordsJSON: Decodable {
    struct Word: Decodable {
        let start: Double
        let end: Double
        let text: String
        let probability: Double?

        private enum CodingKeys: String, CodingKey {
            case start
            case end
            case text
            case probability
        }
    }

    let language: String?
    let words: [Word]
}

func loadLocalASRTranscript(
    wordsJSON: URL,
    requestedLanguageCode: String,
    transcriptID: String
) throws -> ASRTranscript {
    let data = try Data(contentsOf: wordsJSON)
    let language = requestedLanguageCode.trimmingCharacters(in: .whitespacesAndNewlines)
    // Route by top-level shape instead of try?-then-fall-through: a corrupt Moongate words file
    // (has "words") must surface its own decode error, not be misreported as a whisper.cpp parse
    // failure ("emptyTranscript"). Only fall to the raw whisper.cpp parser when there is no
    // "words" key at all.
    let topLevel = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    let looksLikeMoongateWords = (topLevel?["words"] is [Any])
    if looksLikeMoongateWords {
        let payload = try JSONDecoder().decode(ASRWordsJSON.self, from: data)
        return ASRTranscript(
            id: transcriptID,
            languageCode: language.isEmpty ? (payload.language ?? "und") : language,
            durationSeconds: nil,
            words: payload.words.map {
                ASRWord(
                    text: $0.text,
                    startSeconds: $0.start,
                    endSeconds: $0.end,
                    probability: $0.probability
                )
            },
            sourceModelID: "subtitle_timing_eval"
        )
    }

    let request = ASRRequest(
        audioURL: wordsJSON,
        languageCode: language.isEmpty ? nil : language,
        modelID: "whisper.cpp:raw-json"
    )
    return try WhisperCppJSONTranscriptParser().parse(
        data: data,
        request: request,
        transcriptID: transcriptID
    )
}

func writeLocalASRSRT(
    wordsJSON: URL,
    languageCode: String,
    outputURL: URL,
    fileName: String? = nil,
    audioActivity: ASRAudioActivity? = nil,
    timingProfile: SubtitleTimingProfile? = nil
) throws {
    let transcript = try loadLocalASRTranscript(
        wordsJSON: wordsJSON,
        requestedLanguageCode: languageCode,
        transcriptID: outputURL.deletingPathExtension().lastPathComponent
    )
    let cues: [SubtitleCue]
    if let timingProfile {
        cues = ASRTranscriptMapper.sourceCues(from: transcript, profile: timingProfile, audioActivity: audioActivity)
    } else if let fileName, !fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        cues = ASRTranscriptMapper.sourceCues(from: transcript, fileName: fileName, audioActivity: audioActivity)
    } else {
        cues = ASRTranscriptMapper.sourceCues(from: transcript, audioActivity: audioActivity)
    }
    guard !cues.isEmpty else {
        throw MoongateError.translateFailed("Local ASR words did not contain any usable timed speech.")
    }
    try FileManager.default.createDirectory(
        at: outputURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let raw = cues.map { cue in
        """
        \(cue.index)
        \(cue.start) --> \(cue.end)
        \(cue.text)
        """
    }.joined(separator: "\n\n") + "\n"
    try raw.write(to: outputURL, atomically: true, encoding: .utf8)
}

/// 凭证脱敏：只显示前 6 位，绝不回显完整值。
func maskToken(_ token: String) -> String {
    // 复用 Core 的 CredentialMasking（已下沉+测试），避免 CLI 各自实现脱敏规则漂移。
    CredentialMasking.masked(token)
}

/// 解析 translate / ping-llm 共用的 LLM 相关 flags，覆盖到 settings；返回 token 是否被命令行覆盖。
func applyLLMFlags(
    _ arguments: [String], startingAt start: Int,
    settings: inout AppSettings, style: inout SubtitleStyle, allowStyle: Bool
) -> Bool {
    var index = start
    var tokenOverridden = false
    var endpointOverridden = false
    while index < arguments.count {
        let flag = arguments[index]
        guard index + 1 < arguments.count else {
            printErr("选项 \(flag) 缺少取值。")
            exit(1)
        }
        let value = arguments[index + 1]
        switch flag {
        case "--style" where allowStyle:
            switch value {
            case "bilingual": style = .bilingual
            case "zh": style = .chineseOnly
            default:
                printErr("未知字幕样式：\(value)（支持 bilingual / zh）")
                exit(1)
            }
        case "--provider":
            switch value {
            case "anthropic", "claude":
                settings.setTranslationProvider(.anthropic)
                endpointOverridden = true
            case "openai":
                settings.setTranslationProvider(.openai)
                endpointOverridden = true
            default:
                printErr("未知接口协议：\(value)（支持 anthropic / openai）")
                exit(1)
            }
        case "--engine":
            guard let engine = TranslationEngine(cliValue: value) else {
                printErr("未知翻译引擎：\(value)（支持 \(TranslationEngine.supportedCLIValues.joined(separator: " / "))）")
                exit(1)
            }
            if let provider = engine.legacyProvider {
                settings.setTranslationProvider(provider)
            } else {
                settings.translationEngine = engine
            }
            endpointOverridden = true
        case "--base":
            settings.translationBaseURL = value
            endpointOverridden = true
        case "--model":
            settings.translationModel = value
            endpointOverridden = true
        case "--token":
            settings.translationAuthToken = value
            tokenOverridden = true
            endpointOverridden = true
        default:
            printErr("未知选项：\(flag)\n" + usageText)
            exit(1)
        }
        index += 2
    }
    if endpointOverridden {
        settings.translationFollowsDefault = false
    }
    return tokenOverridden
}

/// 0...1 进度打印：单行刷新。
final class PercentPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private let label: String
    private var lineOpen = false

    init(label: String) {
        self.label = label
    }

    func update(_ fraction: Double) {
        lock.lock()
        defer { lock.unlock() }
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
        print("\r\(label) \(percent)%   ", terminator: "")
        fflush(stdout)
        lineOpen = true
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        if lineOpen {
            print("")
            lineOpen = false
        }
    }
}

/// 下载进度打印：下载中单行刷新，阶段切换时换行。
final class ProgressPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPhase: DownloadProgress.Phase?
    private var lineOpen = false

    func handle(_ p: DownloadProgress) {
        lock.lock()
        defer { lock.unlock() }
        switch p.phase {
        case .preparing:
            if lastPhase != .preparing { print("准备中…") }
        case .downloading:
            var parts: [String] = ["下载中"]
            if let percent = p.percent { parts.append(String(format: "%5.1f%%", percent)) }
            if let speed = p.speedText { parts.append(speed) }
            if let eta = p.etaText { parts.append("剩余 \(eta)") }
            let line = parts.joined(separator: "  ")
            let padding = String(repeating: " ", count: max(0, 50 - line.count))
            print("\r\(line)\(padding)", terminator: "")
            fflush(stdout)
            lineOpen = true
        case .processing:
            if lastPhase != .processing {
                if lineOpen { print(""); lineOpen = false }
                print("处理中（合并 / 转换）…")
            }
        case .finished:
            if lineOpen { print(""); lineOpen = false }
            print("下载完成")
        }
        lastPhase = p.phase
    }
}

// MARK: - run

/// Whether a downloaded MP4 labels H.265 as hev1, which the system player rejects. The same
/// check as the app's (`EmbeddedPlayback.needsHEVCRelabel`), so `run` relabels the same files.
func needsHEVCRelabel(_ url: URL) async -> Bool {
    #if canImport(AVFoundation)
    guard url.pathExtension.lowercased() == "mp4",
          let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
          let formats = try? await track.load(.formatDescriptions) else {
        return false
    }
    return formats.contains { CMFormatDescriptionGetMediaSubType($0) == 0x6865_7631 } // hev1
    #else
    return false
    #endif
}

// MARK: - 组件

func runComponents(_ args: [String]) async throws {
    var rest = args
    var root: URL?
    if let flag = rest.firstIndex(of: "--root"), flag + 1 < rest.count {
        root = URL(fileURLWithPath: rest[flag + 1], isDirectory: true)
        rest.removeSubrange(flag...(flag + 1))
    }
    let manager = ComponentManager.standard(rootDirectory: root)
    let progress: ComponentManager.ProgressHandler = { update in
        printErr("  \(update.component.rawValue) \(update.phase) \(Int(update.fraction * 100))%")
    }
    func component(_ index: Int) throws -> ManagedComponentID {
        guard rest.count > index, let id = ManagedComponentID(rawValue: rest[index]) else {
            printErr("要写 yt-dlp 或 deno。\n" + usageText)
            exit(1)
        }
        return id
    }
    switch rest.first ?? "status" {
    case "status":
        break
    case "ensure":
        let ready = try await manager.ensureReady(progress: progress)
        for (id, location) in ready.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            print("\(id.rawValue)：\(location.path)（\(location.source)）")
        }
    case "update":
        for (id, outcome) in await manager.updateIfDue(progress: progress) {
            print("\(id.rawValue)：\(outcome)")
        }
    case "force":
        print(try await manager.forceUpdate(try component(1), progress: progress))
    case "rollback":
        let record = try await manager.rollback(try component(1))
        print("已回到 \(record.version)")
    default:
        printErr(usageText)
        exit(1)
    }
    for status in await manager.statuses() {
        print("\(status.component.rawValue)：\(status.availability)，上一版 \(status.previousVersion ?? "无")")
    }
}

// MARK: - 入口

let cliArguments = Array(CommandLine.arguments.dropFirst())
guard let command = cliArguments.first else {
    printErr(usageText)
    exit(1)
}

let engine = makeDefaultEngine()

do {
    switch command {
    case "resolve":
        guard cliArguments.count >= 2 else {
            printErr("缺少链接参数。\n" + usageText)
            exit(1)
        }
        let candidates = try await engine.resolveCandidates(for: cliArguments[1])
        print("共找到 \(candidates.count) 个视频：")
        for (index, candidate) in candidates.enumerated() {
            print("[\(index + 1)] (\(candidate.kind.rawValue)) \(candidate.title)")
            print("    \(candidate.url)")
            if let detail = candidate.detail { print("    \(detail)") }
        }

    case "analyze":
        guard cliArguments.count >= 2 else {
            printErr("缺少链接参数。\n" + usageText)
            exit(1)
        }
        let info = try await engine.analyze(url: cliArguments[1])
        print("标题：\(info.title)")
        print("视频 ID：\(info.videoID)")
        if let duration = info.durationText { print("时长：\(duration)") }
        if let uploader = info.uploader { print("上传者：\(uploader)") }
        if let thumbnail = info.thumbnailURL { print("封面：\(thumbnail.absoluteString)") }
        print("格式：")
        for (index, format) in info.formats.enumerated() {
            var line = "  [\(index + 1)] \(format.label)"
            if let detail = format.detail { line += "（\(detail)）" }
            line += "   --format \(format.id)"
            print(line)
        }
        if info.subtitles.isEmpty {
            print("字幕：无")
        } else {
            print("字幕：")
            for subtitle in info.subtitles {
                let flag = subtitle.isAuto ? "--auto-subs" : "--subs"
                let mark = subtitle.isAuto ? "（自动生成）" : ""
                print("  - \(subtitle.label)\(mark)   \(flag) \(subtitle.languageCode)")
            }
        }

    case "download":
        guard cliArguments.count >= 2 else {
            printErr("缺少链接参数。\n" + usageText)
            exit(1)
        }
        let url = cliArguments[1]
        var videoID: String?
        var formatID: String?
        var subs: [String] = []
        var autoSubs: [String] = []
        var destDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)

        var index = 2
        while index < cliArguments.count {
            let flag = cliArguments[index]
            guard index + 1 < cliArguments.count else {
                printErr("选项 \(flag) 缺少取值。")
                exit(1)
            }
            let value = cliArguments[index + 1]
            switch flag {
            case "--video-id":
                videoID = value
            case "--format":
                formatID = value
            case "--subs":
                subs = splitLangs(value)
            case "--auto-subs":
                autoSubs = splitLangs(value)
            case "--dest":
                destDir = URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true)
            default:
                printErr("未知选项：\(flag)\n" + usageText)
                exit(1)
            }
            index += 2
        }
        guard let videoID, let formatID else {
            printErr("download 需要 --video-id 与 --format。\n" + usageText)
            exit(1)
        }

        let request = DownloadRequest(
            url: url,
            videoID: videoID,
            formatID: formatID,
            subtitleLangs: subs,
            autoSubtitleLangs: autoSubs,
            destinationDirectory: destDir
        )
        let printer = ProgressPrinter()
        let result = try await engine.download(request) { printer.handle($0) }
        print("产出文件：")
        for file in result.files {
            print("  \(file.path)")
        }

    case "translate":
        guard cliArguments.count >= 2 else {
            printErr("缺少 srt 文件路径。\n" + usageText)
            exit(1)
        }
        let srtURL = URL(fileURLWithPath: (cliArguments[1] as NSString).expandingTildeInPath)
        var settings = AppSettings.load()
        var style = settings.subtitleStyle
        let tokenOverridden = applyLLMFlags(
            cliArguments, startingAt: 2,
            settings: &settings, style: &style, allowStyle: true
        )
        if tokenOverridden {
            print("使用命令行凭证：\(maskToken(settings.translationAuthToken))")
        }
        let translator = makeTranslator(settings: settings)
        let printer = PercentPrinter(label: "翻译中")
        let outputURL = try await translator.translate(
            srtFile: srtURL,
            style: style,
            context: settings.makeTranslationContext(
                sourceLanguage: TranslationContext.sourceLanguageIdentifier(fromSubtitleFile: srtURL)
            )
        ) { printer.update($0) }
        printer.finish()
        print("译文文件：\(outputURL.path)")

    case "clean-srt":
        guard cliArguments.count >= 2 else {
            printErr("缺少 srt 文件路径。\n" + usageText)
            exit(1)
        }
        let srtURL = URL(fileURLWithPath: (cliArguments[1] as NSString).expandingTildeInPath)
        let result = try cleanSRTFile(at: srtURL)
        print("解析 \(result.parsed) 条 → 清洗后 \(result.cleaned) 条")
        print("输出：\(result.output.path)")

    case "readability-report":
        var bilingual = false
        var path: String?
        for argument in cliArguments.dropFirst() {
            if argument == "--bilingual" {
                bilingual = true
            } else if argument.hasPrefix("-") {
                printErr("未知选项：\(argument)\n" + usageText)
                exit(1)
            } else if path == nil {
                path = argument
            }
        }
        guard let path else {
            printErr("缺少 srt 文件路径。\n" + usageText)
            exit(1)
        }
        let raw = try String(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath), encoding: .utf8)
        print(SubtitleReadabilityReport.summarize(srt: raw, bilingual: bilingual).jsonString())

    case "readability-pass":
        var bilingual = false
        var lyrics = false
        var path: String?
        var target: String?
        var outputPath: String?
        var index = 1
        while index < cliArguments.count {
            let argument = cliArguments[index]
            switch argument {
            case "--bilingual":
                bilingual = true
            case "--lyrics":
                lyrics = true
            case "--target", "-o", "--out":
                guard index + 1 < cliArguments.count else {
                    printErr("选项 \(argument) 缺少取值。")
                    exit(1)
                }
                if argument == "--target" {
                    target = cliArguments[index + 1]
                } else {
                    outputPath = cliArguments[index + 1]
                }
                index += 1
            default:
                if argument.hasPrefix("-") {
                    printErr("未知选项：\(argument)\n" + usageText)
                    exit(1)
                }
                if path == nil { path = argument }
            }
            index += 1
        }
        guard let path, let target, let outputPath else {
            printErr("readability-pass 需要 srt 路径、--target 与 -o。\n" + usageText)
            exit(1)
        }
        let raw = try String(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath), encoding: .utf8)
        let result = SubtitleReadabilityReport.applyPass(
            toSRT: raw,
            targetLanguage: target,
            bilingual: bilingual,
            keepsLineStructure: lyrics
        )
        let outputURL = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath)
        try result.write(to: outputURL, atomically: true, encoding: .utf8)
        print("输出：\(outputURL.path)")

    case "local-asr-srt":
        var wordsURL: URL?
        var languageCode = ""
        var outputURL: URL?
        var fileName: String?
        var silencedetectLogURL: URL?
        var timingProfile: SubtitleTimingProfile?
        var index = 1
        while index < cliArguments.count {
            let flag = cliArguments[index]
            guard index + 1 < cliArguments.count else {
                printErr("选项 \(flag) 缺少取值。")
                exit(1)
            }
            let value = cliArguments[index + 1]
            switch flag {
            case "--asr-words":
                wordsURL = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
            case "--language":
                languageCode = value
            case "--out":
                outputURL = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
            case "--file-name":
                fileName = value
            case "--timing-profile":
                guard let parsed = SubtitleTimingProfile(rawValue: value) else {
                    printErr("未知 timing profile：\(value)（支持 speech / lyrics / japaneseLyrics / anime）")
                    exit(1)
                }
                timingProfile = parsed
            case "--silencedetect-log":
                silencedetectLogURL = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
            default:
                printErr("未知选项：\(flag)\n" + usageText)
                exit(1)
            }
            index += 2
        }
        guard let wordsURL, let outputURL else {
            printErr("local-asr-srt 需要 --asr-words 与 --out。\n" + usageText)
            exit(1)
        }
        let audioActivity = try silencedetectLogURL.map {
            try ASRAudioActivity.parseSilencedetectOutput(String(contentsOf: $0, encoding: .utf8))
        }
        try writeLocalASRSRT(
            wordsJSON: wordsURL,
            languageCode: languageCode,
            outputURL: outputURL,
            fileName: fileName,
            audioActivity: audioActivity,
            timingProfile: timingProfile
        )
        print("输出：\(outputURL.path)")

    case "burn":
        guard cliArguments.count >= 3 else {
            printErr("burn 需要视频与 srt 两个路径。\n" + usageText)
            exit(1)
        }
        let videoURL = URL(fileURLWithPath: (cliArguments[1] as NSString).expandingTildeInPath)
        let subtitleURL = URL(fileURLWithPath: (cliArguments[2] as NSString).expandingTildeInPath)
        // 缺省读设置里的最大高度；命令行可覆盖。
        var maxHeight: Int? = AppSettings.load().maxBurnHeight
        var bIndex = 3
        while bIndex < cliArguments.count {
            let flag = cliArguments[bIndex]
            switch flag {
            case "--keep-resolution":
                maxHeight = nil
                bIndex += 1
            case "--max-height":
                guard bIndex + 1 < cliArguments.count, let value = Int(cliArguments[bIndex + 1]), value > 0 else {
                    printErr("--max-height 需要一个正整数。")
                    exit(1)
                }
                maxHeight = value
                bIndex += 2
            default:
                printErr("未知选项：\(flag)\n" + usageText)
                exit(1)
            }
        }
        let burner = makeBurner()
        let printer = PercentPrinter(label: "烧录中")
        let outputURL = try await burner.burn(
            video: videoURL, subtitle: subtitleURL,
            maxHeight: maxHeight, control: nil,
            subtitleFontScale: AppSettings.load().subtitleFontScale.multiplier,
            subtitleAlignment: AppSettings.load().subtitlePosition.assAlignment,
            subtitleColorBGRHex: AppSettings.load().subtitleColor.assBGRHex
        ) {
            printer.update($0)
        }
        printer.finish()
        print("输出文件：\(outputURL.path)")

    case "ping-llm":
        var settings = AppSettings.load()
        var style = settings.subtitleStyle
        let tokenOverridden = applyLLMFlags(
            cliArguments, startingAt: 1,
            settings: &settings, style: &style, allowStyle: false
        )
        guard settings.translationEngine.requiresCloudConfiguration else {
            throw MoongateError.translateFailed("ping-llm 只支持 Anthropic-compatible / OpenAI-compatible。\(settings.translationEngine.displayName) 请使用 translate --engine 或运行时能力检测。")
        }
        if tokenOverridden {
            print("使用命令行凭证：\(maskToken(settings.translationAuthToken))")
        }
        let reply = try await testTranslationConnection(settings: settings)
        print("服务回复：\(reply)")

    case "components":
        try await runComponents(Array(cliArguments.dropFirst()))

    case "lyrics-check":
        let options: CLILyricsCheck.Options
        do {
            options = try CLILyricsCheck.parse(Array(cliArguments.dropFirst()))
        } catch {
            printErr("\(error.localizedDescription)\n" + usageText)
            exit(2)
        }
        #if canImport(Darwin)
        if options.lyricsJSON == nil { printErr("联网查询 LRCLIB：只发送从标题里整理出的歌名和频道名。") }
        let report = try await CLILyricsCheck.run(
            options,
            fetch: CLILyricsCheck.onlineFetcher(version: MoongateBuildInfo.version)
        )
        print(options.json ? CLILyricsCheck.json(report) : CLILyricsCheck.text(report))
        #else
        printErr("lyrics-check 只在 macOS 上可用。")
        exit(1)
        #endif

    case "run":
        let options: CLIRunOptions
        do {
            options = try CLIRunOptions.parse(Array(cliArguments.dropFirst()))
        } catch {
            printErr("\(error.localizedDescription)\n" + usageText)
            exit(2)
        }
        let environment = CLIRunEnvironment(
            needsHEVCRelabel: { await needsHEVCRelabel($0) },
            progress: { printErr($0) },
            installInterruptHandler: { action in
                // Children (yt-dlp, ffmpeg, whisper) run in their own process groups, so
                // Ctrl-C reaches only this process: catch it and cancel the task, which
                // stops them, instead of dying and leaving them running.
                #if !os(Windows)
                for sig in [SIGINT, SIGTERM] {
                    signal(sig, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
                    source.setEventHandler { MainActor.assumeIsolated { action() } }
                    source.resume()
                    cliSignalSources.append(source)
                }
                #endif
            }
        )
        let outcome = await CLIRunCommand.execute(options, environment: environment)
        print(outcome.json)
        exit(outcome.exitCode)

    default:
        printErr("未知命令：\(command)\n" + usageText)
        exit(1)
    }
} catch {
    printErr(error.localizedDescription)
    exit(1)
}
