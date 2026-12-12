import XCTest
@testable import MoongateCore

/// A live recording whose broadcaster stopped must end by itself: once its files stop growing
/// and the downloader prints nothing for the idle limit, the recording is closed the way
/// Ctrl-C closes it, the recorded part is kept and the task carries on. Ordinary downloads
/// and live streams that are still sending data are never touched.
final class LiveRecordingWatchTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        dir = nil
    }

    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000_000)
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
    }

    private func liveWatch(_ clock: FakeClock, idleLimit: TimeInterval = 180) -> LiveRecordingWatch {
        let watch = LiveRecordingWatch(idleLimit: idleLimit, now: { clock.now })
        watch.noteOutput("MGLIVE|True")
        return watch
    }

    private func write(_ name: String, _ text: String = "data") throws {
        try Data(text.utf8).write(to: dir.appendingPathComponent(name))
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
    }

    // MARK: - The decision

    func testDefaultIdleLimitIsThreeMinutes() {
        XCTAssertEqual(LiveRecordingLimits().idleLimit, 180)
    }

    func testEndsALiveRecordingThatStoppedGrowingAndPrinting() {
        let clock = FakeClock()
        let watch = liveWatch(clock)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: false))
        clock.advance(179)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: false), "not yet three minutes")
        clock.advance(1)
        XCTAssertTrue(watch.shouldEnd(recordedBytes: 1_000, isPaused: false))
        XCTAssertTrue(watch.endedRecording)
        clock.advance(600)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: false), "asks only once")
    }

    func testAGrowingRecordingNeverEnds() {
        let clock = FakeClock()
        let watch = liveWatch(clock)
        var bytes: Int64 = 1_000
        for _ in 0..<40 {
            clock.advance(60)
            bytes += 500
            XCTAssertFalse(watch.shouldEnd(recordedBytes: bytes, isPaused: false))
        }
        XCTAssertFalse(watch.endedRecording)
    }

    /// A quiet stretch in a running broadcast still writes data now and then: each bit of
    /// growth starts the wait over.
    func testGrowthRestartsTheWait() {
        let clock = FakeClock()
        let watch = liveWatch(clock)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: false))
        clock.advance(170)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_001, isPaused: false))
        clock.advance(170)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_001, isPaused: false))
        clock.advance(10)
        XCTAssertTrue(watch.shouldEnd(recordedBytes: 1_001, isPaused: false))
    }

    func testDownloaderOutputRestartsTheWait() {
        let clock = FakeClock()
        let watch = liveWatch(clock)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: false))
        clock.advance(170)
        watch.noteOutput("[download] MGP|N/A|1.2MiB/s|N/A")
        clock.advance(170)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: false))
        clock.advance(10)
        XCTAssertTrue(watch.shouldEnd(recordedBytes: 1_000, isPaused: false))
    }

    func testAnOrdinaryDownloadIsNeverEnded() {
        for marker in ["MGLIVE|NA", "MGLIVE|False", nil] {
            let clock = FakeClock()
            let watch = LiveRecordingWatch(idleLimit: 180, now: { clock.now })
            if let marker { watch.noteOutput(marker) }
            XCTAssertFalse(watch.isLive)
            _ = watch.shouldEnd(recordedBytes: 1_000, isPaused: false)
            clock.advance(100_000)
            XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: false), marker ?? "no marker")
            XCTAssertFalse(watch.endedRecording)
        }
    }

    func testNothingRecordedYetIsNotAnEndedBroadcast() {
        let clock = FakeClock()
        let watch = liveWatch(clock)
        clock.advance(100_000)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 0, isPaused: false))
    }

    func testAPausedTaskDoesNotCountAsStandingStill() {
        let clock = FakeClock()
        let watch = liveWatch(clock)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: false))
        clock.advance(100_000)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: true))
        clock.advance(179)
        XCTAssertFalse(watch.shouldEnd(recordedBytes: 1_000, isPaused: false), "the wait starts over after the pause")
        clock.advance(1)
        XCTAssertTrue(watch.shouldEnd(recordedBytes: 1_000, isPaused: false))
    }

    func testThePrintArgumentsAskYtDlpWhetherTheVideoIsLive() {
        XCTAssertEqual(LiveRecordingWatch.printArguments, ["--print", "before_dl:MGLIVE|%(is_live)s"])
    }

    // MARK: - Files

    func testRecordedBytesCountsOnlyThisRunsFiles() throws {
        try write("Live [abc].mp4.part", "12345")
        try write("Live [abc].temp.mp4", "123")
        try write("Live [abc] 2.mp4.part", "1234567")   // another version of the same video
        try write("Other [xyz].mp4.part", "123456789")

        XCTAssertEqual(LiveRecordingWatch.recordedBytes(in: dir, outputNames: ["Live [abc].mp4"]), 8)
        XCTAssertEqual(LiveRecordingWatch.recordedBytes(in: dir, outputNames: []), 0)
    }

    func testSalvageRemuxesThePartIntoTheFinalName() async throws {
        try write("Live [abc].mp4.part", "transport-stream")
        let files = await LiveRecordingWatch.salvage(in: dir, outputNames: ["Live [abc].mp4"]) { part, temporary in
            XCTAssertEqual(part.lastPathComponent, "Live [abc].mp4.part")
            XCTAssertEqual(temporary.lastPathComponent, "Live [abc].temp.mp4")
            return (try? Data("remuxed".utf8).write(to: temporary)) != nil
        }
        XCTAssertEqual(files.map(\.lastPathComponent), ["Live [abc].mp4"])
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("Live [abc].mp4"), encoding: .utf8), "remuxed")
        XCTAssertFalse(exists("Live [abc].mp4.part"))
        XCTAssertFalse(exists("Live [abc].temp.mp4"))
    }

    func testSalvageKeepsTheRecordingWhenTheRemuxFails() async throws {
        try write("Live [abc].mp4.part", "transport-stream")
        let files = await LiveRecordingWatch.salvage(in: dir, outputNames: ["Live [abc].mp4"]) { _, temporary in
            try? Data("half".utf8).write(to: temporary)
            return false
        }
        XCTAssertEqual(files.map(\.lastPathComponent), ["Live [abc].mp4"])
        XCTAssertEqual(
            try String(contentsOf: dir.appendingPathComponent("Live [abc].mp4"), encoding: .utf8),
            "transport-stream"
        )
        XCTAssertFalse(exists("Live [abc].temp.mp4"), "a half-written remux is not left behind")
    }

    func testSalvageLeavesFinishedFilesAndIgnoresSubtitlesAndEmptyParts() async throws {
        try write("Done [abc].mp4", "finished")
        try write("Empty [abc].mp4.part", "")
        try write("Live [abc].en.vtt.part", "WEBVTT")
        let files = await LiveRecordingWatch.salvage(
            in: dir, outputNames: ["Done [abc].mp4", "Empty [abc].mp4", "Live [abc].en.vtt", "Missing [abc].mp4"]
        ) { _, _ in
            XCTFail("nothing here needs a remux")
            return false
        }
        XCTAssertEqual(files.map(\.lastPathComponent), ["Done [abc].mp4"])
        XCTAssertTrue(exists("Live [abc].en.vtt.part"))
    }

    /// yt-dlp was killed in the middle of its container fix-up: the final name still holds
    /// the raw recording and a half-written temporary file sits next to it.
    func testSalvageRedoesAnInterruptedFixUp() async throws {
        try write("Live [abc].mp4", "transport-stream")
        try write("Live [abc].temp.mp4", "half")
        let files = await LiveRecordingWatch.salvage(in: dir, outputNames: ["Live [abc].mp4"]) { source, temporary in
            XCTAssertEqual(source.lastPathComponent, "Live [abc].mp4")
            XCTAssertEqual(temporary.lastPathComponent, "Live [abc].temp.mp4")
            XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path), "the half-written file is gone first")
            return (try? Data("remuxed".utf8).write(to: temporary)) != nil
        }
        XCTAssertEqual(files.map(\.lastPathComponent), ["Live [abc].mp4"])
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("Live [abc].mp4"), encoding: .utf8), "remuxed")
        XCTAssertFalse(exists("Live [abc].temp.mp4"), "nothing is left in the download folder")
    }

    func testSalvageKeepsTheRecordingWhenRedoingTheFixUpFails() async throws {
        try write("Live [abc].mp4", "transport-stream")
        try write("Live [abc].temp.mp4", "half")
        let files = await LiveRecordingWatch.salvage(in: dir, outputNames: ["Live [abc].mp4"]) { _, temporary in
            try? Data("half-again".utf8).write(to: temporary)
            return false
        }
        XCTAssertEqual(files.map(\.lastPathComponent), ["Live [abc].mp4"])
        XCTAssertEqual(
            try String(contentsOf: dir.appendingPathComponent("Live [abc].mp4"), encoding: .utf8),
            "transport-stream"
        )
        XCTAssertFalse(exists("Live [abc].temp.mp4"))
    }

    // MARK: - Monitor

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Int64
        init(_ value: Int64) { stored = value }
        var value: Int64 { lock.withLock { stored } }
        func add(_ amount: Int64) { lock.withLock { stored += amount } }
    }

    /// After the polite stop yt-dlp closes the file and rewrites its container, which takes
    /// far longer than the grace for a long recording. It is working, so it is not killed.
    func testMonitorDoesNotForceADownloaderThatIsStillWriting() async {
        let clock = FakeClock()
        let watch = liveWatch(clock, idleLimit: 60)
        _ = watch.shouldEnd(recordedBytes: 500, isPaused: false)
        clock.advance(60)
        let stops = Stops()
        let bytes = Counter(500)
        let monitor = LiveRecordingWatch.monitor(
            watch,
            limits: LiveRecordingLimits(idleLimit: 60, checkInterval: 0.02, stopGrace: 0.3),
            recordedBytes: { bytes.value },
            isPaused: { false },
            stop: { stops.append($0) }
        )
        await waitUntil { !stops.values.isEmpty }
        // The fix-up file grows for five times the grace.
        let writingUntil = Date().addingTimeInterval(1.5)
        while Date() < writingUntil {
            bytes.add(100)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(stops.values, [false], "still writing: not killed, however long it takes")
        // It then hangs: nothing written for the grace, so it is ended by force.
        await waitUntil { stops.values.count == 2 }
        await monitor.value
        XCTAssertEqual(stops.values, [false, true])
    }

    func testDownloaderOutputAfterTheStopHoldsOffTheForce() async {
        let clock = FakeClock()
        let watch = liveWatch(clock, idleLimit: 60)
        _ = watch.shouldEnd(recordedBytes: 500, isPaused: false)
        clock.advance(60)
        let stops = Stops()
        let monitor = LiveRecordingWatch.monitor(
            watch,
            limits: LiveRecordingLimits(idleLimit: 60, checkInterval: 0.02, stopGrace: 0.3),
            recordedBytes: { 500 },
            isPaused: { false },
            stop: { stops.append($0) }
        )
        await waitUntil { !stops.values.isEmpty }
        let printingUntil = Date().addingTimeInterval(1.2)
        while Date() < printingUntil {
            watch.noteOutput("[FixupM3u8] Fixing MPEG-TS in MP4 container")
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(stops.values, [false])
        monitor.cancel()
        await monitor.value
    }

    private final class Stops: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Bool] = []
        var values: [Bool] { lock.withLock { stored } }
        func append(_ force: Bool) { lock.withLock { stored.append(force) } }
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testMonitorAsksTheDownloaderToStopThenForcesItAfterTheGrace() async {
        let clock = FakeClock()
        let watch = liveWatch(clock, idleLimit: 60)
        _ = watch.shouldEnd(recordedBytes: 500, isPaused: false)
        clock.advance(60)
        let stops = Stops()
        let monitor = LiveRecordingWatch.monitor(
            watch,
            limits: LiveRecordingLimits(idleLimit: 60, checkInterval: 0.02, stopGrace: 0.05),
            recordedBytes: { 500 },
            isPaused: { false },
            stop: { stops.append($0) }
        )
        await waitUntil { stops.values.count == 2 }
        await monitor.value
        XCTAssertEqual(stops.values, [false, true], "first a polite stop, then by force")
    }

    func testMonitorDoesNotForceADownloaderThatExitedInTime() async {
        let clock = FakeClock()
        let watch = liveWatch(clock, idleLimit: 60)
        _ = watch.shouldEnd(recordedBytes: 500, isPaused: false)
        clock.advance(60)
        let stops = Stops()
        let monitor = LiveRecordingWatch.monitor(
            watch,
            limits: LiveRecordingLimits(idleLimit: 60, checkInterval: 0.02, stopGrace: 5),
            recordedBytes: { 500 },
            isPaused: { false },
            stop: { stops.append($0) }
        )
        await waitUntil { !stops.values.isEmpty }
        monitor.cancel()   // the downloader exited
        await monitor.value
        XCTAssertEqual(stops.values, [false])
    }

    func testMonitorLeavesAnOrdinaryDownloadAlone() async {
        let clock = FakeClock()
        let watch = LiveRecordingWatch(idleLimit: 0, now: { clock.now })
        let stops = Stops()
        let measured = Stops()
        let monitor = LiveRecordingWatch.monitor(
            watch,
            limits: LiveRecordingLimits(idleLimit: 0, checkInterval: 0.01, stopGrace: 0.01),
            recordedBytes: { measured.append(true); return 500 },
            isPaused: { false },
            stop: { stops.append($0) }
        )
        try? await Task.sleep(nanoseconds: 200_000_000)
        monitor.cancel()
        await monitor.value
        XCTAssertEqual(stops.values, [])
        XCTAssertEqual(measured.values, [], "an ordinary download is not even measured")
    }

    // MARK: - Through the engine, with a stand-in downloader

    /// Points the engine at stand-in `yt-dlp` and `ffmpeg` scripts for the length of `body`.
    private func withStandInTools(downloader script: String, _ body: () async throws -> Void) async throws {
        let tools = dir.appendingPathComponent("tools", isDirectory: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let ytdlp = tools.appendingPathComponent("yt-dlp")
        let ffmpeg = tools.appendingPathComponent("ffmpeg")
        try Data(script.utf8).write(to: ytdlp)
        // Stands in for the remux: copies the file after `-i` to the last argument.
        try Data("""
        #!/usr/bin/perl
        my $in = ""; for my $i (0..$#ARGV) { $in = $ARGV[$i + 1] if $ARGV[$i] eq "-i"; }
        open(my $src, "<", $in) or exit 1; local $/; my $data = <$src>; close($src);
        open(my $dst, ">", $ARGV[-1]) or exit 1; print $dst "remuxed:" . $data; close($dst);
        """.utf8).write(to: ffmpeg)
        for tool in [ytdlp, ffmpeg] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
        let overrides = ["MOONGATE_YTDLP_PATH": ytdlp.path, "MOONGATE_FFMPEG_PATH": ffmpeg.path]
        let previous = overrides.keys.reduce(into: [String: String?]()) {
            $0[$1] = ProcessInfo.processInfo.environment[$1]
        }
        for (key, value) in overrides { setenv(key, value, 1) }
        defer {
            for (key, value) in previous {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        try await body()
    }

    private func engine(_ limits: LiveRecordingLimits) -> YtDlpEngine {
        YtDlpEngine(cookieJars: .directory(dir.appendingPathComponent("cookies")), liveRecording: limits)
    }

    private func request(into folder: URL) -> DownloadRequest {
        DownloadRequest(
            url: "https://example.com/live", videoID: "abc", formatID: "best",
            subtitleLangs: [], autoSubtitleLangs: [],
            destinationDirectory: folder, outputFormat: .original
        )
    }

    /// The stand-in records a little, then sits there for ever, as ffmpeg does once the
    /// broadcaster is gone. The engine must close it, keep the recording and return normally.
    func testEngineClosesAnEndedLiveRecordingAndKeepsWhatWasRecorded() async throws {
        let folder = dir.appendingPathComponent("out", isDirectory: true)
        let script = """
        #!/usr/bin/perl
        $| = 1;
        my $dest = ""; for my $i (0..$#ARGV) { $dest = $ARGV[$i + 1] if $ARGV[$i] eq "-P"; }
        print "MGLIVE|True\\n";
        print "[download] Destination: $dest/Live [abc].mp4\\n";
        open(my $f, ">", "$dest/Live [abc].mp4.part"); print $f "recorded"; close($f);
        $SIG{INT} = sub {
            open(my $m, ">", "$dest/closed-politely"); close($m);
            print STDERR "ERROR: Interrupted by user\\n";
            exit 1;
        };
        sleep 1 while 1;
        """
        try await withStandInTools(downloader: script) {
            let started = Date()
            let result = try await engine(LiveRecordingLimits(idleLimit: 0.6, checkInterval: 0.1, stopGrace: 20))
                .download(request(into: folder), control: TaskControlToken()) { _ in }

            XCTAssertEqual(result.files.map(\.lastPathComponent), ["Live [abc].mp4"])
            XCTAssertEqual(
                try String(contentsOf: folder.appendingPathComponent("Live [abc].mp4"), encoding: .utf8),
                "remuxed:recorded",
                "the recorded part is rewritten into the finished file"
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Live [abc].mp4.part").path))
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: folder.appendingPathComponent("closed-politely").path),
                "the downloader is interrupted, not killed, so it can close the file"
            )
            XCTAssertLessThan(Date().timeIntervalSince(started), 15, "ended by the watch, not by the 20 s force stop")
        }
    }

    /// Interrupted, the real yt-dlp does not die: it renames the recording to its final name
    /// and rewrites the container, which outlasts the stop grace for a long recording. The
    /// engine must let it finish instead of killing it half-way.
    func testEngineLetsTheDownloaderFinishItsFixUpAfterTheStop() async throws {
        let folder = dir.appendingPathComponent("out", isDirectory: true)
        let script = """
        #!/usr/bin/perl
        $| = 1;
        my $dest = ""; for my $i (0..$#ARGV) { $dest = $ARGV[$i + 1] if $ARGV[$i] eq "-P"; }
        print "MGLIVE|True\\n";
        print "[download] Destination: $dest/Live [abc].mp4\\n";
        open(my $f, ">", "$dest/Live [abc].mp4.part"); print $f "recorded"; close($f);
        my $stop = 0;
        $SIG{INT} = sub { $stop = 1; };
        select(undef, undef, undef, 0.1) while !$stop;
        rename("$dest/Live [abc].mp4.part", "$dest/Live [abc].mp4");
        for my $i (1..20) {
            open(my $t, ">>", "$dest/Live [abc].temp.mp4"); print $t "x"; close($t);
            select(undef, undef, undef, 0.1);
        }
        open(my $t, ">", "$dest/Live [abc].temp.mp4"); print $t "fixed-by-downloader"; close($t);
        rename("$dest/Live [abc].temp.mp4", "$dest/Live [abc].mp4");
        print "$dest/Live [abc].mp4\\n";
        exit 0;
        """
        try await withStandInTools(downloader: script) {
            let result = try await engine(LiveRecordingLimits(idleLimit: 0.6, checkInterval: 0.1, stopGrace: 0.5))
                .download(request(into: folder), control: TaskControlToken()) { _ in }

            XCTAssertEqual(result.files.map(\.lastPathComponent), ["Live [abc].mp4"])
            XCTAssertEqual(
                try String(contentsOf: folder.appendingPathComponent("Live [abc].mp4"), encoding: .utf8),
                "fixed-by-downloader",
                "the 2 s fix-up outlasts the 0.5 s grace and is still allowed to finish"
            )
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: folder.appendingPathComponent("Live [abc].temp.mp4").path)
            )
        }
    }

    /// Same silence, but yt-dlp did not call it a live stream: the download is left to finish.
    func testEngineNeverInterruptsAnOrdinaryDownloadThatGoesQuiet() async throws {
        let folder = dir.appendingPathComponent("out", isDirectory: true)
        let script = """
        #!/usr/bin/perl
        $| = 1;
        my $dest = ""; for my $i (0..$#ARGV) { $dest = $ARGV[$i + 1] if $ARGV[$i] eq "-P"; }
        print "MGLIVE|NA\\n";
        print "[download] Destination: $dest/Clip [abc].mp4\\n";
        open(my $f, ">", "$dest/Clip [abc].mp4.part"); print $f "video"; close($f);
        $SIG{INT} = sub { open(my $m, ">", "$dest/interrupted"); close($m); exit 1; };
        sleep 2;
        rename("$dest/Clip [abc].mp4.part", "$dest/Clip [abc].mp4");
        print "$dest/Clip [abc].mp4\\n";
        """
        try await withStandInTools(downloader: script) {
            let result = try await engine(LiveRecordingLimits(idleLimit: 0.3, checkInterval: 0.05, stopGrace: 0.2))
                .download(request(into: folder), control: TaskControlToken()) { _ in }

            XCTAssertEqual(result.files.map(\.lastPathComponent), ["Clip [abc].mp4"])
            XCTAssertEqual(
                try String(contentsOf: folder.appendingPathComponent("Clip [abc].mp4"), encoding: .utf8), "video"
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("interrupted").path))
        }
    }
}
