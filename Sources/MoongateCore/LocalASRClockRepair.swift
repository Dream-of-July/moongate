import Foundation
import CryptoKit

/// Whether a cached local-ASR transcript has word times on whisper.cpp's shortened `--vad`
/// clock: written before word times were put back on the video's clock (no `wordClock`
/// diagnostic) and its words end well before its segments do. Decided from the data, not from
/// `vadRequested`: VAD was asked for on every speech run but only ran when its model was there.
public enum LocalASRTranscriptClock {
    /// The last word may end a little before its segment; drift is the silence removed so far.
    /// Single source of truth: Tests/fixtures/whisper-timing-constants.json `vadClock`.
    public static let driftToleranceSeconds = 1.0

    public static func isDrifted(_ transcript: ASRTranscript) -> Bool {
        // `vadRequested == "true"` says nothing (VAD may not have run), but "false" is conclusive:
        // a run without VAD (songs, no VAD model) never had a shortened clock.
        guard transcript.backendDiagnostics["wordClock"] == nil,
              transcript.backendDiagnostics["vadRequested"] != "false",
              let lastWordEnd = transcript.words.map(\.endSeconds).max(),
              let lastSegmentEnd = transcript.segments.map(\.endSeconds).max() else {
            return false
        }
        return lastSegmentEnd - lastWordEnd > driftToleranceSeconds
    }
}

/// Puts the times of subtitles made from a drifted transcript back on the video's clock, using
/// the same speech segments `--vad` kept (re-detected by whisper.cpp's VAD tool). Only times move:
/// every cue keeps its text, its order and its corrections. Pure and deterministic.
public enum LocalASRSubtitleClockRepair {
    /// Less removed silence than this is not worth a rewrite.
    public static let minimumRemovedSeconds = 1.0
    /// A subtitle on the shortened clock ends within this of the end whisper heard (cue hold).
    public static let shortenedClockSlackSeconds = 1.5
    /// A cue start counts as on speech within this of a speech segment.
    public static let speechAgreementSeconds = 0.5
    /// The cue hold of the subtitles this repairs (0.9.x `holdToNextSeconds`). A cue end at most
    /// this far into the chunk after its start's chunk is that hold, not speech heard there.
    public static let heldEndSpillSeconds = 0.7

    /// Whether cues starting at `starts` and ending last at `lastEnd` sit on the shortened clock of
    /// `timeline`. Both clocks are tried, like `WhisperVADClockCheck`: the file must end near the
    /// end whisper heard, and its cue starts must land on speech more often once mapped. A subtitle
    /// already on the video's clock (repaired before, or retimed by hand) fails and is left alone.
    public static func isOnShortenedClock(starts: [Double], lastEnd: Double, timeline: WhisperVADTimeline) -> Bool {
        guard !starts.isEmpty,
              let last = timeline.chunks.last,
              timeline.removedSeconds >= minimumRemovedSeconds else { return false }
        guard lastEnd <= last.processedEnd + shortenedClockSlackSeconds,
              last.originalEnd - lastEnd > lastEnd - last.processedEnd else { return false }
        let asIs = speechAgreement(starts, timeline: timeline)
        let mapped = speechAgreement(starts.map { timeline.originalSeconds(processed: $0, edge: .start) }, timeline: timeline)
        return mapped > asIs
    }

