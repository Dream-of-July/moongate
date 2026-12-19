import AVFoundation
import CDav1dShim
import CoreImage
import CoreMedia
import XCTest
@testable import Moongate
@testable import MoongateCore

// AV1 software playback (TV4). The policy, geometry and plane-copy tests are
// the AV1 trial's, carried over with its corrected sources; the clips are made
// here with ffmpeg's AV1 encoder, and the tests that decode skip without it or
// without libdav1d.

/// Small AV1 MP4 clips, made once per run.
enum AV1Clips {
    enum Clip: String, CaseIterable {
        /// 320×240, 30 fps, 3 s, a keyframe every second, 8-bit.
        case plain
        /// The same, ten-bit.
        case tenBit
        /// Two seconds at 4K60, for visual checks on demand.
        case ultraHD
        /// `plain` turned a quarter (display matrix).
        case rotated
        /// `plain` cut with `-ss 1.5 -c copy`: an edit list from the keyframe at 1 s.
        case cut
    }

    static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("moongate-av1-clips-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var made: [Clip: URL] = [:]

    static func url(_ clip: Clip) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        if let url = made[clip] { return url }
        guard let ffmpeg = FFmpegBurner.locateAnyFFmpeg() else { throw XCTSkip("needs ffmpeg (Homebrew) to make an AV1 clip") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(clip.rawValue).mp4")
        func encode(_ depth: String, to output: URL) throws {
            try run(ffmpeg, ["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30", "-t", "3",
                             "-c:v", "libsvtav1", "-preset", "12", "-g", "30", "-pix_fmt", depth, output.path])
        }
        switch clip {
        case .plain: try encode("yuv420p", to: url)
        case .tenBit: try encode("yuv420p10le", to: url)
        case .ultraHD:
            try run(ffmpeg, ["-f", "lavfi", "-i", "testsrc2=size=3840x2160:rate=60", "-t", "2",
                             "-c:v", "libsvtav1", "-preset", "12", "-g", "60", "-pix_fmt", "yuv420p10le", url.path])
        case .rotated:
            let plain = made[.plain] ?? folder.appendingPathComponent("plain-for-rotation.mp4")
            if made[.plain] == nil { try encode("yuv420p", to: plain) }
            try run(ffmpeg, ["-display_rotation", "90", "-i", plain.path, "-c", "copy", url.path])
        case .cut:
            let plain = made[.plain] ?? folder.appendingPathComponent("plain-for-cut.mp4")
            if made[.plain] == nil { try encode("yuv420p", to: plain) }
            try run(ffmpeg, ["-ss", "1.5", "-i", plain.path, "-c", "copy", url.path])
        }
        made[clip] = url
        return url
    }

    private static func run(_ ffmpeg: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-nostdin", "-y", "-loglevel", "error"] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw XCTSkip("this ffmpeg cannot encode AV1 (libsvtav1)") }
    }

    static func load(_ url: URL) async throws -> (AVURLAsset, VideoTrackInfo) {
        let asset = AVURLAsset(url: url)
        let info = try await VideoTrackInfo.load(asset)
        return (asset, try XCTUnwrap(info))
    }

    static func requireDecoder() throws {
        guard Dav1dLibrary.isAvailable else { throw XCTSkip("libdav1d is not installed") }
    }
}

// MARK: - The trial's tests

final class DisplayRecoveryTests: XCTestCase {
    func testFailureWhileWaitingFlushesImmediatelyThenFallsBack() {
        var recovery = SoftwareVideoRenderer.DisplayRecovery()
        XCTAssertEqual(recovery.action(needsFlush: false, waitingForPicture: true, now: 0), .wait)
        XCTAssertEqual(recovery.action(needsFlush: true, waitingForPicture: true, now: 0.25), .flush)
        XCTAssertEqual(recovery.action(needsFlush: true, waitingForPicture: true, now: 0.5), .wait)
        XCTAssertEqual(recovery.action(needsFlush: false, waitingForPicture: true, now: 1.25), .fail)
    }

    func testBackPressureWithNoPictureHasABoundedWait() {
        var recovery = SoftwareVideoRenderer.DisplayRecovery()
        XCTAssertEqual(recovery.action(needsFlush: false, waitingForPicture: true, now: 0), .wait)
        XCTAssertEqual(recovery.action(needsFlush: false, waitingForPicture: true, now: 1), .flush)
        XCTAssertEqual(recovery.action(needsFlush: false, waitingForPicture: true, now: 2), .fail)
    }

    func testPausedOrBufferedPlaybackDoesNotSpendTheRecoveryBudget() {
        var recovery = SoftwareVideoRenderer.DisplayRecovery()
        XCTAssertEqual(recovery.action(needsFlush: false, waitingForPicture: true, now: 0), .wait)
        XCTAssertEqual(recovery.action(needsFlush: false, waitingForPicture: false, now: 30), .wait)
        XCTAssertEqual(recovery.action(needsFlush: false, waitingForPicture: true, now: 60), .wait)
        XCTAssertEqual(recovery.action(needsFlush: true, waitingForPicture: false, now: 61), .flush)
        XCTAssertEqual(recovery.action(needsFlush: false, waitingForPicture: false, now: 90), .wait)
    }
}

final class KeepUpWatchdogTests: XCTestCase {
    private let frame = 1.0 / 60

    /// Feeds frames until `windows` windows have closed: decoding at
    /// `factor` × real time, `lateOfTen` of every 10 frames late.
    private func run(_ watchdog: inout KeepUpWatchdog, windows: Int, factor: Double, lateOfTen: Int) -> [GiveUpReason] {
        var reasons: [GiveUpReason] = []
        var closed = 0, index = 0
        while closed < windows {
            watchdog.frameDue(late: index % 10 < lateOfTen)
            index += 1
            guard let (_, giveUp) = watchdog.work(media: frame, busy: frame / factor) else { continue }
            closed += 1
            if let giveUp { reasons.append(giveUp) }
        }
        return reasons
    }

    func testAFastDecoderNeverGivesUp() {
        var watchdog = KeepUpWatchdog(frameDuration: frame)
        XCTAssertEqual(run(&watchdog, windows: 20, factor: 3, lateOfTen: 0), [])
        XCTAssertEqual(watchdog.strikes, 0)
    }

    func testASlowDecoderGivesUpAfterTwoWindowsAndOnlyOnce() {
        var watchdog = KeepUpWatchdog(frameDuration: frame)
        let reasons = run(&watchdog, windows: 6, factor: 1.1, lateOfTen: 0)
        XCTAssertEqual(reasons.count, 1)
        guard case .slowDecode(let factor)? = reasons.first else { return XCTFail("\(reasons)") }
        XCTAssertEqual(factor, 1.1, accuracy: 0.01)
        XCTAssertTrue(watchdog.gaveUp)
    }

    func testLateFramesGiveUpEvenWhenTheSpeedReadsHigh() {
        var watchdog = KeepUpWatchdog(frameDuration: frame)
        let reasons = run(&watchdog, windows: 2, factor: 5, lateOfTen: 2)
        guard case .lateFrames(let ratio)? = reasons.first else { return XCTFail("\(reasons)") }
        XCTAssertEqual(ratio, 0.2, accuracy: 0.01)
    }

