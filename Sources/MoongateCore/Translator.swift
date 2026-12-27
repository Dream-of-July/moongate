import Foundation
import MoongateMobileCore

private let srtTimeLineRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"^\s*(\d{1,2}:\d{2}:\d{2}[,\.]\d{1,3})\s*-->\s*(\d{1,2}:\d{2}:\d{2}[,\.]\d{1,3})"#
)

private let vttTimeLineRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"\s*((?:\d{1,2}:)?\d{2}:\d{2}[,\.]\d{1,3})\s*-->\s*((?:\d{1,2}:)?\d{2}:\d{2}[,\.]\d{1,3})"#
)

private let vttInlineTimeRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"<((?:\d{1,2}:)?\d{2}:\d{2}[,\.]\d{1,3})>"#
)

private let vttTagRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"<[^>]+>"#
)

// MARK: - 默认翻译器

public func makeTranslator(settings: AppSettings) -> any SubtitleTranslator {
    ConfiguredTranslator(settings: settings)
}

// MARK: - SRT 解析与序列化

/// 解析 SRT 文本为字幕条。按时间行锚定切条（而非按空行切块）：
/// YouTube 滚动字幕的文本里常夹空行/纯空白行，按空行切块会把后半句当成
/// 没有时间行的孤块整体丢掉。容忍 BOM、CRLF、多行文本、序号缺失（按顺序补号）；
/// 文本为空的条目直接丢弃。
func parseSRT(_ raw: String) -> [SubtitleCue] {
    var text = raw
    if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
    let lines = text
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .components(separatedBy: "\n")

    // 先找出所有时间行的位置；上一行若是纯数字则视为该条的显式序号。
    struct Anchor {
        let lineIndex: Int
        let start: String
        let end: String
        let explicitIndex: Int?
        let hasIndexLine: Bool
    }
    var anchors: [Anchor] = []
    for (i, line) in lines.enumerated() {
        guard let (start, end) = parseSRTTimeLine(line) else { continue }
        var explicit: Int?
        if i > 0 {
            explicit = Int(lines[i - 1].trimmingCharacters(in: .whitespaces))
        }
        anchors.append(Anchor(
            lineIndex: i, start: start, end: end,
            explicitIndex: explicit, hasIndexLine: explicit != nil
        ))
    }

    var cues: [SubtitleCue] = []
    var nextIndex = 1
    for (a, anchor) in anchors.enumerated() {
        // 文本范围：本条时间行之后 → 下一条的序号行（或时间行）之前
        var textEnd = lines.count
        if a + 1 < anchors.count {
            let next = anchors[a + 1]
            textEnd = next.hasIndexLine ? next.lineIndex - 1 : next.lineIndex
        }
        let textStart = anchor.lineIndex + 1
        guard textStart <= textEnd else { continue }
        let textLines = lines[textStart..<textEnd]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !textLines.isEmpty else { continue }
        let index = anchor.explicitIndex ?? nextIndex
        cues.append(SubtitleCue(
            index: index, start: anchor.start, end: anchor.end,
            text: textLines.joined(separator: "\n")
        ))
        let (followingIndex, overflow) = index.addingReportingOverflow(1)
        nextIndex = overflow ? 1 : followingIndex
    }
    return cues
}

/// 解析 WebVTT 文本为字幕条。YouTube 自动字幕常在 VTT 中保留 `<00:00:00.000>`
/// 词级时间戳；这里把它们转成 `sourceFragments`，供清洗器做真实语音边界对齐。
func parseVTT(_ raw: String) -> [SubtitleCue] {
    var text = raw
    if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
    let lines = text
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .components(separatedBy: "\n")

    var blocks: [[String]] = []
    var currentBlock: [String] = []
    func flushBlock() {
        guard !currentBlock.isEmpty else { return }
        blocks.append(currentBlock)
        currentBlock = []
    }
    // VTT 块以**真正的空行**分隔。但 YouTube 自动字幕会在「时间行」与「文本行」之间插入仅含空格的行
    // （如 " "），它是 cue 内部的占位/对齐填充，不是块边界——若按"trim 后为空"切块，会把时间行与文本
    // 拆成两个块，导致整条 cue 被丢弃（实测 Antigravity 视频首句「This video sponsored by…」因此整条消失，
    // 字幕从第 9 秒变成第 11.8 秒才出现）。因此：块内已出现时间行且尚无正文时，空格行视为正文占位而非分隔。
    var currentBlockHasTiming = false
    var currentBlockHasBodyAfterTiming = false
    for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            // 仅含空格（非完全空）的行：若紧跟在时间行后、正文尚未出现，则当作正文占位保留，不切块。
            let isWhitespacePadding = !line.isEmpty && currentBlockHasTiming && !currentBlockHasBodyAfterTiming
            if isWhitespacePadding {
                continue // 丢弃这个空格占位行，但**不**结束当前块
            }
            flushBlock()
            currentBlockHasTiming = false
            currentBlockHasBodyAfterTiming = false
        } else {
            currentBlock.append(line)
            if parseVTTTimeLine(line) != nil {
                currentBlockHasTiming = true
            } else if currentBlockHasTiming {
                currentBlockHasBodyAfterTiming = true
            }
        }
    }
    flushBlock()

    var cues: [SubtitleCue] = []
    var previousVisible = ""
    for block in blocks {
        guard !shouldSkipVTTBlock(block),
              let timingIndex = block.firstIndex(where: { parseVTTTimeLine($0) != nil }),
              let timing = parseVTTTimeLine(block[timingIndex]) else {
            continue
        }
        let bodyStart = timingIndex + 1
        guard bodyStart < block.endIndex else { continue }
        let bodyLines = Array(block[bodyStart..<block.endIndex])
        guard let parsed = parseVTTCueBody(
            bodyLines,
            cueStart: timing.start,
            cueEnd: max(timing.end, timing.start),
            previousVisible: previousVisible
        ) else {
                continue
        }

        cues.append(SubtitleCue(
            index: cues.count + 1,
            start: secondsToSRTTime(timing.start),
            end: secondsToSRTTime(max(timing.end, timing.start)),
            text: parsed.text,
            sourceFragments: parsed.fragments
        ))
        previousVisible = parsed.text
    }
    return cues
}

private func shouldSkipVTTBlock(_ block: [String]) -> Bool {
    guard let first = block.first?.trimmingCharacters(in: .whitespacesAndNewlines),
          !first.isEmpty else {
        return true
    }
    if first == "WEBVTT" || first.hasPrefix("WEBVTT ") { return true }
    if first == "STYLE" || first.hasPrefix("STYLE ") { return true }
    if first == "REGION" || first.hasPrefix("REGION ") { return true }
    if first == "NOTE" || first.hasPrefix("NOTE ") { return true }
    return false
}

private func parseVTTTimeLine(_ line: String) -> (start: Double, end: Double)? {
    guard let regex = vttTimeLineRegex,
          let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
          let startRange = Range(match.range(at: 1), in: line),
          let endRange = Range(match.range(at: 2), in: line),
          let start = vttTimeToSeconds(String(line[startRange])),
          let end = vttTimeToSeconds(String(line[endRange])) else { return nil }
    return (start, end)
}

private func vttTimeToSeconds(_ raw: String) -> Double? {
    let parts = raw.replacingOccurrences(of: ",", with: ".").split(separator: ":")
    if parts.count == 2 {
        guard let minutes = Double(parts[0]), let seconds = Double(parts[1]) else { return nil }
        return minutes * 60 + seconds
    }
    if parts.count == 3 {
        guard let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }
    return nil
}

private func parseVTTCueBody(
    _ bodyLines: [String],
    cueStart: Double,
    cueEnd: Double,
    previousVisible: String
) -> (text: String, fragments: [SubtitleCueSourceFragment])? {
    let visibleLines = bodyLines
        .map(stripVTTMarkup)
        .filter { !$0.isEmpty }
    guard !visibleLines.isEmpty else { return nil }
    let visibleText = visibleLines.joined(separator: "\n")
    let displayText = removeVTTRollingPrefix(visibleText, previousVisible: previousVisible)
    guard !displayText.isEmpty else { return nil }

    let body = bodyLines.joined(separator: "\n")
    guard let inlineRegex = vttInlineTimeRegex else {
        return (displayText, [])
    }
    let matches = inlineRegex.matches(in: body, range: NSRange(body.startIndex..., in: body))
    guard !matches.isEmpty else {
        let tokens = displayText.split(whereSeparator: { $0.isWhitespace })
        let shouldCapNoInlineHold = displayText != visibleText
            && cueEnd - cueStart > SubtitleTimingPlanner.vttUntimedLongCueSeconds
        let cappedEnd = shouldCapNoInlineHold ? min(
            cueEnd,
            cueStart + Double(max(1, tokens.count)) * SubtitleTimingPlanner.vttUntimedMaxSecondsPerToken
        ) : cueEnd
        return (
            displayText,
            [SubtitleCueSourceFragment(startSeconds: cueStart, endSeconds: cappedEnd, text: displayText)]
        )
    }

    var fragments: [SubtitleCueSourceFragment] = []
    var cursor = body.startIndex
    var segmentStart = cueStart
    var isLeadingSegment = true

    func appendSegment(_ rawSegment: Substring, start: Double, end: Double, capTokenSpan: Bool = false) {
        var text = stripVTTMarkup(String(rawSegment))
        if isLeadingSegment {
            text = removeVTTRollingPrefix(text, previousVisible: previousVisible)
        }
        isLeadingSegment = false
        guard !text.isEmpty else { return }

        let clampedStart = max(cueStart, start)
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var clampedEnd = min(max(clampedStart, end), cueEnd)
        if capTokenSpan,
           clampedEnd - clampedStart > 2.0 {
            let capUnitCount = SubtitleTimingPlanner.containsCJKText(text)
                ? SubtitleTimingPlanner.timingTokens(text).count
                : tokens.count
            clampedEnd = min(
                clampedEnd,
                clampedStart + Double(max(1, capUnitCount)) * SubtitleTimingPlanner.vttUntimedMaxSecondsPerToken
            )
        }
        guard clampedEnd >= clampedStart else { return }
        guard tokens.count > 1 else {
            fragments.append(SubtitleCueSourceFragment(
                startSeconds: clampedStart,
                endSeconds: clampedEnd,
                text: text
            ))
            return
        }

        let duration = clampedEnd - clampedStart
        for (tokenIndex, token) in tokens.enumerated() {
            let tokenStart = clampedStart + duration * Double(tokenIndex) / Double(tokens.count)
            let tokenEnd = clampedStart + duration * Double(tokenIndex + 1) / Double(tokens.count)
            fragments.append(SubtitleCueSourceFragment(
                startSeconds: tokenStart,
                endSeconds: tokenEnd,
                text: token
            ))
        }
    }

    for match in matches {
        guard let markerRange = Range(match.range(at: 0), in: body),
              let timeRange = Range(match.range(at: 1), in: body),
              let markerTime = vttTimeToSeconds(String(body[timeRange])) else { continue }
        appendSegment(body[cursor..<markerRange.lowerBound], start: segmentStart, end: markerTime)
        cursor = markerRange.upperBound
        segmentStart = markerTime
    }
    appendSegment(body[cursor..<body.endIndex], start: segmentStart, end: cueEnd, capTokenSpan: true)

    return (displayText, fragments)
}

private func stripVTTMarkup(_ text: String) -> String {
    var output = text
    if let tagRegex = vttTagRegex {
        output = tagRegex.stringByReplacingMatches(
            in: output,
            range: NSRange(output.startIndex..., in: output),
            withTemplate: " "
        )
    }
    output = decodeBasicHTMLEntities(output)
    return collapseSubtitleWhitespace(output)
}

private func decodeBasicHTMLEntities(_ text: String) -> String {
    text.replacingOccurrences(of: "&nbsp;", with: " ")
        .replacingOccurrences(of: "&#160;", with: " ")
        .replacingOccurrences(of: "&amp;", with: "&")
        .replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&#39;", with: "'")
        .replacingOccurrences(of: "&apos;", with: "'")
}

private func removeVTTRollingPrefix(_ text: String, previousVisible: String) -> String {
    let currentTokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    let previousTokens = previousVisible
        .replacingOccurrences(of: "\n", with: " ")
        .split(whereSeparator: { $0.isWhitespace })
        .map(String.init)
    guard !currentTokens.isEmpty, !previousTokens.isEmpty else { return text }

    var overlap = min(currentTokens.count, previousTokens.count)
    while overlap > 0 {
        if Array(previousTokens.suffix(overlap)) == Array(currentTokens.prefix(overlap)) {
            let remaining = currentTokens.dropFirst(overlap).joined(separator: " ")
            return remaining.isEmpty ? "" : remaining
        }
        overlap -= 1
    }

    let compactText = collapseSubtitleWhitespace(text)
    let compactPrevious = collapseSubtitleWhitespace(previousVisible.replacingOccurrences(of: "\n", with: " "))
    if !compactPrevious.isEmpty,
       compactText != compactPrevious,
       compactText.hasPrefix(compactPrevious) {
        let remainingStart = compactText.index(compactText.startIndex, offsetBy: compactPrevious.count)
        let remaining = String(compactText[remainingStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return remaining.isEmpty ? "" : remaining
    }
    return text
}

/// 解析时间行 "HH:MM:SS,mmm --> HH:MM:SS,mmm"（毫秒分隔符容忍 "," 与 "."）。
private func parseSRTTimeLine(_ line: String) -> (start: String, end: String)? {
    guard let regex = srtTimeLineRegex,
          let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
          let startRange = Range(match.range(at: 1), in: line),
          let endRange = Range(match.range(at: 2), in: line) else { return nil }
    return (String(line[startRange]), String(line[endRange]))
}

/// 序列化为标准 SRT 文本。
func serializeSRT(_ cues: [SubtitleCue]) -> String {
    cues.map { "\($0.index)\n\($0.start) --> \($0.end)\n\($0.text)" }
        .joined(separator: "\n\n") + "\n"
}

// MARK: - 字幕清洗（去重叠 + 按句合并）

// 圆括号类音效/旁注：(...) 与全角（...）。只在内容命中词表时删，保留对话括号（如"(important note)"）。
private let nonSpeechMarkerRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"[\(（]\s*([^\)）]{1,48})\s*[\)）]"#,
    options: [.caseInsensitive]
)

// 方括号 / 书名号类音效标注：[...] 与【...】。这类几乎只用于音效/旁注，内容一律删除，不依赖词表
//（支持 [음악]、[dramatic orchestral music]、【効果音】等任意语言）。
private let bracketMarkerRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"[\[【]\s*[^\]】]{1,48}\s*[\]】]"#,
    options: []
)

// 音符记号 ♪/♫：包裹歌词时只去掉符号本身，保留内部文字（"♪sing this line♪" → "sing this line"）。
private let musicNoteRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"[♪♫]"#,
    options: []
)

/// 归一字幕转义：ASS/SRT 的 \N 硬换行 → 真换行；\h、&nbsp;、不间断空格(NBSP) → 普通空格。
/// 在清洗与翻译前统一，避免这些转义原样进入译文或干扰断句。与 Windows NormalizeSubtitleEscapes 同构。
private func normalizeSubtitleEscapes(_ text: String) -> String {
    text.replacingOccurrences(of: "\\N", with: "\n")
        .replacingOccurrences(of: "\\n", with: "\n")
        .replacingOccurrences(of: "\\h", with: " ")
        .replacingOccurrences(of: "&nbsp;", with: " ")
        .replacingOccurrences(of: "\u{00A0}", with: " ")
}

private let nonSpeechMarkerTerms: Set<String> = [
    "music", "bgm", "backgroundmusic", "instrumentalmusic", "song", "singing", "sings", "lyrics",
    "musica", "música", "musique", "musik", "muziek", "музыка", "♪",
    "音乐", "音樂", "背景音乐", "背景音樂", "歌声", "歌聲",
    "applause", "applauding", "clapping", "claps", "applausecontinues", "clappingcontinues",
    "acclamation", "acclamations", "applaudissement", "applaudissements",
    "aplauso", "aplausos", "applauso", "applausi",
    "掌声", "掌聲", "掌声继续", "掌聲繼續", "鼓掌", "鼓掌声", "鼓掌聲", "拍手", "拍手声", "拍手聲",
    "laughter", "laugh", "laughs", "laughing", "chuckle", "chuckles", "chuckling", "giggle",
    "giggles", "giggling", "snicker", "snickers", "laughingcontinues",
    "笑", "笑声", "笑聲", "笑声继续", "笑聲繼續", "大笑", "轻笑", "輕笑", "哄笑", "偷笑", "笑い", "笑い声",
    "risa", "risas", "rire", "rires", "lachen", "gelächter", "웃음",
    "cry", "crying", "sobbing", "sob", "sobs", "weeping", "sniffles", "sniffling",
    "哭", "哭声", "哭聲", "哭泣", "啜泣", "抽泣", "llanto", "pleurs", "weinen",
    "cheer", "cheers", "cheering", "crowdcheering", "audiencecheering", "欢呼", "歡呼", "喝彩",
    "sigh", "sighs", "sighing", "叹气", "嘆氣", "叹息", "嘆息",
    "cough", "coughs", "coughing", "咳嗽",
    "sneeze", "sneezes", "sneezing", "喷嚏", "噴嚏", "打喷嚏", "打噴嚏",
    "gasp", "gasps", "gasping", "breathing", "heavybreathing", "panting", "喘息", "喘气", "喘氣", "呼吸声", "呼吸聲",
    "scream", "screams", "screaming", "yell", "yells", "groan", "groans", "groaning", "moan", "moans", "moaning",
    "尖叫", "喊叫", "呻吟", "低吟",
    "inaudible", "unintelligible", "silence", "silent", "noise", "noises", "static",
    "backgroundnoise", "ambientnoise", "murmur", "murmurs", "murmuring",
    "听不清", "聽不清", "无法听清", "無法聽清", "沉默", "静音", "靜音", "噪音", "杂音", "雜音", "背景音", "背景噪音",
    "dooropens", "doorcloses", "phonerings", "phoneringing", "ringing", "footsteps", "steps",
    "knocking", "knocks", "beep", "beeping", "bellrings", "alarm", "siren", "windblowing", "rainfalling",
    "门开", "門開", "开门", "開門", "关门", "關門", "门关", "門關", "脚步", "腳步", "脚步声", "腳步聲",
    "敲门", "敲門", "电话响", "電話響", "铃声", "鈴聲", "警报", "警報", "风声", "風聲", "雨声", "雨聲", "人群声", "人群聲"
]

private func normalizedNonSpeechMarker(_ raw: String) -> String {
    raw.lowercased().filter { char in
        !(char.isWhitespace || char == "-" || char == "_" || char == "." || char == "!" || char == "?" || char == "！" || char == "？")
    }
}

/// 广播/CART 字幕（CEA-608）的说话人切换标记：行首或空白后的 ">>"/">>>"（含全角 "＞"）。
/// 例如 ">> 从1949年开始…"。这类标记不是台词内容，应在清洗阶段去掉，
/// 否则会原样进入译文。仅匹配「行首」或「空白后」的连续 ≥2 个尖括号，避免误伤行内 "a>>b"。
private let speakerChangeMarkerRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: #"(?:^|\s)[>＞]{2,}\s*"#,
    options: []
)

private func stripSpeakerChangeMarkers(_ line: String) -> String {
    guard let regex = speakerChangeMarkerRegex else { return line }
    let range = NSRange(line.startIndex..., in: line)
    return regex.stringByReplacingMatches(in: line, range: range, withTemplate: " ")
}

private func stripNonSpeechMarkers(_ text: String) -> String {
    text.components(separatedBy: .newlines).compactMap { rawLine -> String? in
        var line = rawLine
        // 方括号 / 书名号标注：内容一律删（不查词表）。
        if let bracketRegex = bracketMarkerRegex {
            line = bracketRegex.stringByReplacingMatches(
                in: line, range: NSRange(line.startIndex..., in: line), withTemplate: " ")
        }
        // 圆括号标注：仅当内容命中非语音词表才删，保留对话用括号。
        if let regex = nonSpeechMarkerRegex {
            let matches = regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
            for match in matches.reversed() {
                guard let contentRange = Range(match.range(at: 1), in: line),
                      let markerRange = Range(match.range(at: 0), in: line) else { continue }
                let marker = normalizedNonSpeechMarker(String(line[contentRange]))
                if nonSpeechMarkerTerms.contains(marker) {
                    line.replaceSubrange(markerRange, with: " ")
                }
            }
        }
        // 音符记号：只去符号、保留歌词文字。
        if let noteRegex = musicNoteRegex {
            line = noteRegex.stringByReplacingMatches(
                in: line, range: NSRange(line.startIndex..., in: line), withTemplate: " ")
        }
        line = CaptionSpeakerLabel.dialogue(stripSpeakerChangeMarkers(line))
        let cleaned = collapseSubtitleWhitespace(line)
        return cleaned.isEmpty ? nil : cleaned
    }
    .joined(separator: "\n")
}

private func collapseSubtitleWhitespace(_ s: String) -> String {
    let collapsed = s.components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
    return removeSpacesBetweenCJKCharacters(collapsed)
}

private func removeSpacesBetweenCJKCharacters(_ text: String) -> String {
    let chars = Array(text)
    guard chars.count >= 3 else { return text }
    var result: [Character] = []
    result.reserveCapacity(chars.count)
    for index in chars.indices {
        let char = chars[index]
        if char == " ",
           index > chars.startIndex,
           index < chars.index(before: chars.endIndex),
           isCJKSubtitleCharacter(chars[chars.index(before: index)]),
           isCJKSubtitleCharacter(chars[chars.index(after: index)]) {
            continue
        }
        result.append(char)
    }
    return String(result)
}

private func isCJKSubtitleCharacter(_ char: Character) -> Bool {
    char.unicodeScalars.contains { scalar in
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0x3040...0x30FF:
            return true
        default:
            return false
        }
    }
}

/// 把 "HH:MM:SS,mmm"（或用 "." 作毫秒分隔）解析为秒。失败返回 nil。
func srtTimeToSeconds(_ s: String) -> Double? {
    SubtitleTimecode.seconds(fromSRTTime: s)
}

/// 秒转回 "HH:MM:SS,mmm"。
func secondsToSRTTime(_ seconds: Double) -> String {
    SubtitleTimecode.srtTime(from: seconds)
}

