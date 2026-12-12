#if !os(Windows)
import XCTest
@testable import MoongateCore

/// Small /bin/sh scripts stand in for ffmpeg, whisper-cli and a recognition sidecar.
/// They ignore their arguments, except that the last one is the output file.
final class LocalRecognitionWatchdogTests: XCTestCase {
    private var directory: URL!

    /// Short intervals so a stall shows within a second.
    private let quickWatchdog = LocalRecognitionWatchdog(stallTimeout: 0.8, checkInterval: 0.1, terminateGrace: 0.5)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-asr-watchdog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Stall

    func testSilentProcessIsStoppedAndReportedAsStalledLocalRecognition() async throws {
        let script = try makeScript("exec /bin/sleep 30")
        let extractor = ProcessASRAudioExtractor(watchdog: quickWatchdog)
        let started = Date()

        do {
            _ = try await extractor.extractAudio(plan: plan(script), control: nil) { _ in }
            XCTFail("a silent process must not count as finished")
        } catch let error as LocalRecognitionStalledError {
            XCTAssertEqual(error.localizedDescription, CoreL10n.t(L.Core.errorLocalRecognitionStalled))
            let failure = try XCTUnwrap((error as Error).moongateFailure)
            XCTAssertEqual(failure.stage, .transcribe)
            XCTAssertEqual(failure.recognitionEngine, .local)
            // Not "set recognition up": the files are there, the run just hung.
            XCTAssertNotEqual(failure.kind, .recognitionUnavailable)
        }

        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
        let pid = try XCTUnwrap(recordedPID())
        XCTAssertTrue(waitUntilGone(pid), "the stalled process must be gone")
    }

    func testStallMessageIsLocalizedInEveryLanguage() {
        XCTAssertEqual(
            LocalizedStrings.string(L.Core.errorLocalRecognitionStalled, language: .zhHans),
            "本机识别卡住了，已停止"
        )
        for language in ResolvedLanguage.allCases {
            XCTAssertNotEqual(
                LocalizedStrings.string(L.Core.errorLocalRecognitionStalled, language: language),
                L.Core.errorLocalRecognitionStalled
            )
        }
    }

    func testProcessThatIgnoresSIGTERMIsKilledAfterTheGracePeriod() async throws {
        let script = try makeScript("trap '' TERM\nwhile :; do /bin/sleep 1; done")
        let extractor = ProcessASRAudioExtractor(watchdog: quickWatchdog)

        do {
            _ = try await extractor.extractAudio(plan: plan(script), control: nil) { _ in }
            XCTFail("a silent process must not count as finished")
        } catch is LocalRecognitionStalledError {}

        let pid = try XCTUnwrap(recordedPID())
        XCTAssertTrue(waitUntilGone(pid), "SIGKILL must follow an ignored SIGTERM")
    }

    func testWhisperRunnerReportsAStall() async throws {
        let script = try makeScript("exec /bin/sleep 30")
        let runner = ProcessASRCommandRunner(watchdog: quickWatchdog)
        let plan = WhisperCppCommandPlan(
            runtime: ASRRuntimeInfo(executableURL: script),
            modelURL: directory.appendingPathComponent("model.bin"),
            request: ASRRequest(
                audioURL: directory.appendingPathComponent("audio.wav"),
                languageCode: "ja",
                modelID: "whisper.cpp:base",
                cacheKey: "watchdog"
            ),
            outputBaseURL: directory.appendingPathComponent("transcript")
        )

        do {
            _ = try await runner.runWhisper(plan: plan, control: nil) { _ in }
            XCTFail("a silent whisper run must not count as finished")
        } catch is LocalRecognitionStalledError {}
    }

    // MARK: Not a stall

    func testChattyProcessOutlivesTheStallInterval() async throws {
        // 2.4 s of work, a progress line every 0.2 s: three stall intervals, never silent.
        let script = try makeScript("""
        i=0
        while [ $i -lt 12 ]; do echo "progress = $i%" >&2; /bin/sleep 0.2; i=$((i+1)); done
        : > "$out"
        """)
        let extractor = ProcessASRAudioExtractor(watchdog: quickWatchdog)

        let output = try await extractor.extractAudio(plan: plan(script), control: nil) { _ in }

        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    }

