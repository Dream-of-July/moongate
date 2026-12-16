import AVFoundation
import CoreText
import Foundation
import XCTest
@testable import MoongateCore

/// Reading text out of a video's picture. The clips are made here with AVFoundation, with
/// known text at a known place and time; Vision runs on this Mac and nothing is uploaded.
final class ScreenTextRecogniserTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("screen-text-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Which frames are read

    func testTextIsReadAtMostEveryOneAndAHalfSecondsAndOnlyWhenThePictureChanged() {
        var sampler = ScreenTextSampler()
        let blank = grid(0)
        let other = grid(0, changing: 0..<40, to: 200)

        XCTAssertTrue(sampler.shouldRecognise(time: 0, grid: blank), "The first frame is always read")
        sampler.add(time: 0, grid: blank, lines: [])
        XCTAssertFalse(sampler.shouldRecognise(time: 0.5, grid: other), "Changed, but too soon")
        XCTAssertFalse(sampler.shouldRecognise(time: 1.0, grid: other))
        XCTAssertTrue(sampler.shouldRecognise(time: 1.5, grid: other))
        XCTAssertFalse(sampler.shouldRecognise(time: 1.5, grid: blank), "Late enough, but nothing changed")
        XCTAssertFalse(sampler.shouldRecognise(time: 7.5, grid: blank), "No text, no change: not yet")
        XCTAssertTrue(sampler.shouldRecognise(time: 8.0, grid: blank), "A still picture is looked at again eventually")
    }

    func testWhileTextIsThereItIsReadAgainEveryFourSeconds() {
        var sampler = ScreenTextSampler()
        let picture = grid(0)
        sampler.add(time: 0, grid: picture, lines: [line("EXIT")])

        XCTAssertFalse(sampler.shouldRecognise(time: 3.5, grid: picture))
        XCTAssertTrue(sampler.shouldRecognise(time: 4.0, grid: picture))
    }

    func testTheDecisionWithoutTheLastReadingIsTheSamplersRule() {
        let settings = ScreenTextRecognitionSettings.standard
        let still = grid(0)
        let changed = grid(0, changing: 0..<40, to: 200)
        func decision(_ time: Double, _ grid: [UInt8]) -> ScreenTextSampler.Decision {
            ScreenTextSampler.decision(time: time, grid: grid, lastTime: 0, lastGrid: still, settings: settings)
        }
        XCTAssertEqual(decision(1.0, changed), .skip, "too soon")
        XCTAssertEqual(decision(1.5, changed), .read)
        XCTAssertEqual(decision(3.5, still), .skip)
        XCTAssertEqual(decision(4.0, still), .readIfLastHadText, "only the last reading's lines can tell")
        XCTAssertEqual(decision(8.0, still), .read)

        // Resolved with the last reading's lines, it is what the sampler decides.
        for hadText in [false, true] {
            var sampler = ScreenTextSampler(settings: settings)
            sampler.add(time: 0, grid: still, lines: hadText ? [line("EXIT")] : [])
            for (time, picture) in [(1.0, changed), (1.5, changed), (3.5, still), (4.0, still), (6.0, still), (8.0, still)] {
                XCTAssertEqual(
                    decision(time, picture).resolve(lastHadText: hadText),
                    sampler.shouldRecognise(time: time, grid: picture),
                    "at \(time), text: \(hadText)"
                )
            }
        }
    }

    func testTheTracksOfAScanLastUntilTheNextFrameButNotPastTheEnd() {
        let box = ScreenTextBox(x: 0.25, y: 0.5, width: 0.25, height: 0.1)
        let scan = ScreenTextRecogniser.Scan(
            observations: [1.0, 1.5, 2.0, 8.5, 9.0].map {
                ScreenTextObservation(time: $0, text: $0 < 5 ? "EXIT" : "OPEN", box: box, confidence: 0.9)
            },
            aspect: 16.0 / 9.0, duration: 9.2, recognitionCount: 2
        )
        let tracks = ScreenTextRecogniser.tracks(from: scan, constants: .standard, settings: .standard)
        XCTAssertEqual(tracks.map(\.text), ["EXIT", "OPEN"])
        XCTAssertEqual(tracks.map(\.end), [2.5, 9.2])
        XCTAssertEqual(tracks[0].duration, 1.5, "three frames half a second apart")
        XCTAssertEqual(
            ScreenTextRecognitionSettings.recogniserVersion, 4,
            "tracks of version 1 end a frame early; version 2 dropped every unsure text; version 3 cut name cards into pieces"
        )
    }

    func testASmallFlickerIsNotAChange() {
        let settings = ScreenTextRecognitionSettings.standard
        let base = grid(100)
        XCTAssertFalse(ScreenTextSampler.changed(base, grid(100 + UInt8(settings.cellChangeThreshold)), settings: settings))
        // 1% of 576 cells is 5.76: five cells are not enough, six are.
        XCTAssertFalse(ScreenTextSampler.changed(base, grid(100, changing: 0..<5, to: 200), settings: settings))
        XCTAssertTrue(ScreenTextSampler.changed(base, grid(100, changing: 0..<6, to: 200), settings: settings))
    }

    func testFramesBetweenTwoReadingsAreFilledIn() {
        var sampler = ScreenTextSampler()
        let settings = sampler.settings
        let box = ScreenTextBox(x: 0.25, y: 0.5, width: 0.25, height: 0.1)
        let without = grid(20)
        let with = grid(20, under: box, to: 220, settings: settings)
        let sign = ScreenTextFrameLine(text: "EXIT", box: box, confidence: 0.9)

        // Read at 0 (nothing), 1.5 (the sign), 3.0 (the sign), 4.5 (nothing).
        sampler.add(time: 0, grid: without, lines: [])
        sampler.add(time: 0.5, grid: without, lines: nil)
        sampler.add(time: 1.0, grid: with, lines: nil)
        sampler.add(time: 1.5, grid: with, lines: [sign])
        sampler.add(time: 2.0, grid: with, lines: nil)
        sampler.add(time: 2.5, grid: with, lines: nil)
        sampler.add(time: 3.0, grid: with, lines: [sign])
        sampler.add(time: 3.5, grid: with, lines: nil)
        sampler.add(time: 4.0, grid: without, lines: nil)
        sampler.add(time: 4.5, grid: without, lines: [])
        sampler.finish()

        XCTAssertEqual(sampler.recognitionCount, 4)
        XCTAssertEqual(
            sampler.observations.map(\.time).sorted(), [1.0, 1.5, 2.0, 2.5, 3.0, 3.5],
            "There from the frame the cells under it changed to the last frame they looked the same"
        )
        XCTAssertEqual(sampler.observations.filter(\.wasRead).map(\.time).sorted(), [1.5, 3.0], "only these were read")
        let tracks = ScreenTextTracker.tracks(from: sampler.observations)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(tracks.first?.start, 1.0)
        XCTAssertEqual(tracks.first?.end, 3.5)
    }

    func testTextStillThereWhenTheVideoEndsKeepsItsLastFrames() {
        var sampler = ScreenTextSampler()
        let picture = grid(50)
        sampler.add(time: 0, grid: picture, lines: [line("EXIT")])
        sampler.add(time: 0.5, grid: picture, lines: nil)
        sampler.add(time: 1.0, grid: picture, lines: nil)
        sampler.finish()

        XCTAssertEqual(sampler.observations.map(\.time), [0, 0.5, 1.0])
    }

    // MARK: Boxes and crops

    func testVisionCornersBecomeATopLeftBox() {
        // Bottom-left origin: this text sits in the upper left of the picture.
        let box = ScreenTextRecogniser.topLeftBox(corners: [
            CGPoint(x: 0.1, y: 0.9), CGPoint(x: 0.4, y: 0.9), CGPoint(x: 0.1, y: 0.8), CGPoint(x: 0.4, y: 0.8),
        ])
        XCTAssertEqual(box.x, 0.1, accuracy: 1e-9)
        XCTAssertEqual(box.y, 0.1, accuracy: 1e-9)
        XCTAssertEqual(box.width, 0.3, accuracy: 1e-9)
        XCTAssertEqual(box.height, 0.1, accuracy: 1e-9)

        let clipped = ScreenTextRecogniser.topLeftBox(corners: [
            CGPoint(x: -0.2, y: 1.3), CGPoint(x: 0.5, y: 1.3), CGPoint(x: -0.2, y: 0.5), CGPoint(x: 0.5, y: 0.5),
        ])
        XCTAssertEqual(clipped, ScreenTextBox(x: 0, y: 0, width: 0.5, height: 0.5), "Kept inside the picture")
    }

    func testACropGrowsTheBoxByFortyPercentAndStaysSmall() throws {
        let frame = try XCTUnwrap(Self.picture(width: 1920, height: 1080) { _ in })
        let data = try XCTUnwrap(
            ScreenTextFrameGrabber.jpegCrop(of: frame, box: ScreenTextBox(x: 0.25, y: 0.25, width: 0.5, height: 0.25))
        )
        XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8], "A JPEG")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let crop = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // 0.5 × 1.8 of 1920 = 1728 wide, 0.25 × 1.8 of 1080 = 486 high, scaled to 384 on the long side.
        XCTAssertEqual(crop.width, ScreenTextFrameGrabber.maximumLongSide)
        XCTAssertEqual(Double(crop.height), 384.0 * 486 / 1728, accuracy: 1.5)
        XCTAssertLessThan(data.count, 60_000)

        XCTAssertNil(ScreenTextFrameGrabber.jpegCrop(of: frame, box: ScreenTextBox(x: 2, y: 2, width: 0, height: 0)))
    }

    // MARK: Cache

    func testTheCacheKeyIsTheFilesSizeAndTimeTheVersionAndTheLanguage() throws {
        let video = directory.appendingPathComponent("a.mp4")
        try Data(repeating: 7, count: 1234).write(to: video)
        let modified = Date(timeIntervalSince1970: 1_700_000_000.5)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: video.path)

        let key = try XCTUnwrap(ScreenTextRecognitionCache.key(for: video, sourceLanguage: "ja", version: 3))
        XCTAssertEqual(key, "v3-1234-1700000000500-ja")
        XCTAssertEqual(
            ScreenTextRecognitionCache.key(for: video, sourceLanguage: "../../etc", version: 3), "v3-1234-1700000000500-etc",
            "Nothing of the hint can leave the cache folder"
        )
        XCTAssertEqual(ScreenTextRecognitionCache.key(for: video, sourceLanguage: nil, version: 3), "v3-1234-1700000000500-auto")

        // The same bytes somewhere else are the same video.
        let copy = directory.appendingPathComponent("b.mp4")
        try FileManager.default.copyItem(at: video, to: copy)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: copy.path)
        XCTAssertEqual(ScreenTextRecognitionCache.key(for: copy, sourceLanguage: "ja", version: 3), key)

        try Data(repeating: 7, count: 1235).write(to: video)
        XCTAssertNotEqual(ScreenTextRecognitionCache.key(for: video, sourceLanguage: "ja", version: 3), key)
        XCTAssertNil(ScreenTextRecognitionCache.key(for: directory.appendingPathComponent("missing.mp4"), sourceLanguage: nil))
    }

    func testTracksSurviveTheCache() throws {
        let cache = ScreenTextRecognitionCache(directory: directory.appendingPathComponent("cache"))
        let track = ScreenTextTrack(
            text: "EXIT\n出口", start: 1, end: 3.5, box: ScreenTextBox(x: 0.1, y: 0.2, width: 0.3, height: 0.1),
            samples: [.init(time: 1, box: ScreenTextBox(x: 0.1, y: 0.2, width: 0.3, height: 0.1))],
            drift: .init(centre: 0.01, heightChange: 0.02), meanConfidence: 0.8
        )
        cache.store(ScreenTextRecognition(tracks: [track], aspect: 1.5, duration: 9), key: "v1-1-1-auto")

        let loaded = try XCTUnwrap(cache.load(key: "v1-1-1-auto"))
        XCTAssertEqual(loaded, ScreenTextRecognition(tracks: [track], aspect: 1.5, duration: 9, cacheHit: true))
        XCTAssertNil(cache.load(key: "v1-1-2-auto"))
    }

    // MARK: A real clip

    func testReadsKnownTextAtItsPlaceAndTime() async throws {
        let clip = try await makeClip()
        let recogniser = ScreenTextRecogniser(cache: nil, decoder: .systemOnly)
        let events = EventLog()

        let scan = try await recogniser.observations(in: clip.url, sourceLanguage: "en") { events.add($0) }
        let tracks = ScreenTextTracker.tracks(from: scan.observations)

        let track = try XCTUnwrap(
            tracks.first { ScreenTextMetrics.similarity($0.text, clip.text) >= 0.8 },
            "Recognised: \(tracks.map(\.text))"
        )
        // Loose on purpose: what Vision returns shifts a little between system versions.
        XCTAssertEqual(track.box.x, clip.box.x, accuracy: 0.03)
        XCTAssertEqual(track.box.y, clip.box.y, accuracy: 0.03)
        XCTAssertEqual(track.box.maxX, clip.box.maxX, accuracy: 0.03)
        XCTAssertEqual(track.box.maxY, clip.box.maxY, accuracy: 0.03)
        XCTAssertEqual(track.start, clip.shownFrom, accuracy: 0.6)
        XCTAssertEqual(track.end, clip.shownUntil, accuracy: 0.6)

        XCTAssertEqual(scan.aspect, 16.0 / 9.0, accuracy: 0.01)
        XCTAssertEqual(scan.duration, clip.duration, accuracy: 0.3)
        XCTAssertLessThanOrEqual(scan.recognitionCount, 6, "Six seconds are read a handful of times, not twelve")
        XCTAssertEqual(events.all.first, .preparing, "The first reading is announced, it can take a while")
        XCTAssertEqual(events.all.last, .progress(1))
    }

    func testReadingSeveralFramesAtOnceGivesWhatReadingOneAfterTheOtherGives() async throws {
        let clip = try await makeClip(seconds: 12)
        var oneByOne = ScreenTextRecognitionSettings()
        oneByOne.concurrentRecognitions = 1
        var together = ScreenTextRecognitionSettings()
        together.concurrentRecognitions = 3
        XCTAssertEqual(ScreenTextRecognitionSettings.standard.concurrentRecognitions, 3)

        let first = try await ScreenTextRecogniser(settings: oneByOne, cache: nil, decoder: .systemOnly)
            .observations(in: clip.url, sourceLanguage: "en")
        let events = EventLog()
        let second = try await ScreenTextRecogniser(settings: together, cache: nil, decoder: .systemOnly)
            .observations(in: clip.url, sourceLanguage: "en") { events.add($0) }
        XCTAssertFalse(first.observations.isEmpty)
        XCTAssertEqual(second.observations, first.observations)
        XCTAssertEqual(second.recognitionCount, first.recognitionCount)
        XCTAssertEqual(events.all.first, .preparing)
        XCTAssertEqual(events.all.last, .progress(1))
        let progress = events.all.compactMap { event -> Double? in
            if case .progress(let value) = event { return value } else { return nil }
        }
        XCTAssertEqual(progress, progress.sorted(), "progress only moves forward")
    }

    func testCancellingTheScanCancelsTheReadingsInFlightAtOnce() async throws {
        // Readings run in tasks of their own, which would not see the scan's
        // cancellation: each would keep Vision busy until it finished.
        let readings = ScreenTextReadingTasks<Int>()
        let started = AsyncStream<Void>.makeStream()
        let scan = Task {
            try await withTaskCancellationHandler {
                let reading = readings.start {
                    started.continuation.yield()
                    try await Task.sleep(for: .seconds(30))
                    return 1
                }
                return try await reading.value
            } onCancel: {
                readings.cancelAll()
            }
        }
        var waiting = started.stream.makeAsyncIterator()
        _ = await waiting.next()
        let clock = ContinuousClock()
        let begin = clock.now
        scan.cancel()
        do {
            _ = try await scan.value
            XCTFail("a cancelled reading gives no lines")
        } catch is CancellationError {}
        XCTAssertLessThan(clock.now - begin, .seconds(5), "the reading stopped with the scan")
        XCTAssertEqual(readings.runningCount, 0)

        // A reading started after the scan ended is cancelled at once.
        let late = readings.start { try await Task.sleep(for: .seconds(30)); return 2 }
        do {
            _ = try await late.value
            XCTFail("started after the end")
        } catch is CancellationError {}
    }

    func testCancellingMidScanStartsNoMoreReadingsAndCachesNothing() async throws {
        // Both ways a job is cancelled: its token (the cancel button) and its task.
        for viaToken in [true, false] {
            let video = directory.appendingPathComponent("stand-in-\(viaToken).mp4")
            try Data("frames come from the stand-in reader".utf8).write(to: video)
            let cache = ScreenTextRecognitionCache(directory: directory.appendingPathComponent("cache-\(viaToken)"))
            let recogniser = ScreenTextRecogniser(cache: cache, locator: Self.noTools, decoder: .ffmpegOnly)
            let control = TaskControlToken()
            let readings = ReadingLog()
            // Every frame looks different, so every 1.5 s one is read; each reading
            // takes far longer than the test, unless it is cancelled.
            let reader = ChangingFrames(count: 200)
            let read: @Sendable (CGImage) async throws -> [ScreenTextFrameLine] = { _ in
                readings.started()
                try await Task.sleep(for: .seconds(30))
                readings.ended()
                return []
            }

            let job = Task {
                try await recogniser.recognise(video: video, sourceLanguage: "en", constants: .standard, control: control) {
                    try await recogniser.scan(reader: reader, read: read, control: control, onEvent: { _ in })
                }
            }
            // Three readings at once, then the scan waits for the oldest.
            try await readings.waitUntil(3)
            let clock = ContinuousClock()
            let begin = clock.now
            if viaToken { control.cancel() } else { job.cancel() }
            do {
                _ = try await job.value
                XCTFail("a cancelled scan gives no tracks")
            } catch {
                guard case MoongateError.cancelled = error else { return XCTFail("\(error)") }
            }
            XCTAssertLessThan(clock.now - begin, .seconds(5), "the readings in flight stopped with the job")
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(readings.count, 3, "no reading started after the cancellation")
            XCTAssertEqual(readings.finished, 0, "the readings in flight were cut short")
            XCTAssertLessThan(reader.handedOut, 200, "decoding stopped too")
            XCTAssertNil(recogniser.cachedRecognition(video: video, sourceLanguage: "en"))
            let written = (try? FileManager.default.contentsOfDirectory(atPath: cache.directory.path)) ?? []
            XCTAssertTrue(written.isEmpty, "nothing was written to the cache: \(written)")
        }
    }

    func testASecondRunComesFromTheCacheWithoutReadingAnything() async throws {
        let clip = try await makeClip()
        let cache = ScreenTextRecognitionCache(directory: directory.appendingPathComponent("cache"))
        let recogniser = ScreenTextRecogniser(cache: cache, decoder: .systemOnly)
        XCTAssertNil(recogniser.cachedRecognition(video: clip.url, sourceLanguage: "en"))

        let first = try await recogniser.recognise(video: clip.url, sourceLanguage: "en")
        XCTAssertFalse(first.cacheHit)
        XCTAssertFalse(first.tracks.isEmpty)

        let events = EventLog()
        // A decoder that cannot work proves nothing is decoded or read the second time.
        let cachedOnly = ScreenTextRecogniser(
            cache: cache, locator: Self.noTools, decoder: .ffmpegOnly
        )
        let second = try await cachedOnly.recognise(video: clip.url, sourceLanguage: "en") { events.add($0) }
        XCTAssertTrue(second.cacheHit)
        XCTAssertEqual(second.tracks, first.tracks)
        XCTAssertTrue(events.all.isEmpty)
        XCTAssertNotNil(recogniser.cachedRecognition(video: clip.url, sourceLanguage: "en"))

        // Another language hint is another reading.
        XCTAssertNil(recogniser.cachedRecognition(video: clip.url, sourceLanguage: "ja"))
    }

    func testCancellingStopsTheReading() async throws {
        let clip = try await makeClip(seconds: 20)
        let recogniser = ScreenTextRecogniser(cache: nil, decoder: .systemOnly)
        let control = TaskControlToken()
        let events = EventLog()

        do {
            _ = try await recogniser.observations(in: clip.url, sourceLanguage: "en", control: control) { event in
                events.add(event)
                // As soon as the first frame is about to be read.
                control.cancel()
            }
            XCTFail("Expected cancellation")
        } catch {
            guard case MoongateError.cancelled = error else { return XCTFail("\(error)") }
        }
        let progress = events.all.compactMap { event -> Double? in
            if case .progress(let fraction) = event { return fraction }
            return nil
        }
        XCTAssertLessThan(progress.max() ?? 0, 0.2, "It stopped at the next frame, not at the end")
    }

    func testAnAlreadyCancelledTaskReadsNothing() async throws {
        let clip = try await makeClip()
        let control = TaskControlToken()
        control.cancel()
        let events = EventLog()
        do {
            _ = try await ScreenTextRecogniser(cache: nil, decoder: .systemOnly)
                .observations(in: clip.url, sourceLanguage: nil, control: control) { events.add($0) }
            XCTFail("Expected cancellation")
        } catch {
            guard case MoongateError.cancelled = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(events.all.isEmpty)
    }

    func testAFileWithoutAPictureIsATypedError() async throws {
        let notAVideo = directory.appendingPathComponent("broken.mp4")
        try Data("this is not a video".utf8).write(to: notAVideo)

        for decoder in [ScreenTextRecogniser.Decoder.systemOnly, .automatic] {
            // No ffmpeg anywhere: the fallback has nothing to run.
            let recogniser = ScreenTextRecogniser(
                cache: nil, locator: Self.noTools, decoder: decoder
            )
            do {
                _ = try await recogniser.observations(in: notAVideo, sourceLanguage: nil)
                XCTFail("Expected an error")
            } catch let error as ScreenTextRecognitionError {
                guard case .cannotReadFrames = error else { return XCTFail("\(error)") }
                XCTAssertFalse((error.errorDescription ?? "").isEmpty)
            }
        }
    }

    func testFFmpegReadsTheSameTextWhenTheSystemCannotDecode() async throws {
        guard let ffmpeg = Self.installedTools.locate(.ffmpeg) else {
            throw XCTSkip("ffmpeg is not installed on this Mac")
        }
        let clip = try await makeClip()
        let recogniser = ScreenTextRecogniser(cache: nil, locator: Self.installedTools, decoder: .ffmpegOnly)

        let scan = try await recogniser.observations(in: clip.url, sourceLanguage: "en")
        let tracks = ScreenTextTracker.tracks(from: scan.observations)

        let track = try XCTUnwrap(
            tracks.first { ScreenTextMetrics.similarity($0.text, clip.text) >= 0.8 },
            "Recognised through \(ffmpeg.path): \(tracks.map(\.text))"
        )
        XCTAssertEqual(track.box.x, clip.box.x, accuracy: 0.03)
        XCTAssertEqual(track.box.y, clip.box.y, accuracy: 0.03)
        XCTAssertEqual(track.box.maxX, clip.box.maxX, accuracy: 0.03)
        XCTAssertEqual(track.box.maxY, clip.box.maxY, accuracy: 0.03)
        XCTAssertEqual(track.start, clip.shownFrom, accuracy: 0.6)
        XCTAssertEqual(track.end, clip.shownUntil, accuracy: 0.6)
        XCTAssertEqual(scan.aspect, 16.0 / 9.0, accuracy: 0.01)
        XCTAssertEqual(scan.duration, clip.duration, accuracy: 0.6)
    }

    func testAFFmpegThatCannotReadTheFileIsATypedError() async throws {
        guard Self.installedTools.locate(.ffmpeg) != nil else {
            throw XCTSkip("ffmpeg is not installed on this Mac")
        }
        let notAVideo = directory.appendingPathComponent("broken.mp4")
        try Data("this is not a video".utf8).write(to: notAVideo)
        do {
            _ = try await ScreenTextRecogniser(cache: nil, locator: Self.installedTools, decoder: .ffmpegOnly)
                .observations(in: notAVideo, sourceLanguage: nil)
            XCTFail("Expected an error")
        } catch let error as ScreenTextRecognitionError {
            guard case .cannotReadFrames = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: A stream that ends is not a video that ends

    func testAStreamThatEndsWithFFmpegFailingIsAnErrorNotAShortVideo() async throws {
        let reader = try ScreenTextFFmpegFrameReader(
            ffmpeg: URL(fileURLWithPath: "/usr/bin/false"), video: directory.appendingPathComponent("v.webm"),
            settings: .standard, control: nil, runner: TwoFramesThenExit(status: 1)
        )
        defer { reader.close() }
        let first = try await reader.next()
        let second = try await reader.next()
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        do {
            let third = try await reader.next()
            XCTFail("ffmpeg died after two frames; got \(String(describing: third)) as if the video were over")
        } catch let error as ScreenTextRecognitionError {
            guard case .cannotReadFrames = error else { return XCTFail("\(error)") }
        }
    }

    func testAStreamThatEndsWithFFmpegKilledIsAnError() async throws {
        let reader = try ScreenTextFFmpegFrameReader(
            ffmpeg: URL(fileURLWithPath: "/usr/bin/false"), video: directory.appendingPathComponent("v.webm"),
            settings: .standard, control: nil, runner: TwoFramesThenExit(status: 9, signaled: true)
        )
        defer { reader.close() }
        _ = try await reader.next()
        _ = try await reader.next()
        do {
            _ = try await reader.next()
            XCTFail("Expected an error")
        } catch let error as ScreenTextRecognitionError {
            guard case .cannotReadFrames = error else { return XCTFail("\(error)") }
        }
    }

    func testAStreamThatEndsWithFFmpegDoneIsTheEndOfTheVideo() async throws {
        let reader = try ScreenTextFFmpegFrameReader(
            ffmpeg: URL(fileURLWithPath: "/usr/bin/false"), video: directory.appendingPathComponent("v.webm"),
            settings: .standard, control: nil, runner: TwoFramesThenExit(status: 0)
        )
        defer { reader.close() }
        let first = try await reader.next()
        let second = try await reader.next()
        let third = try await reader.next()
        XCTAssertEqual(first?.time, 0)
        XCTAssertEqual(second?.time, ScreenTextRecognitionSettings.standard.sampleInterval)
        XCTAssertNil(third)
    }

    // MARK: Fixtures

    /// No ffmpeg anywhere.
    private static let noTools = ComponentLocator(environment: [:], managedBinDirectory: nil, isExecutable: { _ in false })
    /// What is installed on this Mac (Homebrew, PATH), without looking into the app's own folders.
    private static let installedTools = ComponentLocator(
        environment: ProcessInfo.processInfo.environment,
        managedBinDirectory: nil,
        isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
    )

    private func line(_ text: String) -> ScreenTextFrameLine {
        ScreenTextFrameLine(text: text, box: ScreenTextBox(x: 0.25, y: 0.5, width: 0.25, height: 0.1), confidence: 0.9)
    }

    private func grid(_ value: UInt8, changing cells: Range<Int> = 0..<0, to changed: UInt8 = 0) -> [UInt8] {
        var grid = [UInt8](repeating: value, count: ScreenTextRecognitionSettings.standard.gridColumns
            * ScreenTextRecognitionSettings.standard.gridRows)
        for cell in cells { grid[cell] = changed }
        return grid
    }

    private func grid(
        _ value: UInt8, under box: ScreenTextBox, to changed: UInt8, settings: ScreenTextRecognitionSettings
    ) -> [UInt8] {
        var grid = [UInt8](repeating: value, count: settings.gridColumns * settings.gridRows)
        for row in 0..<settings.gridRows {
            for column in 0..<settings.gridColumns {
                let x = (Double(column) + 0.5) / Double(settings.gridColumns)
                let y = (Double(row) + 0.5) / Double(settings.gridRows)
                if x >= box.x, x <= box.maxX, y >= box.y, y <= box.maxY { grid[row * settings.gridColumns + column] = changed }
            }
        }
        return grid
    }

    private struct Clip {
        var url: URL
        var text: String
        /// Where the glyphs are, as fractions of the picture from the top-left.
        var box: ScreenTextBox
        var shownFrom: Double
        /// The time of the last frame with the text.
        var shownUntil: Double
        var duration: Double
    }

    /// A 960×540 H.264 clip at 10 frames a second: a dark picture, with "HELLO WORLD" in
    /// white from second 1 to second 4.
    private func makeClip(seconds: Int = 6) async throws -> Clip {
        let width = 960
        let height = 540
        let text = "HELLO WORLD"
        let url = directory.appendingPathComponent("clip-\(UUID().uuidString).mp4")
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mp4) } catch {
            throw XCTSkip("AVAssetWriter is unavailable here: \(error)")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw XCTSkip("Cannot write a test video") }
        writer.startSession(atSourceTime: .zero)

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 72, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        let typeset = CTLineCreateWithAttributedString(attributed)
        let origin = CGPoint(x: 180, y: 300)
        var glyphBounds = CGRect.zero

        for frame in 0..<(seconds * 10) {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { throw XCTSkip("Cannot create a pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            guard let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer),
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else {
                CVPixelBufferUnlockBaseAddress(buffer, [])
                throw XCTSkip("Cannot draw into a pixel buffer")
            }
            context.setFillColor(CGColor(red: 0.08, green: 0.1, blue: 0.14, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            if (10..<40).contains(frame) {
                context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                context.textPosition = origin
                CTLineDraw(typeset, context)
                context.textPosition = origin
                glyphBounds = CTLineGetImageBounds(typeset, context)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            // A wedged system encoder never becomes ready; skip instead of hanging the whole suite.
            let readyBy = ContinuousClock.now + .seconds(20)
            while !input.isReadyForMoreMediaData {
                guard ContinuousClock.now < readyBy else {
                    writer.cancelWriting()
                    throw XCTSkip("The system video encoder stopped responding")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10)) else {
                throw XCTSkip("Cannot append a frame")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw XCTSkip("Writing the test video failed") }

        // CoreGraphics counts from the bottom; the boxes count from the top.
        let box = ScreenTextBox(
            x: glyphBounds.minX / Double(width),
            y: 1 - glyphBounds.maxY / Double(height),
            width: glyphBounds.width / Double(width),
            height: glyphBounds.height / Double(height)
        )
        return Clip(url: url, text: text, box: box, shownFrom: 1.0, shownUntil: 3.9, duration: Double(seconds))
    }

    private static func picture(width: Int, height: Int, draw: (CGContext) -> Void) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 0.3, green: 0.4, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return context.makeImage()
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ScreenTextRecognitionEvent] = []
    var all: [ScreenTextRecognitionEvent] { lock.withLock { events } }
    func add(_ event: ScreenTextRecognitionEvent) { lock.withLock { events.append(event) } }
}

/// Stands in for ffmpeg: writes a two-frame gray stream into the pipe it was told to
/// write to, then ends with the given status.
private struct TwoFramesThenExit: ProcessRunning {
    var status: Int32
    var signaled = false

    func run(
        _ spec: ProcessSpec,
        options: ProcessRunOptions,
        onLine: @escaping @Sendable (ProcessStream, String) -> Void
    ) async throws -> ProcessOutcome {
        let pipe = try XCTUnwrap(spec.arguments.last)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: pipe))
        var stream = Data("YUV4MPEG2 W32 H18 F2:1 Ip A1:1 Cmono\n".utf8)
        for _ in 0..<2 {
            stream.append(Data("FRAME\n".utf8))
            stream.append(Data(repeating: 0x40, count: 32 * 18))
        }
        try handle.write(contentsOf: stream)
        try handle.close()
        onLine(.stderr, "Error while decoding stream #0:0")
        return ProcessOutcome(
            status: status, signaled: signaled, endReason: .exited, stdout: nil, stderrTail: "", pipesLeftOpen: false
        )
    }
}

/// How many readings a stand-in reading started and finished.
private final class ReadingLog: @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0
    private var ends = 0
    var count: Int { lock.withLock { starts } }
    var finished: Int { lock.withLock { ends } }
    func started() { lock.withLock { starts += 1 } }
    func ended() { lock.withLock { ends += 1 } }

    func waitUntil(_ wanted: Int, timeout: Duration = .seconds(10)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while count < wanted {
            guard clock.now < deadline else { return XCTFail("only \(count) readings started") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Stands in for a decoder: frames twice a second, each brighter or darker
/// than the one before, so every one the sampler may read is read.
private final class ChangingFrames: ScreenTextFrameReading, @unchecked Sendable {
    let duration: Double?
    let failureReason: String? = nil
    private let count: Int
    private let lock = NSLock()
    private var index = 0
    private let images: [CGImage]

    init(count: Int) {
        self.count = count
        duration = Double(count) * 0.5
        images = [0.1, 0.9].compactMap { gray in
            let context = CGContext(
                data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
            context?.setFillColor(CGColor(gray: gray, alpha: 1))
            context?.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
            return context?.makeImage()
        }
    }

    var handedOut: Int { lock.withLock { index } }

    func next() async throws -> ScreenTextFrame? {
        let current: Int? = lock.withLock {
            guard index < count else { return nil }
            defer { index += 1 }
            return index
        }
        guard let current else { return nil }
        return ScreenTextFrame(time: Double(current) * 0.5, image: images[current % images.count])
    }

    func close() {}
}
