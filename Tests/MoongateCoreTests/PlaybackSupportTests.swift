import AppKit
import AVFoundation
import UserNotifications
import XCTest
@testable import Moongate
@testable import MoongateCore

final class PlaybackSupportTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("playback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    func testAnOrdinaryVideoIsSupported() async throws {
        let result = await EmbeddedPlayback.examine(try await makeVideo())
        XCTAssertEqual(result, .supported)
    }

    func testAPictureThisMacCannotDecodeIsNamedDespiteTheMP4Extension() async throws {
        let url = try await makeVideo()
        // The same file, labelled with a codec the system has no decoder for.
        var data = try Data(contentsOf: url)
        let label = try XCTUnwrap(data.range(of: Data("avc1".utf8), options: .backwards))
        data.replaceSubrange(label, with: Data("vp08".utf8))
        let relabelled = folder.appendingPathComponent("relabelled.mp4")
        try data.write(to: relabelled)

        let result = await EmbeddedPlayback.examine(relabelled)
        XCTAssertEqual(result, .undecodable(codec: "VP8"))
    }

    func testAFileThatCannotBeReadIsNotBlamedOnItsCodec() async throws {
        let url = folder.appendingPathComponent("damaged.mp4")
        try Data("not a video".utf8).write(to: url)
        let result = await EmbeddedPlayback.examine(url)
        XCTAssertEqual(result, .supported)
    }

    func testAReplacedFileIsExaminedAgain() throws {
        let url = folder.appendingPathComponent("video.mp4")
        try Data(count: 4).write(to: url)
        let before = PlaybackFileIdentity(url)
        XCTAssertEqual(before, PlaybackFileIdentity(url))
        try Data(count: 8).write(to: url)
        XCTAssertNotEqual(before, PlaybackFileIdentity(url))
    }

    func testAppsWithTheSameDecodersAreNotOffered() {
        XCTAssertFalse(ExternalPlayer.canHelp(bundleIdentifier: "com.apple.QuickTimePlayerX"))
        XCTAssertFalse(ExternalPlayer.canHelp(bundleIdentifier: nil))
        XCTAssertTrue(ExternalPlayer.canHelp(bundleIdentifier: "org.example.player"))
    }

    /// Two black H.264 frames.
    private func makeVideo() async throws -> URL {
        let url = folder.appendingPathComponent("video.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<2 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &buffer)
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(adaptor.append(try XCTUnwrap(buffer), withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }
}

@MainActor
final class NotificationCoverTests: XCTestCase {
    private let cover = URL(string: "https://example.com/cover.webp")!

    private func makePicture() throws -> URL {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 180, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func posted(coverFile: URL?) async throws -> UNNotificationRequest {
        let done = expectation(description: "posted")
        var request: UNNotificationRequest?
        let notifier = SystemQueueCompletionNotifier(
            settingsProvider: { AppSettings() },
            resultIsOnScreen: { false },
            post: { request = $0; done.fulfill(); return true },
            playSound: {},
            canPost: { true },
            coverFile: { [cover] in
                XCTAssertEqual($0, cover)
                return coverFile
            }
        )
        notifier.queueDidComplete(QueueCompletionNotification(
            completedCount: 1, partialFailureCount: 0, failedCount: 0, cancelledCount: 0,
            titles: ["Video"], libraryItemIDs: [UUID()], coverURL: cover
        ))
        await fulfillment(of: [done], timeout: 5)
        for _ in 0..<10 { await Task.yield() }
        return try XCTUnwrap(request)
    }

    func testTheCoverTravelsWithTheNotificationAndLeavesNoFileBehind() async throws {
        let converted = await NotificationCover.file(for: try makePicture())
        let file = try XCTUnwrap(converted)
        XCTAssertEqual(try Data(contentsOf: file).prefix(2), Data([0xFF, 0xD8]), "Attachments need JPEG, not WebP")

        let request = try await posted(coverFile: file)
        XCTAssertEqual(request.content.attachments.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// What happens when nothing can be shown: the sound, at once and only once.
    private func soundsWithoutPosting(allowed: Bool, returnsDuringCover: Bool) async -> (sounds: Int, coverLoads: Int) {
        var isOnScreen = false
        var sounds = 0
        var coverLoads = 0
        let done = expectation(description: "sound")
        let notifier = SystemQueueCompletionNotifier(
            settingsProvider: { AppSettings() },
            resultIsOnScreen: { isOnScreen },
            post: { _ in XCTFail("Nothing should be posted"); return true },
            playSound: { sounds += 1; done.fulfill() },
            canPost: { allowed },
            coverFile: { _ in coverLoads += 1; isOnScreen = returnsDuringCover; return nil }
        )
        notifier.queueDidComplete(QueueCompletionNotification(
            completedCount: 1, partialFailureCount: 0, failedCount: 0, cancelledCount: 0,
            titles: ["Video"], libraryItemIDs: [UUID()], coverURL: cover
        ))
        await fulfillment(of: [done], timeout: 5)
        return (sounds, coverLoads)
    }

    func testDeniedPermissionPlaysTheSoundWithoutLoadingACover() async {
        let result = await soundsWithoutPosting(allowed: false, returnsDuringCover: false)
        XCTAssertEqual(result.sounds, 1)
        XCTAssertEqual(result.coverLoads, 0)
    }

    func testReturningToTheWindowWhileTheCoverLoadsKeepsTheSound() async {
        let result = await soundsWithoutPosting(allowed: true, returnsDuringCover: true)
        XCTAssertEqual(result.sounds, 1)
        XCTAssertEqual(result.coverLoads, 1)
    }

    func testAMissingCoverStillNotifies() async throws {
        let missing = await NotificationCover.file(for: URL(fileURLWithPath: "/nonexistent.png"))
        XCTAssertNil(missing)
        let request = try await posted(coverFile: nil)
        XCTAssertTrue(request.content.attachments.isEmpty)
        XCTAssertEqual(request.content.body, "Video")
    }
}
