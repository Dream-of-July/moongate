import Foundation
import CryptoKit

/// What a local-ASR source subtitle was planned from, kept in the transcript cache directory
/// (never in the download folder). It is filed under the SHA-256 of the SRT bytes we wrote, so a
/// subtitle is found only while it is byte-for-byte what the planner produced: a subtitle someone
/// edited (in Moongate or elsewhere) has no record and is never rewritten. Copies made for a
/// library reprocess have the same bytes and so the same record.
public struct LocalASRSourcePlanRecord: Codable, Equatable, Sendable {
    public let cuePlannerVersion: Int
    public let sourceSRTSHA256: String
    /// Key of the `ASRTranscriptCacheStore` entry holding the transcript the SRT was planned from.
    public let transcriptCacheKey: String
    /// SHA-256 of that cached transcript file, so a transcript rewritten under the same key is
    /// never mistaken for the one the SRT came from.
    public let transcriptSHA256: String
    /// The video's file name: the timing profile (speech / lyrics) is detected from it.
    public let videoFileName: String
    public let audioActivity: ASRAudioActivity?
    public let createdAt: Date
    /// The timing profile the cues were planned with. nil in records written before it was kept.
    public let timingProfile: SubtitleTimingProfile?

    public init(
        cuePlannerVersion: Int,
        sourceSRTSHA256: String,
        transcriptCacheKey: String,
        transcriptSHA256: String,
        videoFileName: String,
        audioActivity: ASRAudioActivity?,
        createdAt: Date = Date(),
        timingProfile: SubtitleTimingProfile? = nil
    ) {
        self.cuePlannerVersion = cuePlannerVersion
        self.sourceSRTSHA256 = sourceSRTSHA256
        self.transcriptCacheKey = transcriptCacheKey
        self.transcriptSHA256 = transcriptSHA256
        self.videoFileName = videoFileName
        self.audioActivity = audioActivity
        self.createdAt = createdAt
        self.timingProfile = timingProfile
    }
}

/// The result of looking at an existing local-ASR source subtitle before it is reused.
public enum LocalASRSourceRefreshOutcome: String, Equatable, Sendable {
    /// No record for these exact bytes: written before planner versions existed, edited since,
    /// or not made by the cue planner. Also a subtitle corrected in Moongate (its subtitle
    /// document sits beside it), even when its text reads as recognized again. Left as it is.
    case notTracked
    /// Planned by the current planner. Left as it is.
    case upToDate
    /// Planned by an older planner, but its cached transcript is gone or changed (or the file
    /// could not be rewritten). Left as it is.
    case transcriptUnavailable
    /// Re-planned from the cached transcript (no recognition ran) and rewritten.
    case refreshed
}

/// Records which cached transcript each local-ASR source SRT was planned from, and re-plans an
/// unedited SRT written by an older cue planner (`LocalASRCuePlanner.version`) without running
/// whisper again.
public struct LocalASRSourcePlanStore: Sendable {
    public let cacheStore: ASRTranscriptCacheStore

    public init(cacheStore: ASRTranscriptCacheStore) {
        self.cacheStore = cacheStore
    }

    public func recordURL(sourceSRTSHA256: String) -> URL {
        cacheStore.directoryURL
            .appendingPathComponent("source-srt", isDirectory: true)
            .appendingPathComponent("\(sourceSRTSHA256).plan.json", isDirectory: false)
    }

    /// Notes that `subtitle` was just planned from the transcript cached under `cacheKey`.
    /// Does nothing when that transcript is not in the cache (nothing to re-plan from later).
    @discardableResult
    public func recordPlannedSubtitle(
        _ subtitle: URL,
        transcriptCacheKey cacheKey: String,
        videoFileName: String,
        audioActivity: ASRAudioActivity?,
        timingProfile: SubtitleTimingProfile? = nil,
        plannerVersion: Int = LocalASRCuePlanner.version,
        createdAt: Date = Date()
    ) throws -> LocalASRSourcePlanRecord? {
        guard let entry = try cacheStore.readEntry(cacheKey: cacheKey),
              FileManager.default.fileExists(atPath: entry.transcriptURL.path) else {
            return nil
        }
        let record = LocalASRSourcePlanRecord(
            cuePlannerVersion: plannerVersion,
            sourceSRTSHA256: try Self.sha256(of: Data(contentsOf: subtitle)),
            transcriptCacheKey: cacheKey,
            transcriptSHA256: try ASRModelStore.sha256(of: entry.transcriptURL),
            videoFileName: videoFileName,
            audioActivity: audioActivity,
            createdAt: createdAt,
            timingProfile: timingProfile
        )
        try write(record)
        return record
    }