    func testOneBadWindowBetweenGoodOnesIsForgiven() {
        var watchdog = KeepUpWatchdog(frameDuration: frame)
        XCTAssertEqual(run(&watchdog, windows: 1, factor: 1.0, lateOfTen: 5), [])
        XCTAssertEqual(watchdog.strikes, 1)
        XCTAssertEqual(run(&watchdog, windows: 1, factor: 3, lateOfTen: 0), [])
        XCTAssertEqual(watchdog.strikes, 0)
        XCTAssertEqual(run(&watchdog, windows: 1, factor: 1.0, lateOfTen: 5), [])
    }

    func testAFewLateFramesAfterASeekDoNotCount() {
        // Fewer frames due than half a window: too little to judge by.
        var watchdog = KeepUpWatchdog(frameDuration: frame)
        for index in 0..<240 {
            if index % 120 < 20 { watchdog.frameDue(late: true) }
            XCTAssertNil(watchdog.work(media: frame, busy: frame / 4)?.giveUp)
        }
        XCTAssertEqual(watchdog.strikes, 0)
    }
}

final class JumpPolicyTests: XCTestCase {
    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 90_000) }
    private func playing(queued: (Double, Double)?, shown: Bool = true, idle: Bool = false,
                         aim: Double? = nil, through: Double? = nil) -> JumpPolicy.State {
        JumpPolicy.State(queued: queued.map { (time($0.0), time($0.1)) }, shownSinceRestart: shown, idleAtEnd: idle,
                         restartTarget: aim.map(time), decodedThrough: through.map(time))
    }
    private func decide(_ target: Double, playing isPlaying: Bool, _ state: JumpPolicy.State) -> JumpPolicy.Decision {
        JumpPolicy.decide(target: time(target), playing: isPlaying, state: state,
                          frameDuration: 1.0 / 60, backstepTolerance: 0.15)
    }

    func testStartingTheSoundStepsBackWithoutARestart() {
        // Measured: on play and on a rate change the clock lands 30–60 ms before where it was.
        XCTAssertEqual(decide(4.923, playing: true, playing(queued: (4.95, 5.033))), .carryOn)
        XCTAssertEqual(decide(-0.041, playing: true, playing(queued: (0, 0.133))), .carryOn)
    }

    func testPausedTheExactFrameMatters() {
        XCTAssertEqual(decide(4.99, playing: false, playing(queued: (4.95, 5.033))), .carryOn)   // a step forward
        XCTAssertEqual(decide(4.933, playing: false, playing(queued: (4.95, 5.033))), .restart)  // a step back
    }

    func testARealSeekRestarts() {
        XCTAssertEqual(decide(30, playing: true, playing(queued: (4.95, 5.033))), .restart)
        XCTAssertEqual(decide(1, playing: true, playing(queued: (4.95, 5.033))), .restart)
        XCTAssertEqual(decide(5, playing: true, playing(queued: nil, shown: false)), .restart)
    }

    func testTheSecondNoticeOfASeekDuringPlaybackOnlyMovesTheTarget() {
        // Measured: 20 ms after the seek to 9.0 a second notice names 8.938.
        XCTAssertEqual(decide(8.938, playing: true, playing(queued: nil, shown: false, aim: 9.0, through: 7.2)), .retarget)
        XCTAssertEqual(decide(8.938, playing: true, playing(queued: nil, shown: false, aim: 9.0)), .retarget)
        // Already decoded past it: the frame for 8.938 is gone.
        XCTAssertEqual(decide(8.938, playing: true, playing(queued: nil, shown: false, aim: 9.0, through: 8.99)), .restart)
    }

    func testAtTheEndOfTheTrackTheQueueIsStale() {
        XCTAssertEqual(decide(69.95, playing: false, playing(queued: (69.9, 70), idle: true)), .restart)
    }

    private func atEnd(shown: Bool, through: Double?) -> JumpPolicy.State {
        JumpPolicy.State(queued: (time(29.9), time(30)), shownSinceRestart: shown, idleAtEnd: true,
                         restartTarget: time(28), decodedThrough: through.map(time))
    }

    func testReachingTheEndDoesNotDecodeTheLastSecondsAgain() {
        // Measured: AVPlayer posts a jump to the duration when it gets there.
        XCTAssertEqual(decide(30, playing: false, atEnd(shown: true, through: 30)), .carryOn)
        XCTAssertEqual(decide(29.99, playing: false, atEnd(shown: true, through: 30)), .carryOn)   // inside the last frame
    }

    func testAnythingBeforeTheLastFrameStartsOver() {
        XCTAssertEqual(decide(29.95, playing: false, atEnd(shown: true, through: 30)), .restart)
        XCTAssertEqual(decide(0, playing: false, atEnd(shown: true, through: 30)), .restart)
        XCTAssertEqual(decide(30, playing: false, atEnd(shown: false, through: 30)), .restart)     // nothing on screen yet
    }
}

final class VideoGeometryTests: XCTestCase {
    private let natural = CGSize(width: 1920, height: 1080)

    func testAQuarterTurnSwapsTheSides() {
        // ffmpeg's "rotate 90": x' = y, y' = −x in AVFoundation's y-down space.
        let geometry = VideoGeometry(naturalSize: natural, preferredTransform: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0))
        XCTAssertEqual(geometry.displaySize, CGSize(width: 1080, height: 1920))
        XCTAssertTrue(geometry.isRotated)
        XCTAssertEqual(geometry.videoRect(in: CGRect(x: 0, y: 0, width: 800, height: 600)),
                       CGRect(x: 231.25, y: 0, width: 337.5, height: 600))
        // For a y-up layer the rotation is the mirror image.
        XCTAssertEqual(geometry.layerOrientation, CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0))
        let layout = geometry.layerLayout(in: CGRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertEqual(layout.bounds.size, CGSize(width: 600, height: 337.5))   // the stored picture, scaled
        XCTAssertEqual(layout.bounds.applying(layout.transform).size, CGSize(width: 337.5, height: 600))
    }

    func testAnUprightPictureIsAspectFitted() {
        let geometry = VideoGeometry(naturalSize: natural, preferredTransform: .identity)
        XCTAssertEqual(geometry.displaySize, natural)
        XCTAssertFalse(geometry.isRotated)
        XCTAssertEqual(geometry.videoRect(in: CGRect(x: 0, y: 0, width: 800, height: 600)),
                       CGRect(x: 0, y: 75, width: 800, height: 450))
    }

    func testATransformWithATranslationGivesTheSameSize() {
        let geometry = VideoGeometry(naturalSize: natural, preferredTransform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0))
        XCTAssertEqual(geometry.displaySize, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(geometry.layerOrientation.tx, 0)
    }
}