    /// One cue's times on the video's clock, in whole milliseconds both ways, so an SRT line and
    /// its subtitle document cue (matched by start millisecond) map to the same new time. A cue
    /// whose start and end fall in the same inserted silence keeps its length after the start.
    /// On the shortened clock the next chunk starts 0.2 s after the speech ends, so a cue's hold
    /// often reaches into it; that end stays a hold after its own speech (`heldEndSpillSeconds`)
    /// instead of being scaled past the whole removed pause.
    public static func retimed(start: Double, end: Double, timeline: WhisperVADTimeline) -> (start: Double, end: Double) {
        func milliseconds(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
        let start = milliseconds(start)
        let end = milliseconds(end)
        let newStart = milliseconds(max(0, timeline.originalSeconds(processed: start, edge: .start)))
        var mappedEnd = timeline.originalSeconds(processed: end, edge: .end)
        if let index = timeline.chunkIndex(processedStart: start), index + 1 < timeline.chunks.count {
            let own = timeline.chunks[index]
            let next = timeline.chunks[index + 1]
            if end > own.processedEnd, end < next.processedEnd, end - next.processedStart <= heldEndSpillSeconds {
                let held = own.originalEnd + min(end - own.processedEnd, heldEndSpillSeconds)
                mappedEnd = min(mappedEnd, held, next.originalStart)
            }
        }
        var newEnd = milliseconds(mappedEnd)
        if newEnd <= newStart { newEnd = milliseconds(newStart + max(0, end - start)) }
        return (newStart, newEnd)
    }

    /// `raw` SRT with only the times rewritten: every other byte (numbers, text, blank lines,
    /// line endings) stays. nil when the file is not on the shortened clock or has no cues.
    public static func retimedSRT(_ raw: String, timeline: WhisperVADTimeline) -> String? {
        let lines = raw.components(separatedBy: "\n")
        var timed: [(line: Int, start: Double, end: Double, prefix: String, suffix: String)] = []
        for (index, line) in lines.enumerated() {
            guard let match = timingLine(line) else { continue }
            timed.append((index, match.start, match.end, match.prefix, match.suffix))
        }
        guard let lastEnd = timed.map(\.end).max(),
              isOnShortenedClock(starts: timed.map(\.start), lastEnd: lastEnd, timeline: timeline) else { return nil }
        var output = lines
        for entry in timed {
            let times = retimed(start: entry.start, end: entry.end, timeline: timeline)
            output[entry.line] = entry.prefix
                + SubtitleTimecode.srtTime(from: times.start) + " --> " + SubtitleTimecode.srtTime(from: times.end)
                + entry.suffix
        }
        return output.joined(separator: "\n")
    }

    /// The subtitle document with its cue times on the video's clock, and a map from each cue's
    /// old key to its new one (for glosses that point at cues). nil when not on the shortened clock.
    public static func retimedDocument(
        _ document: SubtitleDocument,
        timeline: WhisperVADTimeline
    ) -> (document: SubtitleDocument, keys: [SubtitleDocument.CueKey: SubtitleDocument.CueKey])? {
        let cues = document.cues
        guard let lastEnd = cues.map(\.end).max(),
              isOnShortenedClock(starts: cues.map(\.start), lastEnd: lastEnd, timeline: timeline) else { return nil }
        let retimed = document.retimingCues { start, end in
            let times = Self.retimed(start: start, end: end, timeline: timeline)
            return (times.start, times.end)
        }
        var keys: [SubtitleDocument.CueKey: SubtitleDocument.CueKey] = [:]
        for index in cues.indices where retimed.cues.indices.contains(index) {
            keys[SubtitleDocument.CueKey(index: index, start: cues[index].start)]
                = SubtitleDocument.CueKey(index: index, start: retimed.cues[index].start)
        }
        return (retimed, keys)
    }

    /// Glosses follow their cue to its new start. nil when no gloss points at a moved cue.
    public static func retimedGlosses(
        _ screenText: ScreenTextDocument,
        keys: [SubtitleDocument.CueKey: SubtitleDocument.CueKey]
    ) -> ScreenTextDocument? {
        var updated = screenText
        var changed = false
        for index in updated.glosses.indices {
            guard let moved = keys[updated.glosses[index].cueKey], moved != updated.glosses[index].cueKey else { continue }
            updated.glosses[index].cueKey = moved
            changed = true
        }
        return changed ? updated : nil
    }

    private static func speechAgreement(_ starts: [Double], timeline: WhisperVADTimeline) -> Double {
        guard !starts.isEmpty else { return 0 }
        let tolerance = speechAgreementSeconds
        let onSpeech = starts.filter { start in
            timeline.chunks.contains { start >= $0.originalStart - tolerance && start <= $0.originalEnd + tolerance }
        }
        return Double(onSpeech.count) / Double(starts.count)
    }

    private static func timingLine(_ line: String) -> (start: Double, end: Double, prefix: String, suffix: String)? {
        guard let arrow = line.range(of: "-->") else { return nil }
        let left = line[..<arrow.lowerBound]
        let right = line[arrow.upperBound...]
        let leftTrimmed = left.trimmingCharacters(in: .whitespaces)
        let rightTrimmed = right.drop { $0 == " " || $0 == "\t" }
        let endText = rightTrimmed.prefix { !$0.isWhitespace }
        guard let start = SubtitleTimecode.seconds(fromSRTTime: String(leftTrimmed)),
              let end = SubtitleTimecode.seconds(fromSRTTime: String(endText)) else { return nil }
        let prefix = String(left.prefix { $0 == " " || $0 == "\t" || $0 == "\u{FEFF}" })
        let suffix = String(rightTrimmed.dropFirst(endText.count))
        return (start, end, prefix, suffix)
    }
}

/// What looking for drifted subtitle times found.
public enum LocalASRClockRepairStatus: String, Sendable, Equatable {
    /// The subtitles are on the video's clock (or were checked before).
    case notNeeded
    /// Something needed is missing (VAD tool or model, audio, cache): nothing was changed.
    case unavailable
    /// At least one file was rewritten.
    case repaired
}

public struct LocalASRClockRepairResult: Sendable, Equatable {
    public let status: LocalASRClockRepairStatus
    public let repairedFiles: [URL]

