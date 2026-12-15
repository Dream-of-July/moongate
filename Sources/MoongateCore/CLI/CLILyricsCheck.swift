import Foundation

/// `moongate-cli lyrics-check`: shows what the lyrics reference would do with one
/// recognized subtitle, without writing anything. With `--lyrics-json` it is fully
/// offline; this is the tool the out-of-repo evaluation and the threshold
/// calibration run.
public enum CLILyricsCheck {
    public struct Options: Equatable, Sendable {
        public var subtitle: URL
        public var title: String
        public var uploader: String?
        public var durationSeconds: Double?
        public var lyricsJSON: URL?
        public var languageCode: String?
        public var json: Bool

        public init(
            subtitle: URL, title: String, uploader: String? = nil, durationSeconds: Double? = nil,
            lyricsJSON: URL? = nil, languageCode: String? = nil, json: Bool = false
        ) {
            self.subtitle = subtitle
            self.title = title
            self.uploader = uploader
            self.durationSeconds = durationSeconds
            self.lyricsJSON = lyricsJSON
            self.languageCode = languageCode
            self.json = json
        }
    }

    public static let usage = "lyrics-check --srt <源字幕.srt> --title <视频标题> [--uploader <频道名>] [--duration <秒>] [--lyrics-json <LRCLIB 响应.json>] [--language <语言>] [--json]"

