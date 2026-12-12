import Foundation

/// How long a live recording may stand still before it is closed, and how often to look.
public struct LiveRecordingLimits: Sendable, Equatable {
    /// The recording is closed after this long with no growth in its files and no line from
    /// the downloader.
    public var idleLimit: TimeInterval
    /// How often the files are measured.
    public var checkInterval: TimeInterval
    /// After being asked to stop, the downloader is killed once it has gone this long without
    /// writing or printing anything. While it is still working (closing the file, rewriting
    /// the container) it is left to finish, however long that takes.
    public var stopGrace: TimeInterval

    public init(idleLimit: TimeInterval = 180, checkInterval: TimeInterval = 15, stopGrace: TimeInterval = 30) {
        self.idleLimit = idleLimit
        self.checkInterval = checkInterval
        self.stopGrace = stopGrace
    }
}

/// Notices a live recording whose broadcast has ended.
///
/// A live stream is recorded by ffmpeg under yt-dlp. When the broadcaster stops, ffmpeg keeps
/// retrying and keeps printing its status line, so the engine's "no output" watchdog never
/// fires and the recording never ends. What does stop is the data: the recording's files no
/// longer grow and yt-dlp itself prints nothing. A quiet stretch inside a running broadcast
/// (a break, silence) still writes video, so it is not mistaken for the end.
///
/// The watch only ever acts on a download yt-dlp itself reported as live, and only once
/// something has been recorded; every other download is left alone.
final class LiveRecordingWatch: @unchecked Sendable {
    /// yt-dlp prints this before the download starts: `MGLIVE|True` for a live stream.
    static let marker = "MGLIVE|"
    /// The `--print` arguments that make yt-dlp report whether the video is live.
    static let printArguments = ["--print", "before_dl:\(marker)%(is_live)s"]

    private let idleLimit: TimeInterval
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var live = false
    private var ended = false
    private var lastActivity: Date
    private var lastBytes: Int64 = 0
    private var outputLines = 0

    init(idleLimit: TimeInterval, now: @escaping @Sendable () -> Date = { Date() }) {
        self.idleLimit = idleLimit
        self.now = now
        self.lastActivity = now()
    }

    /// True once yt-dlp reported the download as a live stream.
    var isLive: Bool { lock.withLock { live } }

    /// True once `shouldEnd` asked for the recording to be closed.
    var endedRecording: Bool { lock.withLock { ended } }

    /// How many lines the downloader has printed so far.
    var outputLineCount: Int { lock.withLock { outputLines } }

    /// Every line the downloader prints on stdout goes through here.
    func noteOutput(_ line: String) {
        lock.withLock {
            lastActivity = now()
            outputLines += 1
            if line.hasPrefix(Self.marker) {
                live = line.dropFirst(Self.marker.count).trimmingCharacters(in: .whitespaces) == "True"
            }
        }
    }

    /// Called at every check with the current size of the recording's files. Returns true
    /// exactly once: when a live recording that already holds data has neither grown nor
    /// printed anything for `idleLimit`. A paused task does not count as standing still.
    func shouldEnd(recordedBytes: Int64, isPaused: Bool) -> Bool {
        lock.withLock {
            guard live, !ended else { return false }
            let current = now()
            if isPaused || recordedBytes != lastBytes {
                lastBytes = recordedBytes
                lastActivity = current
                return false
            }
            guard recordedBytes > 0, current.timeIntervalSince(lastActivity) >= idleLimit else { return false }
            ended = true
            return true
        }
    }

    // MARK: - Files

    private static let subtitleExtensions: Set<String> = ["srt", "vtt", "ass", "ssa", "lrc", "ttml"]