    public init(status: LocalASRClockRepairStatus, repairedFiles: [URL] = []) {
        self.status = status
        self.repairedFiles = repairedFiles
    }

    public static let notNeeded = LocalASRClockRepairResult(status: .notNeeded)
    public static let unavailable = LocalASRClockRepairResult(status: .unavailable)
}

/// Runs whisper.cpp's VAD tool (`whisper-vad-speech-segments`): the same Silero model and defaults
/// whisper-cli uses for `--vad`, so it finds the same speech segments in seconds, not minutes.
public protocol ASRVADSegmentsRunner: Sendable {
    func speechSegments(
        toolURL: URL,
        vadModelURL: URL,
        audioURL: URL,
        control: TaskControlToken?
    ) async throws -> [WhisperVADTimeline.SpeechSegment]
}

public enum ASRVADSegmentsRunnerError: Error, Equatable {
    case processFailed(status: Int32)
}

public struct ProcessASRVADSegmentsRunner: ASRVADSegmentsRunner {
    public let watchdog: LocalRecognitionWatchdog

    public init(watchdog: LocalRecognitionWatchdog = .standard) {
        self.watchdog = watchdog
    }

    public func speechSegments(
        toolURL: URL,
        vadModelURL: URL,
        audioURL: URL,
        control: TaskControlToken?
    ) async throws -> [WhisperVADTimeline.SpeechSegment] {
        let lines = VADLogLines()
        let result = try await LocalRecognitionProcess.run(
            executableURL: toolURL,
            arguments: ["-vm", vadModelURL.path, "-f", audioURL.path],
            outputURL: nil,
            control: control,
            watchdog: watchdog
        ) { line in
            if line.contains("VAD segment") { lines.append(line) }
        }
        guard result.status == 0 else { throw ASRVADSegmentsRunnerError.processFailed(status: result.status) }
        return WhisperVADTimeline.speechSegments(fromLog: lines.all())
    }
}

private final class VADLogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ line: String) {
        lock.lock()
        storage.append(line)
        lock.unlock()
    }

    func all() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Which subtitles were already checked, filed beside the plan records under the SHA-256 of the
/// local-ASR source SRT bytes, so a video is looked at once and a repaired file never twice.
/// Only the bytes left on disk are filed: a drifted twin elsewhere (the same video saved twice, a
/// version copied before the repair) still has the old bytes and is repaired in its turn.
struct LocalASRClockCheckRecord: Codable, Equatable, Sendable {
    let verdict: String
    let checkedAt: Date

    /// Judged on the video's clock: nothing to do.
    static let original = "original"
    /// Rewritten, but the library has not yet recorded that a burned video lacks the new times.
    /// Seen again, the repair reports `.repaired` (no work) so the caller records it this time.
    static let repairedPendingMark = "repairedPendingMark"
    /// Rewritten and recorded in the library.
    static let repaired = "repaired"

    static func url(in cacheStore: ASRTranscriptCacheStore, sourceSRTSHA256: String) -> URL {
        cacheStore.directoryURL
            .appendingPathComponent("source-srt", isDirectory: true)
            .appendingPathComponent("\(sourceSRTSHA256).clock.json", isDirectory: false)
    }

    static func read(in cacheStore: ASRTranscriptCacheStore, sourceSRTSHA256: String) -> LocalASRClockCheckRecord? {
        guard let data = try? Data(contentsOf: url(in: cacheStore, sourceSRTSHA256: sourceSRTSHA256)) else { return nil }
        return try? ASRJSON.makeDecoder().decode(LocalASRClockCheckRecord.self, from: data)
    }

