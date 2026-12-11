import AppKit
import AVFoundation
import XCTest
@testable import Moongate

final class CoversTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("covers-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Keys

    func testRemoteKeyIsStableAndDistinguishesURLs() {
        let url = URL(string: "https://i.ytimg.com/vi/abc/maxresdefault.jpg")!
        let key = CoverCacheKey.remote(url)
        XCTAssertEqual(key, CoverCacheKey.remote(URL(string: url.absoluteString)!))
        XCTAssertEqual(key.count, 64, "A SHA-256 hex digest")
        XCTAssertTrue(key.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertNotEqual(key, CoverCacheKey.remote(URL(string: "https://i.ytimg.com/vi/abd/maxresdefault.jpg")!))
        XCTAssertEqual(
            key, "b08297bc999d043c67a03796b80e74a9be6bd548765530393a8932d76dd3025d",
            "Covers written by an earlier launch must still be found"
        )
    }

    func testFrameKeyChangesWithFileVersionButNotWithSpelling() {
        let file = URL(fileURLWithPath: "/tmp/Moongate/video.mp4")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let key = CoverCacheKey.videoFrame(fileURL: file, modifiedAt: date)
        XCTAssertEqual(key, CoverCacheKey.videoFrame(
            fileURL: URL(fileURLWithPath: "/tmp/Moongate/./video.mp4"), modifiedAt: date
        ))
        XCTAssertNotEqual(key, CoverCacheKey.videoFrame(fileURL: file, modifiedAt: date.addingTimeInterval(1)))
        XCTAssertNotEqual(key, CoverCacheKey.videoFrame(
            fileURL: URL(fileURLWithPath: "/tmp/Moongate/other.mp4"), modifiedAt: date
        ))
        XCTAssertNotEqual(key, CoverCacheKey.remote(file), "A frame never collides with a picture")
    }

    // MARK: Disk

    func testDiskRoundTripSurvivesANewCacheInstance() async {
        let data = Data((0..<500).map { UInt8($0 % 251) })
        let first = CoverDiskCache(directory: directory)
        await first.store(data, for: "abc")

        let second = CoverDiskCache(directory: directory)
        let read = await second.data(for: "abc")
        XCTAssertEqual(read, data)
        let missing = await second.data(for: "missing")
        XCTAssertNil(missing)
        let count = await second.byteCount()
        XCTAssertEqual(count, data.count)
    }

    func testReplacingAnEntryKeepsTheByteCountRight() async {
        let cache = CoverDiskCache(directory: directory)
        await cache.store(Data(repeating: 1, count: 300), for: "a")
        await cache.store(Data(repeating: 2, count: 100), for: "a")
        let count = await cache.byteCount()
        XCTAssertEqual(count, 100)
        let read = await cache.data(for: "a")
        XCTAssertEqual(read, Data(repeating: 2, count: 100))
    }

    func testEvictsLeastRecentlyUsedFirst() async {
        let clock = TestClock()
        let cache = CoverDiskCache(directory: directory, byteLimit: 250, now: { clock.next() })
        let payload = Data(repeating: 7, count: 100)

        await cache.store(payload, for: "a")
        await cache.store(payload, for: "b")
        _ = await cache.data(for: "a")
        await cache.store(payload, for: "c")

        let hasA = await cache.contains("a")
        let hasB = await cache.contains("b")
        let hasC = await cache.contains("c")
        XCTAssertTrue(hasA, "Read most recently but one")
        XCTAssertFalse(hasB, "Used least recently")
        XCTAssertTrue(hasC, "Just written")
        let count = await cache.byteCount()
        XCTAssertLessThanOrEqual(count, 250)
    }

    func testRefusesEntriesLargerThanTheWholeCache() async {
        let cache = CoverDiskCache(directory: directory, byteLimit: 10)
        await cache.store(Data(repeating: 1, count: 11), for: "big")
        let hasBig = await cache.contains("big")
        XCTAssertFalse(hasBig)
    }

    // MARK: Frames

    func testFrameTimeIsATenthInAndCapped() {
        XCTAssertEqual(VideoFrameGenerator.frameTime(forDuration: 60), 6, accuracy: 0.001)
        XCTAssertEqual(VideoFrameGenerator.frameTime(forDuration: 3_600), VideoFrameGenerator.latestFrameSeconds)
        XCTAssertEqual(VideoFrameGenerator.frameTime(forDuration: .nan), 0)
        XCTAssertEqual(VideoFrameGenerator.frameTime(forDuration: 0), 0)
    }

    func testGeneratesAndCachesAFrameFromALocalVideo() async throws {
        let video = try await makeVideo()
        let cache = CoverDiskCache(directory: directory)

        let cover = try await ThumbnailImageLoader.loadCover(
            ThumbnailCoverRequest(remoteURL: nil, videoFileURL: video), diskCache: cache
        )
        // An image made with size .zero takes the picture's pixel size.
        XCTAssertEqual(cover.image.size, NSSize(width: 320, height: 180))

        let modified = try XCTUnwrap(video.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let key = CoverCacheKey.videoFrame(fileURL: video, modifiedAt: modified)
        let stored = await cache.contains(key)
        XCTAssertTrue(stored, "The frame is kept on disk for the next launch")

        // The next time it comes from disk, without decoding the video.
        let generated = await cache.data(for: key)
        XCTAssertNotNil(NSImage(data: try XCTUnwrap(generated)))
        let again = try await ThumbnailImageLoader.loadVideoFrameCover(
            video, diskCache: cache, limiter: CoverWorkLimiter(limit: 1)
        )
        XCTAssertEqual(again.image.size.width, 320)
    }

    func testCachedFrameIsReadFromDiskBeforeDecoding() async throws {
        // Not a video at all: only the disk cache can produce a cover for it.
        let file = directory.appendingPathComponent("not-a-video.mp4")
        try Data("garbage".utf8).write(to: file)
        let modified = try XCTUnwrap(file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let cache = CoverDiskCache(directory: directory.appendingPathComponent("Covers"))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 54, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let encoded = try XCTUnwrap(CoverImageCodec.encode(try XCTUnwrap(bitmap.cgImage)))
        await cache.store(encoded, for: CoverCacheKey.videoFrame(fileURL: file, modifiedAt: modified))

        let cover = try await ThumbnailImageLoader.loadCover(
            ThumbnailCoverRequest(remoteURL: nil, videoFileURL: file), diskCache: cache
        )
        XCTAssertEqual(cover.image.size.width, 96)
    }

    func testFrameCoverFailsQuietlyForAMissingFile() async {
        let cache = CoverDiskCache(directory: directory)
        let missing = directory.appendingPathComponent("gone.mp4")
        do {
            _ = try await ThumbnailImageLoader.loadCover(
                ThumbnailCoverRequest(remoteURL: nil, videoFileURL: missing), diskCache: cache
            )
            XCTFail("There is nothing to show")
        } catch {}
        let count = await cache.byteCount()
        XCTAssertEqual(count, 0)
    }

    func testFallsBackToTheVideoWhenTheRemotePictureFails() async throws {
        let video = try await makeVideo()
        // A local picture URL that does not exist fails without the network.
        let brokenPicture = directory.appendingPathComponent("missing.jpg")
        let cover = try await ThumbnailImageLoader.loadCover(
            ThumbnailCoverRequest(remoteURL: brokenPicture, videoFileURL: video),
            diskCache: CoverDiskCache(directory: directory)
        )
        XCTAssertEqual(cover.image.size.width, 320)
    }

    // MARK: Reuse

    func testLateResultForAReusedCellIsDropped() {
        let first = ThumbnailCoverRequest(remoteURL: URL(string: "https://example.com/1.jpg"), videoFileURL: nil)
        let second = ThumbnailCoverRequest(remoteURL: URL(string: "https://example.com/2.jpg"), videoFileURL: nil)

        XCTAssertTrue(ThumbnailCoverRequest.accepts(completed: first, current: first, isVisible: true, isCancelled: false))
        XCTAssertFalse(ThumbnailCoverRequest.accepts(completed: first, current: second, isVisible: true, isCancelled: false))
        XCTAssertFalse(ThumbnailCoverRequest.accepts(completed: first, current: nil, isVisible: true, isCancelled: false))
        XCTAssertFalse(ThumbnailCoverRequest.accepts(completed: first, current: first, isVisible: false, isCancelled: false))
        XCTAssertFalse(ThumbnailCoverRequest.accepts(completed: first, current: first, isVisible: true, isCancelled: true))
    }

    func testImageForAnotherRequestIsNeverDrawn() {
        let picture = URL(string: "https://example.com/1.jpg")
        let video = URL(fileURLWithPath: "/tmp/a.mp4")
        let pictureOnly = ThumbnailCoverRequest(remoteURL: picture, videoFileURL: nil)
        let withVideo = ThumbnailCoverRequest(remoteURL: picture, videoFileURL: video)
        let other = ThumbnailCoverRequest(remoteURL: URL(string: "https://example.com/2.jpg"), videoFileURL: nil)

        XCTAssertTrue(ThumbnailCoverRequest.shows(loadedFor: pictureOnly, current: pictureOnly))
        XCTAssertFalse(ThumbnailCoverRequest.shows(loadedFor: pictureOnly, current: other))
        XCTAssertFalse(ThumbnailCoverRequest.shows(loadedFor: nil, current: pictureOnly))
        XCTAssertTrue(ThumbnailCoverRequest.shows(loadedFor: pictureOnly, current: withVideo), "The cover stays while the downloaded file arrives")
        // Both share one memory entry, so the switch is redrawn at once.
        XCTAssertEqual(pictureOnly.memoryKey, withVideo.memoryKey)
        XCTAssertEqual(ThumbnailCoverRequest(remoteURL: nil, videoFileURL: video).memoryKey, video)
        XCTAssertNil(ThumbnailCoverRequest(remoteURL: nil, videoFileURL: nil).memoryKey)
    }

    // MARK: Memory

    @MainActor
    func testTrimKeepsTheMostRecentlyUsedImages() {
        let cache = ThumbnailImageCache(maximumEntryCount: 10, maximumCost: .max)
        let urls = (0..<3).map { URL(string: "https://example.com/\($0).jpg")! }
        for url in urls { cache.insert(NSImage(size: NSSize(width: 4, height: 4)), for: url, cost: 100) }
        _ = cache.image(for: urls[0])

        cache.trim(toCost: 150)

        XCTAssertNotNil(cache.image(for: urls[0]))
        XCTAssertNil(cache.image(for: urls[1]))
        XCTAssertNil(cache.image(for: urls[2]))
        XCTAssertEqual(cache.totalCost, 100)
    }

    // MARK: Helpers

    /// A two-second 320×180 H.264 clip, written with AVFoundation.
    private func makeVideo() async throws -> URL {
        let url = directory.appendingPathComponent("clip.mp4")
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mp4) } catch {
            throw XCTSkip("AVAssetWriter is unavailable here: \(error)")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw XCTSkip("Cannot write a test video") }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<20 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { throw XCTSkip("Cannot create a pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, Int32(frame * 12), CVPixelBufferGetDataSize(buffer))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10)) else {
                throw XCTSkip("Cannot append a frame")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw XCTSkip("Writing the test video failed") }
        return url
    }
}

/// Hands out one second later each time, so access order is unambiguous on
/// any file system.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_700_000_000)

    func next() -> Date {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(60)
        return current
    }
}