/// 清洗字幕：
/// (a) 解析时间戳为秒，按 start 稳定升序；
/// (b) 去重叠：每条 end 截断到 min(自身 end, 下一条 start)，截断后 <0.3s 则设为 start+0.3s；
/// (c) 按句合并（仅对滚动字幕启用）：相邻碎条拼接，遇句末标点 / 累积≥6s / 累积≥84 字符断句；
/// (d) 防误伤：合并后条数 ≥ 原条数则放弃合并，只返回去重叠结果；
/// (e) 滚动判定（满足其一即按句合并）：时间戳重叠率 > 50%（样式 A），
///     或相邻条文本重复率 > 30%（样式 B：两行滚动窗口，先做文本去重再合并）。
func cleanCues(_ input: [SubtitleCue]) -> [SubtitleCue] {
    guard !input.isEmpty else { return input }

    // (a) 解析时间 + 稳定升序排序
    struct Fragment { var start: Double; var end: Double; var text: String }
    struct Timed {
        var start: Double
        var end: Double
        var text: String
        var order: Int
        var fragments: [Fragment]
        var hasSourceAnchors: Bool
    }
    func fragmentMatchTokens(_ text: String) -> [String] {
        SubtitleTimingPlanner.timingTokens(text)
    }
    func fallbackFragment(start: Double, end: Double, text: String) -> [Fragment] {
        [Fragment(start: start, end: end, text: text)]
    }
    func sourceFragments(for cue: SubtitleCue, start: Double, end: Double, text: String) -> [Fragment] {
        let fragments = cue.sourceFragments.compactMap { fragment -> Fragment? in
            let fragmentText = stripNonSpeechMarkers(normalizeSubtitleEscapes(fragment.text))
            guard !fragmentText.isEmpty else { return nil }
            let fragmentStart = max(start, fragment.startSeconds)
            let fragmentEnd = min(end, fragment.endSeconds)
            guard fragmentEnd >= fragmentStart else { return nil }
            return Fragment(start: fragmentStart, end: fragmentEnd, text: fragmentText)
        }
        return fragments.isEmpty ? fallbackFragment(start: start, end: end, text: text) : fragments
    }
    func clippedFragments(_ fragments: [Fragment], start: Double, end: Double, text: String) -> [Fragment] {
        let clipped = fragments.compactMap { fragment -> Fragment? in
            let fragmentStart = max(start, fragment.start)
            let fragmentEnd = min(end, fragment.end)
            guard fragmentEnd >= fragmentStart else { return nil }
            return Fragment(start: fragmentStart, end: fragmentEnd, text: fragment.text)
        }
        return clipped.isEmpty ? fallbackFragment(start: start, end: end, text: text) : clipped
    }
    func fragmentsMatching(text: String, from fragments: [Fragment], fallbackStart: Double, fallbackEnd: Double) -> [Fragment] {
        let targetTokens = fragmentMatchTokens(text)
        guard !targetTokens.isEmpty else {
            return fallbackFragment(start: fallbackStart, end: fallbackEnd, text: text)
        }
        var cursor = 0
        var matched: [Fragment] = []
        for fragment in fragments {
            let tokens = fragmentMatchTokens(fragment.text)
            guard !tokens.isEmpty, cursor + tokens.count <= targetTokens.count else { continue }
            let targetSlice = Array(targetTokens[cursor..<(cursor + tokens.count)])
            guard targetSlice == tokens else { continue }
            matched.append(fragment)
            cursor += tokens.count
            if cursor == targetTokens.count { break }
        }
        return cursor == targetTokens.count && !matched.isEmpty
            ? matched
            : fallbackFragment(start: fallbackStart, end: fallbackEnd, text: text)
    }

    var timed: [Timed] = []
    for (i, cue) in input.enumerated() {
        guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end) else {
            continue
        }
        let text = stripNonSpeechMarkers(normalizeSubtitleEscapes(cue.text))
        guard !text.isEmpty else { continue }
        let clampedEnd = max(end, start)
        timed.append(Timed(
            start: start,
            end: clampedEnd,
            text: text,
            order: i,
            fragments: sourceFragments(for: cue, start: start, end: clampedEnd, text: text),
            hasSourceAnchors: !cue.sourceFragments.isEmpty
        ))
    }
    guard !timed.isEmpty else { return [] }
    timed.sort { $0.start != $1.start ? $0.start < $1.start : $0.order < $1.order }

    // (e) 滚动判定一：时间戳重叠（样式 A）——相邻条 start < 上一条 end 的比例 > 50%
    var overlapCount = 0
    if timed.count >= 2 {
        for i in 1..<timed.count where timed[i].start < timed[i - 1].end {
            overlapCount += 1
        }
    }
    let overlapRatio = timed.count >= 2 ? Double(overlapCount) / Double(timed.count - 1) : 0

    // (e2) 滚动判定二：文本重复（样式 B）——每条开头重复上一条的尾行
    //（两行滚动窗口 + 10ms 过渡条，时间戳首尾相接不重叠，靠时间戳判不出来）。
    func overlapPrefixCount(prev: [String], cur: [String]) -> Int {
        var k = min(prev.count, cur.count)
        while k > 0 {
            if Array(prev.suffix(k)) == Array(cur.prefix(k)) { return k }
            k -= 1
        }
        return 0
    }
    var textRepeatPairs = 0
    if timed.count >= 2 {
        for i in 1..<timed.count {
            let prev = timed[i - 1].text.components(separatedBy: "\n")
            let cur = timed[i].text.components(separatedBy: "\n")
            if overlapPrefixCount(prev: prev, cur: cur) > 0 { textRepeatPairs += 1 }
        }
    }
    let textRepeatRatio = timed.count >= 2 ? Double(textRepeatPairs) / Double(timed.count - 1) : 0

    let isRolling = overlapRatio > 0.5 || textRepeatRatio > 0.3

    // (a2) 样式 B 先做文本去重：删掉每条开头与上一条结尾重复的行，只留新增内容；
    //      删空的条目（纯过渡条）整条丢弃。对照对象用上一条的「原始」行，因为
    //      滚动窗口重复的是原文而非去重后的残句。阈值 0.3 防止误伤歌词等合法重复。
    if textRepeatRatio > 0.3 {
        var deduped: [Timed] = []
        var prevOriginalLines: [String] = []
        for item in timed {
            let curLines = item.text.components(separatedBy: "\n")
            let k = overlapPrefixCount(prev: prevOriginalLines, cur: curLines)
            prevOriginalLines = curLines
            let newLines = Array(curLines.dropFirst(k))
            guard !newLines.isEmpty else { continue }
            var copy = item
            copy.text = newLines.joined(separator: "\n")
            copy.fragments = fragmentsMatching(
                text: copy.text,
                from: item.fragments,
                fallbackStart: copy.start,
                fallbackEnd: copy.end
            )
            deduped.append(copy)
        }
        if !deduped.isEmpty { timed = deduped }
    }

    // (b) 去重叠：end 截断到下一条 start，过短则补到 start+0.3s（但不越过下一条 start）
    let minDuration = 0.3
    for i in 0..<timed.count {
        let nextStart = i + 1 < timed.count ? timed[i + 1].start : nil
        let preserveSourceWindow = isRolling && timed[i].hasSourceAnchors
        if let nextStart, !preserveSourceWindow {
            timed[i].end = min(timed[i].end, nextStart)
        }
        if timed[i].end - timed[i].start < minDuration {
            var compensated = timed[i].start + minDuration
            if let nextStart { compensated = min(compensated, nextStart) }
            timed[i].end = compensated
        }
        if !preserveSourceWindow {
            timed[i].fragments = clippedFragments(
                timed[i].fragments,
                start: timed[i].start,
                end: timed[i].end,
                text: timed[i].text
            )
        }
    }

    func makeCues(_ items: [Timed]) -> [SubtitleCue] {
        items.enumerated().map { idx, t in
            SubtitleCue(index: idx + 1, start: secondsToSRTTime(t.start),
                        end: secondsToSRTTime(t.end), text: t.text)
        }
    }

    // (c) 按句合并：把碎条文本规整空白后用空格累积，满足任一断句条件即收一条
    let sentenceEnders: Set<Character> = [".", "!", "?", "。", "！", "？"]
    let trailingAllowed: Set<Character> = ["\"", "'", "”", "’", ")", "）", "」", "』", "]"]
    func endsSentence(_ text: String) -> Bool {
        var chars = Array(text)
        // 跳过尾部的引号 / 括号
        while let last = chars.last, trailingAllowed.contains(last) || last == " " {
            chars.removeLast()
        }
        guard let last = chars.last else { return false }
        return sentenceEnders.contains(last)
    }
    func wordTokens(_ text: String) -> [String] {
        SubtitleTimingPlanner.wordTokens(text)
    }
    func looksLikeContinuation(current: String, nextPiece: String?) -> Bool {
        guard let nextPiece, !endsSentence(current) else { return false }
        let currentWords = wordTokens(current)
        let nextWords = wordTokens(nextPiece)
        guard let last = currentWords.last, let first = nextWords.first else { return false }
        return SubtitleTimingPlanner.isWeakBoundary(leftToken: last, rightToken: first)
    }

    var merged: [Timed] = []
    var curText = ""
    var curStart = 0.0
    var curEnd = 0.0
    var curFragments: [Fragment] = []
    var curHasSourceAnchors = false
    var hasCurrent = false

    func flush() {
        guard hasCurrent else { return }
        merged.append(Timed(
            start: curStart,
            end: curEnd,
            text: curText,
            order: merged.count,
            fragments: curFragments,
            hasSourceAnchors: curHasSourceAnchors
        ))
        hasCurrent = false
        curText = ""
        curFragments = []
        curHasSourceAnchors = false
    }

    let softDuration = 6.0
    let softCharacterBudget = 84
    let hardDuration = 18.0
    let hardCharacterBudget = 220
    let normalReadableCueSeconds = SubtitleTimingPlanner.normalReadableCueSeconds
    let emergencyReadableCueSeconds = SubtitleTimingPlanner.emergencyReadableCueSeconds

    func textWeight(_ text: String) -> Int {
        let words = wordTokens(text)
        return words.isEmpty ? max(1, text.count) : words.count
    }

    func speechTokens(_ text: String) -> [String] {
        SubtitleTimingPlanner.speechTokens(text)
    }

    func timingUnits(_ text: String) -> [String] {
        SubtitleTimingPlanner.timingTokens(text)
    }

    func speechAlignedVisibleSeconds(_ text: String) -> Double {
        SubtitleTimingPlanner.speechAlignedVisibleSeconds(text, endsSentence: endsSentence(text))
    }

    struct TokenTiming {
        let token: String
        let start: Double
        let end: Double
        let fragmentIndex: Int
        let fragmentStart: Double
        let fragmentEnd: Double
    }

    func effectiveFragmentEnd(
        _ fragment: Fragment,
        speechAlignTimings: Bool,
        isTerminalSourceFragment: Bool,
        itemTokenCount: Int
    ) -> Double {
        let duration = fragment.end - fragment.start
        let tokenCount = timingUnits(fragment.text).count
        guard speechAlignTimings,
              tokenCount > 0,
              (tokenCount <= 3 || duration > normalReadableCueSeconds) else {
            return fragment.end
        }
        if isTerminalSourceFragment, itemTokenCount > tokenCount {
            return fragment.end
        }
        if tokenCount <= 3, duration <= SubtitleTimingPlanner.shortSourceFragmentWindowSeconds {
            return fragment.end
        }
        return min(fragment.end, fragment.start + speechAlignedVisibleSeconds(fragment.text))
    }

    func tokenTimings(for item: Timed, speechAlignTimings: Bool) -> [TokenTiming] {
        var output: [TokenTiming] = []
        let itemTokenCount = timingUnits(item.text).count
        for (fragmentIndex, fragment) in item.fragments.enumerated() {
            let tokens = timingUnits(fragment.text)
            guard !tokens.isEmpty else { continue }
            let fragmentEnd = max(fragment.start, effectiveFragmentEnd(
                fragment,
                speechAlignTimings: speechAlignTimings,
                isTerminalSourceFragment: fragmentIndex == item.fragments.count - 1,
                itemTokenCount: itemTokenCount
            ))
            let duration = fragmentEnd - fragment.start
            for tokenIndex in tokens.indices {
                let tokenStart = fragment.start + duration * Double(tokenIndex) / Double(tokens.count)
                let tokenEnd = fragment.start + duration * Double(tokenIndex + 1) / Double(tokens.count)
                output.append(TokenTiming(
                    token: tokens[tokenIndex],
                    start: tokenStart,
                    end: tokenEnd,
                    fragmentIndex: fragmentIndex,
                    fragmentStart: fragment.start,
                    fragmentEnd: fragmentEnd
                ))
            }
        }
        return output
    }

    func alignedTokenRange(pieceTokens: [String], timings: [TokenTiming], from cursor: Int) -> Range<Int>? {
        guard let firstToken = pieceTokens.first else { return nil }
        let lowerBound = max(0, cursor)
        guard lowerBound < timings.count else { return nil }

        for candidateStart in lowerBound..<timings.count where timings[candidateStart].token == firstToken {
            var searchIndex = candidateStart
            var matchedLast = candidateStart
            var didMatch = true
            for token in pieceTokens {
                while searchIndex < timings.count, timings[searchIndex].token != token {
                    searchIndex += 1
                }
                guard searchIndex < timings.count else {
                    didMatch = false
                    break
                }
                matchedLast = searchIndex
                searchIndex += 1
            }
            if didMatch {
                return candidateStart..<(matchedLast + 1)
            }
        }
        return nil
    }

    func splitSentencePieces(_ text: String) -> [String] {
        // A piece must carry at least one letter or digit. Closers that directly follow a
        // sentence ender (`.”`, `?)`, `!」`) stay with the sentence they close, and a run
        // that is punctuation only ("...", "?!") is attached to its neighbour instead of
        // becoming a cue of its own.
        func hasSpokenContent(_ piece: String) -> Bool {
            piece.contains { $0.isLetter || $0.isNumber }
        }
        var pieces: [String] = []
        var current = ""
        var afterEnder = false
        let chars = Array(text)
        for index in chars.indices {
            let char = chars[index]
            current.append(char)
            if sentenceEnders.contains(char) {
                if char == ".",
                   index > chars.startIndex,
                   index < chars.index(before: chars.endIndex),
                   chars[chars.index(before: index)].isNumber,
                   chars[chars.index(after: index)].isNumber {
                    continue
                }
                afterEnder = true
            } else if !(afterEnder && trailingAllowed.contains(char)) {
                continue
            }
            if index + 1 < chars.count, trailingAllowed.contains(chars[index + 1]) {
                // The closer is appended by the next iteration; cut after the last one.
                continue
            }
            afterEnder = false
            let piece = collapseSubtitleWhitespace(current)
            guard !piece.isEmpty else {
                current = ""
                continue
            }
            if hasSpokenContent(piece) {
                pieces.append(piece)
                current = ""
            } else if !pieces.isEmpty {
                pieces[pieces.count - 1] += piece
                current = ""
            }
            // Otherwise (leading punctuation, nothing before it) keep accumulating.
        }
        let tail = collapseSubtitleWhitespace(current)
        if !tail.isEmpty {
            if hasSpokenContent(tail) || pieces.isEmpty {
                pieces.append(tail)
            } else {
                pieces[pieces.count - 1] += tail
            }
        }
        return pieces
    }

    func packPiecesByWeight(_ pieces: [String], targetParts: Int) -> [String] {
        guard targetParts > 1 else { return [collapseSubtitleWhitespace(pieces.joined(separator: " "))] }
        let totalWeight = max(1, pieces.map(textWeight).reduce(0, +))
        var output: [String] = []
        var start = 0
        var emittedWeight = 0
        for part in 0..<targetParts {
            let remainingParts = targetParts - part
            let remainingPieces = pieces.count - start
            var end = start
            var currentWeight = 0
            let targetWeight = Int(ceil(Double(totalWeight - emittedWeight) / Double(remainingParts)))
            while end < pieces.count, remainingPieces - (end - start) > remainingParts - 1 {
                currentWeight += textWeight(pieces[end])
                end += 1
                if currentWeight >= targetWeight { break }
            }
            if end == start { end += 1 }
            let piece = collapseSubtitleWhitespace(pieces[start..<end].joined(separator: " "))
            if !piece.isEmpty {
                output.append(piece)
                emittedWeight += textWeight(piece)
            }
            start = end
        }
        return output
    }

    func lastMeaningfulCharacter(_ text: String) -> Character? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).reversed().first { char in
            !trailingAllowed.contains(char) && char != " "
        }
    }

    func semanticBoundaryBonus(leftToken: String) -> Double {
        guard let last = lastMeaningfulCharacter(leftToken) else { return 0 }
        if sentenceEnders.contains(last) { return 400 }
        if [",", "，"].contains(last) { return 140 }
        if [";", "；", ":", "：", "-", "–", "—"].contains(last) { return 220 }
        return 0
    }

    func isBadBoundary(leftToken: String, rightToken: String) -> Bool {
        SubtitleTimingPlanner.isWeakBoundary(leftToken: leftToken, rightToken: rightToken)
    }

    func startsLikeNewSentence(_ text: String) -> Bool {
        let skippableOpeners: Set<Character> = ["\"", "'", "“", "‘", "(", "（", "¿", "¡"]
        for char in text.trimmingCharacters(in: .whitespacesAndNewlines) {
            if skippableOpeners.contains(char) { continue }
            let scalars = String(char).unicodeScalars
            if scalars.contains(where: { CharacterSet.letters.contains($0) }) {
                return scalars.contains(where: { CharacterSet.uppercaseLetters.contains($0) })
            }
            if scalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) {
                return true
            }
            return false
        }
        return false
    }

    func splitTextByCharacters(_ text: String, targetParts: Int) -> [String] {
        let chars = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !chars.isEmpty else { return [] }
        let parts = min(SubtitleTimingPlanner.characterSplitPartCount(text: text, requestedParts: targetParts), chars.count)
        return (0..<parts).compactMap { part in
            let start = chars.count * part / parts
            let end = part == parts - 1 ? chars.count : chars.count * (part + 1) / parts
            let piece = String(chars[start..<end]).trimmingCharacters(in: .whitespaces)
            return piece.isEmpty ? nil : piece
        }
    }

    func chooseSemanticBoundary(
        words: [String],
        previous: Int,
        remainingParts: Int,
        desired: Double,
        allowBad: Bool
    ) -> Int? {
        let minWordsPerPiece = words.count - previous >= (remainingParts + 1) * 2 ? 2 : 1
        let minBoundary = previous + minWordsPerPiece
        let maxBoundary = words.count - remainingParts * minWordsPerPiece
        guard minBoundary <= maxBoundary else { return nil }

        var best: (index: Int, score: Double, bad: Bool)?
        for boundary in minBoundary...maxBoundary {
            let leftToken = words[boundary - 1]
            let rightToken = words[boundary]
            let bad = isBadBoundary(leftToken: leftToken, rightToken: rightToken)
            if bad && !allowBad { continue }

            let leftCount = boundary - previous
            let rightCount = words.count - boundary
            let shortEdgePenalty = Double(max(0, 3 - min(leftCount, rightCount))) * 45
            let score = abs(Double(boundary) - desired) * 10
                + shortEdgePenalty
                + (bad ? 75 : 0)
                - semanticBoundaryBonus(leftToken: leftToken)
            if best == nil || score < best!.score {
                best = (boundary, score, bad)
            }
        }
        return best?.index
    }

    func splitTextSemantically(_ text: String, targetParts: Int, mustSplit: Bool) -> [String] {
        let targetParts = max(1, targetParts)
        guard targetParts > 1 else { return [collapseSubtitleWhitespace(text)] }

        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count >= targetParts else {
            if speechTokens(text).isEmpty, SubtitleTimingPlanner.containsCJKText(text) {
                return splitTextByCharacters(text, targetParts: targetParts)
            }
            return mustSplit ? splitTextByCharacters(text, targetParts: targetParts) : [collapseSubtitleWhitespace(text)]
        }

        var boundaries: [Int] = []
        var previous = 0
        for part in 1..<targetParts {
            let remainingParts = targetParts - part
            let desired = Double(words.count) * Double(part) / Double(targetParts)
            if let boundary = chooseSemanticBoundary(
                words: words,
                previous: previous,
                remainingParts: remainingParts,
                desired: desired,
                allowBad: mustSplit
            ) {
                boundaries.append(boundary)
                previous = boundary
                continue
            }

            guard mustSplit,
                  let fallback = chooseSemanticBoundary(
                    words: words,
                    previous: previous,
                    remainingParts: remainingParts,
                    desired: desired,
                    allowBad: true
                  ) else {
                return [collapseSubtitleWhitespace(text)]
            }
            boundaries.append(fallback)
            previous = fallback
        }

        var output: [String] = []
        var start = 0
        for boundary in boundaries + [words.count] {
            let piece = collapseSubtitleWhitespace(words[start..<boundary].joined(separator: " "))
            if !piece.isEmpty { output.append(piece) }
            start = boundary
        }
        return output.count > 1 ? output : [collapseSubtitleWhitespace(text)]
    }

    func splitReadableText(_ text: String, targetParts: Int, mustSplit: Bool) -> [String] {
        let targetParts = max(1, targetParts)
        let sentences = splitSentencePieces(text)
        if sentences.count >= targetParts {
            return packPiecesByWeight(sentences, targetParts: targetParts)
        }
        if sentences.count > 1 {
            return sentences
        }
        return splitTextSemantically(text, targetParts: targetParts, mustSplit: mustSplit)
    }

    func firstMeaningfulCharacter(_ text: String) -> Character? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).first { char in
            !trailingAllowed.contains(char) && char != " "
        }
    }

    func isSmallKanaContinuation(_ char: Character) -> Bool {
        let smallKana: Set<Character> = [
            "ぁ", "ぃ", "ぅ", "ぇ", "ぉ", "っ", "ゃ", "ゅ", "ょ", "ゎ",
            "ァ", "ィ", "ゥ", "ェ", "ォ", "ッ", "ャ", "ュ", "ョ", "ヮ",
            "ー"
        ]
        return smallKana.contains(char)
    }

    func cjkSourceBoundaryPenalty(leftText: String, rightText: String) -> Double {
        guard SubtitleTimingPlanner.containsCJKText(leftText + rightText) else { return 0 }
        let leftWeight = timingUnits(leftText).count
        let rightWeight = timingUnits(rightText).count
        var penalty = 0.0

        if leftWeight <= 1 || rightWeight <= 1 {
            penalty += 320
        } else if leftWeight <= 2 || rightWeight <= 2 {
            penalty += 110
        }

        if let left = lastMeaningfulCharacter(leftText), isSmallKanaContinuation(left) {
            penalty += 900
        }
        if let right = firstMeaningfulCharacter(rightText), isSmallKanaContinuation(right) {
            penalty += 900
        }
        return penalty
    }

    func sourceAnchoredCJKReadablePieces(_ item: Timed, targetParts: Int) -> [String]? {
        let targetParts = max(2, targetParts)
        let units = item.fragments.map { collapseSubtitleWhitespace($0.text) }.filter { !$0.isEmpty }
        guard units.count >= targetParts,
              SubtitleTimingPlanner.containsCJKText(item.text),
              speechTokens(item.text).isEmpty else {
            return nil
        }

        let unitTokens = timingUnits(units.joined())
        let itemTokens = timingUnits(item.text)
        guard !unitTokens.isEmpty, unitTokens == itemTokens else { return nil }

        let weights = units.map { max(1, timingUnits($0).count) }
        let totalWeight = weights.reduce(0, +)
        guard totalWeight >= targetParts else { return nil }
        let prefixWeights = weights.reduce(into: [0]) { partial, weight in
            partial.append((partial.last ?? 0) + weight)
        }

        var boundaries: [Int] = []
        var previous = 0
        for part in 1..<targetParts {
            let remainingParts = targetParts - part
            let minBoundary = previous + 1
            let maxBoundary = units.count - remainingParts
            guard minBoundary <= maxBoundary else { return nil }

            let desired = Double(totalWeight) * Double(part) / Double(targetParts)
            var best: (boundary: Int, score: Double)?
            for boundary in minBoundary...maxBoundary {
                let currentWeight = prefixWeights[boundary] - prefixWeights[previous]
                let remainingWeight = totalWeight - prefixWeights[boundary]
                let shortPiecePenalty = Double(max(0, 4 - min(currentWeight, remainingWeight))) * 55
                let score = abs(Double(prefixWeights[boundary]) - desired) * 10
                    + shortPiecePenalty
                    + cjkSourceBoundaryPenalty(leftText: units[boundary - 1], rightText: units[boundary])
                if best == nil || score < best!.score {
                    best = (boundary, score)
                }
            }
            guard let chosen = best?.boundary else { return nil }
            boundaries.append(chosen)
            previous = chosen
        }

        var output: [String] = []
        var start = 0
        for boundary in boundaries + [units.count] {
            let piece = collapseSubtitleWhitespace(units[start..<boundary].joined(separator: " "))
            if !piece.isEmpty { output.append(piece) }
            start = boundary
        }
        return output.count > 1 ? output : nil
    }

    func isPunctuationIsland(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            CharacterSet.punctuationCharacters.contains(scalar)
                || CharacterSet.symbols.contains(scalar)
        }
    }

    func appendPunctuationIsland(_ punctuation: String, to text: String) -> String {
        let punctuation = punctuation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !punctuation.isEmpty else { return text }
        if punctuation.first == "-" || punctuation.first == "–" || punctuation.first == "—" {
            return collapseSubtitleWhitespace(text + " " + punctuation)
        }
        return collapseSubtitleWhitespace(text) + punctuation
    }

    func collapsePunctuationIslands(_ items: [Timed]) -> [Timed] {
        var output: [Timed] = []
        var pendingPrefix: Timed?
        for item in items {
            if isPunctuationIsland(item.text) {
                if var previous = output.popLast() {
                    previous.text = appendPunctuationIsland(item.text, to: previous.text)
                    previous.end = max(previous.end, item.end)
                    previous.order = output.count
                    output.append(previous)
                } else {
                    pendingPrefix = item
                }
                continue
            }

            var current = item
            if let prefix = pendingPrefix {
                current.start = min(prefix.start, current.start)
                current.text = collapseSubtitleWhitespace(prefix.text + " " + current.text)
                pendingPrefix = nil
            }
            current.order = output.count
            output.append(current)
        }
        return output
    }

    func rebalanceHandoffBoundaries(_ items: [Timed]) -> [Timed] {
        guard items.count >= 2 else { return items }
        var adjusted = items
        for index in 0..<(adjusted.count - 1) {
            let previous = adjusted[index]
            let next = adjusted[index + 1]
            if abs(next.start - previous.end) <= 0.05,
               SubtitleTimingPlanner.shouldBorrowBoundaryForHandoff(
                    previousText: previous.text,
                    nextText: next.text
               ) {
                let borrow = min(
                    SubtitleTimingPlanner.handoffBoundaryBorrowSeconds,
                    max(0, previous.end - previous.start - minDuration)
                )
                guard borrow > 0 else { continue }
                let boundary = previous.end - borrow
                adjusted[index].end = boundary
                adjusted[index].fragments = [Fragment(start: previous.start, end: boundary, text: previous.text)]
                adjusted[index + 1].start = boundary
                adjusted[index + 1].fragments = [Fragment(start: boundary, end: next.end, text: next.text)]
                continue
            }

            let handoffGap = next.start - previous.end
            guard handoffGap >= -0.001,
                  handoffGap <= SubtitleTimingPlanner.sentenceHandoffGapSeconds + 0.02,
                  endsSentence(previous.text),
                  startsLikeNewSentence(next.text) else {
                continue
            }
            let forward = min(
                SubtitleTimingPlanner.sentenceHandoffForwardSeconds,
                max(0, next.end - next.start - minDuration)
            )
            guard forward > 0 else { continue }
            let boundary = min(next.start + forward, next.end - minDuration)
            guard boundary > previous.end + 0.001 else { continue }
            adjusted[index].end = boundary
            adjusted[index].fragments = [Fragment(start: previous.start, end: boundary, text: previous.text)]
            adjusted[index + 1].start = boundary
            adjusted[index + 1].fragments = [Fragment(start: boundary, end: next.end, text: next.text)]
        }
        return adjusted
    }

    func mergeShortContinuationPrefixes(_ items: [Timed]) -> [Timed] {
        guard items.count >= 2 else { return items }
        var output: [Timed] = []
        var index = 0
        func containsDecimalDigit(_ text: String) -> Bool {
            text.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
        }
        func isDecimalDigit(_ character: Character?) -> Bool {
            guard let character else { return false }
            return String(character).unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
        }
        func firstTokenLooksLikeContinuationTail(_ text: String, tokens: [String]) -> Bool {
            guard !tokens.isEmpty else { return false }
            if tokens.contains(where: containsDecimalDigit) { return true }
            guard let first = firstMeaningfulCharacter(text) else { return false }
            let scalars = String(first).unicodeScalars
            return scalars.contains { CharacterSet.lowercaseLetters.contains($0) }
        }
        func containsNumericToken(_ tokens: [String]) -> Bool {
            tokens.contains(where: containsDecimalDigit)
        }
        func endsWithNumericDecimalPrefix(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.last == ".", let beforeDot = trimmed.dropLast().last else { return false }
            return isDecimalDigit(beforeDot)
        }
        while index < items.count {
            if index + 1 < items.count {
                let current = items[index]
                let next = items[index + 1]
                let currentTokens = wordTokens(current.text)
                let nextTokens = wordTokens(next.text)
                let combinedDuration = next.end - current.start
                let handoffGap = next.start - current.end
                let weakPair: Bool
                if let last = currentTokens.last, let first = nextTokens.first {
                    weakPair = SubtitleTimingPlanner.isWeakBoundary(leftToken: last, rightToken: first)
                } else {
                    weakPair = false
                }
                let shortContinuationPrefix = currentTokens.count >= 2
                    && currentTokens.count <= 3
                    && !endsSentence(current.text)
                    && weakPair
                let orphanTail = !endsSentence(current.text)
                    && currentTokens.count >= 2
                    && nextTokens.count <= 2
                    && firstTokenLooksLikeContinuationTail(next.text, tokens: nextTokens)
                let modelContinuationPrefix = !endsSentence(current.text)
                    && currentTokens.count >= 1
                    && currentTokens.count <= 3
                    && containsNumericToken(nextTokens)
                let numericContinuation = endsWithNumericDecimalPrefix(current.text)
                    && isDecimalDigit(nextTokens.first?.first)
                if (shortContinuationPrefix || orphanTail || modelContinuationPrefix || numericContinuation),
                   handoffGap >= -0.001,
                   handoffGap <= 0.12,
                   combinedDuration <= normalReadableCueSeconds {
                    output.append(Timed(
                        start: current.start,
                        end: max(current.end, next.end),
                        text: collapseSubtitleWhitespace(current.text + " " + next.text),
                        order: output.count,
                        fragments: current.fragments + next.fragments,
                        hasSourceAnchors: current.hasSourceAnchors || next.hasSourceAnchors
                    ))
                    index += 2
                    continue
                }
            }
            var item = items[index]
            item.order = output.count
            output.append(item)
            index += 1
        }
        return output
    }

    func mergeShortCJKSingletons(_ items: [Timed]) -> [Timed] {
        guard items.count >= 2 else { return items }
        var output: [Timed] = []
        var index = 0
        while index < items.count {
            if index + 1 < items.count {
                let current = items[index]
                let next = items[index + 1]
                let currentUnits = timingUnits(current.text).count
                let nextUnits = timingUnits(next.text).count
                let handoffGap = next.start - current.end
                let combinedDuration = next.end - current.start
                if SubtitleTimingPlanner.containsCJKText(current.text + next.text),
                   (currentUnits <= 1 || nextUnits <= 1),
                   currentUnits + nextUnits <= 4,
                   handoffGap >= -0.001,
                   handoffGap <= 0.12,
                   combinedDuration <= SubtitleTimingPlanner.shortSourceFragmentWindowSeconds {
                    output.append(Timed(
                        start: current.start,
                        end: max(current.end, next.end),
                        text: collapseSubtitleWhitespace(current.text + next.text),
                        order: output.count,
                        fragments: current.fragments + next.fragments,
                        hasSourceAnchors: current.hasSourceAnchors || next.hasSourceAnchors
                    ))
                    index += 2
                    continue
                }
            }
            var item = items[index]
            item.order = output.count
            output.append(item)
            index += 1
        }
        return output
    }

    func compactDuplicateKey(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    func dropUltraShortCJKDuplicateTransitions(_ items: [Timed]) -> [Timed] {
        guard items.count >= 2 else { return items }
        var output: [Timed] = []
        for index in items.indices {
            let item = items[index]
            let key = compactDuplicateKey(item.text)
            if item.end - item.start <= 0.08,
               !key.isEmpty,
               SubtitleTimingPlanner.containsCJKText(item.text) {
                let previousKey = output.last.map { compactDuplicateKey($0.text) } ?? ""
                let nextKey = index + 1 < items.count ? compactDuplicateKey(items[index + 1].text) : ""
                if (!previousKey.isEmpty && previousKey.contains(key))
                    || (!nextKey.isEmpty && nextKey.contains(key)) {
                    continue
                }
            }
            var copy = item
            copy.order = output.count
            output.append(copy)
        }
        return output
    }

    func sourceAnchoredPieces(_ pieces: [String], item: Timed, speechAlignTimings: Bool) -> [Timed]? {
        let timings = tokenTimings(for: item, speechAlignTimings: speechAlignTimings)
        guard !pieces.isEmpty, !timings.isEmpty else { return nil }

        var output: [Timed] = []
        var cursor = 0
        var previousEnd = item.start
        var previousEndedSentence = false
        for piece in pieces {
            let piece = collapseSubtitleWhitespace(piece)
            let pieceTokens = timingUnits(piece)
            let pieceTokenCount = pieceTokens.count
            guard pieceTokenCount > 0, cursor < timings.count else { return nil }
            let endCursor: Int
            if let alignedRange = alignedTokenRange(pieceTokens: pieceTokens, timings: timings, from: cursor) {
                cursor = alignedRange.lowerBound
                endCursor = alignedRange.upperBound
            } else {
                endCursor = min(cursor + pieceTokenCount, timings.count)
            }
            guard endCursor > cursor else { return nil }
            let covered = Array(timings[cursor..<endCursor])
            guard let first = covered.first, let last = covered.last else { return nil }

            var start = first.start
            let firstFragmentIndex = first.fragmentIndex
            let firstFragmentCount = covered.prefix { $0.fragmentIndex == firstFragmentIndex }.count
            let firstFragmentTokenCount = timingUnits(item.fragments[firstFragmentIndex].text).count
            if cursor > 0,
               firstFragmentTokenCount > firstFragmentCount,
               (firstFragmentCount <= 2 || startsLikeNewSentence(piece)),
               firstFragmentCount * 2 < covered.count,
               let later = covered.first(where: { $0.fragmentIndex != firstFragmentIndex }) {
                start = later.fragmentStart
            }
            start = max(start, previousEnd)
            if previousEndedSentence {
                start = min(max(start, previousEnd + SubtitleTimingPlanner.sentenceHandoffGapSeconds), last.end)
            }

            var end = last.end
            if endsSentence(piece) {
                end = max(end, min(last.fragmentEnd, end + 0.35))
            } else if endCursor < timings.count {
                end = min(max(end, end + 0.12), timings[endCursor].start)
            }
            end = max(end, start)

            output.append(Timed(
                start: start,
                end: end,
                text: piece,
                order: output.count,
                fragments: [Fragment(start: start, end: end, text: piece)],
                hasSourceAnchors: true
            ))
            previousEnd = end
            previousEndedSentence = endsSentence(piece)
            cursor = endCursor
        }
        return output
    }

    func splitLongReadableCues(_ items: [Timed], collapsePunctuation: Bool, speechAlignTimings: Bool) -> [Timed] {
        var output: [Timed] = []
        for item in items {
            let originalDuration = item.end - item.start
            let visibleLines = item.text
                .split(separator: "\n", omittingEmptySubsequences: true)
            if !collapsePunctuation,
               !speechAlignTimings,
               originalDuration <= emergencyReadableCueSeconds,
               visibleLines.count > 1,
               SubtitleTimingPlanner.containsCJKText(item.text),
               !item.hasSourceAnchors {
                output.append(Timed(
                    start: item.start,
                    end: item.end,
                    text: item.text,
                    order: output.count,
                    fragments: item.fragments,
                    hasSourceAnchors: item.hasSourceAnchors
                ))
                continue
            }
            let wordCount = wordTokens(item.text).count
            let cjkUnitCount = speechTokens(item.text).isEmpty && SubtitleTimingPlanner.containsCJKText(item.text)
                ? timingUnits(item.text).count
                : 0
            let canUseSourceAnchors = !item.fragments.isEmpty
                && (speechAlignTimings || item.hasSourceAnchors)
                && (item.hasSourceAnchors || originalDuration <= hardDuration)
            let hasGranularSourceAnchors = canUseSourceAnchors && item.fragments.count > 1
            let shouldAlignToSpeech = SubtitleTimingPlanner.shouldAlignToSpeechWindow(
                text: item.text,
                originalDuration: originalDuration,
                speechAlignTimings: speechAlignTimings,
                canUseSourceAnchors: canUseSourceAnchors,
                endsSentence: endsSentence(item.text)
            )
            let effectiveEnd = shouldAlignToSpeech
                ? min(item.end, item.start + speechAlignedVisibleSeconds(item.text))
                : item.end
            let effectiveItem = Timed(
                start: item.start,
                end: effectiveEnd,
                text: item.text,
                order: item.order,
                fragments: item.fragments,
                hasSourceAnchors: item.hasSourceAnchors
            )
            let sentenceDrivenTargetParts = hasGranularSourceAnchors ? splitSentencePieces(effectiveItem.text).count : 1
            let anchoredTimings = canUseSourceAnchors
                ? tokenTimings(for: effectiveItem, speechAlignTimings: speechAlignTimings)
                : []
            let duration = anchoredTimings.isEmpty
                ? effectiveItem.end - effectiveItem.start
                : max(0, (anchoredTimings.last?.end ?? effectiveItem.end) - (anchoredTimings.first?.start ?? effectiveItem.start))
            let hasCJKWhitespaceWordBoundaries = cjkUnitCount > 0
                && SubtitleTimingPlanner.containsHangulText(item.text)
                && item.text.split(whereSeparator: { $0.isWhitespace }).count > 1
            let noAnchorUnspacedCJK = cjkUnitCount > 0 && !canUseSourceAnchors && !hasCJKWhitespaceWordBoundaries
            let cjkReadableSplitThreshold = hasGranularSourceAnchors
                ? 4.0
                : (noAnchorUnspacedCJK ? hardDuration : emergencyReadableCueSeconds)
            let shouldSplitCJKByReadableWindow = cjkUnitCount > 18
                && duration > cjkReadableSplitThreshold
            let textDrivenTargetParts = wordCount > 18
                ? Int(ceil(Double(wordCount) / 14.0))
                : (shouldSplitCJKByReadableWindow ? Int(ceil(Double(cjkUnitCount) / 14.0)) : 1)
            let durationSplitThreshold = noAnchorUnspacedCJK
                ? hardDuration
                : normalReadableCueSeconds
            let durationDrivenTargetParts = duration > durationSplitThreshold
                ? Int(ceil(duration / durationSplitThreshold))
                : 1
            var targetParts = max(durationDrivenTargetParts, textDrivenTargetParts, sentenceDrivenTargetParts)
            guard targetParts > 1 else {
                if canUseSourceAnchors,
                   let anchored = sourceAnchoredPieces([effectiveItem.text], item: effectiveItem, speechAlignTimings: speechAlignTimings) {
                    output.append(contentsOf: anchored.map {
                        Timed(
                            start: $0.start,
                            end: $0.end,
                            text: $0.text,
                            order: output.count + $0.order,
                            fragments: $0.fragments,
                            hasSourceAnchors: $0.hasSourceAnchors
                        )
                    })
                } else {
                    output.append(Timed(
                        start: effectiveItem.start,
                        end: effectiveItem.end,
                        text: effectiveItem.text,
                        order: output.count,
                        fragments: effectiveItem.fragments,
                        hasSourceAnchors: effectiveItem.hasSourceAnchors
                    ))
                }
                continue
            }

            targetParts = max(2, targetParts)
            let balancedMaxParts = max(2, wordCount / 2)
            let maxTargetParts = max(targetParts, balancedMaxParts)
            func readablePieces(for partCount: Int, mustSplit: Bool) -> [String] {
                if canUseSourceAnchors,
                   cjkUnitCount > 0,
                   let anchoredCJKPieces = sourceAnchoredCJKReadablePieces(effectiveItem, targetParts: partCount) {
                    return anchoredCJKPieces
                }
                return splitReadableText(
                    effectiveItem.text,
                    targetParts: partCount,
                    mustSplit: mustSplit
                )
            }

            var pieces = readablePieces(
                for: targetParts,
                mustSplit: duration > emergencyReadableCueSeconds
            )
            while pieces.count > 1,
                  targetParts < maxTargetParts {
                let totalWeight = max(1, pieces.map(textWeight).reduce(0, +))
                let longestEstimatedDuration = pieces
                    .map { duration * Double(textWeight($0)) / Double(totalWeight) }
                    .max() ?? 0
                guard longestEstimatedDuration > emergencyReadableCueSeconds else { break }
                targetParts += 1
                pieces = readablePieces(for: targetParts, mustSplit: true)
            }
            guard pieces.count > 1 else {
                if canUseSourceAnchors,
                   let anchored = sourceAnchoredPieces([effectiveItem.text], item: effectiveItem, speechAlignTimings: speechAlignTimings) {
                    output.append(contentsOf: anchored.map {
                        Timed(
                            start: $0.start,
                            end: $0.end,
                            text: $0.text,
                            order: output.count + $0.order,
                            fragments: $0.fragments,
                            hasSourceAnchors: $0.hasSourceAnchors
                        )
                    })
                } else {
                    output.append(Timed(
                        start: effectiveItem.start,
                        end: effectiveItem.end,
                        text: effectiveItem.text,
                        order: output.count,
                        fragments: effectiveItem.fragments,
                        hasSourceAnchors: effectiveItem.hasSourceAnchors
                    ))
                }
                continue
            }

            if canUseSourceAnchors,
               let anchored = sourceAnchoredPieces(pieces, item: effectiveItem, speechAlignTimings: speechAlignTimings) {
                output.append(contentsOf: anchored.map {
                    Timed(
                        start: $0.start,
                        end: $0.end,
                        text: $0.text,
                        order: output.count + $0.order,
                        fragments: $0.fragments,
                        hasSourceAnchors: $0.hasSourceAnchors
                    )
                })
                continue
            }

            let totalWeight = max(1, pieces.map(textWeight).reduce(0, +))
            var emittedWeight = 0
            for (index, piece) in pieces.enumerated() {
                let pieceWeight = textWeight(piece)
                let start = index == 0
                    ? effectiveItem.start
                    : effectiveItem.start + duration * Double(emittedWeight) / Double(totalWeight)
                emittedWeight += pieceWeight
                var end = index == pieces.count - 1
                    ? effectiveItem.end
                    : effectiveItem.start + duration * Double(emittedWeight) / Double(totalWeight)
                if end < start { end = start }
                output.append(Timed(
                    start: start,
                    end: end,
                    text: piece,
                    order: output.count,
                    fragments: [Fragment(start: start, end: end, text: piece)],
                    hasSourceAnchors: false
                ))
            }
        }
        let mergedContinuations = mergeShortContinuationPrefixes(output)
        let mergedCJKSingletons = mergeShortCJKSingletons(mergedContinuations)
        let dedupedTransitions = dropUltraShortCJKDuplicateTransitions(mergedCJKSingletons)
        return collapsePunctuation ? collapsePunctuationIslands(dedupedTransitions) : dedupedTransitions
    }

    func isSingleFragmentVTTSource(_ item: Timed) -> Bool {
        guard item.hasSourceAnchors, item.fragments.count == 1, let fragment = item.fragments.first else {
            return false
        }
        return collapseSubtitleWhitespace(fragment.text) == collapseSubtitleWhitespace(item.text)
    }

    func trimNoInlineVTTCJKIdleTails(_ items: [Timed]) -> [Timed] {
        guard items.count >= 2 else { return items }
        var adjusted = items
        for index in adjusted.indices {
            var item = adjusted[index]
            let duration = item.end - item.start
            let cjkUnits = timingUnits(item.text).count
            guard isSingleFragmentVTTSource(item),
                  SubtitleTimingPlanner.containsCJKText(item.text),
                  cjkUnits >= 8,
                  duration > 3.5 else {
                continue
            }

            var changed = false
            if index + 1 < adjusted.count {
                let nextGap = adjusted[index + 1].start - item.end
                let characterDensity = Double(cjkUnits) / max(duration, 0.001)
                let tailTrim = min(1.6, max(0, (3.75 - characterDensity) * 0.95))
                if nextGap > 0.03, tailTrim >= 0.08 {
                    item.end = max(item.start + minDuration, item.end - tailTrim)
                    changed = true
                }
            }

            if index > 0 {
                let previousGap = item.start - adjusted[index - 1].end
                let characterDensity = Double(cjkUnits) / max(duration, 0.001)
                let delay = min(0.35, max(0, item.end - item.start - minDuration))
                if previousGap > 0.15, characterDensity >= 3.35, delay >= 0.08 {
                    item.start += delay
                    changed = true
                }
            }

            if changed {
                item.fragments = [Fragment(start: item.start, end: item.end, text: item.text)]
                adjusted[index] = item
            }
        }
        return adjusted
    }

    // 非滚动字幕：只做去重叠，不做滚动合并；但仍应用可读窗口兜底，避免原始长 cue 拖住画面。
    guard isRolling else {
        let timingAdjusted = trimNoInlineVTTCJKIdleTails(timed)
        let readable = splitLongReadableCues(timingAdjusted, collapsePunctuation: false, speechAlignTimings: false)
        return makeCues(rebalanceHandoffBoundaries(readable))
    }

    for i in timed.indices {
        let t = timed[i]
        let piece = collapseSubtitleWhitespace(t.text)
            if !hasCurrent {
                curText = piece
                curStart = t.start
                curEnd = t.end
                curFragments = t.fragments
                curHasSourceAnchors = t.hasSourceAnchors
                hasCurrent = true
            } else {
                curText = collapseSubtitleWhitespace(curText + " " + piece)
                curEnd = t.end
                curFragments.append(contentsOf: t.fragments)
                curHasSourceAnchors = curHasSourceAnchors || t.hasSourceAnchors
            }
        let nextPiece = i + 1 < timed.count ? collapseSubtitleWhitespace(timed[i + 1].text) : nil
        let nextGap = i + 1 < timed.count ? timed[i + 1].start - curEnd : nil
        let hardLimitReached = (curEnd - curStart) >= hardDuration || curText.count >= hardCharacterBudget
        let softLimitReached = (curEnd - curStart) >= softDuration || curText.count >= softCharacterBudget
        let shouldHoldForContinuation = looksLikeContinuation(current: curText, nextPiece: nextPiece)
        if endsSentence(curText)
            || (nextGap ?? 0) > 1.2
            || hardLimitReached
            || (softLimitReached && !shouldHoldForContinuation) {
            flush()
        }
    }
    flush()

    // (d) 防误伤：合并后条数没减少则放弃合并。
    // (f) 可读窗口兜底：滚动字幕常把一整句拖成 10s+ 长 cue；即使语义上仍是同一句，
    //     最终可见字幕也要拆到约 6s 以内，避免画面已经变化但字幕还停在上一大段。
    let readable = splitLongReadableCues(
        merged.count < timed.count ? merged : timed,
        collapsePunctuation: true,
        speechAlignTimings: textRepeatRatio > 0.3
    )
    return makeCues(rebalanceHandoffBoundaries(readable))
}

