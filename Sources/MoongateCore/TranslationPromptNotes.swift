import Foundation

/// What the translation prompt is told besides the numbered lines: how the video spells its
/// names, which lines come after a pause, and the lines just outside the chunk.
///
/// The model sees 30 lines at a time and no times. Without the video's information it
/// translates 「夜遊び」, the reading of YOASOBI, as a song title; without pauses it cannot
/// tell two lines said in one breath from two sentences; without the neighbouring lines the
/// first line of a chunk, which often finishes a sentence begun in the chunk before, loses
/// its subject. None of this changes the numbered lines or the reply format.
struct TranslationPromptNotes: Equatable, Sendable {
    var videoTitle: String?
    var videoChannel: String?
    var names: [SubtitleNameSpelling.Variants] = []
    /// Numbers of lines that start after a pause of at least `minimumPauseSeconds`.
    var pausedNumbers: [Int] = []
    var precedingLines: [String] = []
    var followingLines: [String] = []

    static let minimumPauseSeconds = 0.6
    static let neighbourLineCount = 2
    static let maximumInfoLength = 200
    static let maximumSpellingsPerName = 6

    var isEmpty: Bool {
        videoTitle == nil && videoChannel == nil && names.isEmpty && pausedNumbers.isEmpty
            && precedingLines.isEmpty && followingLines.isEmpty
    }

    var promptText: String {
        guard !isEmpty else { return "" }
        var text = ""
        if videoTitle != nil || videoChannel != nil || !names.isEmpty {
            text += "\n\n视频信息（只用来认出人名、团体名、作品名，不是字幕内容，不要翻译它）："
            if let videoTitle { text += "\n标题：\(videoTitle)" }
            if let videoChannel { text += "\n频道：\(videoChannel)" }
            if !names.isEmpty {
                text += "\n名字的写法以视频信息为准，译文里照抄这个写法："
                for entry in names {
                    let spellings = entry.spellings.prefix(Self.maximumSpellingsPerName)
                    if spellings.isEmpty {
                        text += "\n- \(entry.name.spelling)"
                    } else {
                        text += "\n- \(entry.name.spelling)（识别稿里也写成：\(spellings.joined(separator: "、"))）"
                    }
                }
                if names.contains(where: { !$0.spellings.isEmpty }) {
                    text += "\n识别稿里的这些写法是同一个名字的同音写法，不要按字面意思翻译，也不要当成别的名字。"
                }
            }
        }
        if !pausedNumbers.isEmpty {
            let numbers = pausedNumbers.map(String.init).joined(separator: "、")
            text += "\n\n停顿：编号 \(numbers) 的前面有明显停顿（0.6 秒以上），一般是新起的一句；其余相邻行几乎是连着说的。"
        }
        if !precedingLines.isEmpty {
            text += "\n\n前文（上一段最后几行，只供理解，不要翻译、不要输出）：\n" + precedingLines.joined(separator: "\n")
        }
        if !followingLines.isEmpty {
            text += "\n\n后文（下一段开头几行，只供理解，不要翻译、不要输出）：\n" + followingLines.joined(separator: "\n")
        }
        return text
    }

    static func info(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let line = trimmed.components(separatedBy: .newlines).joined(separator: " ")
        return line.count > maximumInfoLength ? String(line.prefix(maximumInfoLength)) + "…" : line
    }

    /// The notes for the lines `range` of `cues` (numbered from `range.lowerBound + 1`).
    static func forChunk(
        _ range: Range<Int>,
        of cues: [SubtitleCue],
        videoTitle: String?,
        videoChannel: String?,
        names: [SubtitleNameSpelling.Variants]
    ) -> TranslationPromptNotes {
        var notes = TranslationPromptNotes(
            videoTitle: info(videoTitle),
            videoChannel: info(videoChannel),
            names: names
        )
        for index in range where index > 0 {
            guard let start = srtTimeToSeconds(cues[index].start),
                  let previousEnd = srtTimeToSeconds(cues[index - 1].end) else { continue }
            if start - previousEnd >= minimumPauseSeconds - 0.0005 {
                notes.pausedNumbers.append(index + 1)
            }
        }
        let before = max(0, range.lowerBound - neighbourLineCount)..<range.lowerBound
        notes.precedingLines = cues[before].map { ConfiguredTranslator.flattened($0.text) }.filter { !$0.isEmpty }
        let after = range.upperBound..<min(cues.count, range.upperBound + neighbourLineCount)
        notes.followingLines = cues[after].map { ConfiguredTranslator.flattened($0.text) }.filter { !$0.isEmpty }
        return notes
    }
}