    static func write(_ record: LocalASRClockCheckRecord, in cacheStore: ASRTranscriptCacheStore, sourceSRTSHA256: String) {
        let url = url(in: cacheStore, sourceSRTSHA256: sourceSRTSHA256)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? ASRJSON.makeEncoder().encode(record).write(to: url, options: .atomic)
    }

    static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension WhisperCppLocalASRSubtitleGenerator {
    /// Repairs the times of local-ASR subtitles made from a drifted `--vad` transcript (see
    /// `LocalASRTranscriptClock`): the source subtitle, every subtitle in `subtitles` (translations),
    /// their subtitle documents and the glosses that point at their cues. No recognition and no
    /// translation runs; only whisper.cpp's VAD tool (seconds). Never throws: anything missing or
    /// unexpected leaves the files as they are. Files are judged one by one, so one already on the
    /// video's clock is never moved.
    public func repairDriftedSubtitleClock(
        videoFile: URL,
        languageCode: String,
        sourceSubtitle: URL,
        subtitles: [URL],
        control: TaskControlToken?
    ) async -> LocalASRClockRepairResult {
        guard let vadToolURL, FileManager.default.isExecutableFile(atPath: vadToolURL.path),
              let vadModelURL, FileManager.default.fileExists(atPath: vadModelURL.path),
              let sourceData = try? Data(contentsOf: sourceSubtitle) else {
            return .unavailable
        }
        let cacheStore = planStore?.cacheStore
        let sourceSHA = LocalASRClockCheckRecord.sha256(of: sourceData)
        if let cacheStore, let record = LocalASRClockCheckRecord.read(in: cacheStore, sourceSRTSHA256: sourceSHA) {
            return record.verdict == LocalASRClockCheckRecord.repairedPendingMark
                ? LocalASRClockRepairResult(status: .repaired)
                : .notNeeded
        }
        let audioURL = audioURL(for: videoFile, languageCode: languageCode)
        // What the cached transcript says. nil: no transcript found, the files decide alone.
        let transcriptDrifted = cachedTranscriptDrift(sourceSubtitleData: sourceData, audioURL: audioURL)
        if transcriptDrifted == false {
            if let cacheStore {
                LocalASRClockCheckRecord.write(.init(verdict: LocalASRClockCheckRecord.original, checkedAt: Date()), in: cacheStore, sourceSRTSHA256: sourceSHA)
            }
            return .notNeeded
        }
        // Audio extracted only for this check is a full-length WAV nothing else reads: removed after.
        let extractsAudio = !FileManager.default.fileExists(atPath: audioURL.path)
        defer {
            if extractsAudio { try? FileManager.default.removeItem(at: audioURL) }
        }
        do {
            if extractsAudio {
                try FileManager.default.createDirectory(at: audioURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let plan = ASRAudioExtractionPlan(ffmpegURL: ffmpegURL, inputURL: videoFile, outputURL: audioURL)
                _ = try await audioExtractor.extractAudio(plan: plan, control: control) { _ in }
            }
            let segments = try await vadSegmentsRunner.speechSegments(
                toolURL: vadToolURL,
                vadModelURL: vadModelURL,
                audioURL: audioURL,
                control: control
            )
            let timeline = WhisperVADTimeline(
                speechSegments: segments,
                audioDurationSeconds: ASRWAVInfo.durationSeconds(of: audioURL)
            )
            let repaired = Self.repairFiles([sourceSubtitle] + subtitles, timeline: timeline)
            if let cacheStore {
                let verdict = repaired.isEmpty ? LocalASRClockCheckRecord.original : LocalASRClockCheckRecord.repairedPendingMark
                // Filed under the bytes now on disk only, never the drifted ones (see the record).
                let current = (try? Data(contentsOf: sourceSubtitle)).map(LocalASRClockCheckRecord.sha256(of:)) ?? sourceSHA
                LocalASRClockCheckRecord.write(.init(verdict: verdict, checkedAt: Date()), in: cacheStore, sourceSRTSHA256: current)
            }
            DiagnosticLog.shared.info(
                String(format: "subtitleClockRepair=%@ files=%d removed=%.1fs transcript=%@",
                       repaired.isEmpty ? "notNeeded" : "repaired", repaired.count, timeline.removedSeconds,
                       transcriptDrifted == nil ? "unknown" : "drifted"),
                category: "local-asr"
            )
            return repaired.isEmpty ? .notNeeded : LocalASRClockRepairResult(status: .repaired, repairedFiles: repaired)
        } catch {
            DiagnosticLog.shared.info("subtitleClockRepair=unavailable error=\(error.localizedDescription)", category: "local-asr")
            return .unavailable
        }
    }

    /// Call once the library has recorded a `.repaired` result (the burned video lacks the new
    /// times). Until then the repair keeps reporting `.repaired` for this subtitle, so a failed
    /// library write or a quit in between is made good the next time the video is opened.
    public func confirmSubtitleClockRepair(sourceSubtitle: URL) {
        guard let cacheStore = planStore?.cacheStore, let data = try? Data(contentsOf: sourceSubtitle) else { return }
        let sha = LocalASRClockCheckRecord.sha256(of: data)
        guard LocalASRClockCheckRecord.read(in: cacheStore, sourceSRTSHA256: sha)?.verdict
                == LocalASRClockCheckRecord.repairedPendingMark else { return }
        LocalASRClockCheckRecord.write(.init(verdict: LocalASRClockCheckRecord.repaired, checkedAt: Date()), in: cacheStore, sourceSRTSHA256: sha)
    }

    /// true / false from the cached transcript the source subtitle came from: its plan record, else
    /// the cache entries made from the same audio and model. nil when none is found.
    private func cachedTranscriptDrift(sourceSubtitleData: Data, audioURL: URL) -> Bool? {
        guard let planStore else { return nil }
        let cacheStore = planStore.cacheStore
        if let record = planStore.record(forSubtitleData: sourceSubtitleData),
           let entry = try? cacheStore.readEntry(cacheKey: record.transcriptCacheKey),
           let transcript = try? cacheStore.readTranscript(entry: entry) {
            return LocalASRTranscriptClock.isDrifted(transcript)
        }
        guard FileManager.default.fileExists(atPath: audioURL.path),
              let digest = try? ASRModelStore.sha256(of: audioURL) else { return nil }
        let transcripts = cacheStore.entries(audioFingerprint: "sha256:\(digest)", modelID: modelID)
            .compactMap { try? cacheStore.readTranscript(entry: $0) }
        guard !transcripts.isEmpty else { return nil }
        return transcripts.contains(where: LocalASRTranscriptClock.isDrifted)
    }

    /// Rewrites each SRT on the shortened clock, its subtitle document and the glosses beside it.
    /// Returns the files written.
    static func repairFiles(_ subtitles: [URL], timeline: WhisperVADTimeline) -> [URL] {
        var written: [URL] = []
        var seen = Set<String>()
        for subtitle in subtitles where seen.insert(subtitle.standardizedFileURL.path).inserted {
            if let raw = try? String(contentsOf: subtitle, encoding: .utf8),
               let retimed = LocalASRSubtitleClockRepair.retimedSRT(raw, timeline: timeline),
               (try? Data(retimed.utf8).write(to: subtitle, options: .atomic)) != nil {
                written.append(subtitle)
            }
            let documentURL = SubtitleDocument.sidecarURL(forTranslatedSubtitle: subtitle)
            guard let data = try? Data(contentsOf: documentURL),
                  let document = SubtitleDocument.decode(data),
                  let retimed = LocalASRSubtitleClockRepair.retimedDocument(document, timeline: timeline),
                  let encoded = try? retimed.document.encodedData(),
                  (try? encoded.write(to: documentURL, options: .atomic)) != nil else { continue }
            written.append(documentURL)
            let screenTextURL = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: subtitle)
            if let screenText = ScreenTextDocument.load(from: screenTextURL),
               let moved = LocalASRSubtitleClockRepair.retimedGlosses(screenText, keys: retimed.keys),
               (try? moved.write(to: screenTextURL)) != nil {
                written.append(screenTextURL)
            }
        }
        return written
    }
}

extension ASRTranscriptCacheStore {
    /// Cache entries made from this audio with this model (any request settings).
    func entries(audioFingerprint: String, modelID: String) -> [ASRTranscriptCacheEntry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)) ?? []
        let decoder = ASRJSON.makeDecoder()
        return files
            .filter { $0.lastPathComponent.hasSuffix(".entry.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url),
                      let entry = try? decoder.decode(ASRTranscriptCacheEntry.self, from: data),
                      entry.audioFingerprint == audioFingerprint,
                      entry.modelID == modelID,
                      FileManager.default.fileExists(atPath: entry.transcriptURL.path) else { return nil }
                return entry
            }
    }
}
