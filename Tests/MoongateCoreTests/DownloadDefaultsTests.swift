import AVFoundation
import XCTest
@testable import Moongate
@testable import MoongateCore

final class DownloadDefaultsTests: XCTestCase {
    // MARK: Selectors

    func testEverySelectorReadsBackAsTheChoiceThatMadeIt() {
        var seen = Set<String>()
        for resolution in DownloadResolution.allCases {
            for codecs in DownloadResolution.codecPreferences {
                let selector = resolution.selector(preferring: codecs)
                XCTAssertTrue(seen.insert(selector).inserted, "two choices share a selector")
                XCTAssertEqual(DownloadResolution(selector: selector), resolution)
                XCTAssertEqual(DownloadResolution.preferredCodecs(in: selector), codecs)
            }
        }
    }

    func testEveryPreferenceInUseCanBeReadBack() {
        let used = DownloadFormatChoice.allCases.map(\.preferredCodecs)
            + [DownloadFormatChoice.playableCodecs(decodesAV1: true),
               DownloadFormatChoice.playableCodecs(decodesAV1: false)]
        for codecs in used {
            XCTAssertTrue(DownloadResolution.codecPreferences.contains(codecs))
        }
    }

    func testSelectorsFromEarlierVersionsKeepTheirMeaning() {
        XCTAssertEqual(DownloadResolution(selector: "best"), .best)
        XCTAssertEqual(DownloadResolution(selector: "bv*[height<=1080]+ba/b[height<=1080]"), .upTo1080p)
        XCTAssertEqual(DownloadResolution(selector: "bv*[height<=720]+ba/b[height<=720]"), .upTo720p)
        XCTAssertNil(DownloadResolution(selector: YtDlpEngine.videoTierFormatSelector(height: 1080)))
        XCTAssertNil(DownloadResolution(selector: "audio"))
    }

    func testACodecNeverWinsOverAHigherResolution() throws {
        let branches = DownloadResolution.best.selector(preferring: [.hevc, .h264])
            .components(separatedBy: "/")
        let any2160 = try XCTUnwrap(branches.firstIndex(of: "bv*[height<=2160][height>1920]+ba"))
        let h264At2160 = try XCTUnwrap(branches.firstIndex {
            $0.hasPrefix("bv*[height<=2160][height>1920]") && $0.contains("avc")
        })
        let hevcAt2160 = try XCTUnwrap(branches.firstIndex {
            $0.hasPrefix("bv*[height<=2160][height>1920]") && $0.contains("hvc1")
        })
        let h264At1080 = try XCTUnwrap(branches.firstIndex {
            $0.hasPrefix("bv*[height<=1080][height>854]") && $0.contains("avc")
        })
        XCTAssertLessThan(hevcAt2160, h264At2160)
        XCTAssertLessThan(h264At2160, any2160)
        XCTAssertLessThan(any2160, h264At1080)
    }

    func testALimitedSelectorStaysWithinItsLimitUntilNothingElseIsLeft() {
        for codecs in DownloadResolution.codecPreferences {
            let branches = DownloadResolution.upTo1080p.selector(preferring: codecs).components(separatedBy: "/")
            XCTAssertEqual(branches.suffix(2), ["wv*+ba", "w"])
            for branch in branches.dropLast(2) {
                XCTAssertTrue(branch.contains("[width<=1080]") || branch.contains("[height<="), branch)
                XCTAssertFalse(branch.contains("[height<=1280]"), branch)
            }
        }
    }

    // MARK: Settings