    /// Total size of everything this run is writing: for each file name yt-dlp announced
    /// (`<stem>.<ext>`), every file in `directory` named `<stem>.…` — the `.part` file being
    /// recorded, fragments and the temporary file of a container fix-up.
    static func recordedBytes(in directory: URL, outputNames: [String]) -> Int64 {
        let prefixes = Set(outputNames.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent + "." })
        guard !prefixes.isEmpty,
              let contents = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.fileSizeKey]
              ) else { return 0 }
        var total: Int64 = 0
        for file in contents where prefixes.contains(where: { file.lastPathComponent.hasPrefix($0) }) {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    /// Turns what an ended live recording left behind into finished files and returns them.
    ///
    /// Asked to stop, yt-dlp normally finishes the file itself; such a file is returned
    /// unchanged. Two cases are left for this function, both holding MPEG-TS data that the
    /// name's container does not promise:
    /// - yt-dlp died before closing the recording, which is still `<name>.part`;
    /// - yt-dlp was killed in the middle of its container fix-up: the final name exists next
    ///   to a half-written `<stem>.temp.<ext>`.
    /// `remux(source, temporary)` rewrites the recording into the right container, as yt-dlp's
    /// own fix-up would have, and the half-written file is removed. When the remux fails the
    /// recording is kept as it is under the final name, so it is never lost.
    static func salvage(
        in directory: URL,
        outputNames: [String],
        remux: (_ part: URL, _ temporary: URL) async -> Bool
    ) async -> [URL] {
        let fm = FileManager.default
        func size(_ url: URL) -> Int64 {
            Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        var files: [URL] = []
        for name in outputNames {
            let final = directory.appendingPathComponent(name)
            guard !subtitleExtensions.contains(final.pathExtension.lowercased()), !files.contains(final) else { continue }
            let part = directory.appendingPathComponent(name + ".part")
            let stem = final.deletingPathExtension().lastPathComponent
            let ext = final.pathExtension
            let temporary = directory.appendingPathComponent(ext.isEmpty ? "\(stem).temp" : "\(stem).temp.\(ext)")
            if fm.fileExists(atPath: final.path) {
                guard size(final) > 0 else { continue }
                if fm.fileExists(atPath: temporary.path) {
                    // An interrupted fix-up: start it over from the untouched recording.
                    try? fm.removeItem(at: temporary)
                    if await remux(final, temporary), size(temporary) > 0 {
                        _ = try? fm.replaceItemAt(final, withItemAt: temporary)
                    }
                    try? fm.removeItem(at: temporary)
                }
                files.append(final)
                continue
            }
            guard fm.fileExists(atPath: part.path), size(part) > 0 else { continue }
            try? fm.removeItem(at: temporary)
            if await remux(part, temporary), size(temporary) > 0,
               (try? fm.moveItem(at: temporary, to: final)) != nil {
                try? fm.removeItem(at: part)
                files.append(final)
                continue
            }
            try? fm.removeItem(at: temporary)
            if (try? fm.moveItem(at: part, to: final)) != nil { files.append(final) }
        }
        return files
    }

    // MARK: - Monitor

    /// Looks at the recording every `limits.checkInterval` until cancelled. When the watch
    /// says the broadcast ended, `stop(false)` asks the downloader to close the file. The
    /// downloader then gets as long as it needs while it is visibly working: closing the file
    /// and rewriting its container can take minutes for a long recording. Only when the
    /// monitor is still running (the downloader has not exited) and neither the files' size
    /// nor the downloader's output has changed for `limits.stopGrace` does `stop(true)` end
    /// it by force. Cancel the returned task when the downloader exits.
    static func monitor(
        _ watch: LiveRecordingWatch,
        limits: LiveRecordingLimits,
        recordedBytes: @escaping @Sendable () -> Int64,
        isPaused: @escaping @Sendable () -> Bool,
        stop: @escaping @Sendable (_ force: Bool) -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            func sleep(_ seconds: TimeInterval) async {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            }
            while !Task.isCancelled {
                await sleep(limits.checkInterval)
                // Not a live stream: nothing is measured and nothing is ever stopped.
                guard !Task.isCancelled, watch.isLive else { continue }
                guard watch.shouldEnd(recordedBytes: recordedBytes(), isPaused: isPaused()) else { continue }
                stop(false)
                let step = min(limits.checkInterval, limits.stopGrace / 2)
                var bytes = recordedBytes()
                var lines = watch.outputLineCount
                var lastProgress = Date()
                while true {
                    await sleep(step)
                    if Task.isCancelled { return }
                    let (newBytes, newLines) = (recordedBytes(), watch.outputLineCount)
                    if isPaused() || newBytes != bytes || newLines != lines {
                        (bytes, lines, lastProgress) = (newBytes, newLines, Date())
                    } else if Date().timeIntervalSince(lastProgress) >= limits.stopGrace {
                        stop(true)
                        return
                    }
                }
            }
        }
    }
}
