import XCTest
@testable import MoongateCore

/// The ffmpeg capability queries (`-encoders`, `-filters`) run on `ProcessRunner` with a
/// time limit: an ffmpeg that hangs cannot hold its caller, and counts as not available.
final class FFmpegProbeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        dir = nil
    }

    private func standIn(_ name: String, _ script: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    func testProbeReturnsStatusAndBothStreams() throws {
        let tool = try standIn("ffmpeg", "echo ' V..... libx265  H.265'; echo 'note' >&2; exit 3")
        let result = try XCTUnwrap(FFmpegBurner.probe(tool, ["-hide_banner", "-encoders"]))
        XCTAssertEqual(result.status, 3)
        XCTAssertTrue(result.text.contains("libx265"))
        XCTAssertTrue(result.text.contains("note"))
    }

    func testAHungFfmpegIsGivenUpOnAfterTheTimeout() throws {
        let tool = try standIn("ffmpeg", "echo ' V..... libx265'; sleep 600")
        let started = Date()
        XCTAssertNil(FFmpegBurner.probe(tool, ["-hide_banner", "-encoders"], timeout: 0.5))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testAMissingFfmpegIsNotAvailable() {
        XCTAssertNil(FFmpegBurner.probe(dir.appendingPathComponent("nope").path, ["-version"]))
    }

    func testEncoderLookupReadsTheProbeOutput() throws {
        let working = try standIn("ffmpeg-working", "echo ' V..... libx265'; echo ' V..... h264_videotoolbox'")
        XCTAssertTrue(FFmpegBurner.encoderAvailable("libx265", ffmpeg: working))
        XCTAssertTrue(FFmpegBurner.encoderAvailable("h264_videotoolbox", ffmpeg: working))
        XCTAssertFalse(FFmpegBurner.encoderAvailable("hevc_videotoolbox", ffmpeg: working))
        XCTAssertFalse(FFmpegBurner.encoderAvailable("libx265", ffmpeg: dir.appendingPathComponent("nope").path))
    }

    func testTheProbeTimeoutIsFifteenSeconds() {
        XCTAssertEqual(FFmpegBurner.probeTimeout, 15)
    }
}