    func testGrowingOutputFileCountsAsProgressWithoutAnyOutput() async throws {
        let script = try makeScript("""
        i=0
        while [ $i -lt 12 ]; do printf x >> "$out"; /bin/sleep 0.2; i=$((i+1)); done
        """)
        let extractor = ProcessASRAudioExtractor(watchdog: quickWatchdog)

        let output = try await extractor.extractAudio(plan: plan(script), control: nil) { _ in }

        XCTAssertEqual(try Data(contentsOf: output).count, 12)
    }

    func testPausedTaskIsNotTakenForAStall() async throws {
        let script = try makeScript("/bin/sleep 0.5\n: > \"$out\"")
        let control = TaskControlToken()
        let extractor = ProcessASRAudioExtractor(watchdog: quickWatchdog)
        let plan = plan(script)
        let run = Task { try await extractor.extractAudio(plan: plan, control: control, progress: { _ in }) }
        let pid = try await waitForRecordedPID()

        // Paused (SIGSTOP) for more than two stall intervals: silent by design.
        XCTAssertTrue(control.pause())
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(kill(pid, 0), 0, "a paused process must be left alone")
        XCTAssertTrue(control.resume())

        let output = try await run.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    }

    // MARK: Cancel

    func testCancellingTheTaskKillsTheChild() async throws {
        let script = try makeScript("exec /bin/sleep 30")
        let extractor = ProcessASRAudioExtractor(watchdog: LocalRecognitionWatchdog(stallTimeout: 60))
        let plan = plan(script)
        let run = Task { try await extractor.extractAudio(plan: plan, control: nil, progress: { _ in }) }
        let pid = try await waitForRecordedPID()

        run.cancel()

        do {
            _ = try await run.value
            XCTFail("a cancelled run must throw")
        } catch is CancellationError {}
        XCTAssertTrue(waitUntilGone(pid), "cancel must kill the child")
    }

    func testCancellingTheControlTokenStillEndsTheChild() async throws {
        let script = try makeScript("exec /bin/sleep 30")
        let extractor = ProcessASRAudioExtractor(watchdog: LocalRecognitionWatchdog(stallTimeout: 60))
        let control = TaskControlToken()
        let plan = plan(script)
        let run = Task { try await extractor.extractAudio(plan: plan, control: control, progress: { _ in }) }
        let pid = try await waitForRecordedPID()
        XCTAssertEqual(control.currentPID, pid, "the child is registered with the control token")

        control.cancel()

        do {
            _ = try await run.value
            XCTFail("a run ended by its control token must throw")
        } catch {
            XCTAssertFalse(error is LocalRecognitionStalledError)
        }
        XCTAssertTrue(waitUntilGone(pid), "the control token must still end the child")
        XCTAssertEqual(control.currentPID, 0, "the pid is cleared when the stage ends")
    }

    // MARK: Helpers

    /// A script that records its pid, then runs `body` with `$out` set to its last argument.
    private func makeScript(_ body: String, name: String = "tool.sh") throws -> URL {
        let url = directory.appendingPathComponent(name)
        let pidFile = directory.appendingPathComponent("pid").path
        let script = """
        #!/bin/sh
        echo $$ > '\(pidFile)'
        for out; do :; done
        \(body)
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func plan(_ script: URL) -> ASRAudioExtractionPlan {
        ASRAudioExtractionPlan(
            ffmpegURL: script,
            inputURL: directory.appendingPathComponent("video.mp4"),
            outputURL: directory.appendingPathComponent("audio.wav")
        )
    }

    private func recordedPID() -> Int32? {
        let url = directory.appendingPathComponent("pid")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func waitForRecordedPID() async throws -> Int32 {
        for _ in 0..<200 {
            if let pid = recordedPID() { return pid }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw XCTSkip("the test script did not start in time")
    }

    /// Waits until `pid` is gone, at most 10 seconds.
    private func waitUntilGone(_ pid: Int32) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return true }
            usleep(50_000)
        }
        return false
    }
}
#endif