final class PlaneCopyTests: XCTestCase {
    /// A picture of `width`×`height` whose planes hold recognisable values,
    /// with padded strides (as dav1d's are).
    private func withPicture<Sample: FixedWidthInteger>(
        _: Sample.Type, width: Int, height: Int, bits: Int32, body: (inout MGPicture, Int) -> Void
    ) {
        let chromaWidth = (width + 1) / 2, chromaHeight = (height + 1) / 2
        let lumaStride = width + 7, chromaStride = chromaWidth + 5      // in samples
        var y = [Sample](repeating: 0, count: lumaStride * height)
        var u = [Sample](repeating: 0, count: chromaStride * chromaHeight)
        var v = [Sample](repeating: 0, count: chromaStride * chromaHeight)
        for row in 0..<height { for x in 0..<width { y[row * lumaStride + x] = Sample((row * 31 + x) % 200 + 16) } }
        for row in 0..<chromaHeight {
            for x in 0..<chromaWidth {
                u[row * chromaStride + x] = Sample((row * 7 + x) % 100 + 20)
                v[row * chromaStride + x] = Sample((row * 3 + x) % 100 + 130)
            }
        }
        let size = MemoryLayout<Sample>.size
        y.withUnsafeBytes { yp in u.withUnsafeBytes { up in v.withUnsafeBytes { vp in
            var picture = MGPicture()
            picture.planes = (yp.baseAddress, up.baseAddress, vp.baseAddress)
            picture.luma_stride = lumaStride * size
            picture.chroma_stride = chromaStride * size
            picture.width = Int32(width)
            picture.height = Int32(height)
            picture.bits_per_component = bits
            picture.layout = 1
            body(&picture, chromaStride)
        } } }
    }

    func testEightBitPlanesInterleaveIntoNV12IncludingOddSizes() {
        for (width, height) in [(64, 36), (65, 37)] {
            withPicture(UInt8.self, width: width, height: height, bits: 8) { picture, _ in
                let chromaWidth = (width + 1) / 2, chromaHeight = (height + 1) / 2
                let yStride = width + 16, uvStride = chromaWidth * 2 + 16
                var y = [UInt8](repeating: 0xEE, count: yStride * height)
                var uv = [UInt8](repeating: 0xEE, count: uvStride * chromaHeight)
                mg_copy_nv12(&picture, &y, yStride, &uv, uvStride)
                for row in 0..<height {
                    for x in 0..<width { XCTAssertEqual(y[row * yStride + x], UInt8((row * 31 + x) % 200 + 16)) }
                    XCTAssertEqual(y[row * yStride + width], 0xEE, "padding untouched")
                }
                for row in 0..<chromaHeight {
                    for x in 0..<chromaWidth {
                        XCTAssertEqual(uv[row * uvStride + 2 * x], UInt8((row * 7 + x) % 100 + 20))
                        XCTAssertEqual(uv[row * uvStride + 2 * x + 1], UInt8((row * 3 + x) % 100 + 130))
                    }
                    XCTAssertEqual(uv[row * uvStride + 2 * chromaWidth], 0xEE, "padding untouched")
                }
            }
        }
    }

    func testTenBitSamplesMoveToTheTopOfSixteenBits() {
        let width = 66, height = 38
        withPicture(UInt16.self, width: width, height: height, bits: 10) { picture, _ in
            let chromaWidth = width / 2, chromaHeight = height / 2
            let yStride = (width + 8) * 2, uvStride = (chromaWidth * 2 + 8) * 2
            var y = [UInt16](repeating: 0xEEEE, count: yStride / 2 * height)
            var uv = [UInt16](repeating: 0xEEEE, count: uvStride / 2 * chromaHeight)
            y.withUnsafeMutableBytes { yp in uv.withUnsafeMutableBytes { uvp in
                mg_copy_x420(&picture, yp.baseAddress, yStride, uvp.baseAddress, uvStride)
            } }
            for row in 0..<height {
                for x in 0..<width { XCTAssertEqual(y[row * yStride / 2 + x], UInt16((row * 31 + x) % 200 + 16) << 6) }
                XCTAssertEqual(y[row * yStride / 2 + width], 0xEEEE, "padding untouched")
            }
            for row in 0..<chromaHeight {
                for x in 0..<chromaWidth {
                    XCTAssertEqual(uv[row * uvStride / 2 + 2 * x], UInt16((row * 7 + x) % 100 + 20) << 6)
                    XCTAssertEqual(uv[row * uvStride / 2 + 2 * x + 1], UInt16((row * 3 + x) % 100 + 130) << 6)
                }
            }
        }
    }

    /// The NEON paths take 16 (8-bit) or 8 (16-bit) samples at a time and
    /// finish with a scalar tail: widths around those block sizes, against a
    /// plain reference.
    func testEveryWidthAroundTheVectorBlocksMatchesAPlainCopy() {
        for width in [2, 15, 16, 17, 30, 31, 32, 33, 34, 62, 63, 66, 67, 130] {
            let height = 5
            let cw = (width + 1) / 2, ch = (height + 1) / 2
            for bits in [8, 10] as [Int32] {
                let size = bits > 8 ? 2 : 1
                let lumaStride = (width + 9) * size, chromaStride = (cw + 3) * size
                var y = [UInt8](repeating: 0, count: lumaStride * height)
                var u = [UInt8](repeating: 0, count: chromaStride * ch), v = u
                func put(_ plane: inout [UInt8], _ stride: Int, _ row: Int, _ x: Int, _ value: Int) {
                    plane[row * stride + x * size] = UInt8(value & 0xff)
                    if size == 2 { plane[row * stride + x * size + 1] = UInt8(value >> 8) }
                }
                let top = bits > 8 ? 1023 : 255
                for row in 0..<height { for x in 0..<width { put(&y, lumaStride, row, x, (row * 131 + x * 7) % (top + 1)) } }
                for row in 0..<ch { for x in 0..<cw {
                    put(&u, chromaStride, row, x, (row * 17 + x * 5 + 3) % (top + 1))
                    put(&v, chromaStride, row, x, top - (row * 29 + x * 11) % (top + 1))
                } }
                let yOut = (width + 4) * size, uvOut = (cw * 2 + 4) * size
                var dy = [UInt8](repeating: 0xEE, count: yOut * height), duv = [UInt8](repeating: 0xEE, count: uvOut * ch)
                y.withUnsafeBytes { yp in u.withUnsafeBytes { up in v.withUnsafeBytes { vp in
                    var picture = MGPicture()
                    picture.planes = (yp.baseAddress, up.baseAddress, vp.baseAddress)
                    picture.luma_stride = lumaStride
                    picture.chroma_stride = chromaStride
                    picture.width = Int32(width)
                    picture.height = Int32(height)
                    picture.bits_per_component = bits
                    picture.layout = 1
                    if bits > 8 { mg_copy_x420(&picture, &dy, yOut, &duv, uvOut) } else { mg_copy_nv12(&picture, &dy, yOut, &duv, uvOut) }
                } } }
                func get(_ plane: [UInt8], _ stride: Int, _ row: Int, _ x: Int) -> Int {
                    size == 2 ? Int(plane[row * stride + x * 2]) | Int(plane[row * stride + x * 2 + 1]) << 8 : Int(plane[row * stride + x])
                }
                let shift = bits > 8 ? 6 : 0
                for row in 0..<height {
                    for x in 0..<width { XCTAssertEqual(get(dy, yOut, row, x), get(y, lumaStride, row, x) << shift, "Y \(width) \(bits)") }
                    XCTAssertEqual(dy[row * yOut + width * size], 0xEE, "Y padding \(width) \(bits)")
                }
                for row in 0..<ch {
                    for x in 0..<cw {
                        XCTAssertEqual(get(duv, uvOut, row, 2 * x), get(u, chromaStride, row, x) << shift, "U \(width) \(bits)")
                        XCTAssertEqual(get(duv, uvOut, row, 2 * x + 1), get(v, chromaStride, row, x) << shift, "V \(width) \(bits)")
                    }
                    XCTAssertEqual(duv[row * uvOut + cw * 2 * size], 0xEE, "UV padding \(width) \(bits)")
                }
            }
        }
    }
}