// MARK: - LLM API 请求

/// 一次模型调用的结果：文本 + 是否因为输出上限被截断。
struct ModelReply {
    let text: String
    let reachedOutputLimit: Bool
}

typealias ConfiguredModelSender = @Sendable (
    AppSettings,
    String?,
    String,
    Int,
    TranslationContext
) async throws -> ModelReply

func sendConfiguredMessage(
    settings: AppSettings,
    system: String?,
    userContent: String,
    maxTokens: Int,
    context: TranslationContext = TranslationContext()
) async throws -> ModelReply {
    switch settings.translationEngine {
    case .anthropicCompatible:
        return try await sendAnthropicMessage(
            settings: settings,
            system: system,
            userContent: userContent,
            maxTokens: maxTokens
        )
    case .openAICompatible:
        return try await sendOpenAIChatCompletion(
            settings: settings,
            instructions: system,
            input: userContent,
            maxOutputTokens: maxTokens
        )
    case .appleTranslationLowLatency:
        let readiness = settings.translationReadiness(context: context)
        let message = readiness.issues.map(\.message).joined(separator: " ")
        throw MoongateError.translateFailed(message.isEmpty ? TranslatorL10n.engineNotReady : message)
    }
}

private func normalizedToken(_ raw: String) -> String {
    var token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    // 用户误把 "Bearer xxx" 整段贴进凭证框时剥掉前缀，避免双重 Bearer。
    if token.lowercased().hasPrefix("bearer ") {
        token = String(token.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
    }
    return token
}

private enum TranslatorL10n {
    static var engineNotReady: String {
        CoreL10n.text(en: "The current translation engine is not ready.", zhHans: "当前翻译引擎不可运行。", zhHant: "目前翻譯引擎不可執行。")
    }

    static var invalidServiceURL: String {
        CoreL10n.text(en: "Invalid service URL", zhHans: "服务地址无效", zhHant: "服務地址無效")
    }

    static var requestFailed: String {
        CoreL10n.text(en: "Request failed", zhHans: "请求失败", zhHant: "請求失敗")
    }

    static var missingModel: String {
        CoreL10n.text(en: "No model is configured. Enter a model name in Settings.", zhHans: "尚未配置模型，请在设置里填写模型名称。", zhHant: "尚未設定模型，請在設定裡填寫模型名稱。")
    }

    static var missingCredential: String {
        CoreL10n.text(en: "No API credential is configured. Fill it in Settings.", zhHans: "尚未配置 API 凭证，请在设置里填写。", zhHant: "尚未設定 API 憑證，請在設定裡填寫。")
    }

    static var unrecognizedResponse: String {
        CoreL10n.text(en: "The service returned an unrecognized response.", zhHans: "服务返回了无法识别的响应。", zhHant: "服務回傳了無法識別的回應。")
    }

    static var connectionFailed: String {
        CoreL10n.text(en: "Could not connect to the translation service. Check the service URL and network.", zhHans: "无法连接到翻译服务，请检查服务地址和网络。", zhHant: "無法連線到翻譯服務，請檢查服務地址與網路。")
    }

    static var modelListInvalid: String {
        CoreL10n.text(en: "Failed to fetch model list: invalid response.", zhHans: "拉取模型列表失败：无效响应。", zhHant: "拉取模型列表失敗：無效回應。")
    }

    static var modelListEmpty: String {
        CoreL10n.text(en: "The service returned an empty model list. Enter the model name manually.", zhHans: "服务返回的模型列表为空，请手动填写模型名。", zhHant: "服務回傳的模型列表為空，請手動填寫模型名稱。")
    }

    static func cannotReadSubtitle(_ name: String) -> String {
        "\(CoreL10n.text(en: "Could not read subtitle file", zhHans: "无法读取字幕文件", zhHant: "無法讀取字幕檔"))：\(name)"
    }

    static var emptySubtitle: String {
        CoreL10n.text(en: "The subtitle file has no recognizable subtitle content.", zhHans: "字幕文件里没有可识别的字幕内容。", zhHant: "字幕檔裡沒有可識別的字幕內容。")
    }

    static var missingTranslatedLine: String {
        CoreL10n.text(en: "The model response format is invalid: missing translated lines", zhHans: "模型返回格式异常，缺失译文行", zhHant: "模型回傳格式異常，缺少譯文行")
    }

    static var translationOutputSourceLanguageLeakage: String {
        CoreL10n.text(
            en: "The translated subtitles still contain too much source-language text. Retry translation or switch to a more reliable subtitle source.",
            zhHans: "译文仍残留较多源语言内容，请重试翻译或换用更可靠的字幕来源。",
            zhHant: "譯文仍殘留較多來源語言內容，請重試翻譯或改用更可靠的字幕來源。"
        )
    }

    static var outputLimitReached: String {
        CoreL10n.text(en: "The translation exceeded the model output limit. Reduce subtitle chunk size or check the model max_tokens limit.", zhHans: "译文超出模型输出上限，请减小每块字幕条数或检查模型 max_tokens 限制", zhHant: "譯文超出模型輸出上限，請減小每塊字幕條數或檢查模型 max_tokens 限制")
    }

    static var smartPromptNeedsSummaryModel: String {
        CoreL10n.text(en: "Translation planning needs an API service that can generate text. Set one up in Settings › Subtitles & Translation, or turn translation planning off.", zhHans: "翻译规划需要能生成文本的 API 服务。请在设置 › 字幕与翻译里配置，或关闭翻译规划。", zhHant: "翻譯規劃需要能生成文字的 API 服務。請在設定 › 字幕與翻譯裡設定，或關閉翻譯規劃。")
    }

    static var smartAnalysisInvalid: String {
        CoreL10n.text(en: "AI translation planning analysis returned an invalid format. Retry or turn off AI translation planning.", zhHans: "AI 翻译规划分析返回格式异常，请重试或关闭 AI 翻译规划。", zhHant: "AI 翻譯規劃分析回傳格式異常，請重試或關閉 AI 翻譯規劃。")
    }

    static var truncatedMarker: String {
        CoreL10n.text(en: "...[truncated]", zhHans: "…（已截断）", zhHant: "…（已截斷）")
    }
}

private func endpointURL(baseURL: String, endpointPath: String) throws -> URL {
    var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    while base.hasSuffix("/") { base.removeLast() }

    let path = endpointPath.hasPrefix("/") ? endpointPath : "/" + endpointPath
    let lowerBase = base.lowercased()
    let lowerPath = path.lowercased()
    let urlString: String
    if lowerBase.hasSuffix(lowerPath) {
        urlString = base
    } else if lowerBase.hasSuffix("/v1"), lowerPath.hasPrefix("/v1/") {
        urlString = base + String(path.dropFirst("/v1".count))
    } else {
        urlString = base + path
    }

    guard !base.isEmpty,
          let url = URL(string: urlString),
          let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          url.host != nil else {
        throw MoongateError.translateFailed(TranslatorL10n.invalidServiceURL)
    }
    return url
}

private func responseErrorMessage(from data: Data) -> String {
    struct ErrorBody: Decodable {
        struct Inner: Decodable {
            let type: String?
            let message: String?
        }
        let error: Inner?
    }
    let decoded = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error?.message
    let fallback = String(decoding: data.prefix(200), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return decoded ?? (fallback.isEmpty ? TranslatorL10n.requestFailed : fallback)
}

private func requestFailureMessage(statusCode: Int, data: Data, settings: AppSettings) -> String {
    let message = responseErrorMessage(from: data)
    let lowerMessage = message.lowercased()
    guard statusCode == 503 || lowerMessage.contains("no available accounts") else {
        return "HTTP \(statusCode)：\(message)"
    }

    let model = settings.translationModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let modelStatus = model.isEmpty
        ? CoreL10n.text(en: "filled in", zhHans: "已填写", zhHant: "已填寫")
        : "「\(model)」"
    return CoreL10n.text(
        en: "HTTP \(statusCode): the gateway has no available account, or the model mapping was not found. Confirm model \(modelStatus) is registered in the company gateway. Click Fetch models and choose a model actually provided by the gateway. Original error: \(message)",
        zhHans: "HTTP \(statusCode)：网关没有可用账号或模型映射未命中。请确认模型名 \(modelStatus) 在公司网关里已登记——点「拉取模型」选一个网关实际提供的模型。原始错误：\(message)",
        zhHant: "HTTP \(statusCode)：閘道沒有可用帳號或模型映射未命中。請確認模型名 \(modelStatus) 已在公司閘道登記，點「拉取模型」選一個閘道實際提供的模型。原始錯誤：\(message)"
    )
}

/// 模型请求在 429/5xx 时的退避间隔：最多重试 2 次（2s、8s）。
let modelRequestBackoffNanoseconds: [UInt64] = [2_000_000_000, 8_000_000_000]

/// 重试之间的等待；测试注入一个不真睡的版本。
typealias ModelRequestSleep = @Sendable (UInt64) async throws -> Void

let defaultModelRequestSleep: ModelRequestSleep = { nanoseconds in
    try await Task.sleep(nanoseconds: nanoseconds)
}

/// 发一次模型请求，三家协议共用的传输 + 重试 + 错误映射：
/// - 200：把响应体交给 `parse`，由各协议自己解出 `ModelReply`；
/// - 429/5xx：按 `modelRequestBackoffNanoseconds` 退避重试，用完后按下一条报错；
/// - 其它状态码：立刻映射成带网关提示的 `MoongateError.translateFailed`；
/// - 取消 → `.cancelled`，网络错误 → 连接失败文案。
///
/// `onFailureStatus` 只是旁听：请求最终因某个 HTTP 状态码失败时，在抛错前告知这个状态码
/// （带图请求据此判断「模型不收图」）。不传时行为与以前完全一样。
func performModelRequest(
    _ request: URLRequest,
    settings: AppSettings,
    sleep: ModelRequestSleep = defaultModelRequestSleep,
    onFailureStatus: ((Int) -> Void)? = nil,
    parse: (Data) throws -> ModelReply
) async throws -> ModelReply {
    var attempt = 0
    while true {
        if Task.isCancelled { throw MoongateError.cancelled }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw MoongateError.translateFailed(TranslatorL10n.unrecognizedResponse)
            }
            if http.statusCode == 200 {
                return try parse(data)
            }
            let retryable = http.statusCode == 429 || (500...599).contains(http.statusCode)
            if retryable, attempt < modelRequestBackoffNanoseconds.count {
                try await sleep(modelRequestBackoffNanoseconds[attempt])
                attempt += 1
                continue
            }
            onFailureStatus?(http.statusCode)
            throw MoongateError.translateFailed(requestFailureMessage(
                statusCode: http.statusCode,
                data: data,
                settings: settings
            ))
        } catch let error as MoongateError {
            throw error
        } catch is CancellationError {
            throw MoongateError.cancelled
        } catch let error as URLError {
            if error.code == .cancelled { throw MoongateError.cancelled }
            throw MoongateError.translateFailed(TranslatorL10n.connectionFailed)
        } catch {
            throw MoongateError.translateFailed(error.localizedDescription)
        }
    }
}

/// 调一次 Anthropic Messages API，返回回复里所有 type=="text" 块拼接后的文本。
/// 重试与错误映射见 `performModelRequest`。
func sendAnthropicMessage(
    settings: AppSettings,
    system: String?,
    userContent: String,
    maxTokens: Int,
    sleep: ModelRequestSleep = defaultModelRequestSleep
) async throws -> ModelReply {
    let model = settings.translationModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
        throw MoongateError.translateFailed(TranslatorL10n.missingModel)
    }
    let token = normalizedToken(settings.translationAuthToken)
    guard !token.isEmpty else {
        throw MoongateError.translateFailed(TranslatorL10n.missingCredential)
    }

    let url = try endpointURL(baseURL: settings.translationBaseURL, endpointPath: "/v1/messages")
    let host = url.host ?? ""

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 120
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    // 官方 API 只认 x-api-key（两个鉴权头同时发会被拒）；其他网关两个都发以求兼容。
    request.setValue(token, forHTTPHeaderField: "x-api-key")
    if host.lowercased() != "api.anthropic.com" {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    struct Message: Encodable {
        let role: String
        let content: String
    }
    struct Payload: Encodable {
        let model: String
        let max_tokens: Int
        let system: String?
        let messages: [Message]
    }
    do {
        request.httpBody = try JSONEncoder().encode(Payload(
            model: model,
            max_tokens: maxTokens,
            system: system,
            messages: [Message(role: "user", content: userContent)]
        ))
    } catch {
        throw MoongateError.translateFailed("\(CoreL10n.text(en: "Could not build request body", zhHans: "无法构造请求体", zhHant: "無法構造請求本文"))：\(error.localizedDescription)")
    }

    return try await performModelRequest(request, settings: settings, sleep: sleep) { data in
        struct Block: Decodable {
            let type: String
            let text: String?
        }
        struct Reply: Decodable {
            let content: [Block]
            let stop_reason: String?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.content.contains(where: { $0.type == "text" }) else {
            throw MoongateError.translateFailed(CoreL10n.text(
                en: "The service response does not match the Anthropic Messages protocol. Check the service URL.",
                zhHans: "服务响应不符合 Anthropic Messages 协议，请检查服务地址。",
                zhHant: "服務回應不符合 Anthropic Messages 協定，請檢查服務地址。"
            ))
        }
        let text = reply.content.filter { $0.type == "text" }.compactMap(\.text).joined()
        return ModelReply(text: text, reachedOutputLimit: reply.stop_reason == "max_tokens")
    }
}

/// 调一次 OpenAI Chat Completions API（POST {baseURL}/v1/chat/completions）。
/// 这是 OpenAI 协议里最通用的端点：官方、Azure、以及绝大多数"OpenAI 兼容"网关
/// （DeepSeek / OpenRouter / Ollama / vLLM / LM Studio 等）都实现它；
/// 而 /v1/responses 是 OpenAI 的私有新端点，多数兼容服务并不提供，
/// 之前测试连接走 responses 会在这些服务上报错。
/// 重试与错误映射见 `performModelRequest`。
func sendOpenAIChatCompletion(
    settings: AppSettings,
    instructions: String?,
    input: String,
    maxOutputTokens: Int,
    sleep: ModelRequestSleep = defaultModelRequestSleep
) async throws -> ModelReply {
    let model = settings.translationModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
        throw MoongateError.translateFailed(TranslatorL10n.missingModel)
    }
    let token = normalizedToken(settings.translationAuthToken)
    guard !token.isEmpty else {
        throw MoongateError.translateFailed(TranslatorL10n.missingCredential)
    }

    let url = try endpointURL(baseURL: settings.translationBaseURL, endpointPath: "/v1/chat/completions")

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 120
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

    struct Message: Encodable {
        let role: String
        let content: String
    }
    struct Payload: Encodable {
        let model: String
        let messages: [Message]
        let max_completion_tokens: Int
    }
    var messages: [Message] = []
    if let instructions, !instructions.isEmpty {
        messages.append(Message(role: "system", content: instructions))
    }
    messages.append(Message(role: "user", content: input))
    do {
        request.httpBody = try JSONEncoder().encode(Payload(
            model: model,
            messages: messages,
            max_completion_tokens: maxOutputTokens
        ))
    } catch {
        throw MoongateError.translateFailed("\(CoreL10n.text(en: "Could not build request body", zhHans: "无法构造请求体", zhHant: "無法構造請求本文"))：\(error.localizedDescription)")
    }

    return try await performModelRequest(request, settings: settings, sleep: sleep) { data in
        struct Choice: Decodable {
            struct Msg: Decodable { let content: String? }
            let message: Msg?
            let finish_reason: String?
        }
        struct Reply: Decodable { let choices: [Choice] }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let first = reply.choices.first else {
            throw MoongateError.translateFailed(CoreL10n.text(
                en: "The service response does not match the OpenAI Chat Completions protocol. Check the service URL.",
                zhHans: "服务响应不符合 OpenAI Chat Completions 协议，请检查服务地址。",
                zhHant: "服務回應不符合 OpenAI Chat Completions 協定，請檢查服務地址。"
            ))
        }
        let text = (first.message?.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw MoongateError.translateFailed(CoreL10n.text(
                en: "The OpenAI response did not contain text. Check the model or service URL.",
                zhHans: "OpenAI 响应里没有文本内容，请检查模型或服务地址。",
                zhHant: "OpenAI 回應裡沒有文字內容，請檢查模型或服務地址。"
            ))
        }
        return ModelReply(text: text, reachedOutputLimit: first.finish_reason == "length")
    }
}