    public static func parse(
        _ arguments: [String],
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    ) throws -> Options {
        var subtitle: URL?
        var title: String?
        var uploader: String?
        var duration: Double?
        var lyricsJSON: URL?
        var language: String?
        var json = false
        var index = 0
        func value(_ flag: String) throws -> String {
            guard index + 1 < arguments.count else { throw CLIRunOptions.UsageError("\(flag) 缺少取值。") }
            let value = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { throw CLIRunOptions.UsageError("\(flag) 缺少取值。") }
            index += 1
            return value
        }
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--srt":
                subtitle = CLIRunOptions.absoluteURL(try value(argument), relativeTo: currentDirectory, isDirectory: false)
            case "--title":
                title = try value(argument)
            case "--uploader":
                uploader = try value(argument)
            case "--duration":
                let raw = try value(argument)
                guard let seconds = Double(raw), seconds > 0, seconds.isFinite else {
                    throw CLIRunOptions.UsageError("--duration 要写秒数，收到：\(raw)")
                }
                duration = seconds
            case "--lyrics-json":
                lyricsJSON = CLIRunOptions.absoluteURL(try value(argument), relativeTo: currentDirectory, isDirectory: false)
            case "--language":
                language = try value(argument)
            case "--json":
                json = true
            default:
                throw CLIRunOptions.UsageError("未知选项：\(argument)")
            }
            index += 1
        }
        guard let subtitle else { throw CLIRunOptions.UsageError("lyrics-check 需要 --srt <源字幕>。") }
        guard let title else { throw CLIRunOptions.UsageError("lyrics-check 需要 --title <视频标题>。") }
        return Options(
            subtitle: subtitle, title: title, uploader: uploader, durationSeconds: duration,
            lyricsJSON: lyricsJSON, languageCode: language, json: json
        )
    }

    /// One cue the reference would change.
    public struct CueChange: Sendable, Equatable, Codable {
        public let cue: Int
        public let start: String
        public let end: String
        public let recognized: String
        public let corrected: String
        public let confidence: Double
    }

    public struct Report: Sendable, Equatable, Codable {
        /// What a task would do: "accepted", "skipped:<reason>" or "unavailable:<failure>".
        public let outcome: String
        public let query: LyricsQuery?
        public let candidateCount: Int
        public let evaluations: [LyricsCandidateEvaluation]
        public let chosenID: Int?
        public let chosenTier: LyricsReferenceTier?
        public let matchedCueCount: Int
        public let unmatchedLyricLineCount: Int
        public let changes: [CueChange]
        public let algorithmVersion: Int
        public let thresholds: LyricsReferenceThresholds
    }

    /// Reads LRCLIB's response: an array of records, or one record.
    public static func candidates(fromJSON data: Data) throws -> [LyricsCandidate] {
        if let list = LyricsCandidate.lenientList(from: data) { return list }
        if let single = try? JSONDecoder().decode(LyricsCandidate.self, from: data) { return [single] }
        throw CLIRunOptions.UsageError("歌词 JSON 读不懂：要 LRCLIB /api/search 的数组或 /api/get 的单条记录。")
    }

    #if canImport(Darwin)
    /// One LRCLIB search of the check: a request and the deadline of the whole lookup.
    public typealias Search = @Sendable (LyricsQuery.Request, Date) async -> LRCLIBSearchOutcome

    /// Runs the check through the task's own lookup (`LyricsReferenceStage`): the same
    /// song gate, reading language, requests, stops and first-strong acceptance, so the
    /// calibration measures what the app does. With `--lyrics-json` every request is
    /// answered with those records; else `search` asks LRCLIB, and nil keeps it offline.
    public static func run(
        _ options: Options,
        normalizer: any LyricsReadingNormalizing = TokenizerLyricsReadingNormalizer(),
        thresholds: LyricsReferenceThresholds = .standard,
        search: Search? = nil
    ) async throws -> Report {
        let raw: String
        do {
            raw = try String(contentsOf: options.subtitle, encoding: .utf8)
        } catch {
            throw CLIRunOptions.UsageError("读不了字幕文件：\(options.subtitle.path)")
        }
        let cues = parseSubtitleCues(raw, fileName: options.subtitle.lastPathComponent)
        guard !cues.isEmpty else { throw CLIRunOptions.UsageError("字幕文件里没有字幕条：\(options.subtitle.path)") }
        let stageSearch: LyricsReferenceStage.Search
        if let lyricsJSON = options.lyricsJSON {
            let records = try Self.candidates(fromJSON: Data(contentsOf: lyricsJSON))
            stageSearch = { _, _, _ in .records(records, fromCache: true) }
        } else if let search {
            stageSearch = { request, _, deadline in await search(request, deadline) }
        } else if LyricsQueryBuilder.build(title: options.title, uploader: options.uploader) == nil {
            stageSearch = { _, _, _ in .records([], fromCache: true) }
        } else {
            throw CLIRunOptions.UsageError("没有 --lyrics-json 时要联网查询 LRCLIB。")
        }
        let stage = LyricsReferenceStage(search: stageSearch, normalizer: normalizer, thresholds: thresholds)
        let lookup = await stage.lookUp(
            LyricsReferenceStage.Input(
                sourceSubtitle: options.subtitle,
                title: options.title,
                uploader: options.uploader,
                mediaDurationSeconds: options.durationSeconds,
                languageCode: options.languageCode
            ),
            control: nil
        )
        let outcome: String
        switch lookup.result {
        case .accepted: outcome = "accepted"
        case .skipped(let reason): outcome = "skipped:\(reason.rawValue)"
        case .unavailable(let failure): outcome = "unavailable:\(failure.rawValue)"
        }
        var changes: [CueChange] = []
        var matched = 0
        var unmatchedLines = 0
        let best = lookup.result.accepted
        if let best {
            let alignment = LyricsCueAligner(normalizer: normalizer, thresholds: thresholds).align(cues: lookup.cues, reference: best)
            matched = alignment.matchedCueCount
            unmatchedLines = alignment.unmatchedLyricLineCount
            changes = alignment.corrections.keys.sorted().map { index in
                let correction = alignment.corrections[index]!
                return CueChange(
                    cue: index + 1, start: lookup.cues[index].start, end: lookup.cues[index].end,
                    recognized: correction.recognized, corrected: correction.corrected,
                    confidence: correction.confidence
                )
            }
        }
        return Report(
            outcome: outcome,
            query: lookup.query ?? LyricsQueryBuilder.build(title: options.title, uploader: options.uploader),
            candidateCount: lookup.collected.count,
            evaluations: lookup.report?.evaluations ?? [],
            chosenID: best?.candidate.id,
            chosenTier: best?.tier,
            matchedCueCount: matched,
            unmatchedLyricLineCount: unmatchedLines,
            changes: changes,
            algorithmVersion: LyricsCandidateScorer(normalizer: normalizer, thresholds: thresholds).algorithmVersion,
            thresholds: thresholds
        )
    }

    /// Asks LRCLIB the way a task does, without a cache. `run` decides which requests
    /// go out and when to stop.
    public static func onlineSearch(version: String) -> Search {
        let client = LRCLIBClient(
            userAgent: LRCLIBClient.userAgent(version: version),
            configuration: LRCLIBClientConfiguration(cacheDirectory: nil),
            log: { _ in }
        )
        return { request, deadline in await client.search(request, deadline: deadline) }
    }
    #endif

    public static func json(_ report: Report) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    public static func text(_ report: Report) -> String {
        var lines: [String] = []
        if let query = report.query {
            lines.append("查询：歌名 \(query.trackCandidates.joined(separator: " / "))"
                + (query.artistCandidates.isEmpty ? "" : "，艺人 \(query.artistCandidates.joined(separator: " / "))")
                + (query.isLikelyCover ? "（翻唱）" : "")
                + (query.versionHint.map { "，版本 \($0.rawValue)" } ?? ""))
        } else {
            lines.append("查询：标题里找不到歌名，不会查询。")
        }
        lines.append("结果：\(report.outcome)")
        lines.append("候选 \(report.candidateCount) 条")
        for evaluation in report.evaluations {
            let verdict = evaluation.tier.map { "接受（\($0.rawValue)）" }
                ?? "拒绝（\(evaluation.rejection?.rawValue ?? "unknown")）"
            let duration = evaluation.durationDifferenceSeconds.map { "，时长差 \(fixed($0, 1)) 秒" } ?? ""
            lines.append(
                "  #\(evaluation.candidateID) \(evaluation.trackName) — \(evaluation.artistName)："
                    + "覆盖 \(fixed(evaluation.coverage))，命中 \(evaluation.matchedCueCount) 条，"
                    + "歌词行 \(evaluation.distinctLineCount)/\(evaluation.lyricLineCount)，回跳 \(evaluation.backwardJumps)，"
                    + "标题 \(fixed(evaluation.titleSimilarity))，艺人 \(fixed(evaluation.artistSimilarity))，"
                    + "排序 \(fixed(evaluation.rankScore, 3))\(duration)"
                    + (evaluation.versionMismatch ? "，版本可能不同" : "") + " → \(verdict)"
            )
        }
        if let id = report.chosenID, let tier = report.chosenTier {
            lines.append("选中 #\(id)（\(tier.rawValue)），对上 \(report.matchedCueCount) 条，没对上的歌词行 \(report.unmatchedLyricLineCount)")
        } else {
            lines.append("没有选中任何候选。")
        }
        if report.changes.isEmpty {
            lines.append("不改字。")
        } else {
            lines.append("改字 \(report.changes.count) 句：")
            for change in report.changes {
                lines.append("  \(change.cue) [\(change.start) → \(change.end)] \(change.recognized) → \(change.corrected)（\(fixed(change.confidence))）")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// `value` with `digits` decimals, without `String(format:)` (not on every platform).
    static func fixed(_ value: Double, _ digits: Int = 2) -> String {
        let scale = pow(10.0, Double(digits))
        let rounded = (value * scale).rounded() / scale
        var text = "\(rounded)"
        if let dot = text.firstIndex(of: ".") {
            let decimals = text.distance(from: text.index(after: dot), to: text.endIndex)
            if decimals < digits { text += String(repeating: "0", count: digits - decimals) }
        } else {
            text += "." + String(repeating: "0", count: digits)
        }
        return text
    }
}