final class TrackTimelineTests: XCTestCase {
    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 90_000) }
    private func range(_ start: Double, _ duration: Double) -> CMTimeRange {
        CMTimeRange(start: time(start), duration: time(duration))
    }

    func testAPlainTrackNeedsNoOffset() {
        let timeline = TrackTimeline(mappings: [(range(0, 30), range(0, 30), false)])
        XCTAssertEqual(timeline, .identity)
        XCTAssertEqual(timeline.assetTime(forMedia: time(4)), time(4))
    }

    func testACutAtTheStartMovesMediaTimeBack() {
        // `ffmpeg -ss 2.5 -c copy`: media 2.5…30 is presented at 0…27.5.
        let timeline = TrackTimeline(mappings: [(range(2.5, 27.5), range(0, 27.5), false)])
        XCTAssertTrue(timeline.isSupported)
        XCTAssertEqual(timeline.assetTime(forMedia: time(2.5)), time(0))
        XCTAssertEqual(timeline.assetTime(forMedia: time(0)), time(-2.5))    // the keyframe before the cut
        XCTAssertEqual(timeline.mediaTime(forAsset: time(3.025)), time(5.525))
    }

    func testAGapAtTheStartMovesMediaTimeForward() {
        let timeline = TrackTimeline(mappings: [(range(0, 0.1), range(0, 0.1), true), (range(0, 30), range(0.1, 30), false)])
        XCTAssertTrue(timeline.isSupported)
        XCTAssertEqual(timeline.assetTime(forMedia: time(0)), time(0.1))
    }

    func testSeveralPiecesOrAChangeOfSpeedAreNotSupported() {
        XCTAssertFalse(TrackTimeline(mappings: [(range(0, 10), range(0, 10), false), (range(20, 10), range(10, 10), false)]).isSupported)
        XCTAssertFalse(TrackTimeline(mappings: [(range(0, 30), range(0, 15), false)]).isSupported)
    }

    func testNoSegmentsMeansNoOffset() {
        XCTAssertEqual(TrackTimeline(mappings: []), .identity)
    }
}

final class Dav1dDecodeTests: XCTestCase {
    func testOnlyLibrariesWithTheLargeFrameFixAreAccepted() {
        XCTAssertTrue(Dav1dLibrary.isAcceptable("1.5.3"))
        XCTAssertTrue(Dav1dLibrary.isAcceptable("1.4.0"))
        XCTAssertTrue(Dav1dLibrary.isAcceptable("1.5.3-12-gabcdef0"))
        XCTAssertTrue(Dav1dLibrary.isAcceptable("2.0"))
        XCTAssertFalse(Dav1dLibrary.isAcceptable("1.3.0"))
        XCTAssertFalse(Dav1dLibrary.isAcceptable("0.9.2"))
        XCTAssertFalse(Dav1dLibrary.isAcceptable("unknown"))
    }

    func testOnlyInvalidDataIsWorthSkippingToTheNextKeyframe() {
        XCTAssertTrue(Dav1dDecoder.DecodeError.dav1d(-EINVAL, "get_picture").isDamagedData)
        XCTAssertFalse(Dav1dDecoder.DecodeError.dav1d(-ERANGE, "send").isDamagedData)        // larger than the size limit
        XCTAssertFalse(Dav1dDecoder.DecodeError.dav1d(-ENOPROTOOPT, "send").isDamagedData)   // unsupported feature
        XCTAssertFalse(Dav1dDecoder.DecodeError.dav1d(-ENOMEM, "send").isDamagedData)
        XCTAssertFalse(Dav1dDecoder.DecodeError.libraryUnavailable("x").isDamagedData)
    }