// MARK: - 带图片的请求（画面翻译）

/// 多段用户消息里的一段：文字，或一张 JPEG。
enum ModelMessagePart: Sendable, Equatable {
    case text(String)
    case jpeg(Data)

    var isImage: Bool {
        if case .jpeg = self { return true }
        return false
    }
}

/// 带图请求被服务拒收（多半是模型不支持看图）。调用方据此改成只发文字再试一次。
struct ModelImageInputRejected: Error {
    let statusCode: Int
    let underlying: MoongateError
}

/// 服务用这些状态码拒绝一条带图请求时，当作「模型不收图」。
let modelImageRejectionStatusCodes: Set<Int> = [400, 404, 415, 422]

typealias MultimodalModelSender = @Sendable (
    AppSettings,
    String?,
    [ModelMessagePart],
    Int
) async throws -> ModelReply

/// 发一条「文字 + 图片」的用户消息，按 `settings.translationEngine` 走对应协议：
/// OpenAI Chat Completions 用 `image_url`（data URL），Anthropic Messages 用 base64 图片块。
/// 地址、凭证、重试与错误映射和纯文字请求完全一样；只有带图请求被 400/404/415/422 拒绝时，
/// 抛 `ModelImageInputRejected`。不带图片的 `parts` 也可以发（就是一条普通文字消息）。
func sendMultimodalModelMessage(
    settings: AppSettings,
    system: String?,
    parts: [ModelMessagePart],
    maxTokens: Int,
    sleep: ModelRequestSleep = defaultModelRequestSleep
) async throws -> ModelReply {
    let request: URLRequest
    let parse: (Data) throws -> ModelReply
    switch settings.translationEngine {
    case .openAICompatible:
        request = try makeOpenAIMultimodalRequest(settings: settings, system: system, parts: parts, maxTokens: maxTokens)
        parse = parseOpenAIChatCompletionReply
    case .anthropicCompatible:
        request = try makeAnthropicMultimodalRequest(settings: settings, system: system, parts: parts, maxTokens: maxTokens)
        parse = parseAnthropicMessageReply
    case .appleTranslationLowLatency:
        throw MoongateError.translateFailed(TranslatorL10n.engineNotReady)
    }
    let hasImages = parts.contains(where: \.isImage)
    var failedStatus: Int?
    do {
        return try await performModelRequest(
            request,
            settings: settings,
            sleep: sleep,
            onFailureStatus: { failedStatus = $0 },
            parse: parse
        )
    } catch let error as MoongateError {
        if hasImages, let failedStatus, modelImageRejectionStatusCodes.contains(failedStatus) {
            throw ModelImageInputRejected(statusCode: failedStatus, underlying: error)
        }
        throw error
    }
}

private func multimodalCredentials(_ settings: AppSettings) throws -> (model: String, token: String) {
    let model = settings.translationModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
        throw MoongateError.translateFailed(TranslatorL10n.missingModel)
    }
    let token = normalizedToken(settings.translationAuthToken)
    guard !token.isEmpty else {
        throw MoongateError.translateFailed(TranslatorL10n.missingCredential)
    }
    return (model, token)
}

private func multimodalBody(_ object: [String: Any]) throws -> Data {
    do {
        return try JSONSerialization.data(withJSONObject: object)
    } catch {
        throw MoongateError.translateFailed("\(CoreL10n.text(en: "Could not build request body", zhHans: "无法构造请求体", zhHant: "無法構造請求本文"))：\(error.localizedDescription)")
    }
}

/// OpenAI Chat Completions：用户消息的 content 是分段数组（text / image_url）。
func makeOpenAIMultimodalRequest(
    settings: AppSettings,
    system: String?,
    parts: [ModelMessagePart],
    maxTokens: Int
) throws -> URLRequest {
    let (model, token) = try multimodalCredentials(settings)
    let url = try endpointURL(baseURL: settings.translationBaseURL, endpointPath: "/v1/chat/completions")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 120
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

    let content: [[String: Any]] = parts.map { part in
        switch part {
        case .text(let text):
            return ["type": "text", "text": text]
        case .jpeg(let data):
            return [
                "type": "image_url",
                "image_url": ["url": "data:image/jpeg;base64," + data.base64EncodedString()],
            ]
        }
    }
    var messages: [[String: Any]] = []
    if let system, !system.isEmpty {
        messages.append(["role": "system", "content": system])
    }
    messages.append(["role": "user", "content": content])
    request.httpBody = try multimodalBody([
        "model": model,
        "messages": messages,
        "max_completion_tokens": maxTokens,
    ])
    return request
}