    /// The profile `subtitle` was planned with, while its bytes are exactly what was planned.
    public func plannedTimingProfile(forSubtitle subtitle: URL) -> SubtitleTimingProfile? {
        guard let data = try? Data(contentsOf: subtitle) else { return nil }
        return record(forSubtitleData: data)?.timingProfile
    }

    public func record(forSubtitleData data: Data) -> LocalASRSourcePlanRecord? {
        let url = recordURL(sourceSRTSHA256: Self.sha256(of: data))
        guard let recordData = try? Data(contentsOf: url) else { return nil }
        return try? ASRJSON.makeDecoder().decode(LocalASRSourcePlanRecord.self, from: recordData)
    }

    /// Re-plans `subtitle` from its cached transcript when an older planner wrote it and its bytes
    /// are still exactly what that planner wrote. Never throws: anything unexpected leaves the
    /// subtitle as it is.
    ///
    /// A subtitle with a subtitle document beside it was corrected in Moongate: the document
    /// keeps the corrections by cue position, so new cues would no longer match them, even
    /// when every correction was put back and the file reads as planned again.
    public func refreshIfStale(_ subtitle: URL) -> LocalASRSourceRefreshOutcome {
        let document = SubtitleDocument.sidecarURL(forTranslatedSubtitle: subtitle)
        guard !FileManager.default.fileExists(atPath: document.path) else { return .notTracked }
        guard let data = try? Data(contentsOf: subtitle),
              let record = record(forSubtitleData: data) else {
            return .notTracked
        }
        guard record.cuePlannerVersion < LocalASRCuePlanner.version else { return .upToDate }
        guard let entry = try? cacheStore.readEntry(cacheKey: record.transcriptCacheKey),
              let transcriptSHA = try? ASRModelStore.sha256(of: entry.transcriptURL),
              transcriptSHA == record.transcriptSHA256,
              let transcript = try? cacheStore.readTranscript(entry: entry),
              // Words on whisper's shortened VAD clock: re-planning would write the same wrong
              // times again. The clock repair moves the file's times instead.
              !LocalASRTranscriptClock.isDrifted(transcript) else {
            return .transcriptUnavailable
        }
        let (cues, timingProfile) = ASRTranscriptMapper.plannedSourceCues(
            from: transcript,
            fileName: record.videoFileName,
            audioActivity: record.audioActivity
        )
        guard !cues.isEmpty else { return .transcriptUnavailable }
        let replanned = Data(serializeSRT(cues).utf8)
        let changed = replanned != data
        if changed {
            do {
                try replanned.write(to: subtitle, options: .atomic)
            } catch {
                return .transcriptUnavailable
            }
        }
        // Without the new record the rewritten file is simply untracked next time.
        try? write(LocalASRSourcePlanRecord(
            cuePlannerVersion: LocalASRCuePlanner.version,
            sourceSRTSHA256: Self.sha256(of: replanned),
            transcriptCacheKey: record.transcriptCacheKey,
            transcriptSHA256: record.transcriptSHA256,
            videoFileName: record.videoFileName,
            audioActivity: record.audioActivity,
            timingProfile: timingProfile
        ))
        return changed ? .refreshed : .upToDate
    }

    private func write(_ record: LocalASRSourcePlanRecord) throws {
        let url = recordURL(sourceSRTSHA256: record.sourceSRTSHA256)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try ASRJSON.makeEncoder().encode(record).write(to: url, options: .atomic)
    }

    static func sha256(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