    func testEveryCompressedSampleComesBackAsOnePictureAtEitherDepth() async throws {
        try AV1Clips.requireDecoder()
        let directory = ProcessInfo.processInfo.environment["MOONGATE_AV1_SNAPSHOTS"]
        var formats = [(AV1Clips.Clip.plain, 8), (.tenBit, 10)]
        if directory != nil { formats.append((.ultraHD, 10)) }
        for (clip, bits) in formats {
            let (asset, info) = try await AV1Clips.load(try AV1Clips.url(clip))
            let source = try AssetReaderVideoSource(asset: asset, info: info)
            let decoder = try Dav1dDecoder()
            let converter = FrameConverter(maximumBuffers: 4)
            var count = 0
            var last = CMTime.negativeInfinity
            while let picture = try decoder.decodeNext(from: source) {
                XCTAssertEqual(picture.width, clip == .ultraHD ? 3840 : 320)
                XCTAssertEqual(picture.height, clip == .ultraHD ? 2160 : 240)
                XCTAssertEqual(picture.layout, 1)
                XCTAssertEqual(picture.bitsPerComponent, bits)
                XCTAssertGreaterThan(picture.presentationTime, last)
                last = picture.presentationTime
                let tags = ColorTags.resolve(signalled: picture.signalledColor, container: info.formatDescription,
                                             width: picture.width, height: picture.height, contentLight: nil, mastering: nil)
                let sample = try XCTUnwrap(try converter.makeSampleBuffer(picture, tags: tags))
                let buffer = try XCTUnwrap(sample.imageBuffer)
                XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), FrameConverter.pixelFormat(bits: bits, fullRange: false))
                if let directory, clip == .ultraHD, [0, 59, 119].contains(count) {
                    let file = URL(fileURLWithPath: directory).appendingPathComponent("av1-\(count)-small.png")
                    let image = CIImage(cvPixelBuffer: buffer).transformed(by: .init(scaleX: 0.2, y: 0.2))
                    try CIContext().writePNGRepresentation(of: image, to: file, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                }
                count += 1
            }
            XCTAssertEqual(count, decoder.samplesSent, "\(clip)")
            XCTAssertEqual(count, clip == .ultraHD ? 120 : 90, "\(clip)")
        }
    }

    /// A damaged frame costs the picture up to the next keyframe, no more.
    func testADamagedFrameSkipsToTheNextKeyframe() async throws {
        try AV1Clips.requireDecoder()
        let original = try AV1Clips.url(.plain)
        let damaged = AV1Clips.folder.appendingPathComponent("damaged-\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: original, to: damaged)
        defer { try? FileManager.default.removeItem(at: damaged) }

        // Where a real frame (not a "show the frame decoded earlier" marker)
        // after 1.2 s lives in the file, and the keyframe after it.
        let (_, cleanInfo) = try await AV1Clips.load(original)
        let cursor = try XCTUnwrap(cleanInfo.track.makeSampleCursor(presentationTimeStamp: CMTime(seconds: 1.2, preferredTimescale: 600)))
        while cursor.currentSampleStorageRange.length < 500 { XCTAssertEqual(cursor.stepInDecodeOrder(byCount: 1), 1) }
        let storage = cursor.currentSampleStorageRange
        let handle = try FileHandle(forUpdating: damaged)
        try handle.seek(toOffset: UInt64(storage.offset))
        try handle.write(contentsOf: Data(repeating: 0xFF, count: Int(storage.length)))
        try handle.close()
        var nextKey = CMTime.invalid
        while cursor.stepInDecodeOrder(byCount: 1) == 1 {
            if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue { nextKey = cursor.presentationTimeStamp; break }
        }
        XCTAssertEqual(nextKey.seconds, 2, accuracy: 0.001)

        let (asset, info) = try await AV1Clips.load(damaged)
        let source = try AssetReaderVideoSource(asset: asset, info: info)
        let decoder = try Dav1dDecoder()
        var errors = 0, after = 0
        var firstAfter = CMTime.invalid
        var last = CMTime.negativeInfinity
        while true {
            do {
                guard let picture = try decoder.decodeNext(from: source) else { break }
                XCTAssertGreaterThan(picture.presentationTime, last)
                last = picture.presentationTime
                if errors > 0 {
                    if after == 0 { firstAfter = picture.presentationTime }
                    after += 1
                }
            } catch let error as Dav1dDecoder.DecodeError {
                XCTAssertTrue(error.isDamagedData, "\(error)")
                errors += 1
                XCTAssertLessThan(errors, 5, "the decoder must not fail on every sample")
                decoder.resynchronize()
            }
        }
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(firstAfter, nextKey, "resumes exactly at the keyframe")
        XCTAssertEqual(after, 30, "the last second, every frame")
        XCTAssertGreaterThan(decoder.samplesSkipped, 0)
    }

    /// The edit list moves the samples onto the asset's timeline, where the
    /// player's clock runs.
    func testAnEditListIsApplied() async throws {
        let (asset, info) = try await AV1Clips.load(try AV1Clips.url(.cut))
        // Cut at 1.5 from the keyframe at 1.0: media 0.5 is asset 0.
        XCTAssertEqual(info.timeline.offset.seconds, -0.5, accuracy: 0.001)
        XCTAssertTrue(info.timeline.isSupported)
        // Asset 0.3 is media 0.8: the keyframe before it is media 0, asset −0.5;
        // asset 0.7 is media 1.2, after the keyframe at media 1.0, asset 0.5.
        XCTAssertEqual(try XCTUnwrap(info.keyframe(atOrBefore: CMTime(seconds: 0.3, preferredTimescale: 600))).seconds,
                       -0.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(info.keyframe(atOrBefore: CMTime(seconds: 0.7, preferredTimescale: 600))).seconds,
                       0.5, accuracy: 0.001)
        let source = try AssetReaderVideoSource(asset: asset, info: info)
        let first = try XCTUnwrap(source.nextSample())
        XCTAssertEqual(first.presentationTime.seconds, -0.5, accuracy: 0.001, "decoded, never shown")
        XCTAssertTrue(first.isSync)
    }

    func testTheSpeedCheckMeasuresTheFileFromThePlaceItStarts() async throws {
        try AV1Clips.requireDecoder()
        let (asset, info) = try await AV1Clips.load(try AV1Clips.url(.plain))
        let result = try XCTUnwrap(SoftwareDecodeSpeedProbe.measure(asset: asset, info: info, at: CMTime(seconds: 1.5, preferredTimescale: 600)))
        XCTAssertGreaterThan(result.frames, 0)
        XCTAssertGreaterThan(result.realTimeFactor, SoftwareDecodeSpeedProbe.minimumRealTimeFactor, "a 320×240 clip")
    }
}

// MARK: - The static gate

final class SoftwareDecodeSupportTests: XCTestCase {
    private func shape(_ bytes: [UInt8]) -> SoftwareDecodeSupport.StreamShape? {
        SoftwareDecodeSupport.StreamShape(av1C: Data(bytes))
    }

    func testTheAV1ConfigurationBoxIsRead() {
        // As ffmpeg writes them: Main profile 4:2:0 at 8 and at 10 bits.
        XCTAssertEqual(shape([0x81, 0x00, 0x0C, 0x00]),
                       .init(profile: 0, bitDepth: 8, monochrome: false, subsamplingX: true, subsamplingY: true))
        XCTAssertEqual(shape([0x81, 0x00, 0x4C, 0x00])?.bitDepth, 10)
        XCTAssertEqual(shape([0x81, 0x40, 0x60, 0x00])?.bitDepth, 12)
        XCTAssertEqual(shape([0x81, 0x20, 0x40, 0x00])?.profile, 1)
        XCTAssertNil(shape([0x01, 0x00, 0x0C]), "no marker")
        XCTAssertNil(shape([0x81, 0x00]), "too short")
    }

    func testMainProfileFourTwoZeroUpTo4KIsDrawn() {
        func accepts(_ bytes: [UInt8], _ width: Int = 3840, _ height: Int = 2160, library: Bool = true) -> Bool {
            SoftwareDecodeSupport.accepts(shape: shape(bytes), width: width, height: height, libraryAvailable: library)
        }
        XCTAssertTrue(accepts([0x81, 0x00, 0x0C, 0x00]))
        XCTAssertTrue(accepts([0x81, 0x00, 0x4C, 0x00]))
        XCTAssertTrue(accepts([0x81, 0x00, 0x0C, 0x00], 2160, 3840), "either way up")
        XCTAssertTrue(accepts([0x81, 0x00, 0x0C, 0x00], 4096, 2160), "DCI 4K")
        XCTAssertFalse(accepts([0x81, 0x20, 0x40, 0x00]), "4:4:4")
        XCTAssertFalse(accepts([0x81, 0x40, 0x6C, 0x00]), "12-bit")
        XCTAssertFalse(accepts([0x81, 0x00, 0x1C, 0x00]), "monochrome")
        XCTAssertFalse(accepts([0x81, 0x00, 0x0C, 0x00], 4480, 2520), "larger than 4K")
        XCTAssertFalse(accepts([0x81, 0x00, 0x0C, 0x00], library: false), "no libdav1d, or one too old")
        XCTAssertFalse(SoftwareDecodeSupport.accepts(shape: nil, width: 1920, height: 1080, libraryAvailable: true),
                       "no av1C box")
    }

    func testTheBitstreamsColourWinsOverTheContainersAndGapsAreFilled() throws {
        func format(_ extensions: [CFString: Any]) throws -> CMFormatDescription {
            var description: CMFormatDescription?
            CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_AV1, width: 3840, height: 2160,
                                           extensions: extensions as CFDictionary, formatDescriptionOut: &description)
            return try XCTUnwrap(description)
        }
        let unspecified = SignalledColor(primaries: 2, transfer: 2, matrix: 2, fullRange: false, chromaPosition: 0)
        let pqContainer = try format([
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
        ])
        let containerOnly = ColorTags.resolve(signalled: unspecified, container: pqContainer, width: 3840, height: 2160,
                                              contentLight: nil, mastering: nil)
        XCTAssertTrue(containerOnly.isPQ, "only the container says PQ")
        XCTAssertEqual(containerOnly.primaries, kCVImageBufferColorPrimaries_ITU_R_2020)