/// Anthropic Messages：用户消息的 content 是内容块数组（text / base64 image）。
func makeAnthropicMultimodalRequest(
    settings: AppSettings,
    system: String?,
    parts: [ModelMessagePart],
    maxTokens: Int
) throws -> URLRequest {
    let (model, token) = try multimodalCredentials(settings)
    let url = try endpointURL(baseURL: settings.translationBaseURL, endpointPath: "/v1/messages")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 120
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    // 与 sendAnthropicMessage 相同：官方 API 只认 x-api-key，其他网关两个都发。
    request.setValue(token, forHTTPHeaderField: "x-api-key")
    if (url.host ?? "").lowercased() != "api.anthropic.com" {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    let content: [[String: Any]] = parts.map { part in
        switch part {
        case .text(let text):
            return ["type": "text", "text": text]
        case .jpeg(let data):
            return [
                "type": "image",
                "source": ["type": "base64", "media_type": "image/jpeg", "data": data.base64EncodedString()],
            ]
        }
    }
    var body: [String: Any] = [
        "model": model,
        "max_tokens": maxTokens,
        "messages": [["role": "user", "content": content]],
    ]
    if let system, !system.isEmpty { body["system"] = system }
    request.httpBody = try multimodalBody(body)
    return request
}

private func parseOpenAIChatCompletionReply(_ data: Data) throws -> ModelReply {
    struct Choice: Decodable {
        struct Msg: Decodable { let content: String? }
        let message: Msg?
        let finish_reason: String?
    }
    struct Reply: Decodable { let choices: [Choice] }
    guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
          let first = reply.choices.first else {
        throw MoongateError.translateFailed(CoreL10n.text(
            en: "The service response does not match the OpenAI Chat Completions protocol. Check the service URL.",
            zhHans: "服务响应不符合 OpenAI Chat Completions 协议，请检查服务地址。",
            zhHant: "服務回應不符合 OpenAI Chat Completions 協定，請檢查服務地址。"
        ))
    }
    let text = (first.message?.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else {
        throw MoongateError.translateFailed(CoreL10n.text(
            en: "The OpenAI response did not contain text. Check the model or service URL.",
            zhHans: "OpenAI 响应里没有文本内容，请检查模型或服务地址。",
            zhHant: "OpenAI 回應裡沒有文字內容，請檢查模型或服務地址。"
        ))
    }
    return ModelReply(text: text, reachedOutputLimit: first.finish_reason == "length")
}

private func parseAnthropicMessageReply(_ data: Data) throws -> ModelReply {
    struct Block: Decodable {
        let type: String
        let text: String?
    }
    struct Reply: Decodable {
        let content: [Block]
        let stop_reason: String?
    }
    guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
          reply.content.contains(where: { $0.type == "text" }) else {
        throw MoongateError.translateFailed(CoreL10n.text(
            en: "The service response does not match the Anthropic Messages protocol. Check the service URL.",
            zhHans: "服务响应不符合 Anthropic Messages 协议，请检查服务地址。",
            zhHant: "服務回應不符合 Anthropic Messages 協定，請檢查服務地址。"
        ))
    }
    let text = reply.content.filter { $0.type == "text" }.compactMap(\.text).joined()
    return ModelReply(text: text, reachedOutputLimit: reply.stop_reason == "max_tokens")
}

// MARK: - 联网搜索的请求（名词注释）

/// DeepSeek 服务端联网搜索只有这个模型支持。只在名词注释「联网查证」这一步用，
/// 其余请求仍然用设置里配的模型。
public let deepSeekWebSearchModel = "deepseek-flash"
/// DeepSeek 服务端联网搜索工具的类型名。
let deepSeekWebSearchToolType = "deepseek_web_search"

/// 回复里的一条来源：链接、标题，以及它佐证的是回复正文的哪一段。
struct WebSearchCitation: Sendable, Equatable {
    var url: String
    var title: String?
    /// 在回复正文里的位置，按 Unicode 码位计（DeepSeek 的 `start_index` / `end_index`）。
    /// 服务没给位置时为 nil。
    var range: Range<Int>?
}

/// 服务端搜索这一次实际搜到的一个网页（`server_tool_calls[].calls[].sources[]`）。
/// 它不指明支持回复里的哪一句，由调用方按标题和摘要判断它说的是哪个词。
struct WebSearchSource: Sendable, Equatable {
    var url: String
    var title: String?
    var snippet: String?
    /// 搜到它的那次（或那几次）搜索用的检索词（`action.queries`）。服务没报时为空。
    var queries: [String]

    init(url: String, title: String? = nil, snippet: String? = nil, queries: [String] = []) {
        self.url = url
        self.title = title
        self.snippet = snippet
        self.queries = queries
    }
}

/// 带联网搜索的一次模型回复。`text` 保持原样（不去首尾空白），来源的位置才对得上。
struct WebSearchModelReply: Sendable, Equatable {
    var text: String
    /// `message.annotations` 里的 `url_citation`；DeepSeek 实际回复里常常没有。
    var citations: [WebSearchCitation]
    /// 服务端搜索搜到的网页，按出现顺序、同一网址只留一次。
    var sources: [WebSearchSource]
    /// `usage.server_tool_use.tool_search`：这次实际搜了几次。服务没报时为 nil。
    var searchCount: Int?
    var reachedOutputLimit: Bool

    init(
        text: String,
        citations: [WebSearchCitation] = [],
        sources: [WebSearchSource] = [],
        searchCount: Int? = nil,
        reachedOutputLimit: Bool = false
    ) {
        self.text = text
        self.citations = citations
        self.sources = sources
        self.searchCount = searchCount
        self.reachedOutputLimit = reachedOutputLimit
    }
}

typealias WebSearchModelSender = @Sendable (
    AppSettings,
    String?,
    String,
    Int
) async throws -> WebSearchModelReply

/// DeepSeek 文档里联网搜索用的路径（`https://api.deepseek.com/chat/completions`）。
/// 实测 `/v1/chat/completions` 也收这个工具，但搜索时有时无，所以这一个请求不走 `/v1`。
let deepSeekWebSearchPath = "/chat/completions"

/// DeepSeek Chat Completions + 服务端联网搜索工具：
/// - 模型固定 `deepseek-flash`（只有它支持），关掉思考（联网搜索的「边想边搜」又慢又贵）；
/// - `tools` 只有 `{"type":"deepseek_web_search"}`；文档写明 `tool_choice` 不能点名这个工具
///   （会 400）、`"required"` 按 `auto` 处理，所以没法强制搜索，只能在提示里要求先搜；
/// - 不带 `response_format`：开着这类工具时，非 text 的 `response_format` 会被 400 拒绝，
///   所以回复只能是纯文本，由调用方按行解析；
/// - 不流式。
/// 地址和凭证取自翻译实际使用的那套配置（`effectiveTranslationConfig`：跟随默认服务时是默认
/// 服务那一格），与 `GlossAvailability` 的判断同源；是不是 DeepSeek 官方由调用方先判断。
/// 地址只取协议、主机和端口，路径固定为文档里的 `/chat/completions`，填了 `/v1` 也一样。
func makeDeepSeekWebSearchRequest(
    settings: AppSettings,
    system: String?,
    input: String,
    maxTokens: Int
) throws -> URLRequest {
    let config = settings.effectiveTranslationConfig
    let token = normalizedToken(config.authToken)
    guard !token.isEmpty else {
        throw MoongateError.translateFailed(TranslatorL10n.missingCredential)
    }
    guard let base = URLComponents(string: config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = base.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = base.host, !host.isEmpty else {
        throw MoongateError.translateFailed(TranslatorL10n.invalidServiceURL)
    }
    var components = URLComponents()
    components.scheme = scheme
    components.host = host
    components.port = base.port
    components.path = deepSeekWebSearchPath
    guard let url = components.url else {
        throw MoongateError.translateFailed(TranslatorL10n.invalidServiceURL)
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 180
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

    var messages: [[String: Any]] = []
    if let system, !system.isEmpty {
        messages.append(["role": "system", "content": system])
    }
    messages.append(["role": "user", "content": input])
    request.httpBody = try multimodalBody([
        "model": deepSeekWebSearchModel,
        "messages": messages,
        "tools": [["type": deepSeekWebSearchToolType]],
        "thinking": ["type": "disabled"],
        "max_tokens": maxTokens,
    ])
    return request
}

/// 解析带联网搜索的 Chat Completions 回复：
/// - 正文在 `choices[0].message.content`；
/// - 搜到的网页在 `choices[0].message.server_tool_calls[].calls[]` 里 `kind == "search"` 的
///   `sources[]`（`{type:"url", url, title, snippet, site_name, published_at, site_icon}`），
///   那次搜索的检索词在同一条的 `action.queries[]`，随网页一起留下；
/// - 句子级来源（若有）在 `message.annotations`，每条是 `{"type":"url_citation","url_citation":{url,title,
///   start_index,end_index}}`（也接受字段直接平铺在条目上的写法）。没有来源时服务不带这个键；
/// - 实际搜了几次在 `usage.server_tool_use.tool_search`。
/// 这里不判断链接是否可信，只原样取出；由调用方校验。
func parseDeepSeekWebSearchReply(_ data: Data) throws -> WebSearchModelReply {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let first = (root["choices"] as? [Any])?.first as? [String: Any] else {
        throw MoongateError.translateFailed(CoreL10n.text(
            en: "The service response does not match the OpenAI Chat Completions protocol. Check the service URL.",
            zhHans: "服务响应不符合 OpenAI Chat Completions 协议，请检查服务地址。",
            zhHant: "服務回應不符合 OpenAI Chat Completions 協定，請檢查服務地址。"
        ))
    }
    let message = first["message"] as? [String: Any] ?? [:]
    let text = message["content"] as? String ?? ""
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw MoongateError.translateFailed(CoreL10n.text(
            en: "The OpenAI response did not contain text. Check the model or service URL.",
            zhHans: "OpenAI 响应里没有文本内容，请检查模型或服务地址。",
            zhHant: "OpenAI 回應裡沒有文字內容，請檢查模型或服務地址。"
        ))
    }
    var citations: [WebSearchCitation] = []
    for case let annotation as [String: Any] in message["annotations"] as? [Any] ?? [] {
        guard annotation["type"] as? String == "url_citation" else { continue }
        let fields = annotation["url_citation"] as? [String: Any] ?? annotation
        guard let url = fields["url"] as? String else { continue }
        var range: Range<Int>?
        if let start = (fields["start_index"] as? NSNumber)?.intValue,
           let end = (fields["end_index"] as? NSNumber)?.intValue,
           start >= 0, end >= start {
            range = start..<end
        }
        citations.append(WebSearchCitation(url: url, title: fields["title"] as? String, range: range))
    }
    var sources: [WebSearchSource] = []
    var indexByURL: [String: Int] = [:]
    for case let step as [String: Any] in message["server_tool_calls"] as? [Any] ?? [] {
        for case let call as [String: Any] in step["calls"] as? [Any] ?? [] {
            // A search call; a page fetch (`read_url`) carries `page`, not `sources`.
            if let kind = call["kind"] as? String, kind != "search" { continue }
            let queries = ((call["action"] as? [String: Any])?["queries"] as? [Any] ?? []).compactMap { $0 as? String }
            for case let source as [String: Any] in call["sources"] as? [Any] ?? [] {
                if let type = source["type"] as? String, type != "url" { continue }
                guard let url = source["url"] as? String else { continue }
                if let index = indexByURL[url] {
                    // Found again by another search: it was found for those words too.
                    for query in queries where !sources[index].queries.contains(query) {
                        sources[index].queries.append(query)
                    }
                    continue
                }
                indexByURL[url] = sources.count
                sources.append(WebSearchSource(
                    url: url,
                    title: source["title"] as? String,
                    snippet: source["snippet"] as? String,
                    queries: queries
                ))
            }
        }
    }
    let toolUse = (root["usage"] as? [String: Any])?["server_tool_use"] as? [String: Any]
    let searchCount = (toolUse?["tool_search"] as? NSNumber)?.intValue
    return WebSearchModelReply(
        text: text,
        citations: citations,
        sources: sources,
        searchCount: searchCount,
        reachedOutputLimit: first["finish_reason"] as? String == "length"
    )
}

/// 发一条带联网搜索的请求。重试与错误映射见 `performModelRequest`。
func sendDeepSeekWebSearchMessage(
    settings: AppSettings,
    system: String?,
    input: String,
    maxTokens: Int,
    sleep: ModelRequestSleep = defaultModelRequestSleep
) async throws -> WebSearchModelReply {
    let request = try makeDeepSeekWebSearchRequest(
        settings: settings, system: system, input: input, maxTokens: maxTokens
    )
    var parsed: WebSearchModelReply?
    _ = try await performModelRequest(request, settings: settings, sleep: sleep) { data in
        let reply = try parseDeepSeekWebSearchReply(data)
        parsed = reply
        return ModelReply(text: reply.text, reachedOutputLimit: reply.reachedOutputLimit)
    }
    guard let parsed else {
        throw MoongateError.translateFailed(TranslatorL10n.unrecognizedResponse)
    }
    return parsed
}

// MARK: - 连接测试

/// 设置面板「测试连接」：发一条迷你请求，返回模型回复文本。
public func testTranslationConnection(settings: AppSettings) async throws -> String {
    // 上限别给太小：推理型模型（gpt-5 / o 系列等）会先消耗思考 token，
    // 16 会导致可见输出为空、把"连接正常"误报成失败。
    let reply = try await sendConfiguredMessage(
        settings: settings,
        system: nil,
        userContent: "请只回复两个字：正常",
        maxTokens: 1024
    )
    return reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// 拉取服务端可用模型列表（GET {baseURL}/v1/models）。
/// 官方 Anthropic 与 OpenAI、以及大多数企业网关都暴露这个端点；返回模型 id 数组。
/// 只需服务地址 + 凭证，不需要先填模型。
public func listTranslationModels(settings: AppSettings) async throws -> [String] {
    guard settings.translationEngine.requiresCloudConfiguration else {
        throw MoongateError.translateFailed(CoreL10n.text(
            en: "\(settings.translationEngine.displayName) does not support fetching cloud model lists. Use the runtime check to confirm system capability.",
            zhHans: "\(settings.translationEngine.displayName) 不支持拉取云端模型列表。请使用运行前检测确认系统能力。",
            zhHant: "\(settings.translationEngine.displayName) 不支援拉取雲端模型列表。請使用執行前檢測確認系統能力。"
        ))
    }

    let token = normalizedToken(settings.translationAuthToken)
    guard !token.isEmpty else {
        throw MoongateError.translateFailed(CoreL10n.text(
            en: "No API credential is configured. Fill the credential before fetching models.",
            zhHans: "尚未配置 API 凭证，请先填写凭证再拉取模型。",
            zhHant: "尚未設定 API 憑證，請先填寫憑證再拉取模型。"
        ))
    }
    let urls = try modelListCandidateURLs(baseURL: settings.translationBaseURL)
    do {
        for (index, url) in urls.enumerated() {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 20
            configureModelListHeaders(
                request: &request,
                token: token,
                engine: settings.translationEngine,
                host: (url.host ?? "").lowercased()
            )

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw MoongateError.translateFailed(TranslatorL10n.modelListInvalid)
            }
            guard http.statusCode == 200 else {
                if index + 1 < urls.count,
                   shouldRetryModelListWithoutLimit(statusCode: http.statusCode) {
                    continue
                }
                throw MoongateError.translateFailed(requestFailureMessage(
                    statusCode: http.statusCode, data: data, settings: settings
                ))
            }
            let ids = parseModelIDs(from: data)
            guard !ids.isEmpty else {
                throw MoongateError.translateFailed(TranslatorL10n.modelListEmpty)
            }
            return ids
        }
        throw MoongateError.translateFailed(TranslatorL10n.connectionFailed)
    } catch let error as MoongateError {
        throw error
    } catch let error as URLError {
        if error.code == .cancelled { throw MoongateError.cancelled }
        throw MoongateError.translateFailed(TranslatorL10n.connectionFailed)
    } catch {
        throw MoongateError.translateFailed(error.localizedDescription)
    }
}

private func modelListCandidateURLs(baseURL: String) throws -> [URL] {
    let bareURL = try endpointURL(baseURL: baseURL, endpointPath: "/v1/models")
    guard var components = URLComponents(url: bareURL, resolvingAgainstBaseURL: false),
          components.queryItems?.isEmpty != false else {
        return [bareURL]
    }
    components.queryItems = [URLQueryItem(name: "limit", value: "1000")]
    let limitedURL = components.url ?? bareURL
    let host = (limitedURL.host ?? "").lowercased()
    if host == "api.anthropic.com" {
        return [limitedURL]
    }
    return [limitedURL, bareURL]
}

private func configureModelListHeaders(
    request: inout URLRequest,
    token: String,
    engine: TranslationEngine,
    host: String
) {
    // 鉴权头按协议区分，避免把 Anthropic 私有头泄漏给 OpenAI / 严格网关导致 4xx 拒绝：
    // - OpenAI 兼容：只发 Authorization: Bearer；
    // - 其它（Anthropic 官方 / 网关）：发 x-api-key + anthropic-version，并补 Bearer 以兼容网关。
    if engine == .openAICompatible {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    } else {
        request.setValue(token, forHTTPHeaderField: "x-api-key")
        if host != "api.anthropic.com" {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    }
}

private func shouldRetryModelListWithoutLimit(statusCode: Int) -> Bool {
    [400, 404, 405, 422].contains(statusCode)
}

/// 解析 /v1/models 响应。兼容 OpenAI 风格 {"data":[{"id":...}]} 与 Anthropic 风格
/// {"data":[{"id":...,"type":"model"}]}，以及个别网关的 {"models":[...]} / 纯数组。
private func parseModelIDs(from data: Data) -> [String] {
    guard let obj = try? JSONSerialization.jsonObject(with: data) else { return [] }
    func ids(from arr: [Any]) -> [String] {
        arr.compactMap { entry in
            if let s = entry as? String { return s }
            if let d = entry as? [String: Any] {
                return (d["id"] as? String) ?? (d["name"] as? String) ?? (d["model"] as? String)
            }
            return nil
        }
    }
    if let dict = obj as? [String: Any] {
        if let arr = dict["data"] as? [Any] { return dedupePreservingOrder(ids(from: arr)) }
        if let arr = dict["models"] as? [Any] { return dedupePreservingOrder(ids(from: arr)) }
    }
    if let arr = obj as? [Any] { return dedupePreservingOrder(ids(from: arr)) }
    return []
}

private func dedupePreservingOrder(_ items: [String]) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for item in items where !item.isEmpty && seen.insert(item).inserted {
        out.append(item)
    }
    return out
}

/// 调试辅助：只清洗不翻译（解析 → cleanCues → 序列化），输出 "<名>.clean.srt"。
/// 供 moongate-cli clean-srt 在不调 LLM 的情况下验证字幕清洗效果。
public func cleanSRTFile(at url: URL) throws -> (parsed: Int, cleaned: Int, output: URL) {
    let raw: String
    do {
        raw = try String(contentsOf: url, encoding: .utf8)
    } catch {
        throw MoongateError.translateFailed(TranslatorL10n.cannotReadSubtitle(url.lastPathComponent))
    }
    let parsed = parseSubtitleCues(raw, fileName: url.lastPathComponent)
    guard !parsed.isEmpty else {
        throw MoongateError.translateFailed(TranslatorL10n.emptySubtitle)
    }
    let cleaned = cleanCues(parsed)
    let name = url.lastPathComponent
    let stem = subtitleOutputStem(name)
    let outputURL = url.deletingLastPathComponent().appendingPathComponent(stem + ".clean.srt")
    try serializeSRT(cleaned).write(to: outputURL, atomically: true, encoding: .utf8)
    return (parsed.count, cleaned.count, outputURL)
}

func parseSubtitleCues(_ raw: String, fileName: String) -> [SubtitleCue] {
    fileName.lowercased().hasSuffix(".vtt") ? parseVTT(raw) : parseSRT(raw)
}

private func subtitleOutputStem(_ fileName: String) -> String {
    let lowercased = fileName.lowercased()
    if lowercased.hasSuffix(".srt") || lowercased.hasSuffix(".vtt") {
        return String(fileName.dropLast(4))
    }
    return fileName
}

// MARK: - ConfiguredTranslator

/// 第一层规划判定的视频内容类型（canonical content type）。这个枚举**就是** advice 的内容类型字段——
/// 我们不再单独引入 `contentType`，preset 同时承担「翻译风格」「重分段断句风格（segmentChunk）」两个角色。
/// 新增内容类型时只加 case 并在第一层 prompt 选项里列出即可。
public enum TranslationPromptPreset: String, Codable, Sendable, Equatable, CaseIterable {
    case general
    case songLyrics
    case anime
    case interviewConversation
    case tutorialHowTo
    case lectureCourse
    case newsExplainer
    case reviewProduct
    case vlogLifestyle
    case shortSocial
    case documentaryNarrative
    case gamingEntertainment
}

public struct TranslationPromptPresetProfile: Equatable, Sendable {
    public let planningHint: String
    public let segmentationGuidance: String
    public let translationGuidance: String
    public let qualityAnchors: [String]
}

extension TranslationPromptPreset {
    public var profile: TranslationPromptPresetProfile {
        switch self {
        case .general:
            return TranslationPromptPresetProfile(
                planningHint: "普通或混合内容；无法高置信归入其它类型时选择，翻译应准确自然、保守使用上下文。",
                segmentationGuidance: "你是通用字幕断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，仅添加标点并按完整语义和自然停顿重新断行；不要把专名、数字、固定短语或语法核心切断。每个完整语气单元输出为一行，格式严格为 编号|句子（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容没有强类型风格。翻译时优先准确、自然和清楚，保守使用上下文；不要把摘要、人物或术语里没有对应原文的信息加进译文。",
                qualityAnchors: ["准确", "自然", "清楚", "保守"]
            )
        case .songLyrics:
            return TranslationPromptPresetProfile(
                planningHint: "歌曲、歌词、MV、现场演唱或翻唱；常有意象、旋律、重复、副歌、短句呼吸和较少完整标点。",
                segmentationGuidance: "你是歌词字幕断行助手。下面是一段逐字、缺少标点的歌曲或 MV 自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，仅添加必要标点，并按歌词行、乐句、换气、节拍和副歌重复重新断行；不要把日语词语、助词、活用尾、押韵片段或固定短语切断。源转写常被切成很碎的小段，请主动把相邻碎段合并成完整乐句：宁可一行长一点，也不要让某行以助词（が/を/に/は/へ/と/の 等）悬空结尾，或把一个词（如「感じた」「伸ばせば」「さんざめく」）拆到两行。但每行也不要过长，大致控制在一屏能读完（约 20 个假名/汉字以内）；若一个乐句很长，请在它内部的自然停顿、换气或语气转折处再切成多行，只要每次切分都不拆断词、不让助词悬空结尾即可。务必逐字保留原文每一个假名和汉字，只能添加标点，绝不改字、补字、删字或纠正疑似错字（一旦改字，整段重排会被判定对不齐而被放弃，反而退回更碎的断行）。每个歌词行输出为一行，格式严格为 编号|歌词行（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段字幕更接近歌曲、歌词或带旋律的演唱内容。请先通读整段上下文，再当作要发表的中文歌词译本来打磨：更灵动、有诗意，重视意象、情绪、节奏、副歌重复、短句呼吸感、文学性和可吟唱感；用词可以更凝练、更有画面感，不必逐字贴着原句。相邻几行常属同一句，可在它们之间自由合并、重排，让整段读起来像通顺的中文歌词；不要让某行以悬空助词或半截词组结尾。歌词重排示例（把被切碎的相邻行补成完整中文乐句）：「今日も渋谷の街に朝が」「降るどこか虚しいような」→「今天 晨光又落在涩谷街头」「像是藏着一丝说不清的空虚」；「怖くて仕方ない」「けど本当の自分」→「怕得无以复加」「却撞见了真正的自己」。若源字幕出现明显 ASR 错字、乱码或重复碎片，只翻译可高置信的歌词意象，不要把乱码逐字译出或放大。源里偶发的 ASR 错字常『单看像个词、放进整句却语义突兀、与上下文意象矛盾』（如把『青あざ＝淤青』听成『青朝＝蓝色清晨』、把『笑って』听成『言って』）：遇到这种突兀词，不要因为它单看像词就逐字直译，而要顺着该乐句整体的情绪与意象译成通顺的一句，必要时把该词弱化或模糊处理。但无论如何不得凭空加入原文没有的具体情节、人名或事件——拿不准时宁可译得含蓄笼统、宁可弱化，也绝不编造或放大。仅本段为歌曲，放宽前面第 4 条“不增不减”的限制：可在忠于每句情绪重心与意象的前提下做合理引申和润色；但不得编造原文完全没有的情节或事实。",
                qualityAnchors: ["诗意", "意象", "节奏", "副歌", "可吟唱"]
            )
        case .anime:
            return TranslationPromptPresetProfile(
                planningHint: "动漫、动画、番剧或角色对白；常有角色称呼、敬语、口癖、语气词、短反馈和夸张情绪。",
                segmentationGuidance: "你是动漫/动画对白断句助手。下面是一段逐字、缺少标点的动画对白自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，仅添加标点并按对白的自然停顿断行：每句台词或每个完整语气单元输出为一行，保留短反馈、语气词、感叹和喜剧停顿的节奏；不要把日语词语、助词、活用尾、角色称呼或固定短语切断。格式严格为 编号|台词（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像动漫或动画对白。翻译时优先保持每个角色的声线、称呼、敬语、口癖和语气词前后一致；对白要自然像真人说话，短反馈要利落，情绪要到位。人名、招式、设定、角色关系等专名要稳定统一，不要给同一角色忽男忽女或忽敬忽简的称呼。",
                qualityAnchors: ["角色", "称呼", "口癖", "敬语", "对白"]
            )
        case .interviewConversation:
            return TranslationPromptPresetProfile(
                planningHint: "访谈、播客、圆桌或多人对话；常有问答、打断、犹豫、转折和真实口语。",
                segmentationGuidance: "你是访谈对话断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，按说话人的完整问答、转折和自然停顿断行；保留犹豫、补充和短反馈，但不要把同一个观点拆到难以理解。格式严格为 编号|句子（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像访谈或对话。翻译时优先保留说话人的口吻、犹豫、转折和真实交流感；句子可以自然顺一点，但不要把口语磨成书面报告。多人对话要尽量保持称呼、立场和语气差异。",
                qualityAnchors: ["访谈", "口语", "问答", "转折", "真实交流"]
            )
        case .tutorialHowTo:
            return TranslationPromptPresetProfile(
                planningHint: "教程、操作演示、软件/硬件步骤说明；常有按钮名、条件、动作顺序和可跟做步骤。",
                segmentationGuidance: "你是教程字幕断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，按步骤、条件、按钮名、对象和动作顺序断行；不要把一个操作条件或按钮名拆开。格式严格为 编号|步骤句（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像教程或操作说明。翻译时优先让步骤、条件、按钮名、菜单名和动作顺序清楚可执行；语气保持简洁直接，技术词前后统一，读者应能照着字幕完成操作。",
                qualityAnchors: ["步骤", "按钮名", "动作顺序", "可执行", "技术词"]
            )
        case .lectureCourse:
            return TranslationPromptPresetProfile(
                planningHint: "课程、讲座、严肃科普或知识讲解；常有概念、定义、逻辑层级、因果关系和专业术语。",
                segmentationGuidance: "你是课程/科普字幕断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，按完整语义、术语边界、定义、因果和逻辑层级断行；不要把关键概念、数字单位或论证关系拆散。格式严格为 编号|句子（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像课程、讲座或严肃科普。翻译时应专业、严肃、清楚，优先保留概念层次、术语一致性、逻辑推进、因果关系和论证结构；表达可以更易懂，但不要把讲者的铺垫、限定条件和重点压扁。",
                qualityAnchors: ["专业", "严肃", "逻辑", "术语", "因果"]
            )
        case .newsExplainer:
            return TranslationPromptPresetProfile(
                planningHint: "新闻、评论、政策/财经/科技解释型视频；常有事实、数字、时间、地点、因果和立场边界。",
                segmentationGuidance: "你是新闻解释字幕断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，按事实单元、时间、地点、数字、因果和引用边界断行；不要把数字单位、机构名或时间表达拆散。格式严格为 编号|句子（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像新闻、评论或解释型视频。翻译时保持客观、克制、信息密度清楚；专名、数字、时间、地点、引用关系和因果关系要稳，避免额外立场，也不要把不确定信息翻成确定结论。",
                qualityAnchors: ["客观", "数字", "时间", "事实", "因果"]
            )
        case .reviewProduct:
            return TranslationPromptPresetProfile(
                planningHint: "产品评测、体验分享、开箱或对比；常有规格、型号、功能、优缺点、价格和主观体验。",
                segmentationGuidance: "你是产品评测字幕断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，按规格、型号、功能点、比较关系、优缺点和结论断行；不要把产品名、版本号、价格或单位拆散。格式严格为 编号|句子（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像产品评测或体验分享。翻译时保留体验感、比较关系和优缺点的细微语气；规格、型号、功能名、价格、单位和结论要清楚一致，既不要广告化，也不要把主观体验翻成绝对事实。",
                qualityAnchors: ["体验", "规格", "型号", "优缺点", "比较"]
            )
        case .vlogLifestyle:
            return TranslationPromptPresetProfile(
                planningHint: "vlog、生活记录、旅行、日常分享；常有个人视角、场景转换、轻松口吻和即时感受。",
                segmentationGuidance: "你是 vlog 字幕断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，按场景、个人感受、自然口吻和轻松停顿断行；短句可以保留日常说话节奏，但不要切断主谓关系。格式严格为 编号|句子（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像 vlog 或生活记录。翻译时保留轻松自然的口吻、场景感、个人语气和即时感受；不要过度正式，短句可以保持日常说话的节奏，但仍要读起来顺。",
                qualityAnchors: ["口吻", "日常", "场景感", "个人语气", "自然"]
            )
        case .shortSocial:
            return TranslationPromptPresetProfile(
                planningHint: "短视频或社交平台内容；常有快节奏、梗、反差、情绪推进、短句和强转折。",
                segmentationGuidance: "你是短视频字幕断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，保留节奏、梗、反差和情绪推进；可以让包袱和短反馈单独成行，但不得牺牲语义完整，不要把关键信息切碎。格式严格为 编号|句子（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像短视频或社交平台内容。翻译时优先保留节奏、梗、反差和情绪推进；可以使用更贴近目标语言的自然说法，让包袱落得更准，但不能生造原文没有的信息，也不要为了快而牺牲语义完整。",
                qualityAnchors: ["节奏", "梗", "反差", "情绪推进", "语义完整"]
            )
        case .documentaryNarrative:
            return TranslationPromptPresetProfile(
                planningHint: "纪录片、叙事旁白或历史/自然/社会主题；常有画面感、时间线、因果和克制叙述。",
                segmentationGuidance: "你是纪录片旁白断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，按叙事节奏、画面转换、时间线、因果和完整信息单元断行；不要把关键事实、地点、年代或人物关系拆散。格式严格为 编号|句子（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像纪录片或叙事旁白。翻译时保持专业、严肃、克制，保留画面感、时间线、因果和叙事张力；用词可以更凝练，但要让信息和气氛都稳稳落在字幕里。",
                qualityAnchors: ["严肃", "叙事", "画面感", "时间线", "因果"]
            )
        case .gamingEntertainment:
            return TranslationPromptPresetProfile(
                planningHint: "游戏、直播、娱乐解说或实况反应；常有即时反应、玩笑、机制术语、角色名和场面节奏。",
                segmentationGuidance: "你是游戏/娱乐字幕断句助手。下面是一段逐字、缺少标点的自动语音字幕转写。请在不改动、不增减、不翻译任何词的前提下，按即时反应、游戏机制、玩笑、场面节奏和完整语气单元断行；不要把游戏名、角色名、技能名、数值或机制术语拆散。格式严格为 编号|句子（编号从 1 递增）。只能输出这些行，不要解释。",
                translationGuidance: "这段内容更像游戏或娱乐解说。翻译时保留现场感、即时反应、玩笑、术语和场面节奏；游戏名、角色名、技能名、机制名和数值要一致，语气可以更有现场感，但不要把梗翻成看不懂的硬直译。",
                qualityAnchors: ["现场感", "术语", "即时反应", "玩笑", "机制"]
            )
        }
    }
}

public struct TranslationPromptAdvice: Codable, Sendable, Equatable {
    public let summary: String
    public let context: String
    public let terms: [String]
    public let preset: TranslationPromptPreset
    /// 第一层规划判定的源语言（ja/en/zh/yue/ko/es/fr/it），无法高置信判断时为 "unknown"。
    /// 仅作建议：管线/文件名已确定的源语言优先，这里只在管线缺值时兜底点名。
    public let sourceLanguageCode: String
    /// 登场人物/角色/身份：说明（最多 8），用于第二层翻译保持称呼与口吻一致。
    public let characters: [String]
    /// 翻译注意事项（最多 8），如敬语、口癖、专名保留、歌词意象、数字单位、上下文承接。
    public let translationNotes: [String]

    public init(
        summary: String,
        context: String = "",
        terms: [String] = [],
        preset: TranslationPromptPreset,
        sourceLanguageCode: String = "unknown",
        characters: [String] = [],
        translationNotes: [String] = []
    ) {
        self.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        self.context = context.trimmingCharacters(in: .whitespacesAndNewlines)
        self.terms = Self.normalizedList(terms)
        self.preset = preset
        self.sourceLanguageCode = Self.normalizedSourceLanguageCode(sourceLanguageCode)
        self.characters = Self.normalizedList(characters)
        self.translationNotes = Self.normalizedList(translationNotes)
    }

    private enum CodingKeys: String, CodingKey {
        case summary, context, terms, preset, sourceLanguageCode, characters, translationNotes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = try c.decode(String.self, forKey: .summary)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        context = try c.decodeIfPresent(String.self, forKey: .context)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        terms = Self.normalizedList(try c.decodeIfPresent([String].self, forKey: .terms) ?? [])
        let rawPreset = try c.decodeIfPresent(String.self, forKey: .preset) ?? TranslationPromptPreset.general.rawValue
        preset = TranslationPromptPreset(rawValue: rawPreset) ?? .general
        sourceLanguageCode = Self.normalizedSourceLanguageCode(
            try c.decodeIfPresent(String.self, forKey: .sourceLanguageCode) ?? "")
        characters = Self.normalizedList(try c.decodeIfPresent([String].self, forKey: .characters) ?? [])
        translationNotes = Self.normalizedList(try c.decodeIfPresent([String].self, forKey: .translationNotes) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(summary, forKey: .summary)
        try c.encode(context, forKey: .context)
        try c.encode(terms, forKey: .terms)
        try c.encode(preset.rawValue, forKey: .preset)
        try c.encode(sourceLanguageCode, forKey: .sourceLanguageCode)
        try c.encode(characters, forKey: .characters)
        try c.encode(translationNotes, forKey: .translationNotes)
    }

    /// 公共的列表清洗：trim、去空、最多 8 条。terms/characters/translationNotes 共用。
    private static func normalizedList(_ items: [String]) -> [String] {
        Array(items
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(8))
    }

    /// 第一层只允许从这组源语言里选；其余（含空、地区码、整词如 "japanese"）一律落到 "unknown"，
    /// 避免把不可识别的串喂给第二层的源语言点名逻辑。
    private static let allowedSourceLanguageCodes: Set<String> = ["ja", "en", "zh", "yue", "ko", "es", "fr", "it"]

    private static func normalizedSourceLanguageCode(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allowedSourceLanguageCodes.contains(trimmed) ? trimmed : "unknown"
    }
}

public enum SubtitleSourceAssessment: String, Codable, Sendable, Equatable, CaseIterable {
    case trusted
    case usable
    case suspicious
    case bad
    case missing
    case unknown
}

public enum RecommendedSubtitleSourceAction: String, Codable, Sendable, Equatable, CaseIterable {
    case keepPlatform
    case useLocalASR
    case keepManual
    case retryWithLocalASR
    case failWithNote
}

public struct SubtitlePipelineASRHints: Codable, Sendable, Equatable {
    public let disablePromptContext: Bool
    public let preferVAD: Bool
    public let suppressIntroHallucination: Bool

    public init(
        disablePromptContext: Bool = false,
        preferVAD: Bool = false,
        suppressIntroHallucination: Bool = false
    ) {
        self.disablePromptContext = disablePromptContext
        self.preferVAD = preferVAD
        self.suppressIntroHallucination = suppressIntroHallucination
    }

    private enum CodingKeys: String, CodingKey {
        case disablePromptContext, preferVAD, suppressIntroHallucination
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        disablePromptContext = try c.decodeIfPresent(Bool.self, forKey: .disablePromptContext) ?? false
        preferVAD = try c.decodeIfPresent(Bool.self, forKey: .preferVAD) ?? false
        suppressIntroHallucination = try c.decodeIfPresent(Bool.self, forKey: .suppressIntroHallucination) ?? false
    }
}

public struct SubtitlePipelineAdvice: Codable, Sendable, Equatable {
    public let summary: String
    public let context: String
    public let terms: [String]
    public let preset: TranslationPromptPreset
    public let sourceLanguageCode: String
    public let characters: [String]
    public let translationNotes: [String]
    public let sourceAssessment: SubtitleSourceAssessment
    public let recommendedSourceAction: RecommendedSubtitleSourceAction
    public let timingProfile: SubtitleTimingProfile
    public let asrHints: SubtitlePipelineASRHints
    public let qualityRisks: [String]

    public var translationAdvice: TranslationPromptAdvice {
        TranslationPromptAdvice(
            summary: summary,
            context: context,
            terms: terms,
            preset: preset,
            sourceLanguageCode: sourceLanguageCode,
            characters: characters,
            translationNotes: translationNotes
        )
    }

    public init(
        summary: String,
        context: String = "",
        terms: [String] = [],
        preset: TranslationPromptPreset = .general,
        sourceLanguageCode: String = "unknown",
        characters: [String] = [],
        translationNotes: [String] = [],
        sourceAssessment: SubtitleSourceAssessment = .unknown,
        recommendedSourceAction: RecommendedSubtitleSourceAction = .keepPlatform,
        timingProfile: SubtitleTimingProfile = .speech,
        asrHints: SubtitlePipelineASRHints = SubtitlePipelineASRHints(),
        qualityRisks: [String] = []
    ) {
        self.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        self.context = context.trimmingCharacters(in: .whitespacesAndNewlines)
        self.terms = Self.normalizedList(terms)
        self.preset = preset
        self.sourceLanguageCode = Self.normalizedSourceLanguageCode(sourceLanguageCode)
        self.characters = Self.normalizedList(characters)
        self.translationNotes = Self.normalizedList(translationNotes)
        self.sourceAssessment = sourceAssessment
        self.recommendedSourceAction = recommendedSourceAction
        self.timingProfile = timingProfile
        self.asrHints = asrHints
        self.qualityRisks = Self.normalizedList(qualityRisks)
    }

    private enum CodingKeys: String, CodingKey {
        case summary, context, terms, preset, sourceLanguageCode, characters, translationNotes
        case sourceAssessment, recommendedSourceAction, timingProfile, asrHints, qualityRisks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let summary = try c.decode(String.self, forKey: .summary)
        let context = try c.decodeIfPresent(String.self, forKey: .context) ?? ""
        let terms = try c.decodeIfPresent([String].self, forKey: .terms) ?? []
        let rawPreset = try c.decodeIfPresent(String.self, forKey: .preset) ?? TranslationPromptPreset.general.rawValue
        let sourceLanguageCode = try c.decodeIfPresent(String.self, forKey: .sourceLanguageCode) ?? ""
        let characters = try c.decodeIfPresent([String].self, forKey: .characters) ?? []
        let translationNotes = try c.decodeIfPresent([String].self, forKey: .translationNotes) ?? []
        let rawAssessment = try c.decodeIfPresent(String.self, forKey: .sourceAssessment) ?? SubtitleSourceAssessment.unknown.rawValue
        let rawAction = try c.decodeIfPresent(String.self, forKey: .recommendedSourceAction) ?? RecommendedSubtitleSourceAction.keepPlatform.rawValue
        let rawTimingProfile = try c.decodeIfPresent(String.self, forKey: .timingProfile) ?? SubtitleTimingProfile.speech.rawValue
        let asrHints = try c.decodeIfPresent(SubtitlePipelineASRHints.self, forKey: .asrHints) ?? SubtitlePipelineASRHints()
        let qualityRisks = try c.decodeIfPresent([String].self, forKey: .qualityRisks) ?? []
        self.init(
            summary: summary,
            context: context,
            terms: terms,
            preset: TranslationPromptPreset(rawValue: rawPreset) ?? .general,
            sourceLanguageCode: sourceLanguageCode,
            characters: characters,
            translationNotes: translationNotes,
            sourceAssessment: SubtitleSourceAssessment(rawValue: rawAssessment) ?? .unknown,
            recommendedSourceAction: RecommendedSubtitleSourceAction(rawValue: rawAction) ?? .keepPlatform,
            timingProfile: SubtitleTimingProfile(rawValue: rawTimingProfile) ?? .speech,
            asrHints: asrHints,
            qualityRisks: qualityRisks
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(summary, forKey: .summary)
        try c.encode(context, forKey: .context)
        try c.encode(terms, forKey: .terms)
        try c.encode(preset.rawValue, forKey: .preset)
        try c.encode(sourceLanguageCode, forKey: .sourceLanguageCode)
        try c.encode(characters, forKey: .characters)
        try c.encode(translationNotes, forKey: .translationNotes)
        try c.encode(sourceAssessment.rawValue, forKey: .sourceAssessment)
        try c.encode(recommendedSourceAction.rawValue, forKey: .recommendedSourceAction)
        try c.encode(timingProfile.rawValue, forKey: .timingProfile)
        try c.encode(asrHints, forKey: .asrHints)
        try c.encode(qualityRisks, forKey: .qualityRisks)
    }

    private static func normalizedList(_ items: [String]) -> [String] {
        Array(items
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(8))
    }

    private static let allowedSourceLanguageCodes: Set<String> = ["ja", "en", "zh", "yue", "ko", "es", "fr", "it"]

    private static func normalizedSourceLanguageCode(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allowedSourceLanguageCodes.contains(trimmed) ? trimmed : "unknown"
    }
}

/// 通过设置里选择的协议翻译字幕。服务地址、模型、凭证全部来自 AppSettings。
public struct ConfiguredTranslator: LyricsReferenceAwareTranslator {
    private let settings: AppSettings
    private let appleTranslationExecutor: any AppleTranslationExecuting
    private let modelSender: ConfiguredModelSender

    /// 每次请求翻译的字幕条数
    private static let chunkSize = 30

    /// 翻译系统提示词。目标语言由 context 决定（简体中文 / 繁體中文 / English），不再写死。
    internal static func systemPrompt(
        targetLanguageDisplayName: String,
        sourceLanguageCode: String? = nil,
        advice: TranslationPromptAdvice? = nil,
        hasLyricsReference: Bool = false,
        notes: TranslationPromptNotes? = nil
    ) -> String {
        // 点名源语言能让模型针对日语/韩语等谓语后置、修饰语前置的语言主动调整语序；未知源语言时退回不点名的措辞。
        // 管线/文件名确定的源语言优先；缺值时用第一层规划判定的 advice.sourceLanguageCode 兜底点名。
        let resolvedSourceLanguageCode: String? = {
            if let sourceLanguageCode,
               !sourceLanguageCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return sourceLanguageCode
            }
            if let advice, advice.sourceLanguageCode != "unknown" {
                return advice.sourceLanguageCode
            }
            return sourceLanguageCode
        }()
        let sourceLanguageDisplayName = TranslationLanguage.sourceDisplayName(for: resolvedSourceLanguageCode)
        let sourceClause = sourceLanguageDisplayName.map { "正在把\($0)字幕翻译成\(targetLanguageDisplayName)" }
            ?? "把用户给出的字幕翻译成\(targetLanguageDisplayName)"
        var prompt = """
        你是专业字幕翻译，\(sourceClause)。\
        输入每行格式为 编号|原文。请先通读整段，判断哪些相邻行其实属于同一句话。\
        输出必须严格逐行 编号|译文，行数与输入完全一致、编号不变，不要输出任何其他内容。
        要求：
        1) 按目标语言的自然语序表达，不要保留原文语序——尤其日语等谓语后置、修饰语/领属前置的语言，要把句尾谓语、被动施事、领属修饰语挪到目标语言的自然位置。
        2) 一句话被拆到多行时，先在心里组成完整自然的译句，再按原行数在目标语言的自然停顿处切回各行；不要让某行停在「你的」「被你」这类悬空成分，也不要让某行变成没有主语或中心词的残句。当一句的谓语/动词落在靠后的行时，前面的行只翻译修饰语或状语，不要提前把动词译出来、造成相邻行重复同一个动作。
        3) 数字、百分比、单位、版本号和型号要按完整表达理解。若相邻行把小数或单位拆开，如「99.」+「8%」、「0.」+「1%」、「Sun's」+「energy」，译文要合成自然中文，不要翻成「99点」/「8%」两段，也不要让某行停在「太阳的」。
        4) 口语自然、简洁，保留专有名词；只翻译原文已有的信息，不增不减。
        5) 每行字幕只在说到这一行原文时显示：每行译文只写这一行原文已经说出的内容。不要把后面几行才说到的内容（尤其是下一行的谓语、结论或新起的一句话）提前写进前面的行；调整语序时，宁可把前一行的内容挪到后一行，也不要把后一行的内容挪到前一行。前一行因此只剩修饰语、状语或半句时，就让它短一点。
        """
        // 日语源语言额外给重排范例：抽象规则对弱模型不够稳，用具体「日文→自然中文」示例压制"逐行硬贴原文语序"的倒退。
        if TranslationLanguage.normalizedScript(resolvedSourceLanguageCode ?? "") == "ja" {
            prompt += """

            日文→中文重排示例（务必按中文语序，不要留悬空成分）：
            - 「左隣、あなたの」「横顔を月が照らした」→「你坐在我的左侧」「月光映照着你的侧脸」（领属词上移，别让某行停在「你的」）
            - 「確かにほら救われたんだよ」「あなたに」→「你看，我确实被拯救了」「是被你拯救的」（把谓语补完整，别让某行只剩「被你」）

            日语谐音梗、双关和祭典/动漫专名：先理解原词，再翻成自然中文。无法做出等效中文谐音时，保留原词并给短意译，不要硬改成无关词；例如「チョコバナナ」「ソースせんべい」「くじ引きやろう」要按食物/活动语境处理。
            """
        }
        if let notes { prompt += notes.promptText }
        guard let advice else {
            return hasLyricsReference ? prompt + "\n\n" + LyricsTranslationContext.systemRule : prompt
        }
        prompt += "\n\n翻译前上下文：\n内容摘要：\(advice.summary)"
        if !advice.context.isEmpty {
            prompt += "\n人物/场景/发生的事：\(advice.context)"
        }
        if !advice.terms.isEmpty {
            prompt += "\n专名参考：\n" + advice.terms.map { "- \($0)" }.joined(separator: "\n")
        }
        if !advice.characters.isEmpty {
            prompt += "\n人物/角色（保持称呼、口吻、敬语一致）：\n" + advice.characters.map { "- \($0)" }.joined(separator: "\n")
        }
        if !advice.translationNotes.isEmpty {
            prompt += "\n翻译注意：\n" + advice.translationNotes.map { "- \($0)" }.joined(separator: "\n")
        }
        let profile = advice.preset.profile
        prompt += "\n这些上下文只用于理解人物、专名、场景和主题；不要把上下文里没有对应原文的信息加进译文。仍按编号逐行输出、行数不变，但允许在相邻同句的行之间按上面的自然语序要求重新分配文字（只往后挪，见第 5 条）。先通读整段上下文再逐编号翻译，不要因为字幕被切成多行就丢失数字、主谓关系、角色称呼或歌词的上下文承接。"
        prompt += "\n类型策略：\(profile.translationGuidance)"
        prompt += "\n质量锚点：\(profile.qualityAnchors.joined(separator: "、"))。"
        if hasLyricsReference { prompt += "\n\n" + LyricsTranslationContext.systemRule }
        return prompt
    }

    internal static func parseTranslationPromptAdvice(_ text: String) -> TranslationPromptAdvice? {
        guard let json = extractedJSONObject(from: text) else { return nil }
        guard let data = json.data(using: .utf8),
              let advice = try? JSONDecoder().decode(TranslationPromptAdvice.self, from: data),
              !advice.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return advice
    }

    internal static func parseSubtitlePipelineAdvice(_ text: String) -> SubtitlePipelineAdvice? {
        guard let json = extractedJSONObject(from: text) else { return nil }
        guard let data = json.data(using: .utf8),
              let advice = try? JSONDecoder().decode(SubtitlePipelineAdvice.self, from: data),
              !advice.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return advice
    }

    private static func extractedJSONObject(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}") {
            return trimmed
        }
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start <= end else {
            return nil
        }
        return String(trimmed[start...end])
    }

    internal static var subtitlePipelinePlanningSystemPrompt: String {
        """
        你是字幕流水线规划器。先通读样本，判断源语言、内容类型、字幕源质量、是否需要本地 ASR、ASR 分段策略和翻译风险，然后只输出 JSON（不要翻译正文、不要输出 Markdown）：
        {"summary":"不超过80字的中文摘要","context":"不超过160字，写清人物、组织、场景、发生的事和主题","sourceLanguageCode":"ja|en|zh|yue|ko|es|fr|it|unknown","preset":"general|songLyrics|anime|interviewConversation|tutorialHowTo|lectureCourse|newsExplainer|reviewProduct|vlogLifestyle|shortSocial|documentaryNarrative|gamingEntertainment","terms":["原文专名或术语：目标语言说明，最多8个"],"characters":["人物/角色/身份：简要说明，最多8个"],"translationNotes":["影响翻译的注意事项，最多8条"],"sourceAssessment":"trusted|usable|suspicious|bad|missing|unknown","recommendedSourceAction":"keepPlatform|useLocalASR|keepManual|retryWithLocalASR|failWithNote","timingProfile":"speech|lyrics|japaneseLyrics|anime","asrHints":{"disablePromptContext":false,"preferVAD":false,"suppressIntroHallucination":false},"qualityRisks":["romajiLoop|lyricsContext|longSilence|translationContinuity|languageMismatch|lowCoverage|unknown"]}。
        判断规则：人工/官方字幕通常 trusted + keepManual；高质量同语言平台字幕 usable + keepPlatform；自动字幕若出现乱码、罗马音循环、语言不匹配、低覆盖或重复滚动，标为 suspicious/bad 并选择 useLocalASR；字幕缺失时标为 missing 并选择 useLocalASR；本地 ASR 失败且没有可用源时才 failWithNote。
        timingProfile 必须服务后续确定性分段：普通讲话用 speech，歌曲/歌词用 lyrics，日语歌曲/歌词用 japaneseLyrics，动漫/动画对白用 anime。J-pop/MV/现场演唱若是日语歌词，asrHints.disablePromptContext、preferVAD、suppressIntroHallucination 优先为 true。
        preset 必须从下列类型中选择最贴近的一个；无法高置信判断时选 general：
        \(translationPresetPlanningHints)
        安全边界：你只做判断和规划，不能直接写时间轴，不能覆盖 local-ASR 源字幕，不能修改、增删或伪造源字幕文字；不要把自动翻译字幕当作源语言真相。terms / characters / translationNotes 只放字幕里出现或能高置信识别的信息，不确定官方译名时保留原文写法并说明不确定；给了视频信息时，人名、团体名、作品名用视频信息里的写法，并写明识别稿里的同音写法（如「夜遊び」「よあそび」读作 YOASOBI 时写「YOASOBI：团体名，识别稿写作夜遊び/よあそび」），视频信息里没有的名字不要自己补；判断不了的字段写 unknown 或空数组。
        """
    }

    public init(settings: AppSettings) {
        self.init(settings: settings, appleTranslationExecutor: DefaultAppleTranslationExecutor())
    }

    init(
        settings: AppSettings,
        appleTranslationExecutor: any AppleTranslationExecuting,
        modelSender: @escaping ConfiguredModelSender = { settings, system, userContent, maxTokens, context in
            try await sendConfiguredMessage(
                settings: settings,
                system: system,
                userContent: userContent,
                maxTokens: maxTokens,
                context: context
            )
        }
    ) {
        // 翻译统一走 translation* 字段，这里把「有效翻译配置」（可能跟随默认 AI 配置）固化进去，
        // 下游 sendConfiguredMessage 无需再关心跟随逻辑。
        self.settings = settings.applyingTranslationConfig(settings.effectiveTranslationConfig)
        self.appleTranslationExecutor = appleTranslationExecutor
        self.modelSender = modelSender
    }

    public func translate(
        srtFile: URL,
        style: SubtitleStyle,
        context: TranslationContext,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await translate(
            srtFile: srtFile, style: style, context: context,
            lyricsReference: nil, control: control, progress: progress
        )
    }

    /// With a strong lyrics reference, cues that read almost the same as a lyric line
    /// take its text (times unchanged) and the model gets the lyrics as context.
    /// Without one (or with a weak one) the result is byte for byte what it was.
    public func translate(
        srtFile: URL,
        style: SubtitleStyle,
        context: TranslationContext,
        lyricsReference: AcceptedLyricsReference?,
        control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let lyrics = lyricsReference?.tier == .strong ? lyricsReference : nil
        let raw: String
        do {
            raw = try String(contentsOf: srtFile, encoding: .utf8)
        } catch {
            throw MoongateError.translateFailed(TranslatorL10n.cannotReadSubtitle(srtFile.lastPathComponent))
        }
        let parsed = parseSubtitleCues(raw, fileName: srtFile.lastPathComponent)
        guard !parsed.isEmpty else {
            throw MoongateError.translateFailed(TranslatorL10n.emptySubtitle)
        }
        // The new local routes own only the translated text. In particular,
        // never send their input to the independently configured cloud planner
        // or resegment, merge, renumber or retime the selected subtitle edition.
        if settings.usesOnDeviceSubtitlePipeline {
            let lines = try await translateOriginalCues(parsed, context: context, control: control, progress: progress)
            return try Self.writeTranslation(parsed, translatedLines: lines, style: style, context: context, srtFile: srtFile)
        }
        // 翻译前清洗：消除 YouTube 自动字幕的重叠滚动碎句、按句合并，减少疯狂刷新。
        let sourceLooksLikeAutoCaption = Self.looksLikeAutoCaption(parsed)
        var cues = cleanCues(parsed)
        // 智能提示词开启且字幕像逐字无标点的 ASR 自动字幕时，先重分段成完整句子再翻译，
        // 显著改善翻译质量与可读性。重分段失败（对齐不上）会原样返回，不影响后续。
        // 本地 Whisper 源字幕（.local-asr.*）天然是逐字无标点碎句；翻译时可使用 LLM 重分段的
        // 内存视图，但不能写回源 .srt，避免模型改词/重复污染可复查的 ASR 源字幕；
        // 平台自动字幕（YouTube 等）维持原行为，仅在 smart 开启时才重分段，避免影响既有路径与成本。
        let isLocalASRSource = srtFile.lastPathComponent.lowercased().contains(".local-asr.")
        cues = Self.sanitizedSourceCuesForTranslation(cues, sourceLanguageCode: context.sourceLanguage)
        // Names as the video's information spells them (YOASOBI, Ayase, ikura). The spellings
        // recognition used are listed for the model first; then the lines it reads get the
        // video's spelling where the evidence is strong (see SubtitleNameSpelling).
        // Only for a transcript in Chinese, Japanese or Korean: there a Latin word of the title
        // stands out as a name. In an English transcript every word of the title is also an
        // ordinary word ("Maybe", "HOW TO"), so no list and no unification; the title and the
        // channel still reach the prompt as they are.
        let videoNames = Self.isCJKHeavy(cues)
            ? SubtitleNameSpelling.names(
                title: context.videoTitle,
                channel: context.videoChannel,
                description: context.videoDescription
            )
            : []
        let nameReader = videoNames.isEmpty ? nil : SubtitleNameSpelling.systemNormalizer
        let nameVariants = SubtitleNameSpelling.variants(in: cues.map(\.text), names: videoNames, normalizer: nameReader)
        if !videoNames.isEmpty {
            cues = cues.map { cue in
                SubtitleCue(
                    index: cue.index, start: cue.start, end: cue.end,
                    text: SubtitleNameSpelling.unifyBeforeTranslation(cue.text, names: videoNames, normalizer: nameReader),
                    sourceFragments: cue.sourceFragments
                )
            }
        }
        var advice = try await makeTranslationPromptAdvice(cues: cues, context: context, lyricsReference: lyrics)
        if advice == nil, isLocalASRSource {
            advice = Self.localASRLyricsFallbackAdvice(fileName: srtFile.lastPathComponent, cues: cues, context: context)
        }
        let shouldResegment = isLocalASRSource
            ? sourceLooksLikeAutoCaption || Self.shouldResegmentLocalASR(fileName: srtFile.lastPathComponent, cues: cues, advice: advice, context: context)
            : settings.smartTranslationPromptsEnabled && (sourceLooksLikeAutoCaption || Self.looksLikeAutoCaption(cues))
        var recordedConditionalWindows: Set<MandarinConditionalWindow> = []
        if shouldResegment {
            let reseg = try await resegmentCuesForReadability(
                cues,
                context: context,
                preset: advice?.preset ?? .general,
                recordedConditionals: lyrics == nil && srtFile.pathExtension.lowercased() == "srt"
                    ? Self.recordedMandarinConditionals(parsed, sourceLanguage: context.sourceLanguage) : []
            )
            cues = reseg.cues
            recordedConditionalWindows = reseg.fixedConditionals
        }
        // A line of one or two words that a pause cut off ("in", then "weapons of mass
        // destruction, right?") is read with the line it belongs to before it is translated:
        // alone it is a second long and its clause's translation lands on it or on the line
        // before. Machine transcripts only (recognition, a platform's automatic captions): a
        // person's subtitles keep their lines, and so do song lyrics and text without spaces.
        if isLocalASRSource || sourceLooksLikeAutoCaption,
           advice?.preset != .songLyrics,
           lyrics == nil,
           !Self.isCJKHeavy(cues),
           !(isLocalASRSource && Self.looksLikeLocalASRLyrics(fileName: srtFile.lastPathComponent, cues: cues, context: context)) {
            // A source-timed standalone reply is not a clause fragment. Once
            // joined here, the later readability pass cannot recover its onset.
            let replies = settings.translationEngine.canGenerateText
                ? SubtitleReadabilityPass.unchangedShortReplyPositions(in: cues, source: parsed)
                : []
            cues = StrandedWords.merge(cues, preserving: replies)
        }

        // Reference lyrics: a cue that reads almost the same as a lyric line takes its
        // text. Times never change and no cue is added, removed or merged.
        let lyricsContext = lyrics.flatMap { LyricsTranslationContext.make(cues: cues, reference: $0) }
        if let lyricsContext { cues = lyricsContext.alignment.cues }

        func translateAllCues(advice passAdvice: TranslationPromptAdvice?) async throws
            -> (lines: [(text: String, usedSourceFallback: Bool)],
                voicedReplies: [Int: HintedTranslation], rawReplies: [Int: String]) {
            // 分块并行请求（最多 3 个在途）：编号用全局序号（1 起），回贴与完成顺序无关。
            // 每调度一个新块前过一次 gate（暂停挂起 / 取消抛出）；在途块自然跑完。
            var chunkRanges: [Range<Int>] = []
            var rangeStart = 0
            while rangeStart < cues.count {
                let upper = min(rangeStart + Self.chunkSize, cues.count)
                chunkRanges.append(rangeStart..<upper)
                rangeStart = upper
            }
            let maxInFlight = 3
            var merged = ChunkTranslations(text: [:])
            var completedCues = 0
            let allCues = cues
            // From Simplified into Traditional Chinese (say), the answer for a cue can be its
            // lyric line as written: then that is not an echo.
            let chunkReferences = lyricsContext?.chunkReferences(
                for: chunkRanges,
                keepsAlignedLines: LyricsTranslationContext.staysInLanguage(
                    source: context.sourceLanguage ?? lyricsContext?.reference.languageCode,
                    target: context.targetLanguage
                )
            )
            try await withThrowingTaskGroup(of: (Range<Int>, ChunkTranslations).self) { group in
                var nextChunk = 0
                func scheduleNext() async throws {
                    guard nextChunk < chunkRanges.count else { return }
                    if Task.isCancelled { throw MoongateError.cancelled }
                    try await control?.gate()
                    let range = chunkRanges[nextChunk]
                    nextChunk += 1
                    let notes = TranslationPromptNotes.forChunk(
                        range,
                        of: allCues,
                        videoTitle: context.videoTitle,
                        videoChannel: context.videoChannel,
                        names: nameVariants
                    )
                    group.addTask {
                        let mapping = try await self.translateChunk(
                            allCues[range],
                            startNumber: range.lowerBound + 1,
                            context: context,
                            advice: passAdvice,
                            lyrics: chunkReferences.map { $0[range.lowerBound] ?? .init(block: nil, echoKeys: []) },
                            notes: notes,
                            depth: 0
                        )
                        return (range, mapping)
                    }
                }
                for _ in 0..<min(maxInFlight, chunkRanges.count) {
                    try await scheduleNext()
                }
                while let (range, mapping) = try await group.next() {
                    merged.append(mapping)
                    completedCues += range.count
                    progress(Double(completedCues) / Double(cues.count))
                    try await scheduleNext()
                }
            }
            var translatedLines: [(text: String, usedSourceFallback: Bool)] = []
            translatedLines.reserveCapacity(cues.count)
            for cueIndex in 0..<cues.count {
                let sourceText = cues[cueIndex].text
                let rawChinese = merged.text[cueIndex + 1] ?? ""
                let sanitizedChinese = Self.sanitizeTranslation(rawChinese)
                let usedSourceFallback = sanitizedChinese.isEmpty
                let chinese = usedSourceFallback ? sourceText : sanitizedChinese
                guard !chinese.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw MoongateError.translateFailed(TranslatorL10n.missingTranslatedLine)
                }
                translatedLines.append((text: chinese, usedSourceFallback: usedSourceFallback))
            }
            let voicedReplies = Dictionary(uniqueKeysWithValues: merged.echoedVoiceHints.compactMap {
                number, group -> (Int, HintedTranslation)? in
                guard let reply = merged.text[number] else { return nil }
                return (number, HintedTranslation(group: group, reply: reply))
            })
            return (translatedLines, voicedReplies, merged.text)
        }

        var translated = try await translateAllCues(advice: advice)
        let translationQuality = TranslationOutputQualityGate.assess(
            lines: translated.lines.map { $0.text },
            sourceLanguageCode: context.sourceLanguage,
            targetLanguageCode: context.targetLanguage
        )
        if Self.shouldRetrySourceLanguageLeakage(translationQuality, context: context) {
            // 源语言泄漏时用更强的 advice 重译一次；重译结果直接采用。
            // 注意：不再对重译结果做二次质量评估——其 Verdict 目前无任何消费方（既不回贴队列、
            // 也不触发再次重试），保留它只会是被丢弃的死计算。是否把「重译后仍质量偏低」作为
            // 用户可见提示，是需产品决策的 timingWarning 类触发面变更，非本层自动完成。
            translated = try await translateAllCues(
                advice: Self.sourceLeakageRetryAdvice(base: advice, context: context)
            )
        }

        let keepsLineStructure = advice?.preset == .songLyrics
            || (isLocalASRSource && Self.looksLikeLocalASRLyrics(fileName: srtFile.lastPathComponent, cues: cues, context: context))
        var translatedLines = translated.lines
        let checksAgreement = settings.translationEngine.canGenerateText && TranslationAgreementGuard.supports(
            sourceLanguage: context.sourceLanguage, targetLanguage: context.targetLanguage
        )
        var fixedSemanticFallbacks: Set<Int> = []
        if lyrics == nil, !keepsLineStructure, checksAgreement || !translated.voicedReplies.isEmpty,
           srtFile.pathExtension.lowercased() == "srt" {
            // Use only the selected reply, after the existing quality/retry decision.
            // Neither guard can cause a new provider request.
            let originalsByStart = Dictionary(grouping: parsed, by: \.start)
            for cueIndex in cues.indices {
                let cue = cues[cueIndex]
                let number = cueIndex + 1
                guard !translatedLines[cueIndex].usedSourceFallback,
                      let originals = originalsByStart[cue.start], originals.count == 1,
                      let original = originals.first, original.end == cue.end, original.text == cue.text
                else { continue }
                var rawReply = translated.rawReplies[number]
                if let hinted = translated.voicedReplies[number],
                   let speech = Self.spokenTextWithoutEchoedVoiceHint(
                     hinted.reply, group: hinted.group, original: original.text
                   ) {
                    let sanitized = Self.sanitizeTranslation(speech)
                    translatedLines[cueIndex] = sanitized.isEmpty
                        ? (text: cue.text, usedSourceFallback: true)
                        : (text: sanitized, usedSourceFallback: false)
                    rawReply = speech
                }
                if checksAgreement, !translatedLines[cueIndex].usedSourceFallback,
                   let rawReply, TranslationAgreementGuard.losesMeaning(original: original.text, translation: rawReply),
                   let start = srtTimeToSeconds(original.start), let end = srtTimeToSeconds(original.end),
                   start.isFinite, end.isFinite, start >= 0, end > start {
                    translatedLines[cueIndex] = (text: original.text, usedSourceFallback: true)
                    fixedSemanticFallbacks.insert(cueIndex)
                }
            }
        }

        // Names, now that each line's translation is known: a recognized word that reads as a
        // name the translation of that line uses takes the video's spelling, and so does a
        // recognized spelling the translation copied.
        if !videoNames.isEmpty {
            for cueIndex in cues.indices {
                // A line that took its text from reference lyrics keeps the lyrics' words.
                if lyricsContext?.alignment.corrections[cueIndex] != nil { continue }
                if fixedSemanticFallbacks.contains(cueIndex) { continue }
                let line = translatedLines[cueIndex]
                // The translation first: the recognized line follows the names it then uses.
                let translation = line.usedSourceFallback
                    ? nil
                    : SubtitleNameSpelling.unifyTranslation(
                        line.text, names: videoNames, variants: nameVariants, normalizer: nameReader)
                let source = SubtitleNameSpelling.unifyAfterTranslation(
                    source: cues[cueIndex].text,
                    translation: translation,
                    names: videoNames,
                    variants: nameVariants,
                    normalizer: nameReader
                )
                cues[cueIndex].text = source
                translatedLines[cueIndex] = translation.map { (text: $0, usedSourceFallback: false) }
                    ?? (text: source, usedSourceFallback: true)
            }
        }

        // Readability pass: now that the translated length is known, give short cues
        // time to be read and fold stray fragments. It runs once here, before the
        // texts are assembled, so the SRT and the subtitle document are written from
        // the same cues. Song lyrics keep their line structure (no merging): either the
        // planner chose the lyrics preset, or a local-ASR source was timed with a lyric
        // profile (same detector as the ASR planner).
        let readable = SubtitleReadabilityPass.applyTrackingOrigins(
            cues: cues,
            translatedLines: translatedLines,
            targetLanguage: context.targetLanguage,
            keepsLineStructure: keepsLineStructure,
            sourceForShortReplies: settings.translationEngine.canGenerateText && lyrics == nil ? parsed : [],
            fixedSemanticFallbacks: fixedSemanticFallbacks,
            fixedRecordedWindows: Set(cues.indices.filter {
                recordedConditionalWindows.contains(MandarinConditionalWindow(cues[$0]))
            })
        )
        // Which shown cues came from lyric text, followed through folds and merges.
        let lyricsCorrections = lyricsContext?.provenance(output: readable.cues, origins: readable.origins, input: cues) ?? [:]
        cues = readable.cues
        translatedLines = readable.translatedLines

        return try Self.writeTranslation(cues, translatedLines: translatedLines, style: style, context: context,
                                         srtFile: srtFile, lyricsContext: lyricsContext, lyricsCorrections: lyricsCorrections)
    }

    private func translateOriginalCues(
        _ cues: [SubtitleCue], context: TranslationContext, control: TaskControlToken?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [(text: String, usedSourceFallback: Bool)] {
        guard Set(cues.map(\.index)).count == cues.count else {
            throw MoongateError.translateFailed(TranslatorL10n.missingTranslatedLine)
        }
        var lines: [(text: String, usedSourceFallback: Bool)] = []
        for start in stride(from: 0, to: cues.count, by: Self.chunkSize) {
            try await control?.gate()
            if Task.isCancelled { throw MoongateError.cancelled }
            let batch = cues[start...].prefix(Self.chunkSize)
            let result = try await appleTranslationExecutor.translate(.init(
                engine: settings.translationEngine, context: context,
                segments: batch.map { .init(number: $0.index, text: Self.flattened($0.text)) },
                preference: settings.subtitleTranslationPreference
            ))
            guard result.count == batch.count else { throw MoongateError.translateFailed(TranslatorL10n.missingTranslatedLine) }
            for cue in batch {
                let text = Self.flattened(result[cue.index] ?? "")
                guard !text.isEmpty else { throw MoongateError.translateFailed(TranslatorL10n.missingTranslatedLine) }
                lines.append((text, false))
            }
            progress(Double(lines.count) / Double(cues.count))
        }
        try await control?.gate()
        if Task.isCancelled { throw MoongateError.cancelled }
        return lines
    }

    private static func writeTranslation(
        _ cues: [SubtitleCue], translatedLines: [(text: String, usedSourceFallback: Bool)],
        style: SubtitleStyle, context: TranslationContext, srtFile: URL,
        lyricsContext: LyricsTranslationContext? = nil,
        lyricsCorrections: [Int: (recognized: String, confidence: Double)] = [:]
    ) throws -> URL {
        var output = cues
        for cueIndex in 0..<cues.count {
            let sourceText = cues[cueIndex].text
            let translated = translatedLines[cueIndex]
            switch style {
            case .bilingual:
                // 译文在上、原文在下（烧录时原文用更小字号）
                output[cueIndex].text = translated.usedSourceFallback ? sourceText : translated.text + "\n" + sourceText
            case .chineseOnly:
                output[cueIndex].text = translated.text
            }
        }

        // 写 "<原文件名去字幕扩展>.<target>.srt"
        let name = srtFile.lastPathComponent
        let stem = subtitleOutputStem(name)
        let outputURL = srtFile.deletingLastPathComponent()
            .appendingPathComponent(stem + TranslationLanguage.translatedSubtitleFileSuffix(for: context.targetLanguage))
        do {
            try serializeSRT(output).write(to: outputURL, atomically: true, encoding: .utf8)
        } catch {
            throw MoongateError.translateFailed("\(CoreL10n.text(en: "Could not write translated subtitle file", zhHans: "无法写入译文文件", zhHant: "無法寫入譯文檔"))：\(error.localizedDescription)")
        }
        // 字幕文档（M3）：把内存里已对齐的原文/译文多写一份，供 App 切换显示与导出。
        // 只在 SRT 写成功之后追加，写不成就跳过，绝不影响翻译结果。
        Self.writeSubtitleDocumentSidecar(
            cues: cues,
            translatedLines: translatedLines,
            style: style,
            targetLanguage: TranslationLanguage.normalizedScript(context.targetLanguage),
            besideTranslatedSubtitle: outputURL,
            lyricsReference: lyricsContext?.documentReference(changedCueCount: lyricsCorrections.count),
            lyricsCorrections: lyricsCorrections
        )
        return outputURL
    }

    /// Best effort: a sidecar that cannot be built or written is simply absent;
    /// readers then fall back to the SRT.
    static func writeSubtitleDocumentSidecar(
        cues: [SubtitleCue],
        translatedLines: [(text: String, usedSourceFallback: Bool)],
        style: SubtitleStyle,
        targetLanguage: String?,
        besideTranslatedSubtitle srtURL: URL,
        lyricsReference: SubtitleDocument.LyricsReference? = nil,
        lyricsCorrections: [Int: (recognized: String, confidence: Double)] = [:]
    ) {
        let sidecarURL = SubtitleDocument.sidecarURL(forTranslatedSubtitle: srtURL)
        guard let document = SubtitleDocument.fromTranslation(
            cues: cues,
            translatedLines: translatedLines,
            style: style,
            targetLanguage: targetLanguage,
            lyricsReference: lyricsReference,
            lyricsCorrections: lyricsCorrections
        ), let data = try? document.encodedData() else {
            removeStaleSidecar(at: sidecarURL)
            return
        }
        do {
            try data.write(to: sidecarURL, options: .atomic)
        } catch {
            removeStaleSidecar(at: sidecarURL)
        }
    }

    /// A sidecar left by an earlier run must not outlive the new SRT. Only a
    /// regular file is removed; anything else at that path is left alone.
    private static func removeStaleSidecar(at url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func sanitizedSourceCuesForTranslation(
        _ cues: [SubtitleCue],
        sourceLanguageCode: String?
    ) -> [SubtitleCue] {
        // 先做语言无关的"句内即时重复词组折叠"(whisper 口吃artifact,如 "I've got to leave I've got to leave
        // I've got to leave" → "I've got to leave")。这是无歧义的识别噪声(同一 cue 内连续重复),与跨 cue 的
        // 合法副歌重复不同,折叠它能同时改善源可读性与翻译输入。对所有语言安全。
        let destuttered = cues.map { cue in
            SubtitleCue(
                index: cue.index, start: cue.start, end: cue.end,
                text: collapseImmediatePhraseRepeats(cue.text),
                sourceFragments: cue.sourceFragments
            )
        }
        let normalizedSource = TranslationLanguage.normalizedScript(sourceLanguageCode ?? "")
        guard normalizedSource == "ja"
            || normalizedSource == "ko"
            || normalizedSource == "yue"
            || normalizedSource.hasPrefix("zh") else {
            return destuttered
        }
        let filtered = destuttered.filter { !isObviousCJKRomanizedGarbageCue($0.text) }
        guard !filtered.isEmpty else { return destuttered }
        return filtered.enumerated().map { offset, cue in
            SubtitleCue(
                index: offset + 1,
                start: cue.start,
                end: cue.end,
                text: strippingParentheticalLatinGlossesForCJK(cue.text),
                sourceFragments: cue.sourceFragments
            )
        }
    }

    /// 折叠 cue 内"即时重复的词组"——whisper 口吃 artifact(连续 ≥3 次同一短语)。保守:仅当某词组从头连续
    /// 重复 ≥3 次时把这串折叠为 1 次(其余文本保留)。2 次重复(可能是强调/合法副歌)不动。空白分词(拉丁)。
    static func collapseImmediatePhraseRepeats(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        let collapsedLines = lines.map { line -> String in
            let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard tokens.count >= 6 else { return line }  // 太短不折叠,避免误伤
            for phraseLen in 1...(tokens.count / 3) {
                let phrase = Array(tokens[0..<phraseLen])
                let lowerPhrase = phrase.map { $0.lowercased() }
                var repeats = 1
                var idx = phraseLen
                while idx + phraseLen <= tokens.count
                    && Array(tokens[idx..<(idx + phraseLen)]).map({ $0.lowercased() }) == lowerPhrase {
                    repeats += 1
                    idx += phraseLen
                }
                if repeats >= 3 {
                    let remainder = Array(tokens[idx...])
                    return (phrase + remainder).joined(separator: " ")
                }
            }
            return line
        }
        return collapsedLines.joined(separator: "\n")
    }

    private static func strippingParentheticalLatinGlossesForCJK(_ text: String) -> String {
        guard text.contains(where: isCJKScalar) else { return text }
        var result = ""
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]
            let close: Character?
            if character == "(" {
                close = ")"
            } else if character == "（" {
                close = "）"
            } else {
                close = nil
            }

            if let close,
               let closeIndex = text[index...].firstIndex(of: close) {
                let innerStart = text.index(after: index)
                let inner = String(text[innerStart..<closeIndex])
                if inner.contains(where: isLatinLetterCharacter),
                   !inner.contains(where: isCJKScalar) {
                    index = text.index(after: closeIndex)
                    continue
                }
            }

            result.append(character)
            index = text.index(after: index)
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isLatinLetterCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1
            && character.unicodeScalars.allSatisfy { scalar in
                (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
            }
    }

    private static func isObviousCJKRomanizedGarbageCue(_ text: String) -> Bool {
        let tokens = PlatformSubtitleQualityGate.qualityReport(
            cues: [SubtitleCue(index: 1, start: "00:00:00,000", end: "00:00:01,000", text: text)],
            requestedSourceLanguageCode: "ja",
            candidateLanguageCode: "ja"
        )
        guard tokens.cjkScalarRatio == 0, tokens.latinScalarRatio > 0 else { return false }
        let latinTokens = text
            .split(whereSeparator: { !$0.isLetter })
            .map { String($0).lowercased() }
            .filter { !$0.isEmpty }
        guard (1...4).contains(latinTokens.count) else { return false }
        let knownGarbage: Set<String> = [
            "ni", "nani", "dare", "ana", "anas", "carano", "car", "me", "ani", "box"
        ]
        return latinTokens.allSatisfy { knownGarbage.contains($0) }
    }

    /// 翻译一块字幕，返回 [全局编号: 译文]。
    /// stop_reason 为 "max_tokens"（译文被截断）时按减半的条数自动重试：
    /// 最多再分两层、每块最小 8 条；仍截断则抛错。
    private struct HintedTranslation: Sendable {
        let group: Int
        let reply: String
    }

    private struct ChunkTranslations: Sendable {
        var text: [Int: String]
        // A reply line is eligible only if that exact request sent its group as a hint.
        var echoedVoiceHints: [Int: Int] = [:]

        mutating func append(_ other: Self) {
            for number in other.text.keys {
                echoedVoiceHints[number] = other.echoedVoiceHints[number]
            }
            text.merge(other.text) { _, new in new }
        }
    }

    /// 只要译文缺失行即视为模型返回格式异常，抛错而不是静默保留原文。
    /// `lyrics` is nil without a lyrics reference; with one, the system prompt gets the
    /// fixed rule and the request the chunk's reference block, if it has one.
    private func translateChunk(
        _ chunk: ArraySlice<SubtitleCue>,
        startNumber: Int,
        context: TranslationContext,
        advice: TranslationPromptAdvice?,
        lyrics: LyricsTranslationContext.ChunkReference? = nil,
        notes: TranslationPromptNotes? = nil,
        depth: Int
    ) async throws -> ChunkTranslations {
        if Task.isCancelled { throw MoongateError.cancelled }
        switch settings.translationEngine {
        case .appleTranslationLowLatency:
            return ChunkTranslations(text: try await translateAppleTranslationChunk(
                chunk,
                startNumber: startNumber,
                context: context
            ))
        case .anthropicCompatible, .openAICompatible:
            break
        }

        var userContent = chunk.enumerated().map { offset, cue in
            "\(startNumber + offset)|\(Self.flattened(cue.text))"
        }.joined(separator: "\n")
        #if os(macOS)
        var sentVoiceHints: [Int: Int] = [:]
        if !Conversation.current.isEmpty {
            let hints = chunk.enumerated().compactMap { offset, cue -> String? in
                guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end),
                      let voice = Conversation.speaker(Conversation.current, from: start, to: end) else { return nil }
                let number = startNumber + offset
                sentVoiceHints[number] = voice
                return "\(number)=\(voice)"
            }
            if !hints.isEmpty {
                userContent = "Voice groups by line for pronouns and tone only. Never print group labels. " + hints.joined(separator: ", ") + "\n" + userContent
            }
        }
        #else
        let sentVoiceHints: [Int: Int] = [:]
        #endif
        if let block = lyrics?.block {
            userContent = LyricsTranslationContext.userContent(block: block, numberedLines: userContent)
        }

        let reply = try await sendModelMessage(
            settings: settings,
            system: Self.systemPrompt(
                targetLanguageDisplayName: context.targetLanguageDisplayName,
                sourceLanguageCode: context.sourceLanguage,
                advice: advice,
                hasLyricsReference: lyrics != nil,
                notes: notes
            ),
            userContent: userContent,
            maxTokens: 8000,
            context: context
        )
        if reply.reachedOutputLimit {
            let half = chunk.count / 2
            guard depth < 2, half >= 8 else {
                throw MoongateError.translateFailed(TranslatorL10n.outputLimitReached)
            }
            let mid = chunk.startIndex + half
            var merged = try await translateChunk(
                chunk[chunk.startIndex..<mid],
                startNumber: startNumber,
                context: context,
                advice: advice,
                lyrics: lyrics,
                notes: notes,
                depth: depth + 1
            )
            let second = try await translateChunk(
                chunk[mid..<chunk.endIndex],
                startNumber: startNumber + half,
                context: context,
                advice: advice,
                lyrics: lyrics,
                notes: notes,
                depth: depth + 1
            )
            merged.append(second)
            return merged
        }

        let map = Self.parseReply(
            reply.text,
            expectedRange: startNumber..<startNumber + chunk.count,
            referenceEchoes: lyrics?.echoKeys,
            sourceTexts: lyrics == nil ? [:] : Dictionary(uniqueKeysWithValues: chunk.enumerated().map {
                (startNumber + $0.offset, Self.flattened($0.element.text))
            }),
            alignedLines: lyrics?.alignedKeys ?? [:]
        )
        let missing = (startNumber..<startNumber + chunk.count)
            .filter { (map[$0] ?? "").isEmpty }
            .count
        if missing > 0 {
            let half = chunk.count / 2
            if depth < 2, half >= 8 {
                let mid = chunk.startIndex + half
                var merged = try await translateChunk(
                    chunk[chunk.startIndex..<mid],
                    startNumber: startNumber,
                    context: context,
                    advice: advice,
                    lyrics: lyrics,
                    notes: notes,
                    depth: depth + 1
                )
                let second = try await translateChunk(
                    chunk[mid..<chunk.endIndex],
                    startNumber: startNumber + half,
                    context: context,
                    advice: advice,
                    lyrics: lyrics,
                    notes: notes,
                    depth: depth + 1
                )
                merged.append(second)
                return merged
            }
            let repaired = try await repairMissingTranslations(
                chunk: chunk,
                startNumber: startNumber,
                currentMap: map,
                context: context,
                advice: advice,
                lyrics: lyrics,
                notes: notes
            )
            // The existing one-line repair prompt carries no voice hints.
            return ChunkTranslations(text: repaired, echoedVoiceHints: sentVoiceHints.filter {
                !(map[$0.key] ?? "").isEmpty
            })
        }
        return ChunkTranslations(text: map, echoedVoiceHints: sentVoiceHints)
    }

    private func repairMissingTranslations(
        chunk: ArraySlice<SubtitleCue>,
        startNumber: Int,
        currentMap: [Int: String],
        context: TranslationContext,
        advice: TranslationPromptAdvice?,
        lyrics: LyricsTranslationContext.ChunkReference? = nil,
        notes: TranslationPromptNotes? = nil
    ) async throws -> [Int: String] {
        var repaired = currentMap
        for (offset, cue) in chunk.enumerated() {
            if Task.isCancelled { throw MoongateError.cancelled }
            let number = startNumber + offset
            guard (repaired[number] ?? "").isEmpty else { continue }
            let original = Self.flattened(cue.text)
            var userContent = "\(number)|\(original)"
            if let block = lyrics?.block {
                userContent = LyricsTranslationContext.userContent(block: block, numberedLines: userContent)
            }
            let reply: ModelReply
            do {
                reply = try await sendModelMessage(
                    settings: settings,
                    system: Self.systemPrompt(
                        targetLanguageDisplayName: context.targetLanguageDisplayName,
                        sourceLanguageCode: context.sourceLanguage,
                        advice: advice,
                        hasLyricsReference: lyrics != nil,
                        // One line on its own: only what the video is and how it spells names.
                        notes: notes.map {
                            TranslationPromptNotes(videoTitle: $0.videoTitle, videoChannel: $0.videoChannel, names: $0.names)
                        }
                    ),
                    userContent: userContent,
                    maxTokens: 1200,
                    context: context
                )
            } catch {
                repaired[number] = original
                continue
            }
            let retryMap = Self.parseReply(
                reply.text,
                expectedRange: number..<number + 1,
                referenceEchoes: lyrics?.echoKeys,
                sourceTexts: [number: original],
                alignedLines: lyrics?.alignedKeys ?? [:]
            )
            let retryText = retryMap[number]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            repaired[number] = retryText.isEmpty ? original : retryText
        }
        return repaired
    }

    func makeTranslationPromptAdvice(
        cues: [SubtitleCue],
        context: TranslationContext,
        lyricsReference: AcceptedLyricsReference? = nil
    ) async throws -> TranslationPromptAdvice? {
        guard settings.smartTranslationPromptsEnabled, !settings.usesOnDeviceSubtitlePipeline else { return nil }
        let config = settings.effectiveSummaryConfig
        guard config.engine.canGenerateText else {
            throw MoongateError.translateFailed(TranslatorL10n.smartPromptNeedsSummaryModel)
        }
        let sample = Self.subtitleAnalysisSample(cues)
        let summarySettings = settings.applyingTranslationConfig(config)
        var userContent = """
        目标译文语言：\(context.targetLanguageDisplayName)
        """
        if let videoInfo = Self.plannerVideoInfo(context) {
            userContent += "\n" + videoInfo
        }
        userContent += """

        字幕内容分析样本：
        \(sample)
        """
        if let lyricsReference {
            userContent += "\n" + LyricsTranslationContext.plannerAppendix(for: lyricsReference)
        }
        let reply = try await sendModelMessage(
            settings: summarySettings,
            system: Self.subtitlePipelinePlanningSystemPrompt,
            userContent: userContent,
            maxTokens: 1500,
            context: context
        )
        guard let advice = Self.parseSubtitlePipelineAdvice(reply.text)?.translationAdvice
            ?? Self.parseTranslationPromptAdvice(reply.text) else {
            throw MoongateError.translateFailed(TranslatorL10n.smartAnalysisInvalid)
        }
        return advice
    }

    /// The video's title, channel and the start of its description, for the planner: how the
    /// names it lists in terms / characters are really spelled.
    static func plannerVideoInfo(_ context: TranslationContext) -> String? {
        var lines: [String] = []
        if let title = TranslationPromptNotes.info(context.videoTitle) { lines.append("视频标题：\(title)") }
        if let channel = TranslationPromptNotes.info(context.videoChannel) { lines.append("频道：\(channel)") }
        if let description = context.videoDescription?.trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
            let excerpt = description.count > plannerDescriptionLength
                ? String(description.prefix(plannerDescriptionLength)) + "…"
                : description
            lines.append("视频简介（节选）：\n\(excerpt)")
        }
        guard !lines.isEmpty else { return nil }
        return "视频信息（人名、团体名、作品名的写法以这里为准；识别稿常写成同音的假名或汉字）：\n" + lines.joined(separator: "\n")
    }

    private static let plannerDescriptionLength = 600

    private static var translationPresetPlanningHints: String {
        TranslationPromptPreset.allCases
            .map { "- \($0.rawValue)：\($0.profile.planningHint)" }
            .joined(separator: "\n")
    }

    private static func localASRLyricsFallbackAdvice(
        fileName: String,
        cues: [SubtitleCue],
        context: TranslationContext
    ) -> TranslationPromptAdvice? {
        guard looksLikeLocalASRLyrics(fileName: fileName, cues: cues, context: context) else { return nil }
        let stem = subtitleOutputStem(fileName)
            .replacingOccurrences(of: ".local-asr.", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = stem.isEmpty ? "歌曲歌词" : "\(stem) 的歌曲歌词"
        return TranslationPromptAdvice(
            summary: summary,
            context: "本地 ASR 识别的 MV、歌曲或歌词字幕；按歌词行、乐句和副歌重复来理解。",
            preset: .songLyrics
        )
    }

    private static func shouldRetrySourceLanguageLeakage(
        _ verdict: TranslationOutputQualityGate.Verdict,
        context: TranslationContext
    ) -> Bool {
        guard !verdict.usable,
              verdict.reasons.contains(.sourceLanguageLeakage),
              TranslationLanguage.normalizedScript(context.targetLanguage).hasPrefix("zh") else {
            return false
        }
        return !TranslationLanguage.normalizedScript(context.sourceLanguage ?? "").isEmpty
    }

    private static func sourceLeakageRetryAdvice(
        base: TranslationPromptAdvice?,
        context: TranslationContext
    ) -> TranslationPromptAdvice {
        let note = "上一次输出仍保留了较多源语言整句或大片段。请把完整句子翻成\(context.targetLanguageDisplayName)；品牌名、产品名、模型名、UI、API、ChatGPT 等短术语可以保留原文，但不能整句照抄源字幕。"
        if let base {
            return TranslationPromptAdvice(
                summary: base.summary.isEmpty ? "重试翻译" : base.summary,
                context: base.context,
                terms: base.terms,
                preset: base.preset,
                sourceLanguageCode: base.sourceLanguageCode,
                characters: base.characters,
                translationNotes: base.translationNotes + [note]
            )
        }
        return TranslationPromptAdvice(
            summary: "重试翻译",
            context: "上一轮翻译质量检查发现仍有源语言整句残留。",
            preset: .general,
            sourceLanguageCode: context.sourceLanguage ?? "unknown",
            translationNotes: [note]
        )
    }

    static func looksLikeLocalASRLyrics(fileName: String, cues: [SubtitleCue], context: TranslationContext) -> Bool {
        // The profile the cues were planned with, when the pipeline knows it: detecting again from
        // the written cues reads a shape the profile itself produced (a talk timed for speech
        // can read as lyrics). Otherwise the same detector the ASR planner uses.
        let profile = context.sourceTimingProfile.flatMap(SubtitleTimingProfile.init(rawValue:))
            ?? SubtitleTimingProfileDetector.detect(fileName: fileName, cues: cues)
        return profile == .lyrics || profile == .japaneseLyrics
    }

    private func sendModelMessage(
        settings: AppSettings,
        system: String?,
        userContent: String,
        maxTokens: Int,
        context: TranslationContext
    ) async throws -> ModelReply {
        do {
            return try await modelSender(settings, system, userContent, maxTokens, context)
        } catch {
            guard !Task.isCancelled, Self.isTransientModelSendError(error) else { throw error }
            return try await modelSender(settings, system, userContent, maxTokens, context)
        }
    }

    private static func isTransientModelSendError(_ error: Error) -> Bool {
        if error is URLError { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
    }

    private static func subtitleAnalysisSample(_ cues: [SubtitleCue]) -> String {
        let text = cues.prefix(120)
            .map { flattened($0.text) }
            .joined(separator: "\n")
        if text.count > 6000 {
            return String(text.prefix(6000)) + TranslatorL10n.truncatedMarker
        }
        return text
    }

    private func translateAppleTranslationChunk(
        _ chunk: ArraySlice<SubtitleCue>,
        startNumber: Int,
        context: TranslationContext
    ) async throws -> [Int: String] {
        let segments = chunk.enumerated().map { offset, cue in
            AppleTranslationSegment(
                number: startNumber + offset,
                text: Self.flattened(cue.text)
            )
        }
        let map = try await appleTranslationExecutor.translate(AppleTranslationBatchRequest(
            engine: settings.translationEngine,
            context: context,
            segments: segments
        ))
        let missing = (startNumber..<startNumber + chunk.count)
            .filter { (map[$0] ?? "").isEmpty }
            .count
        if missing > 0 {
            throw MoongateError.translateFailed(TranslatorL10n.missingTranslatedLine)
        }
        return map
    }

    /// 字幕条内部换行折叠成一行发给模型。用空格连接（旧版用 " / " 会被模型原样抄进译文，
    /// 出现「可你要真想玩 / 《马力欧赛车 世界》」这种把分隔符当正文的脏输出）。
    static func flattened(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// 清洗单行译文：去掉模型偶尔自加的行首对话破折号（原文并无），并兜底去掉残留的 " / " 分隔符。
    static func sanitizeTranslation(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespaces)
        // 行首对话破折号（"- " / "– " / "— "）：原文没有时模型有时会自加，去掉。
        while let first = t.first, first == "-" || first == "–" || first == "—" {
            t.removeFirst()
            t = t.trimmingCharacters(in: .whitespaces)
        }
        // 兜底：把残留的 " / " 折叠分隔符还原成自然停顿（正常译文不会出现）。
        t = t.replacingOccurrences(of: " / ", with: "，")
        t = Self.removingChineseTerminalPeriod(t)
        return t.trimmingCharacters(in: .whitespaces)
    }

    private static let echoedVoicePrefix = try? NSRegularExpression(
        pattern: #"^(?:(?:speaker|voice[ \t]+group)[ \t]+|(?:说话人|說話人)[ \t]*)([0-3])[ \t]*[:：][ \t]*"#,
        options: [.caseInsensitive]
    )
    private static let possibleLiteralVoiceContext = try? NSRegularExpression(
        pattern: #"[:："`<>«»“”‘「」『』《》\[\]{}()\\|=_\p{N}\r\n]|(?<!\p{L})['’]|['’](?!\p{L})|\b(?:speaker|voice|group|participant|narrator|channel|input|output|one|two|three|zero)\b|说话人|說話人|发言人|發言人|声道|聲道|話者|話し手|発言者|화자|발언자|第[零〇一二三两兩]|[零〇一二三两兩][号號]"#,
        options: [.caseInsensitive]
    )

    /// Nil means keep the reply. Empty means an exact, corroborated metadata-only line:
    /// display the original as a fallback, not an empty or invented translation.
    static func spokenTextWithoutEchoedVoiceHint(_ text: String, group: Int, original: String) -> String? {
        let textRange = NSRange(text.startIndex..., in: text)
        guard let prefix = echoedVoicePrefix?.firstMatch(in: text, range: textRange),
              let number = Range(prefix.range(at: 1), in: text), Int(text[number]) == group,
              let matched = Range(prefix.range, in: text),
              let literal = possibleLiteralVoiceContext,
              literal.firstMatch(in: original, range: NSRange(original.startIndex..., in: original)) == nil,
              original.contains(where: \.isLetter) else { return nil }
        let speech = String(text[matched.upperBound...]).trimmingCharacters(in: .whitespaces)
        // Do not alter marked-up content, signed/numbered values, or nested prefixes.
        guard speech.isEmpty || (speech.first?.isLetter == true
            && echoedVoicePrefix?.firstMatch(in: speech, range: NSRange(speech.startIndex..., in: speech)) == nil)
        else { return nil }
        return speech
    }

    private static func removingChineseTerminalPeriod(_ text: String) -> String {
        var chars = Array(text.trimmingCharacters(in: .whitespaces))
        let trailingClosers: Set<Character> = ["\"", "'", "”", "’", ")", "）", "」", "』", "]", "】"]
        var closing: [Character] = []
        while let last = chars.last, trailingClosers.contains(last) {
            closing.insert(chars.removeLast(), at: 0)
        }
        if chars.last == "。" {
            chars.removeLast()
        }
        return String(chars + closing)
    }

    /// 把模型回复按行解析为 [编号: 译文]；不合规的行忽略。
    ///
    /// - Parameters:
    ///   - expectedRange: numbers outside it (the model numbering something else) are ignored.
    ///   - referenceEchoes: with reference lyrics, the reference lines as echo keys. A
    ///     numbered line that only repeats one of them is not a translation, unless it is
    ///     that cue's own text (a name or an English line kept as it is). The first line
    ///     of a number wins, except that a real translation replaces a line that only
    ///     repeats the cue's own text. Without echo keys the last line wins, as before.
    ///   - sourceTexts: by number, the cue texts sent (only read with `referenceEchoes`).
    ///   - alignedLines: by number, the echo keys of the lyric lines that cue sits on, when
    ///     the translation stays in the lyrics' language; such a line counts as the cue's
    ///     own text (only read with `referenceEchoes`).
    static func parseReply(
        _ reply: String,
        expectedRange: Range<Int>? = nil,
        referenceEchoes: Set<String>? = nil,
        sourceTexts: [Int: String] = [:],
        alignedLines: [Int: Set<String>] = [:]
    ) -> [Int: String] {
        var map: [Int: String] = [:]
        // Numbers whose kept line is only the cue's own text.
        var keptOwnText = Set<Int>()
        for line in reply.split(whereSeparator: \.isNewline) {
            guard let separator = line.firstIndex(of: "|") else { continue }
            guard let number = Int(line[..<separator].trimmingCharacters(in: .whitespaces)) else { continue }
            if let expectedRange, !expectedRange.contains(number) { continue }
            let text = String(line[line.index(after: separator)...])
                .trimmingCharacters(in: .whitespaces)
            if let referenceEchoes {
                let key = LyricsTranslationContext.echoKey(text)
                let isOwnText = sourceTexts[number].map(LyricsTranslationContext.echoKey) == key
                    || alignedLines[number]?.contains(key) == true
                if referenceEchoes.contains(key), !isOwnText { continue }
                if let kept = map[number] {
                    // An empty line, or only the cue's own text, gives way to a real line.
                    guard !text.isEmpty, kept.isEmpty || (keptOwnText.contains(number) && !isOwnText) else { continue }
                }
                if isOwnText { keptOwnText.insert(number) } else { keptOwnText.remove(number) }
            }
            map[number] = text
        }
        return map
    }

    // MARK: - ASR 字幕重分段（resegment for readability）
    // 逐字、无标点的自动字幕每条只是一个时间窗口里的碎词，读起来割裂。
    // 把整段转写发给模型断句，再把断好的句子「严格对齐」回原始 token 序列，
    // 用每个 token 所在原 cue 的本地时间线性插值，重建带正确时间轴的整句字幕。
    // 对齐失败（模型擅自改词/漏词）时原样返回输入，绝不产出错位时间轴。
    // 与 Windows SrtTools/ConfiguredTranslator 的 ResegmentForReadability 同构。

    private static let resegmentChunkCues = 25        // 单次请求最多原始 cue 数（在 cue 边界切块）
    /// 非歌词断句也要逐字保留：识别稿常有同音错写、口吃重复和切在词中间的碎片，模型一「纠正」，
    /// 这一块就对不齐、退回原来的碎句（歌词的断句指引里已有同样的要求）。
    static let verbatimSegmentationRule = "务必逐字保留原文的每一个字（假名、汉字、字母和数字都不能改），只能添加标点和断行；即使看到疑似错字、同音错写、口吃重复或被切开的半个词，也照原样保留，不要纠正、补字或删字（一旦改字，这一段的重新断行会因对不齐被放弃，反而退回更碎的断行）。"
    private static let resegmentMaxSegmentSeconds = 6.0 // 单条安全时长上限：超过且 token 足够多才再切
    private static let resegmentMinSplitTokens = 6      // 只有 token 数达到此值的段才按时长再切
    private static let resegmentMinSegmentSeconds = 3.0 // 合并判据：时长 < 此秒数
    private static let resegmentMinMergeTokens = 3      // 且 token < 此值，才算碎句并入前段
    private static let japaneseLyricDuplicateMinCharacters = 6
    private static let japaneseLyricDuplicateMinOverlap = 0.72

    /// 归一化单个 token 用于对齐比较：小写 + 去掉首尾标点（保留内部，如 well-known）。
    private static func normalizeAlignToken(_ raw: String) -> String {
        let lower = raw.lowercased()
        let chars = Array(lower)
        var start = 0, end = chars.count
        while start < end, !chars[start].isLetter, !chars[start].isNumber { start += 1 }
        while end > start, !chars[end - 1].isLetter, !chars[end - 1].isNumber { end -= 1 }
        return String(chars[start..<end])
    }

    /// 把文本拆成「词 token」：按空白切分后丢弃归一化后为空的纯标点 token。
    private static func alignTokens(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !normalizeAlignToken($0).isEmpty }
    }

    /// 单个字符是否属于 CJK（汉字/假名/谚文）——这类语言词间无空格。
    static func isCJKScalar(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { s in
            (0x3040...0x30FF).contains(s.value) ||   // 平假名 + 片假名
            (0x3400...0x4DBF).contains(s.value) ||   // CJK 扩展 A
            (0x4E00...0x9FFF).contains(s.value) ||   // CJK 基本汉字
            (0xAC00...0xD7A3).contains(s.value) ||   // 谚文音节
            (0xF900...0xFAFF).contains(s.value) ||   // CJK 兼容汉字
            (0x20000...0x2FA1F).contains(s.value)    // CJK 扩展 B+
        }
    }

    /// 判定字幕是否以 CJK（中日韩，词间无空格）为主，决定重分段按「字符」还是按「词」对齐。
    /// 无空格语言里整条字幕只算一个 token，按词对齐必然失败而整体回退；改为逐字符对齐才生效。
    static func isCJKHeavy(_ cues: [SubtitleCue]) -> Bool {
        var cjk = 0, total = 0
        for cue in cues {
            for ch in flattened(cue.text) where !ch.isWhitespace {
                total += 1
                if isCJKScalar(ch) { cjk += 1 }
            }
        }
        guard total > 0 else { return false }
        return Double(cjk) / Double(total) >= 0.5
    }

    /// 对齐单元：CJK 逐字符（丢弃空白与纯标点），其它语言按空白切词。
    /// CJK 模式下「token」= 单个字符，下游 build/merge/split/插值机制全部按字符粒度复用。
    private static func alignmentUnits(_ text: String, cjk: Bool) -> [String] {
        guard cjk else { return alignTokens(text) }
        return text.compactMap { ch in
            ch.isWhitespace ? nil : (normalizeAlignToken(String(ch)).isEmpty ? nil : String(ch))
        }
    }

    private static func containsSuspiciousJapaneseLyricInternalDuplicateNoise(_ text: String) -> Bool {
        let normalizedSeparators = text
            .replacingOccurrences(of: "，", with: "、")
            .replacingOccurrences(of: ",", with: "、")
        let parts = normalizedSeparators
            .split(separator: "、", omittingEmptySubsequences: false)
            .map(String.init)
        guard parts.count >= 2 else { return false }
        var previous: [String] = []
        for part in parts {
            let normalized = normalizedJapaneseLyricDuplicateText(part)
            if isApproximateJapaneseLyricDuplicateSegment(normalized, previous: previous) {
                return true
            }
            if !normalized.isEmpty { previous.append(normalized) }
        }
        return false
    }

    private static func normalizedJapaneseLyricDuplicateText(_ text: String) -> String {
        String(text.filter { isCJKScalar($0) })
    }

    private static func isApproximateJapaneseLyricDuplicateSegment(
        _ candidate: String,
        previous: [String]
    ) -> Bool {
        guard candidate.count >= japaneseLyricDuplicateMinCharacters else { return false }
        for original in previous.suffix(3) {
            guard original.count >= japaneseLyricDuplicateMinCharacters,
                  original != candidate else { continue }
            let smaller = min(original.count, candidate.count)
            let larger = max(original.count, candidate.count)
            guard Double(smaller) / Double(larger) >= 0.55 else { continue }
            if japaneseCharacterOverlapRatio(original, candidate) >= japaneseLyricDuplicateMinOverlap {
                return true
            }
        }
        return false
    }

    private static func japaneseCharacterOverlapRatio(_ lhs: String, _ rhs: String) -> Double {
        let lhsChars = Array(lhs)
        let rhsChars = Array(rhs)
        let denominator = min(lhsChars.count, rhsChars.count)
        guard denominator > 0 else { return 0 }
        var counts: [Character: Int] = [:]
        for ch in lhsChars {
            counts[ch, default: 0] += 1
        }
        var overlap = 0
        for ch in rhsChars {
            let count = counts[ch, default: 0]
            guard count > 0 else { continue }
            overlap += 1
            counts[ch] = count - 1
        }
        return Double(overlap) / Double(denominator)
    }

    /// ASR 判定：像逐字无标点的自动字幕才重分段，尽量避免误伤正常字幕/歌词。
    /// 需同时满足：(1) cue 数足够多；(2) 带句末标点的 cue 比例很低；
    /// (3) 平均时长偏短（碎句特征）；(4) 整体几乎没有换行（ASR 每条单行碎词）。
    static func looksLikeAutoCaption(_ cues: [SubtitleCue]) -> Bool {
        guard cues.count >= 8 else { return false }
        let enders: Set<Character> = [".", "!", "?", "。", "！", "？"]
        let closers: Set<Character> = ["\"", "'", "”", "’", ")", "）", "」", "』", "]", "】"]
        func endsWithPunct(_ text: String) -> Bool {
            var chars = Array(text)
            while let last = chars.last, closers.contains(last) || last == " " { chars.removeLast() }
            guard let last = chars.last else { return false }
            return enders.contains(last)
        }
        let punctuated = cues.filter { endsWithPunct($0.text) }.count
        guard Double(punctuated) / Double(cues.count) < 0.15 else { return false }

        // 平均时长：ASR 碎句通常每条很短；过长（≥6s/条）更像已成句的正常字幕。
        var totalDuration = 0.0
        var measured = 0
        for cue in cues {
            guard let s = srtTimeToSeconds(cue.start), let e = srtTimeToSeconds(cue.end), e > s else { continue }
            totalDuration += e - s
            measured += 1
        }
        let avgDuration = measured > 0 ? totalDuration / Double(measured) : 0
        guard measured == 0 || avgDuration < 6.0 else { return false }

        // 多行比例：ASR 自动字幕基本每条单行；若大量条目本身就是多行排版，更像人工字幕。
        let multiline = cues.filter { $0.text.contains("\n") }.count
        let multilineRatio = Double(multiline) / Double(cues.count)
        guard multilineRatio < 0.5 || (cues.count >= 20 && avgDuration < 2.5) else { return false }
        return true
    }

    private static func shouldResegmentLocalASR(
        fileName: String,
        cues: [SubtitleCue],
        advice: TranslationPromptAdvice?,
        context: TranslationContext
    ) -> Bool {
        guard !cues.isEmpty else { return false }
        if advice?.preset == .songLyrics {
            return true
        }
        if advice == nil, looksLikeLocalASRLyrics(fileName: fileName, cues: cues, context: context) {
            return true
        }
        return looksLikeAutoCaption(cues)
    }
}

@available(*, deprecated, renamed: "ConfiguredTranslator")
public typealias AnthropicTranslator = ConfiguredTranslator

// MARK: - ASR 字幕重分段实现（与 Windows 同构）
extension ConfiguredTranslator {
    /// 展平后的单个 token：归一化文本 + 所属原 cue 索引 + 在该 cue 内的位置（用于本地时间插值）。
    fileprivate struct FlatToken {
        let norm: String
        let cueIndex: Int
        let posInCue: Int
        let cueTokenCount: Int
    }

    /// 把一段（连续若干原 cue）展平为带定位信息的 token 序列。
    /// CJK 模式下 token = 单个字符，posInCue/cueTokenCount 据此变为字符粒度，时间插值更细。
    fileprivate static func flattenCueTokens(_ cues: [SubtitleCue], start: Int, count: Int, cjk: Bool) -> [FlatToken] {
        var flat: [FlatToken] = []
        for c in start..<(start + count) {
            let tokens = alignmentUnits(flattened(cues[c].text), cjk: cjk)
            for (i, tok) in tokens.enumerated() {
                flat.append(FlatToken(norm: normalizeAlignToken(tok), cueIndex: c,
                                      posInCue: i, cueTokenCount: tokens.count))
            }
        }
        return flat
    }

    /// 一个 token 的「时间点」：用它所在原 cue 的本地时间线性插值。
    /// edge=false 取 token 起点（pos/count），edge=true 取 token 终点（(pos+1)/count）。
    fileprivate static func tokenTime(_ cues: [SubtitleCue], _ token: FlatToken, edge: Bool) -> Double {
        let cue = cues[token.cueIndex]
        let s = srtTimeToSeconds(cue.start) ?? 0
        let e = srtTimeToSeconds(cue.end) ?? s
        if token.cueTokenCount <= 0 || e <= s { return edge ? e : s }
        let frac = Double(edge ? token.posInCue + 1 : token.posInCue) / Double(token.cueTokenCount)
        return s + (e - s) * frac
    }

    /// 把一块原 cue 的转写文本发给模型断句，返回模型给出的句子列表（按编号排序）。
    /// 命中输出上限时把这块的 cue 数减半递归重试；单条仍截断则用原文兜底。
    fileprivate func segmentChunk(
        _ cues: [SubtitleCue],
        start: Int,
        count: Int,
        context: TranslationContext,
        preset: TranslationPromptPreset
    ) async throws -> [String] {
        if Task.isCancelled { throw MoongateError.cancelled }
        let transcript = (start..<(start + count))
            .map { Self.flattened(cues[$0].text) }
            .joined(separator: " ")
        let instruction = preset.profile.segmentationGuidance + (preset == .songLyrics ? "" : Self.verbatimSegmentationRule)
        let system = """
        \(instruction)
        待断句文本：
        \(transcript)
        """
        let reply = try await sendModelMessage(
            settings: settings, system: system, userContent: transcript,
            maxTokens: 4000, context: context)
        if reply.reachedOutputLimit {
            if count <= 1 { return [Self.flattened(cues[start].text)] }
            let half = count / 2
            let first = try await segmentChunk(cues, start: start, count: half, context: context, preset: preset)
            let second = try await segmentChunk(
                cues,
                start: start + half,
                count: count - half,
                context: context,
                preset: preset
            )
            return first + second
        }
        let map = Self.parseReply(reply.text)
        let sentences = map.sorted { $0.key < $1.key }
            .map { $0.value.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return sentences.isEmpty ? [transcript] : sentences
    }
}

extension ConfiguredTranslator {
    /// 重分段中间结果：一段连续 token 的起止秒 + 文本。
    fileprivate final class Segment {
        var startSec: Double
        var endSec: Double
        var tokenStart: Int   // 在 flat 序列中的起始索引（含）
        var tokenEnd: Int     // 结束索引（不含）
        var text: String
        var fixedConditional: MandarinConditionalWindow?
        init(startSec: Double, endSec: Double, tokenStart: Int, tokenEnd: Int, text: String) {
            self.startSec = startSec; self.endSec = endSec
            self.tokenStart = tokenStart; self.tokenEnd = tokenEnd; self.text = text
        }
    }

    fileprivate struct MandarinConditionalWindow: Hashable {
        let start: String
        let end: String
        let text: String

        init(_ cue: SubtitleCue) {
            start = cue.start
            end = cue.end
            text = cue.text
        }
    }

    private static func bareMandarinConditional(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespaces)
        if let mark = value.last, "，,".contains(mark) {
            value = String(value.dropLast())
        }
        return value == "如果" || value == "假如" ? value : nil
    }

    static func admitsMandarinConditionalSourceLanguage(_ sourceLanguage: String?) -> Bool {
        guard let language = sourceLanguage?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "_", with: "-") else { return false }
        // Match the app's exact generic Chinese and Mandarin identifiers. Broad
        // normalization also folds explicit extlangs such as zh-yue into zh-Hans.
        return ["zh", "cmn", "zh-hans", "zh-hant", "zh-cn", "zh-sg", "zh-tw", "zh-hk", "zh-mo"].contains(language)
    }

    private static func recordedMandarinConditionals(
        _ parsed: [SubtitleCue], sourceLanguage: String?
    ) -> Set<MandarinConditionalWindow> {
        guard admitsMandarinConditionalSourceLanguage(sourceLanguage) else { return [] }
        let times = parsed.compactMap { cue -> (Double, Double)? in
            guard let start = srtTimeToSeconds(cue.start), let end = srtTimeToSeconds(cue.end),
                  start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
            return (start, end)
        }
        // An overlapping or out-of-order SRT is not evidence for a separate recorded window.
        guard times.count == parsed.count,
              zip(times, times.dropFirst()).allSatisfy({ $0.0.1 <= $0.1.0 }) else { return [] }
        return Set(parsed.compactMap { cue in
            guard bareMandarinConditional(String(cue.text.prefix(2))) != nil else { return nil }
            return MandarinConditionalWindow(cue)
        })
    }

    /// ASR 字幕重分段：把逐字无标点的自动字幕重新断成完整句子，保留原始时间轴。
    /// 对齐失败（模型改词/漏词）时原样返回输入，绝不产出错位时间轴。
    func resegmentForReadability(
        _ cues: [SubtitleCue],
        context: TranslationContext,
        preset: TranslationPromptPreset = .general
    ) async throws -> [SubtitleCue] {
        let result = try await resegmentCuesForReadability(
            cues, context: context, preset: preset, recordedConditionals: []
        )
        return result.cues
    }

    private func resegmentCuesForReadability(
        _ cues: [SubtitleCue],
        context: TranslationContext,
        preset: TranslationPromptPreset,
        recordedConditionals: Set<MandarinConditionalWindow>
    ) async throws -> (cues: [SubtitleCue], fixedConditionals: Set<MandarinConditionalWindow>) {
        guard !cues.isEmpty else { return ([], []) }

        // 1) 在 cue 边界分块请求断句，拼出全部句子。最多 3 块在途并行（此前为串行，是
        //    Whisper/ASR 字幕翻译慢的主因——整段额外断句 LLM 往返一个接一个），结果按块序回拼。
        var chunkRanges: [(index: Int, start: Int, count: Int)] = []
        do {
            var start = 0
            var index = 0
            while start < cues.count {
                let count = min(Self.resegmentChunkCues, cues.count - start)
                chunkRanges.append((index, start, count))
                start += count
                index += 1
            }
        }
        var chunkSentences: [Int: [String]] = [:]
        let maxInFlight = 3
        try await withThrowingTaskGroup(of: (Int, [String]).self) { group in
            var nextChunk = 0
            func scheduleNext() async throws {
                guard nextChunk < chunkRanges.count else { return }
                if Task.isCancelled { throw MoongateError.cancelled }
                let chunk = chunkRanges[nextChunk]
                nextChunk += 1
                group.addTask {
                    (
                        chunk.index,
                        try await self.segmentChunk(
                            cues,
                            start: chunk.start,
                            count: chunk.count,
                            context: context,
                            preset: preset
                        )
                    )
                }
            }
            for _ in 0..<min(maxInFlight, chunkRanges.count) {
                try await scheduleNext()
            }
            while let (index, parts) = try await group.next() {
                chunkSentences[index] = parts
                try await scheduleNext()
            }
        }
        var sentences: [String] = []
        for index in 0..<chunkRanges.count {
            sentences += chunkSentences[index] ?? []
        }
        if preset == .songLyrics,
           Self.containsSuspiciousJapaneseLyricInternalDuplicateNoise(sentences.joined(separator: "、")) {
            Self.resegmentLog("歌词断句疑似包含 cue 内乱码重复，保留原 \(cues.count) 条字幕")
            return (cues, [])
        }

        // 2) 逐块对齐：每块的句子只和这一块原 cue 的 token 比，对得上的块重分段，对不上的块
        //    原样保留这几条原 cue。块本来就在 cue 边界切开，两种块首尾相接不会错位。
        //    此前是整段视频一起对齐：一次请求里模型改了一个字（纠正同音字、删口吃），几十次
        //    请求的结果全部作废，长视频的重分段几乎从不生效，翻译拿到的仍是切在词中间的碎句。
        //    CJK（中日韩，词间无空格）按字符对齐；其它语言按空白切词——否则无空格语言整条
        //    只算一个 token，模型重新断句后必然对不上而整体回退。
        let cjk = Self.isCJKHeavy(cues)
        var result: [SubtitleCue] = []
        var fixedConditionals: Set<MandarinConditionalWindow> = []
        var resegmentedChunks = 0
        for chunk in chunkRanges {
            let original = Array(cues[chunk.start..<(chunk.start + chunk.count)])
            guard let rebuilt = Self.alignedChunk(
                cues, start: chunk.start, count: chunk.count,
                sentences: chunkSentences[chunk.index] ?? [], cjk: cjk,
                recordedConditionals: preset == .songLyrics ? [] : recordedConditionals
            ) else {
                result += original
                continue
            }
            resegmentedChunks += 1
            result += rebuilt.cues
            fixedConditionals.formUnion(rebuilt.fixedConditionals)
        }
        guard resegmentedChunks > 0 else {
            Self.resegmentLog("对齐失败（\(chunkRanges.count) 块都对不上），保留原 \(cues.count) 条字幕")
            return (cues, [])
        }
        // 重排 index；块与块相接处时间保持单调（结束不晚于下一条开始）。
        for position in result.indices {
            var end = result[position].end
            if position + 1 < result.count,
               let endSeconds = srtTimeToSeconds(end),
               let nextStart = srtTimeToSeconds(result[position + 1].start),
               endSeconds > nextStart {
                end = result[position + 1].start
            }
            result[position] = SubtitleCue(
                index: position + 1,
                start: result[position].start,
                end: end,
                text: result[position].text,
                sourceFragments: result[position].sourceFragments
            )
        }
        Self.resegmentLog("生效：\(resegmentedChunks)/\(chunkRanges.count) 块，\(cues.count) 条 → \(result.count) 条整句")
        return (result, fixedConditionals)
    }

    /// One chunk's sentences, aligned token for token with the chunk's own cues and cut into
    /// timed segments; nil when they do not align (the model changed, added or dropped a word).
    fileprivate static func alignedChunk(
        _ cues: [SubtitleCue],
        start: Int,
        count: Int,
        sentences: [String],
        cjk: Bool,
        recordedConditionals: Set<MandarinConditionalWindow>
    ) -> (cues: [SubtitleCue], fixedConditionals: Set<MandarinConditionalWindow>)? {
        let flat = flattenCueTokens(cues, start: start, count: count, cjk: cjk)
        var sentenceTokenCounts: [Int] = []
        var alignedNorms: [String] = []
        for sentence in sentences {
            let toks = alignmentUnits(sentence, cjk: cjk)
            sentenceTokenCounts.append(toks.count)
            alignedNorms += toks.map(normalizeAlignToken)
        }
        // 对齐校验：句子拼接后的 token 必须与这一块原 token 序列逐一一致。
        guard !flat.isEmpty else { return nil }
        if alignedNorms.count != flat.count || zip(alignedNorms, flat).contains(where: { $0 != $1.norm }) {
            // 有空格的语言里，模型常顺手删口吃（"I I think"）或并词（"open AI" → "OpenAI"），
            // 一处就让整块退回自动字幕按时间窗切的碎句，下一句的句头挂在上一行末尾。改动很少时
            // 按最长公共子序列把每句的切点落回原 token，时间仍只取原 token 的时间。
            guard !cjk,
                  let counts = tolerantSentenceCounts(flat: flat, sentenceNorms: sentences.map { alignmentUnits($0, cjk: false).map(normalizeAlignToken) }) else {
                resegmentLog("第 \(start + 1)–\(start + count) 条对齐失败（原 \(flat.count) token vs 模型 \(alignedNorms.count) token），这几条保留原样")
                return nil
            }
            resegmentLog("第 \(start + 1)–\(start + count) 条模型改了少量词，按容错对齐重分段")
            let segments = buildSegments(cues, flat: flat, sentences: sentences, counts: counts)
            return (finalizeSegments(cues, flat: flat, segments: segments), [])
        }
        // 3) 切段 → 4) 合并/拆分/重排。
        var segments = buildSegments(cues, flat: flat, sentences: sentences, counts: sentenceTokenCounts)
        if cjk, !recordedConditionals.isEmpty {
            segments = restoreRecordedMandarinConditionals(cues, flat: flat, segments: segments, recorded: recordedConditionals)
        }
        let fixed = Set(segments.compactMap(\.fixedConditional))
        return (finalizeSegments(cues, flat: flat, segments: segments), fixed)
    }

    /// At most this share of a chunk's words may differ between the model's sentences and
    /// the cues (a removed stutter, two words joined) for its sentence cuts still to be used.
    static let resegmentTolerance = 0.1

    /// How many of the chunk's own tokens each sentence covers, when the model changed only
    /// a few words: the sentences are matched to the tokens by their longest common
    /// subsequence, and each cut falls where the matched words say. Nil when more than
    /// `resegmentTolerance` of either side is unmatched, or a sentence would get no token.
    fileprivate static func tolerantSentenceCounts(flat: [FlatToken], sentenceNorms: [[String]]) -> [Int]? {
        let original = flat.map(\.norm)
        var model: [String] = []
        var sentenceOf: [Int] = []
        for (s, norms) in sentenceNorms.enumerated() {
            model += norms
            sentenceOf += Array(repeating: s, count: norms.count)
        }
        let n = original.count, m = model.count
        guard n > 0, m > 0 else { return nil }
        // LCS table, then the matched pairs walked from the start.
        var table = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = original[i] == model[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        let matched = table[0][0]
        guard Double(n - matched) <= Double(n) * resegmentTolerance,
              Double(m - matched) <= Double(m) * resegmentTolerance else { return nil }
        var pairs: [(orig: Int, model: Int)] = []
        var i = 0, j = 0
        while i < n, j < m {
            if original[i] == model[j] {
                pairs.append((i, j)); i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        let count = sentenceNorms.count
        var first = Array<Int?>(repeating: nil, count: count)
        var last = Array<Int?>(repeating: nil, count: count)
        // Unmatched model words at a sentence's end and at its start, to share the gap.
        for pair in pairs {
            let s = sentenceOf[pair.model]
            if first[s] == nil { first[s] = pair.orig }
            last[s] = pair.orig
        }
        // Every sentence needs a word of its own to place it.
        for s in 0..<count where !sentenceNorms[s].isEmpty {
            guard first[s] != nil else { return nil }
        }
        let placed = (0..<count).filter { !sentenceNorms[$0].isEmpty }
        var cuts: [Int] = [0]
        for (k, s) in placed.enumerated().dropLast() {
            let next = placed[k + 1]
            guard let lastHere = last[s], let firstNext = first[next], firstNext > lastHere else { return nil }
            // The unmatched words between the two go to the side whose model words were
            // unmatched there: "open AI" written "OpenAI" at a sentence's head stays with it.
            let gap = firstNext - lastHere - 1
            let modelEnd = sentenceOf.lastIndex(of: s)!
            let modelStart = sentenceOf.firstIndex(of: next)!
            let lastMatchedModel = pairs.last { $0.orig == lastHere }!.model
            let firstMatchedModel = pairs.first { $0.orig == firstNext }!.model
            let tail = modelEnd - lastMatchedModel
            let head = firstMatchedModel - modelStart
            let share = tail + head == 0 ? gap : Int((Double(gap) * Double(tail) / Double(tail + head)).rounded())
            cuts.append(lastHere + 1 + share)
        }
        cuts.append(n)
        var counts = Array(repeating: 0, count: count)
        for (k, s) in placed.enumerated() {
            let size = cuts[k + 1] - cuts[k]
            guard size > 0 else { return nil }
            counts[s] = size
        }
        return counts
    }

    /// 重分段诊断日志：写 stderr，便于排查「是否生效 / 为何回退」。与 Engine 的 stderr 诊断风格一致。
    fileprivate static func resegmentLog(_ message: String) {
        FileHandle.standardError.write(Data("[resegment] \(message)\n".utf8))
    }
}

extension ConfiguredTranslator {
    /// 按每句覆盖的 token 范围，用 token 所在原 cue 的本地时间插值，切出带时间的段。
    fileprivate static func buildSegments(_ cues: [SubtitleCue], flat: [FlatToken],
                                          sentences: [String], counts: [Int]) -> [Segment] {
        var segments: [Segment] = []
        var cursor = 0
        for (s, sentence) in sentences.enumerated() {
            let tokenCount = counts[s]
            if tokenCount == 0 { continue }
            let tokenStart = cursor
            let tokenEnd = cursor + tokenCount
            cursor = tokenEnd
            segments.append(Segment(
                startSec: tokenTime(cues, flat[tokenStart], edge: false),
                endSec: tokenTime(cues, flat[tokenEnd - 1], edge: true),
                tokenStart: tokenStart, tokenEnd: tokenEnd,
                text: sentence.trimmingCharacters(in: .whitespaces)))
        }
        return segments
    }

    /// Restore one exact on-disk SRT window, never join across two source cues or
    /// reinterpret an explicit sentence/turn boundary. No timing is inferred from letters.
    fileprivate static func restoreRecordedMandarinConditionals(
        _ cues: [SubtitleCue], flat: [FlatToken], segments: [Segment],
        recorded: Set<MandarinConditionalWindow>
    ) -> [Segment] {
        var result: [Segment] = []
        var i = 0
        while i < segments.count {
            let segment = segments[i]
            defer { i += 1 }
            guard let head = bareMandarinConditional(segment.text),
                  segment.tokenEnd - segment.tokenStart == 2 else {
                result.append(segment)
                continue
            }
            let first = flat[segment.tokenStart]
            let cue = cues[first.cueIndex]
            let recordedWindow = MandarinConditionalWindow(cue)
            guard first.posInCue == 0, recorded.contains(recordedWindow),
                  flat[segment.tokenEnd - 1].cueIndex == first.cueIndex else {
                result.append(segment)
                continue
            }
            if first.cueTokenCount == 2, bareMandarinConditional(cue.text) == head {
                // The source itself isolates the word. Do not give it another
                // speaker's time, even if there is not enough reading time.
                segment.text = cue.text
                segment.fixedConditional = recordedWindow
            } else if i + 1 < segments.count,
                      let tail = recordedConditionalTail(cue.text, after: head) {
                let next = segments[i + 1]
                let last = flat[next.tokenEnd - 1]
                if next.tokenStart == segment.tokenEnd,
                   last.cueIndex == first.cueIndex, last.posInCue == first.cueTokenCount - 1,
                   next.text == tail,
                   next.endSec - segment.startSec <= resegmentMaxSegmentSeconds {
                    segment.endSec = next.endSec
                    segment.tokenEnd = next.tokenEnd
                    segment.text = cue.text
                    segment.fixedConditional = recordedWindow
                    i += 1
                }
            }
            result.append(segment)
        }
        return result
    }

    static func recordedConditionalTail(_ text: String, after head: String) -> String? {
        guard text.hasPrefix(head), !text.contains(where: \.isNewline) else { return nil }
        var remainder = text.dropFirst(head.count).drop(while: \.isWhitespace)
        if let mark = remainder.first, "，,".contains(mark) {
            remainder = remainder.dropFirst().drop(while: \.isWhitespace)
        }
        // A broadcast caption can place a new speaker marker directly after
        // punctuation, where the ordinary cleaner intentionally leaves it alone.
        let hasInlineTurn = zip(remainder, remainder.dropFirst()).contains {
            ">＞".contains($0.0) && ">＞".contains($0.1)
        }
        guard !hasInlineTurn, let first = remainder.first, first.isLetter, isCJKScalar(first),
              !remainder.dropLast().contains(where: { "。！？.!?…—–-:：;；「」『』“”".contains($0) }),
              let last = remainder.last,
              last.isLetter || last.isNumber || "。！？.!?".contains(last) else { return nil }
        return String(remainder)
    }

    /// 合并碎句 → 按时长安全拆分过长段 → 单调钳制时间 → 重排 index → 转 SubtitleCue。
    fileprivate static func finalizeSegments(_ cues: [SubtitleCue], flat: [FlatToken],
                                             segments: [Segment]) -> [SubtitleCue] {
        guard !segments.isEmpty else { return cues }

        // 合并：把「时长短且 token 少」的碎句并入前一段。
        var merged: [Segment] = [segments[0]]
        for i in 1..<segments.count {
            let seg = segments[i]
            let tokenCount = seg.tokenEnd - seg.tokenStart
            let durationShort = seg.endSec - seg.startSec < resegmentMinSegmentSeconds
            let prev = merged[merged.count - 1]
            if durationShort && tokenCount < resegmentMinMergeTokens,
               seg.fixedConditional == nil, prev.fixedConditional == nil {
                prev.tokenEnd = seg.tokenEnd
                prev.endSec = seg.endSec
                prev.text = (prev.text + " " + seg.text).trimmingCharacters(in: .whitespaces)
            } else {
                merged.append(seg)
            }
        }

        // 拆分过长段。
        var split: [Segment] = []
        for seg in merged { split += splitLongSegment(cues, flat: flat, seg: seg) }

        // 转 SubtitleCue：index 从 1 连续，时间单调（钳制 end<=下一段 start）。
        var result: [SubtitleCue] = []
        for (i, seg) in split.enumerated() {
            var endSec = seg.endSec
            if i + 1 < split.count { endSec = min(endSec, split[i + 1].startSec) }
            if endSec < seg.startSec { endSec = seg.startSec }
            result.append(SubtitleCue(index: i + 1,
                                      start: secondsToSRTTime(seg.startSec),
                                      end: secondsToSRTTime(endSec),
                                      text: seg.text))
        }
        return result
    }

    /// 把过长段（时长超限且 token 足够多）在 token 边界均分成若干份；否则原样返回单段。
    /// 各份时间用边界 token 的本地插值，文本按词数等比切分。
    fileprivate static func splitLongSegment(_ cues: [SubtitleCue], flat: [FlatToken], seg: Segment) -> [Segment] {
        let tokenCount = seg.tokenEnd - seg.tokenStart
        let duration = seg.endSec - seg.startSec
        if duration <= resegmentMaxSegmentSeconds || tokenCount < resegmentMinSplitTokens {
            return [seg]
        }
        var parts = Int((duration / resegmentMaxSegmentSeconds).rounded(.up))
        parts = max(2, min(parts, tokenCount)) // 至少 2 份，至多每份 1 token
        // Words with spaces: the cuts go where the sentence allows (after a comma, before
        // "and"/"but"), never after "the" or "going to", and the times follow the same cuts.
        let words = seg.text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if words.count >= parts * 2, !words.contains(where: { $0.contains(where: { isCJKScalar($0) }) }) {
            let cuts = wordSplitCuts(words, parts: parts)
            var output: [Segment] = []
            for p in 0..<parts {
                let tStart = min(seg.tokenStart + tokenCount * cuts[p] / words.count, flat.count - 1)
                let tEnd = max(tStart + 1, p == parts - 1 ? seg.tokenEnd : seg.tokenStart + tokenCount * cuts[p + 1] / words.count)
                output.append(Segment(
                    startSec: tokenTime(cues, flat[tStart], edge: false),
                    endSec: tokenTime(cues, flat[tEnd - 1], edge: true),
                    tokenStart: tStart, tokenEnd: tEnd,
                    text: words[cuts[p]..<cuts[p + 1]].joined(separator: " ")))
            }
            return output
        }
        let textParts = splitSegmentText(seg.text, parts: parts)
        var output: [Segment] = []
        for p in 0..<parts {
            var tStart = seg.tokenStart + tokenCount * p / parts
            var tEnd = seg.tokenStart + tokenCount * (p + 1) / parts
            if tEnd <= tStart { tEnd = tStart + 1 }
            if p == parts - 1 { tEnd = seg.tokenEnd }
            tStart = min(tStart, flat.count - 1)

            let text = p < textParts.count ? textParts[p] : seg.text
            output.append(Segment(
                startSec: tokenTime(cues, flat[tStart], edge: false),
                endSec: tokenTime(cues, flat[tEnd - 1], edge: true),
                tokenStart: tStart, tokenEnd: tEnd,
                text: text.trimmingCharacters(in: .whitespaces)))
        }
        return output
    }

    fileprivate static func splitSegmentText(_ text: String, parts: Int) -> [String] {
        guard parts > 1 else { return [text] }
        let words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if words.count >= parts {
            return (0..<parts).map { part in
                let start = words.count * part / parts
                let end = part == parts - 1 ? words.count : words.count * (part + 1) / parts
                return start < end ? words[start..<end].joined(separator: " ") : ""
            }
        }

        let characters = text.filter { !$0.isWhitespace }.map(String.init)
        guard characters.count >= parts else { return [text] }
        return splitCJKSegmentText(characters, parts: parts)
    }

    /// Where a long sentence of spaced words is cut into `parts`: near equal shares, moved
    /// to a clause's edge when one is close. 0, the cuts, then `words.count`.
    static func wordSplitCuts(_ words: [String], parts: Int) -> [Int] {
        var cuts: [Int] = [0]
        let reach = max(2, words.count / max(2, parts * 2))
        for part in 1..<parts {
            let target = words.count * part / parts
            let lower = max(cuts.last! + 1, target - reach)
            let upper = min(words.count - (parts - part), target + reach)
            let cut = (lower...max(lower, upper)).max { lhs, rhs in
                wordSplitScore(words, cut: lhs, target: target) < wordSplitScore(words, cut: rhs, target: target)
            } ?? target
            cuts.append(cut)
        }
        cuts.append(words.count)
        return cuts
    }

    /// Words that open a clause: a cut before them reads as the line's natural end.
    private static let clauseOpeners: Set<String> = [
        "and", "but", "so", "because", "which", "who", "where", "when", "while", "if",
        "or", "then", "although", "though", "since", "unless", "until", "whether", "as"
    ]
    /// Words that lean on the next one: a line must not end on them.
    private static let leaningWords: Set<String> = [
        "the", "a", "an", "to", "of", "on", "in", "at", "for", "with", "from", "by", "about",
        "into", "my", "our", "your", "their", "his", "her", "its", "this", "that", "these",
        "those", "and", "but", "or", "so", "i", "we", "you", "they", "he", "she", "it",
        "is", "are", "was", "were", "be", "been", "going", "gonna", "can", "could", "will",
        "would", "should", "might", "must", "have", "has", "had", "do", "does", "did",
        "not", "very", "really", "more", "most", "that's", "it's", "i'm", "we're", "there"
    ]

    private static func wordSplitScore(_ words: [String], cut: Int, target: Int) -> Int {
        guard cut > 0, cut < words.count else { return Int.min }
        var score = -abs(cut - target) * 4
        let previous = words[cut - 1]
        let next = normalizeAlignToken(words[cut])
        if let mark = previous.last, ".?!;:,—".contains(mark) {
            score += mark == "," ? 30 : 50
        } else if leaningWords.contains(normalizeAlignToken(previous)) {
            score -= 40
        }
        if clauseOpeners.contains(next) { score += 20 }
        return score
    }

    private static func splitCJKSegmentText(_ characters: [String], parts: Int) -> [String] {
        let fullText = characters.joined()
        var cuts: [Int] = [0]
        for part in 1..<parts {
            let target = characters.count * part / parts
            let remainingParts = parts - part
            let lower = max(cuts.last! + 1, target - max(2, characters.count / max(2, parts * 2)))
            let upper = min(characters.count - remainingParts, target + max(2, characters.count / max(2, parts * 2)))
            let candidates = lower...max(lower, upper)
            let cut = candidates.max { lhs, rhs in
                cjkSplitScore(characters, fullText: fullText, cut: lhs, target: target)
                    < cjkSplitScore(characters, fullText: fullText, cut: rhs, target: target)
            } ?? target
            cuts.append(cut)
        }
        cuts.append(characters.count)

        return zip(cuts, cuts.dropFirst()).map { start, end in
            start < end ? characters[start..<end].joined() : ""
        }
    }

    private static func cjkSplitScore(_ characters: [String], fullText: String, cut: Int, target: Int) -> Int {
        guard cut > 0, cut < characters.count else { return Int.min }
        var score = -abs(cut - target)
        if CJKWordBoundary.straddles(fullText, at: cut) {
            score -= 100
        }
        let previous = characters[cut - 1]
        let next = characters[cut]
        if "。！？!?、，,；;：:」』）)]】".contains(previous) {
            score += 80
        }
        if "。！？!?「『（([【".contains(next) {
            score += 40
        }
        if ["を", "が", "は", "に", "へ", "で", "と", "も", "の", "了", "的", "著", "着", "过", "過", "을", "를", "은", "는", "이", "가"].contains(previous) {
            score += 24
        }
        if ["ば", "て", "た", "だ", "ます", "です", "요", "다"].contains(next) {
            score -= 36
        }
        return score
    }
}
