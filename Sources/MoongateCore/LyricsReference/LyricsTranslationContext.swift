import Foundation

/// What the translator does with an accepted (strong) lyrics reference: the cue
/// corrections, the reference text each chunk of the translation request gets,
/// and the provenance written to the subtitle document.
struct LyricsTranslationContext: Sendable {
    let reference: AcceptedLyricsReference
    let alignment: LyricsCueAlignmentResult
    let thresholds: LyricsReferenceThresholds

    /// The reference lines one translation request may see, and the same lines as
    /// echo keys, so a reply that repeats them is not taken for a translation.
    struct ChunkReference: Sendable {
        let block: String?
        /// A reply line equal to one of these is an echo, not a translation, unless
        /// it is that cue's own text (see `ConfiguredTranslator.parseReply`).
        let echoKeys: Set<String>
        /// By reply number: the echo keys of the lyric lines that cue sits on. Only when
        /// the translation stays in the lyrics' language (Simplified to Traditional
        /// Chinese, say): there the right answer for a cue can be its lyric line word for
        /// word, which is then the cue's own line, not an echo. Empty otherwise.
        var alignedKeys: [Int: Set<String>] = [:]
    }

    /// Aligns `cues` to the lyrics. nil where there is no reading normaliser
    /// (outside macOS) or the reference is not strong.
    static func make(
        cues: [SubtitleCue],
        reference: AcceptedLyricsReference,
        thresholds: LyricsReferenceThresholds = .standard
    ) -> LyricsTranslationContext? {
        guard reference.tier == .strong else { return nil }
        #if canImport(Darwin)
        let aligner = LyricsCueAligner(normalizer: TokenizerLyricsReadingNormalizer(), thresholds: thresholds)
        return LyricsTranslationContext(
            reference: reference,
            alignment: aligner.align(cues: cues, reference: reference),
            thresholds: thresholds
        )
        #else
        return nil
        #endif
    }

    // MARK: Prompt text

    /// Added to the system prompt of every request when a reference is used. Fixed
    /// text without any lyrics, so the system prompt stays the same for every chunk.
    static let systemRule = "部分字幕附有公开歌词（LRCLIB）作参考。参考歌词是官方版本，可能与视频实际演唱不同（翻唱、现场、剪辑）。以每条编号原文为准，参考只用于理解听错或断开的词。不要翻译或输出参考段，不要增删编号。"

    static let blockHeader = "【参考歌词（LRCLIB，可能与实际演唱不同，仅作理解参考）】"
    static let blockFooter = "【待翻译字幕】"

    static func userContent(block: String, numberedLines: String) -> String {
        "\(blockHeader)\n\(block)\n\(blockFooter)\n\(numberedLines)"
    }

    /// For the planner: the song's name and its first lines, so it picks the lyrics preset.
    static func plannerAppendix(for reference: AcceptedLyricsReference) -> String {
        let lines = reference.lines.prefix(8).map(escaped).filter { !$0.isEmpty }
        return "参考歌词（LRCLIB，歌名：\(escaped(reference.candidate.trackName))，可能与实际演唱不同）：\n"
            + lines.joined(separator: "\n")
    }