        let bt709 = SignalledColor(primaries: 1, transfer: 1, matrix: 1, fullRange: false, chromaPosition: 0)
        let bitstream = ColorTags.resolve(signalled: bt709, container: pqContainer, width: 3840, height: 2160,
                                          contentLight: nil, mastering: nil)
        XCTAssertFalse(bitstream.isHDR, "the sequence header wins")
        XCTAssertEqual(bitstream.matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        let matrixOnly = ColorTags.resolve(
            signalled: SignalledColor(primaries: 2, transfer: 2, matrix: 9, fullRange: false, chromaPosition: 0),
            container: nil, width: 3840, height: 2160, contentLight: nil, mastering: nil)
        XCTAssertEqual(matrixOnly.primaries, kCVImageBufferColorPrimaries_ITU_R_2020, "BT.2020 primaries go with its matrix")
        XCTAssertFalse(matrixOnly.isHDR, "the transfer is not guessed")

        let hd = ColorTags.resolve(signalled: unspecified, container: nil, width: 1920, height: 1080, contentLight: nil, mastering: nil)
        XCTAssertEqual(hd.matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let sd = ColorTags.resolve(signalled: unspecified, container: nil, width: 640, height: 480, contentLight: nil, mastering: nil)
        XCTAssertEqual(sd.matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
    }
}

// MARK: - The app

final class SoftwarePlaybackChoiceTests: XCTestCase {
    func testSystemDecodingTakesPrecedenceOverTheSoftwareDecoder() async throws {
        let url = try AV1Clips.url(.plain)
        let system = await EmbeddedPlayback.examine(url, systemDecodes: true) { _, _ in
            XCTFail("The system already decodes this track")
            return true
        }
        XCTAssertEqual(system, .supported)

        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let decodable = try await track.load(.isDecodable)
        let actual = await EmbeddedPlayback.examine(url, softwareDecodes: { _, _ in true })
        XCTAssertEqual(actual, decodable ? .supported : .softwareDecodable(codec: "AV1"))
    }

    func testAnAV1FileTheAppDrawsIsSaidSoAndOtherwiseStaysUndecodable() async throws {
        let url = try AV1Clips.url(.plain)
        let drawn = await EmbeddedPlayback.examine(url, systemDecodes: false, softwareDecodes: { _, _ in true })
        XCTAssertEqual(drawn, .softwareDecodable(codec: "AV1"))
        XCTAssertTrue(drawn.playsHere)
        XCTAssertTrue(drawn.decodesInSoftware)
        let notDrawn = await EmbeddedPlayback.examine(url, systemDecodes: false, softwareDecodes: { _, _ in false })
        XCTAssertEqual(notDrawn, .undecodable(codec: "AV1"))
        XCTAssertFalse(notDrawn.playsHere)
    }

    func testTheRealGateTakesTheClipsWhenLibdav1dIsThere() async throws {
        let plain = await EmbeddedPlayback.examine(try AV1Clips.url(.plain), systemDecodes: false)
        let cut = await EmbeddedPlayback.examine(try AV1Clips.url(.cut), systemDecodes: false)
        if Dav1dLibrary.isAvailable {
            XCTAssertEqual(plain, .softwareDecodable(codec: "AV1"))
            XCTAssertEqual(cut, .softwareDecodable(codec: "AV1"), "one plain stretch of media")
        } else {
            XCTAssertEqual(plain, .undecodable(codec: "AV1"), "everything stays off without the library")
        }
    }

    func testAFileTheSystemDecodesComesBeforeOneTheAppDraws() {
        typealias Choice = LibraryWorkspaceModel
        XCTAssertEqual(Choice.preferredPlaybackCandidate([("av1", .softwareDecodable(codec: "AV1")), ("hevc", .supported)]), "hevc")
        XCTAssertEqual(Choice.preferredPlaybackCandidate([("av1", .softwareDecodable(codec: "AV1")), ("new", nil)]), "new",
                       "a file not checked yet may play through the system")
        XCTAssertEqual(Choice.preferredPlaybackCandidate([("vp9", .undecodable(codec: "VP9")), ("av1", .softwareDecodable(codec: "AV1"))]), "av1")
        XCTAssertNil(Choice.preferredPlaybackCandidate([("vp9", EmbeddedPlayback.undecodable(codec: "VP9")), ("mkv", .unavailable)]))
    }
}

@MainActor
final class SoftwarePlaybackSessionTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "SoftwarePlaybackSessionTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func waitUntil(_ timeout: Double = 5, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testATooSlowMacHearsNothingAndGoesBackToTheConversion() async throws {
        let session = PlaybackSession(defaults: defaults)
        session.softwarePlaybackCheck = { _, _ in nil }
        var failed: [PlaybackFileIdentity] = []
        session.onSoftwarePlaybackFailed = { failed.append($0) }
        let url = URL(fileURLWithPath: "/nonexistent-av1.mp4")
        let identity = PlaybackFileIdentity(url)
        session.setVideo(url, hasBurnedSubtitles: false, decodesInSoftware: true, identity: identity)
        XCTAssertTrue(session.decodesInSoftware)
        XCTAssertFalse(try XCTUnwrap(session.player).allowsExternalPlayback, "no AirPlay video without a system picture")
        session.startPlayback()
        XCTAssertEqual(session.player?.rate, 0, "Nothing is heard while the speed is checked")
        await waitUntil { !failed.isEmpty }
        XCTAssertEqual(failed, [identity])
        session.itemBecameReady(duration: 60)
        XCTAssertEqual(session.player?.rate, 0, "Nothing is heard after it failed either")
        XCTAssertNil(session.softwareRenderer)
    }

    func testPlayWaitsForTheSpeedCheck() async throws {
        let session = PlaybackSession(defaults: defaults)
        let gate = AsyncGate()
        session.softwarePlaybackCheck = { _, _ in await gate.wait(); return nil }
        session.setVideo(URL(fileURLWithPath: "/nonexistent-av1.mp4"), hasBurnedSubtitles: false, decodesInSoftware: true)
        session.itemBecameReady(duration: 60)
        session.startPlayback()
        XCTAssertTrue(session.isCheckingSoftwarePlayback)
        XCTAssertEqual(session.player?.rate, 0)
        XCTAssertTrue(session.togglePauses, "Play was asked for: the item says Pause")
        await gate.open()
    }

    /// The speed check measures this Mac's decoding: a background conversion
    /// decoding the same file on every core is lowered meanwhile, or the file
    /// would seem too slow.
    func testTheSpeedCheckLowersBackgroundConversions() async throws {
        let session = PlaybackSession(defaults: defaults)
        var activity: [Bool] = []
        session.onSoftwarePlaybackActivity = { activity.append($0) }
        let gate = AsyncGate()
        session.softwarePlaybackCheck = { _, _ in await gate.wait(); return nil }
        session.setVideo(URL(fileURLWithPath: "/nonexistent-av1.mp4"), hasBurnedSubtitles: false, decodesInSoftware: true)
        XCTAssertTrue(session.isCheckingSoftwarePlayback)
        XCTAssertEqual(activity, [true], "lowered while the check runs")
        await gate.open()
        await waitUntil { !session.isCheckingSoftwarePlayback }
        XCTAssertEqual(activity, [true, false], "too slow: nothing plays, conversions go back to full speed")
    }

