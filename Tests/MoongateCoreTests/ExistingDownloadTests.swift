import Foundation
import XCTest
@testable import MoongateCore

/// Downloading a video again in another format must not hand back the old file.
final class ExistingDownloadTests: XCTestCase {
    private let h264 = ExistingDownload.Choice(
        path: "/v/a [x].mp4", codec: "h264", width: 1920, height: 1080
    )

    private func suffix(
        _ choice: ExistingDownload.Choice, onDisk files: [String: (String?, Int?, Int?)]
    ) async -> Int? {
        await ExistingDownload.suffix(
            for: choice, mergeContainer: "mp4",
            fileExists: { files[$0.lastPathComponent] != nil },
            holdsChoice: { url in
                let file = files[url.lastPathComponent]!
                return choice.matches(codec: file.0, width: file.1, height: file.2)
            }
        )
    }

    func testReadsWhatTheDownloaderWouldFetch() {
        XCTAssertEqual(ExistingDownload.Choice(line: "MGC|avc1.64002A|1920|1080|/v/a [x].mp4"), h264)
        let unknown = ExistingDownload.Choice(line: "MGC|NA|NA|NA|/v/a | b.mp4")
        XCTAssertEqual(unknown, ExistingDownload.Choice(path: "/v/a | b.mp4", codec: nil, width: nil, height: nil))
        XCTAssertNil(ExistingDownload.Choice(line: "[youtube] x: Downloading webpage"))
    }

    func testKeepsThePlainNameWhenFreeOrAlreadyRight() async {
        let free = await suffix(h264, onDisk: [:])
        XCTAssertNil(free)
        let same = await suffix(h264, onDisk: ["a [x].mp4": ("h264", 1920, 1080)])
        XCTAssertNil(same)
        // A few pixels off is how some sites round; it is the same version.
        let rounded = await suffix(h264, onDisk: ["a [x].mp4": ("h264", 1920, 1088)])
        XCTAssertNil(rounded)
    }

    func testAnotherCodecOrSizeGetsItsOwnFile() async {
        let codec = await suffix(h264, onDisk: ["a [x].mp4": ("av1", 1920, 1080)])
        XCTAssertEqual(codec, 2)
        let size = await suffix(h264, onDisk: ["a [x].mp4": ("h264", 1280, 720)])
        XCTAssertEqual(size, 2)
        let unreadable = await suffix(h264, onDisk: ["a [x].mp4": (nil, nil, nil)])
        XCTAssertEqual(unreadable, 2)
        let third = await suffix(h264, onDisk: [
            "a [x].mp4": ("av1", 3840, 2160), "a [x] 2.mp4": ("hevc", 1920, 1080),
        ])
        XCTAssertEqual(third, 3)
        let second = await suffix(h264, onDisk: [
            "a [x].mp4": ("av1", 3840, 2160), "a [x] 2.mp4": ("h264", 1920, 1080),
        ])
        XCTAssertEqual(second, 2)
    }

    func testUnknownDetailsReuseTheFile() async {
        let unknown = ExistingDownload.Choice(path: "/v/a [x].mp4", codec: nil, width: nil, height: nil)
        let number = await suffix(unknown, onDisk: ["a [x].mp4": ("av1", 1920, 1080)])
        XCTAssertNil(number)
    }

    func testHeightAloneTellsSizesApart() async {
        let choice = ExistingDownload.Choice(path: "/v/a [x].mp4", codec: nil, width: nil, height: 1080)
        let smaller = await suffix(choice, onDisk: ["a [x].mp4": ("h264", 640, 360)])
        XCTAssertEqual(smaller, 2)
        let landscape = await suffix(choice, onDisk: ["a [x].mp4": ("h264", 1920, 1080)])
        XCTAssertNil(landscape)
        let portrait = await suffix(choice, onDisk: ["a [x].mp4": ("h264", 1080, 1920)])
        XCTAssertNil(portrait)
        let widescreen = await suffix(choice, onDisk: ["a [x].mp4": ("h264", 1920, 800)])
        XCTAssertNil(widescreen)
    }

    func testNumberGoesBeforeTheExtension() {
        XCTAssertEqual(YtDlpEngine.numberedTemplate("a [%(id)s].%(ext)s", 2), "a [%(id)s] 2.%(ext)s")
    }

    /// ffmpeg gives no picture at all when told to decode AV1 in hardware on a
    /// Mac without it.
    func testConversionSkipsHardwareDecodingTheMacDoesNotHave() {
        for format in [OutputFormat.mp4H264, .mp4H265] {
            for hardware in [true, false] {
                let plan = Transcoder.plan(
                    format: format, inputPath: "/v/a.mp4", outputPath: "/v/b.mp4",
                    sourceVCodec: "av1", sourceIsHDR: false, x265Available: true, backend: .auto,
                    hevcVTAvailable: true, h264VTAvailable: true, hardwareDecodesSource: hardware
                )
                XCTAssertEqual(plan.ffmpegArgs.contains("-hwaccel"), hardware)
                XCTAssertTrue(plan.ffmpegArgs.contains { $0.hasSuffix("_videotoolbox") })
            }
        }
        XCTAssertTrue(Transcoder.hardwareDecodes("vp9"))
        XCTAssertTrue(Transcoder.hardwareDecodes(nil))
    }
}