    func testNewAndOldSettingsStartWithAutomaticAndBest() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        for settings in [AppSettings(), old] {
            XCTAssertEqual(settings.defaultDownloadFormat, .automatic)
            XCTAssertEqual(settings.defaultDownloadResolution, .best)
        }
    }

    func testAConversionChosenBeforeThisSettingExistedIsKept() throws {
        let old = try JSONDecoder().decode(
            AppSettings.self, from: Data(#"{"lastOutputFormat":"mp4H265"}"#.utf8)
        )
        XCTAssertEqual(old.defaultDownloadFormat, .mp4H265)
    }

    func testEveryDefaultSurvivesSaving() throws {
        for format in DownloadFormatChoice.allCases {
            for resolution in DownloadResolution.allCases {
                var settings = AppSettings()
                settings.defaultDownloadFormat = format
                settings.defaultDownloadResolution = resolution
                let read = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
                XCTAssertEqual(read.defaultDownloadFormat, format)
                XCTAssertEqual(read.defaultDownloadResolution, resolution)
            }
        }
    }

    func testAnUnknownResolutionDoesNotLoseTheOtherSettings() throws {
        let data = Data(#"{"defaultDownloadResolution":"4320p","translationTargetLanguage":"en"}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(settings.defaultDownloadResolution, .best)
        XCTAssertEqual(settings.translationTargetLanguage, "en")
    }

    // MARK: New downloads

    func testANewDownloadStartsWithTheDefaultsAndCanDiffer() {
        for format in DownloadFormatChoice.allCases {
            for resolution in DownloadResolution.allCases {
                var settings = AppSettings()
                settings.defaultDownloadFormat = format
                settings.defaultDownloadResolution = resolution
                var draft = DownloadOptionsDraft.defaults(from: settings)
                XCTAssertEqual(draft.format, format)
                XCTAssertEqual(draft.resolution, resolution)

                draft.format = .mp4H264
                draft.resolution = .upTo720p
                let task = draft.queuedConfiguration()
                XCTAssertEqual(task.outputFormat, .mp4H264)
                XCTAssertEqual(task.quality, DownloadResolution.upTo720p.selector(preferring: [.h264]))
            }
        }
    }

    // MARK: Finished videos

    func testConvertingAFinishedVideoDoesNotDownloadItAgain() {
        let quality = DownloadResolution.upTo1080p.selector(
            preferring: DownloadFormatChoice.playableCodecs
        )
        var options = LibraryProcessingConfiguration(outputFormat: "original", quality: quality)
        XCTAssertEqual(options.formatChoice, .automatic)
        options.formatChoice = .mp4H265
        XCTAssertEqual(options.formatChoice, .mp4H265)
        XCTAssertEqual(options.quality, quality)
    }

    func testAutomaticAndSourceFormatAreDifferentChoicesForAFinishedVideo() {
        var options = LibraryProcessingConfiguration(outputFormat: "original", quality: "best")
        XCTAssertEqual(options.formatChoice, .original)
        options.setResolution(.upTo1440p)
        options.formatChoice = .automatic
        XCTAssertEqual(options.formatChoice, .automatic)
        XCTAssertEqual(options.quality.flatMap(DownloadResolution.init(selector:)), .upTo1440p)
        options.formatChoice = .original
        XCTAssertEqual(options.formatChoice, .original)
        XCTAssertEqual(options.quality, DownloadResolution.upTo1440p.selector())
    }

    func testAnExactFormatIsKeptWhenTheOutputDoesNotAskForAutomatic() {
        let exact = YtDlpEngine.videoTierFormatSelector(height: 2160)
        var options = LibraryProcessingConfiguration(outputFormat: "original", quality: exact)
        options.formatChoice = .mkv
        options.formatChoice = .original
        XCTAssertEqual(options.quality, exact)
    }

    // MARK: H.265 label

    func testAnH265FileTheSystemPlayerRejectsOpensAfterRelabelling() async throws {
        try XCTSkipIf(FFmpegBurner.locateAnyFFmpeg() == nil, "needs ffmpeg")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hevc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("video.mp4")
        try await writeHEVC(to: url)
        let playableAsWritten = await EmbeddedPlayback.needsHEVCRelabel(url)
        XCTAssertFalse(playableAsWritten)

        var data = try Data(contentsOf: url)
        let label = try XCTUnwrap(data.range(of: Data("hvc1".utf8), options: .backwards))
        data.replaceSubrange(label, with: Data("hev1".utf8))
        try data.write(to: url)
        let rejected = await EmbeddedPlayback.needsHEVCRelabel(url)
        XCTAssertTrue(rejected)

        let result = try await Transcoder().transcode(
            inputFile: url, format: .mp4H265, sourceVCodec: "h265", sourceIsHDR: false, control: nil
        ) { _ in }
        XCTAssertEqual(result.path, url.path, "the download keeps its name")
        let stillRejected = await EmbeddedPlayback.needsHEVCRelabel(url)
        XCTAssertFalse(stillRejected)
        let playback = await EmbeddedPlayback.examine(url)
        XCTAssertEqual(playback, .supported)
    }

    private func writeHEVC(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<3 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
            while !input.isReadyForMoreMediaData { await Task.yield() }
            adaptor.append(try XCTUnwrap(buffer), withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}