    /// Play from the Beginning (and Play at the end) waits for the check too:
    /// nothing is heard before this Mac is known to keep up.
    func testPlayFromTheBeginningWaitsForTheSpeedCheck() async throws {
        let session = PlaybackSession(defaults: defaults)
        let gate = AsyncGate()
        session.softwarePlaybackCheck = { _, _ in await gate.wait(); return nil }
        session.setVideo(URL(fileURLWithPath: "/nonexistent-av1.mp4"), hasBurnedSubtitles: false, decodesInSoftware: true)
        session.itemBecameReady(duration: 60)
        session.startPlayback(fromBeginning: true)
        XCTAssertEqual(session.player?.rate, 0, "Nothing is heard while the speed is checked")
        XCTAssertTrue(session.togglePauses, "Play was asked for: the item says Pause")
        await gate.open()
        await waitUntil { !session.isCheckingSoftwarePlayback }
        XCTAssertEqual(session.player?.rate, 0, "too slow: still nothing is heard")
    }

    func testASystemFileIsUnchanged() throws {
        let session = PlaybackSession(defaults: defaults)
        session.setVideo(URL(fileURLWithPath: "/nonexistent-h264.mp4"), hasBurnedSubtitles: false)
        XCTAssertFalse(session.decodesInSoftware)
        XCTAssertTrue(try XCTUnwrap(session.player).allowsExternalPlayback)
        session.startPlayback()
        XCTAssertEqual(session.player?.rate, 1)
    }