    /// A lyric line as it may appear in a request: no `|` (the reply format), no
    /// leading `12|` that reads like a numbered line, and no 【】 brackets, so a line
    /// of the (public, anyone-can-edit) record can never pass for the block's own
    /// header or footer and end the reference early.
    static func escaped(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = text.range(of: #"^\s*[0-9０-９]+\s*[|｜]\s*"#, options: .regularExpression) {
            text.removeSubrange(match)
        }
        return text.replacingOccurrences(of: "|", with: "｜")
            .replacingOccurrences(of: "【", with: "〔")
            .replacingOccurrences(of: "】", with: "〕")
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// How a reply line is compared with the reference lines.
    static func echoKey(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "｜")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Whether a translation from `source` into `target` stays in one language (only
    /// the script changes, as zh to zh-Hant): its reply can repeat a lyric line exactly.
    static func staysInLanguage(source: String?, target: String?) -> Bool {
        func primary(_ code: String?) -> String? {
            code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
        }
        guard let source = primary(source), let target = primary(target), !source.isEmpty else { return false }
        return source == target
    }

    /// The reference block of every chunk, by the chunk's first cue index. A chunk
    /// with no cue on the path through the lyrics gets none. Each block holds the
    /// lines its cues reach plus `contextExtraLines` around them, within the size
    /// limits; all blocks together never exceed the lyrics themselves.
    ///
    /// - Parameter keepsAlignedLines: the translation stays in the lyrics' language
    ///   (`staysInLanguage`): a cue's reply may be the lyric line it sits on.
    func chunkReferences(for ranges: [Range<Int>], keepsAlignedLines: Bool = false) -> [Int: ChunkReference] {
        let lines = reference.lines.map(Self.escaped)
        var budget = reference.lines.reduce(0) { $0 + $1.count }
        var result: [Int: ChunkReference] = [:]
        for range in ranges {
            let reached = range.compactMap { alignment.lyricLinesByCue[$0] }
            guard let low = reached.map(\.lowerBound).min(), let high = reached.map(\.upperBound).max() else {
                result[range.lowerBound] = ChunkReference(block: nil, echoKeys: [])
                continue
            }
            let first = max(0, low - thresholds.contextExtraLines)
            let last = min(lines.count - 1, high + thresholds.contextExtraLines)
            var picked: [String] = []
            var characters = 0
            var bytes = 0
            // The lyric text itself, without the line breaks between lines: what the
            // whole song's budget counts.
            var lyricCharacters = 0
            for line in lines[first...last] where !line.isEmpty {
                let addedCharacters = line.count + (picked.isEmpty ? 0 : 1)
                let addedBytes = line.utf8.count + (picked.isEmpty ? 0 : 1)
                guard characters + addedCharacters <= thresholds.contextMaximumCharacters,
                      bytes + addedBytes <= thresholds.contextMaximumBytes,
                      lyricCharacters + line.count <= budget else { break }
                picked.append(line)
                characters += addedCharacters
                bytes += addedBytes
                lyricCharacters += line.count
            }
            budget -= lyricCharacters
            var alignedKeys: [Int: Set<String>] = [:]
            if keepsAlignedLines {
                for cueIndex in range {
                    guard let reached = alignment.lyricLinesByCue[cueIndex] else { continue }
                    // Reply numbers start at 1.
                    alignedKeys[cueIndex + 1] = Set(reached.filter(lines.indices.contains).map { Self.echoKey(lines[$0]) })
                }
            }
            result[range.lowerBound] = ChunkReference(
                block: picked.isEmpty ? nil : picked.joined(separator: "\n"),
                echoKeys: Set(picked.map(Self.echoKey)),
                alignedKeys: alignedKeys
            )
        }
        return result
    }

    // MARK: Provenance

    /// For every cue after the readability pass: what its text was before the
    /// lyrics correction, when one of the cues it came from was corrected, and
    /// the lowest confidence among them.
    ///
    /// - Parameters:
    ///   - output: the cues after the readability pass.
    ///   - origins: for each output cue, the input cues it came from.
    ///   - input: the cues the readability pass was given (already corrected).
    func provenance(
        output: [SubtitleCue],
        origins: [[Int]],
        input: [SubtitleCue]
    ) -> [Int: (recognized: String, confidence: Double)] {
        Self.provenance(output: output, origins: origins, input: input, corrections: alignment.corrections)
    }

    static func provenance(
        output: [SubtitleCue],
        origins: [[Int]],
        input: [SubtitleCue],
        corrections: [Int: LyricsCueCorrection]
    ) -> [Int: (recognized: String, confidence: Double)] {
        guard !corrections.isEmpty, output.count == origins.count else { return [:] }
        var result: [Int: (recognized: String, confidence: Double)] = [:]
        for (position, sources) in origins.enumerated() {
            let corrected = sources.compactMap { corrections[$0] }
            guard !corrected.isEmpty else { continue }
            let confidence = corrected.map(\.confidence).min() ?? 0
            let recognized = replacingCorrections(in: output[position].text, sources: sources, input: input, corrections: corrections)
                ?? joined(sources.map { corrections[$0]?.recognized ?? (input.indices.contains($0) ? input[$0].text : "") })
            result[position] = (recognized, confidence)
        }
        return result
    }

    /// The output text with each corrected source's lyric text put back to what
    /// it replaced, in order. nil when a corrected text cannot be found.
    private static func replacingCorrections(
        in text: String,
        sources: [Int],
        input: [SubtitleCue],
        corrections: [Int: LyricsCueCorrection]
    ) -> String? {
        var rest = Substring(text)
        var result = ""
        for source in sources {
            let piece = corrections[source]?.corrected ?? (input.indices.contains(source) ? input[source].text : "")
            guard !piece.isEmpty else { continue }
            if let found = rest.range(of: piece) {
                result += rest[..<found.lowerBound]
                result += corrections[source]?.recognized ?? piece
                rest = rest[found.upperBound...]
            } else if corrections[source] != nil {
                return nil
            }
        }
        result += rest
        return result
    }

    /// Japanese and Chinese texts join directly; Latin words get one space.
    private static func joined(_ pieces: [String]) -> String {
        var text = ""
        for piece in pieces.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !piece.isEmpty {
            if let last = text.unicodeScalars.last, let first = piece.unicodeScalars.first,
               last.isASCII, first.isASCII, last.properties.isAlphabetic || (0x30...0x39).contains(last.value) || ",.!?".unicodeScalars.contains(last),
               first.properties.isAlphabetic || (0x30...0x39).contains(first.value) {
                text += " "
            }
            text += piece
        }
        return text
    }

    // MARK: Document

    func documentReference(changedCueCount: Int) -> SubtitleDocument.LyricsReference {
        SubtitleDocument.LyricsReference(
            provider: reference.provider,
            id: reference.candidate.id,
            trackName: reference.candidate.trackName,
            artistName: reference.candidate.artistName,
            lyricsDurationSeconds: reference.candidate.duration,
            mediaDurationSeconds: reference.mediaDurationSeconds,
            versionMismatch: reference.versionMismatch,
            coveredCueRatio: (reference.coverage * 1000).rounded() / 1000,
            matchedCueCount: alignment.matchedCueCount,
            changedCueCount: changedCueCount,
            algorithmVersion: reference.algorithmVersion,
            unmatchedLyricLineCount: alignment.unmatchedLyricLineCount
        )
    }
}