    /// A conversion replaced the playing file: the new one opens in its place,
    /// on the system's path, where the old one was and as fast.
    func testAReplacedFileOpensInItsPlaceAtTheSameTimeAndSpeed() throws {
        let session = PlaybackSession(defaults: defaults)
        var time = 0.0
        var seeks: [Double] = []
        session.playerTime = { _ in time }
        session.startSeeker = { _, seconds, done in seeks.append(seconds); time = seconds; done(true) }
        session.softwarePlaybackCheck = { _, _ in nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replaced-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("video.mp4")
        try Data(count: 4).write(to: url)
        session.setVideo(url, hasBurnedSubtitles: false, decodesInSoftware: true, identity: PlaybackFileIdentity(url))
        let first = try XCTUnwrap(session.player)
        session.setSpeed(1.5)
        first.rate = 1.5
        time = 120

        // The same identity changes nothing.
        session.setVideo(url, hasBurnedSubtitles: false, decodesInSoftware: true, identity: PlaybackFileIdentity(url))
        XCTAssertTrue(session.player === first)

        try Data(count: 8).write(to: url)
        session.setVideo(url, hasBurnedSubtitles: false, decodesInSoftware: false, identity: PlaybackFileIdentity(url))
        let second = try XCTUnwrap(session.player)
        XCTAssertFalse(second === first, "a new player for the new file")
        XCTAssertFalse(session.decodesInSoftware)
        XCTAssertEqual(second.defaultRate, 1.5)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(seeks, [120])
        XCTAssertEqual(second.rate, 1.5, "was playing, plays on at its speed")
    }

    /// The whole path on a real clip: the check passes, the picture is drawn
    /// once the item can play, a seek while playing holds the sound until the
    /// new picture is up, and leaving lets the renderer and its frames go.
    func testAClipPlaysHoldsASeekForThePictureAndLetsTheRendererGo() async throws {
        try AV1Clips.requireDecoder()
        let url = try AV1Clips.url(.plain)
        let session = PlaybackSession(defaults: defaults)
        var activity: [Bool] = []
        session.onSoftwarePlaybackActivity = { activity.append($0) }
        session.setVideo(url, hasBurnedSubtitles: false, decodesInSoftware: true, identity: PlaybackFileIdentity(url))
        session.attachView()
        session.startPlayback()
        await waitUntil(10) { session.softwareRenderer != nil && (session.player?.rate ?? 0) > 0 }
        XCTAssertEqual(session.videoSize, CGSize(width: 320, height: 240), "from the track: presentationSize stays 0")
        await waitUntil { session.isPlaying }
        XCTAssertEqual(activity.last, true)

        session.seek(to: 2)
        XCTAssertEqual(session.heldSeekTarget, 2)
        XCTAssertEqual(session.player?.rate, 0, "held until the picture for 2 s is up")
        XCTAssertTrue(session.togglePauses, "still playing as far as the menus go")
        // Well under the hold's own safety net: the picture released it.
        await waitUntil(PlaybackSession.heldSeekTimeout - 0.5) { session.heldSeekTarget == nil }
        XCTAssertGreaterThan(session.player?.rate ?? 0, 0, "plays on")

        // A second seek while the first is held (a key held down) moves the
        // hold; it is released by the new picture, not by the safety net.
        session.seek(to: 0.5)
        session.seek(to: 1.5)
        XCTAssertEqual(session.heldSeekTarget, 1.5)
        XCTAssertEqual(session.player?.rate, 0)
        await waitUntil(PlaybackSession.heldSeekTimeout - 0.5) { session.heldSeekTarget == nil }
        XCTAssertGreaterThan(session.player?.rate ?? 0, 0, "plays on")

        weak let renderer = session.softwareRenderer
        session.close()
        XCTAssertNil(session.softwareRenderer)
        XCTAssertEqual(activity.last, false)
        await waitUntil { renderer == nil }
    }

    /// Exercise the actual clock, speed test, renderer and seek hold on 4K60
    /// when capturing the large fixture. Keep the normal run inexpensive.
    func testTenBitPlaybackAndSeekingAtNativeSize() async throws {
        try AV1Clips.requireDecoder()
        let large = ProcessInfo.processInfo.environment["MOONGATE_AV1_SNAPSHOTS"] != nil
        let url = try AV1Clips.url(large ? .ultraHD : .tenBit)
        let session = PlaybackSession(defaults: defaults)
        defer { session.close() }
        var failed = false
        session.onSoftwarePlaybackFailed = { _ in failed = true }
        session.setVideo(url, hasBurnedSubtitles: false, decodesInSoftware: true, identity: PlaybackFileIdentity(url))
        session.attachView()
        session.startPlayback()
        await waitUntil(12) { failed || (session.isPlaying && session.shownPicture != nil) }
        guard !failed else { return XCTFail("Playback fell back to conversion") }
        XCTAssertEqual(session.videoSize, large ? CGSize(width: 3840, height: 2160) : CGSize(width: 320, height: 240))
        session.pause()
        for target in [1.5, 0.5] {
            session.seek(to: target)
            await waitUntil { session.shownPicture.map { PlaybackSession.pictureShows(target, from: $0.start, to: $0.end) } == true }
            XCTAssertNotNil(session.softwareRenderer)
            XCTAssertFalse(failed)
        }
    }

    /// PLAYER-1: the first play after the speed check waited only for the
    /// check, so the sound ran over a black picture while the renderer was
    /// still decoding from the keyframe. It now waits for the picture, as a
    /// seek while playing does.
    func testTheSoundStartsOnlyOnceThePictureIsUp() async throws {
        try AV1Clips.requireDecoder()
        let url = try AV1Clips.url(.plain)
        let session = PlaybackSession(defaults: defaults)
        session.setVideo(url, hasBurnedSubtitles: false, decodesInSoftware: true, identity: PlaybackFileIdentity(url))
        let player = try XCTUnwrap(session.player)
        // Seen as the rate changes, not by polling: the picture can come
        // within milliseconds of the play, and a poll could miss the gap.
        var pictureWhenPlayed: (start: Double, end: Double)??
        let observation = player.observe(\.rate, options: [.new]) { player, _ in
            MainActor.assumeIsolated {
                if player.rate > 0, pictureWhenPlayed == nil { pictureWhenPlayed = .some(session.shownPicture) }
            }
        }
        defer { observation.invalidate() }
        session.attachView()
        session.startPlayback()
        await waitUntil(10) { pictureWhenPlayed != nil }
        let picture = try XCTUnwrap(pictureWhenPlayed ?? nil, "nothing is heard before the picture is up")
        XCTAssertTrue(PlaybackSession.pictureShows(0, from: picture.start, to: picture.end))
        XCTAssertNil(session.heldSeekTarget)
        session.close()
    }

    /// PLAYER-5: the first picture after a restart is the frame whose time
    /// holds the target, so in a slideshow it can start a second before it.
    /// A hold used to be released only by a picture starting within 0.25 s.
    func testAPictureIsTheOneForATargetAnywhereInItsDuration() {
        XCTAssertTrue(PlaybackSession.pictureShows(1.5, from: 1, to: 2), "a one-second frame holds 1.5 s")
        XCTAssertTrue(PlaybackSession.pictureShows(2, from: 2, to: 2 + 1 / 30.0))
        XCTAssertTrue(PlaybackSession.pictureShows(2, from: 2.2, to: 2.2 + 1 / 30.0), "the next frame, just after")
        XCTAssertTrue(PlaybackSession.pictureShows(1, from: 1, to: 1), "a jump the queued frames cover")
        XCTAssertFalse(PlaybackSession.pictureShows(1.5, from: 0.5, to: 0.5 + 1 / 30.0), "an older seek's picture")
        XCTAssertFalse(PlaybackSession.pictureShows(3, from: 1, to: 2))
        XCTAssertFalse(PlaybackSession.pictureShows(.nan, from: 1, to: 2))
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

// MARK: - The background band

@MainActor
final class SoftwarePlaybackYieldTests: XCTestCase {
    /// Lowered at once, restored a moment after playback stopped, and not at
    /// all when it went on within that moment (a pause, a skip).
    func testConversionsAreRestoredOnlyAMomentAfterPlaybackStops() async throws {
        let queue = QueueManager(engine: BGScriptedEngine(folder: FileManager.default.temporaryDirectory))
        let clock = ContinuousClock()
        let linger: Duration = .milliseconds(50)
        queue.softwarePlaybackLinger = linger
        queue.softwarePlaybackChanged(true)
        XCTAssertTrue(queue.runner.softwarePlaybackActive)

        queue.softwarePlaybackChanged(false)
        let interrupted = try XCTUnwrap(queue.softwarePlaybackLingerObservation)
        XCTAssertTrue(queue.runner.softwarePlaybackActive, "still lowered right after a pause")
        queue.softwarePlaybackChanged(true)
        XCTAssertTrue(interrupted.isCancelled(), "Resuming invalidates the outstanding restore")
        XCTAssertNil(queue.softwarePlaybackLingerObservation)
        try await awaitLinger(interrupted)
        XCTAssertTrue(queue.runner.softwarePlaybackActive, "A cancelled restore never raises priorities")

        let pauseTime = clock.now
        queue.softwarePlaybackChanged(false)
        let finalRestore = try XCTUnwrap(queue.softwarePlaybackLingerObservation)
        XCTAssertTrue(queue.runner.softwarePlaybackActive, "A completed pause still starts a linger")
        try await awaitLinger(finalRestore)
        XCTAssertFalse(finalRestore.isCancelled(), "A completed pause restores without cancellation")
        XCTAssertGreaterThanOrEqual(pauseTime.duration(to: clock.now), linger,
                                    "Background conversions must not be restored before the linger")
        XCTAssertFalse(queue.runner.softwarePlaybackActive, "The owned task restores priorities before it completes")
        XCTAssertNil(queue.softwarePlaybackLingerObservation)
    }

    private func awaitLinger(_ observation: QueueManager.SoftwarePlaybackLingerObservation) async throws {
        let complete = XCTestExpectation(description: "Software playback linger task terminated")
        let witness = Task { @MainActor in
            await observation.waitForCompletion()
            guard !Task.isCancelled else { return }
            complete.fulfill()
        }
        defer { witness.cancel() } // Stop only the test's witness, never the production timer.
        let result = await XCTWaiter.fulfillment(of: [complete], timeout: 2)
        _ = try XCTUnwrap(result == .completed ? () : nil, "Timed out observing the owned linger task")
    }
}

final class BackgroundPriorityTests: XCTestCase {
    func testTheChildProcessMovesToTheBackgroundBandAndBack() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["10"]
        try process.run()
        defer { process.terminate() }
        let pid = process.processIdentifier
        let token = TaskControlToken()
        token.setActivePID(pid)

        token.setBackgroundPriority(true)
        XCTAssertTrue(token.runsAtBackgroundPriority)
        XCTAssertTrue(waitForBackground(pid, true))
        XCTAssertFalse(token.isPaused, "lowered, not paused")

        token.setBackgroundPriority(false)
        XCTAssertTrue(waitForBackground(pid, false))
    }

    func testAProcessThatStartsWhileLoweredStartsLowered() throws {
        let token = TaskControlToken()
        token.setBackgroundPriority(true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["10"]
        try process.run()
        defer { process.terminate() }
        token.setActivePID(process.processIdentifier)
        XCTAssertTrue(waitForBackground(process.processIdentifier, true))
    }

    /// Playback stops (the flag goes back) just as the converter registers a
    /// new ffmpeg: whichever call queues last, the process ends up where the
    /// flag says, not lowered for the rest of the conversion.
    func testRacingCallsLeaveTheProcessInTheBandTheFlagSays() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate() }
        let pid = process.processIdentifier
        let token = TaskControlToken()
        for _ in 0..<30 {
            token.setBackgroundPriority(true)
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                if index == 0 { token.setActivePID(pid) } else { token.setBackgroundPriority(false) }
            }
            TaskControlToken.signalQueue.sync {}
            XCTAssertFalse(token.runsAtBackgroundPriority)
            XCTAssertTrue(waitForBackground(pid, false))
            token.setActivePID(0)
        }
        // And the other way round.
        token.setActivePID(pid)
        token.setBackgroundPriority(true)
        TaskControlToken.signalQueue.sync {}
        XCTAssertTrue(waitForBackground(pid, true))
    }

    /// The background band shows as scheduling priority 4 (31 is the default);
    /// `getpriority` does not report it for another process.
    private func waitForBackground(_ pid: Int32, _ expected: Bool) -> Bool {
        for _ in 0..<100 {
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-o", "pri=", "-p", String(pid)]
            let pipe = Pipe()
            ps.standardOutput = pipe
            guard (try? ps.run()) != nil else { return false }
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            ps.waitUntilExit()
            if let priority = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)), (priority <= 4) == expected {
                return true
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }
}
