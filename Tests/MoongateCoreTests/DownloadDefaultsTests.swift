import AVFoundation
import XCTest
@testable import Moongate
@testable import MoongateCore

final class DownloadDefaultsTests: XCTestCase {
    // MARK: Selectors

    private let codecPreferences: [[VideoCodecFamily]] = [
        [], [.h264], [.hevc],
        DownloadFormatChoice.playableCodecs(decodesAV1: true),
        DownloadFormatChoice.playableCodecs(decodesAV1: false),
    ]

    func testEveryStoredChoiceReadsBack() {
        for resolution in DownloadResolution.allCases {
            for codecs in codecPreferences {
                let stored = resolution.identifier(preferring: codecs)
                XCTAssertEqual(DownloadResolution(identifier: stored), resolution)
                XCTAssertEqual(DownloadResolution.preferredCodecs(in: stored), codecs)
                XCTAssertEqual(DownloadResolution.ytDlpSelector(for: stored), resolution.selector(preferring: codecs))
            }
        }
        XCTAssertEqual(DownloadResolution.upTo1080p.identifier(preferring: [.hevc, .h264]), "1080p[hevc,h264]")
        XCTAssertEqual(DownloadResolution.preferredCodecs(in: "1080p[vvc,h264]"), [.h264])
    }

    func testChoicesSavedByEarlierVersionsKeepTheirMeaning() {
        XCTAssertEqual(DownloadResolution(identifier: "best"), .best)
        XCTAssertEqual(DownloadResolution(identifier: "bv*[height<=1080]+ba/b[height<=1080]"), .upTo1080p)
        XCTAssertEqual(DownloadResolution(identifier: "bv*[height<=720]+ba/b[height<=720]"), .upTo720p)
        for exact in [YtDlpEngine.videoTierFormatSelector(height: 1080), "audio", "137+140", "",
                      "best[height<=720]", "best[ext=mp4]/best", "1080p["] {
            XCTAssertNil(DownloadResolution(identifier: exact))
            XCTAssertEqual(DownloadResolution.ytDlpSelector(for: exact), exact)
        }
    }

    func testSelectorsStayWellWithinWhatTheDownloaderCanRead() {
        for resolution in DownloadResolution.allCases {
            for codecs in codecPreferences {
                let branches = resolution.selector(preferring: codecs).components(separatedBy: "/")
                XCTAssertLessThan(branches.count, 290)
            }
        }
    }

    /// Runs the selectors against what sites offer, read the way yt-dlp reads them.
    func testACodecPreferenceNeverCostsResolution() throws {
        typealias Size = (width: Int, height: Int)
        let ladders: [[Size]] = [
            [(3840, 2160), (2560, 1440), (1920, 1080), (1280, 720), (854, 480), (640, 360), (426, 240)],
            [(2160, 3840), (1440, 2560), (1080, 1920), (720, 1280), (480, 854), (360, 640), (240, 426)],
            [(3840, 1608), (2560, 1072), (1920, 804), (1280, 536), (854, 358), (640, 268)],
            [(2560, 720), (1920, 540), (1280, 360)],
            [(1920, 1080), (1280, 720), (1024, 576), (960, 540), (640, 360)],
            [(1080, 1920), (720, 1280), (576, 1024), (540, 960), (360, 640)],
            [(1440, 1440), (1080, 1080), (720, 720), (480, 480)],
            [(1440, 1080), (960, 720), (640, 480), (480, 360), (320, 240)],
            [(4320, 7680), (2160, 3840), (1080, 1920)],
        ]
        var selectors: [DownloadResolution: [(codecs: [VideoCodecFamily], branches: [Video.Branch])]] = [:]
        for resolution in DownloadResolution.allCases {
            selectors[resolution] = codecPreferences.map {
                ($0, Video.branches(of: resolution.selector(preferring: $0)))
            }
        }
        for ladder in ladders {
            for top in ladder.indices {
                for resolution in DownloadResolution.allCases {
                    let limit = resolution.maximumHeight ?? .max
                    let offered = ladder[top...]
                    let allowed = offered.filter { min($0.width, $0.height) <= limit }
                    let expected = try XCTUnwrap(allowed.first ?? offered.last)
                    for (codecs, branches) in selectors[resolution] ?? [] {
                        // The wanted size comes only as VP9; every other size has everything.
                        var videos = offered.map { Video(width: $0.width, height: $0.height, codec: "vp9") }
                        for size in offered where size != expected {
                            for codec in ["avc1.64", "hev1.1", "av01.0"] {
                                videos.append(Video(width: size.width, height: size.height, codec: codec))
                            }
                        }
                        let chosen = Video.choose(branches, from: videos)
                        XCTAssertEqual(chosen?.width, expected.width, "\(resolution) \(codecs) \(offered)")
                    }
                }
            }
        }
    }

    func testTheFirstPreferredCodecOfferedAtTheBestResolutionIsTaken() {
        let sizes = [(3840, 2160, ["vp9", "av01.0"]), (1920, 1080, ["vp9", "av01.0", "avc1.64"]),
                     (1280, 720, ["av01.0", "avc1.64", "hev1.1"])]
        let videos = sizes.flatMap { size in size.2.map { Video(width: size.0, height: size.1, codec: $0) } }
        func codec(_ resolution: DownloadResolution, _ codecs: [VideoCodecFamily]) -> String? {
            Video.choose(resolution.selector(preferring: codecs), from: videos)?.codec
        }
        XCTAssertEqual(codec(.upTo1080p, [.hevc, .h264]), "avc1.64")
        XCTAssertEqual(codec(.upTo720p, [.hevc, .h264]), "hev1.1")
        XCTAssertEqual(codec(.upTo720p, [.h264]), "avc1.64")
        XCTAssertEqual(codec(.best, [.av1, .hevc, .h264]), "av01.0")
    }

    /// Owner's decision 2026-12-13: 4K prefers H.265. From a short side of 1440,
    /// "Automatic" takes H.265 ahead of AV1 even on a Mac that decodes AV1; below
    /// that the order is what it was.
    func testAutomaticPrefersH265At2KAnd4KEvenWhenThisMacDecodesAV1() {
        let av1Mac = DownloadFormatChoice.playableCodecs(decodesAV1: true)
        XCTAssertEqual(av1Mac, [.av1, .hevc, .h264])
        func offer(_ sizes: [(Int, Int)], _ codecs: [String]) -> [Video] {
            sizes.flatMap { size in codecs.map { Video(width: size.0, height: size.1, codec: $0) } }
        }
        let landscape = offer([(3840, 2160), (2560, 1440)], ["vp9", "av01.0", "hev1.1"])
            + offer([(1920, 1080), (1280, 720)], ["vp9", "av01.0", "hev1.1", "avc1.64"])
        func pick(_ resolution: DownloadResolution, _ videos: [Video]) -> Video? {
            Video.choose(resolution.selector(preferring: av1Mac), from: videos)
        }
        for resolution in [DownloadResolution.best, .upTo2160p] {
            XCTAssertEqual(pick(resolution, landscape)?.codec, "hev1.1", "\(resolution)")
            XCTAssertEqual(pick(resolution, landscape)?.height, 2160, "\(resolution)")
        }
        XCTAssertEqual(pick(.upTo1440p, landscape)?.codec, "hev1.1")
        XCTAssertEqual(pick(.upTo1440p, landscape)?.height, 1440)
        XCTAssertEqual(pick(.upTo1080p, landscape)?.codec, "av01.0", "below 1440 nothing changes")
        XCTAssertEqual(pick(.upTo720p, landscape)?.codec, "av01.0", "below 1440 nothing changes")

        // Portrait: the short side decides, not the height.
        let portrait4K = offer([(2160, 3840), (1080, 1920)], ["av01.0", "hev1.1"])
        XCTAssertEqual(pick(.best, portrait4K)?.codec, "hev1.1")
        XCTAssertEqual(pick(.best, portrait4K)?.width, 2160)
        let portrait1080 = offer([(1080, 1920), (720, 1280)], ["av01.0", "hev1.1"])
        XCTAssertEqual(pick(.best, portrait1080)?.codec, "av01.0", "a 1080 × 1920 video is 1080p")

        // No H.265 at 4K (YouTube): still 4K, in the first preferred codec offered.
        let youtube4K = offer([(3840, 2160)], ["vp9", "av01.0"]) + offer([(1920, 1080)], ["av01.0", "avc1.64"])
        XCTAssertEqual(pick(.best, youtube4K)?.codec, "av01.0")
        XCTAssertEqual(pick(.best, youtube4K)?.height, 2160)
        let noAV1Mac = DownloadFormatChoice.playableCodecs(decodesAV1: false)
        XCTAssertEqual(Video.choose(DownloadResolution.best.selector(preferring: noAV1Mac), from: youtube4K)?.height, 2160)
    }

    func testTheH265FirstBranchIsAddedOnlyWhereItCanChangeTheChoice() {
        let av1Mac = DownloadFormatChoice.playableCodecs(decodesAV1: true)
        let marker = "[width>1439][height>1439]"
        for resolution in [DownloadResolution.best, .upTo2160p, .upTo1440p] {
            XCTAssertTrue(resolution.selector(preferring: av1Mac).contains(marker), "\(resolution)")
        }
        for resolution in [DownloadResolution.upTo1080p, .upTo720p] {
            XCTAssertFalse(resolution.selector(preferring: av1Mac).contains(marker), "\(resolution)")
        }
        // H.265 already first, or not preferred at all: the selector is as before.
        for resolution in DownloadResolution.allCases {
            for codecs in [DownloadFormatChoice.playableCodecs(decodesAV1: false), [.h264], [.hevc], []] {
                XCTAssertFalse(resolution.selector(preferring: codecs).contains(marker), "\(resolution) \(codecs)")
            }
        }
        // The stored choice does not change: saved tasks and library entries read back the same.
        XCTAssertEqual(DownloadResolution.best.identifier(preferring: av1Mac), "best[av1,hevc,h264]")
        XCTAssertEqual(DownloadResolution(identifier: "2160p[av1,hevc,h264]"), .upTo2160p)
        XCTAssertEqual(DownloadResolution.preferredCodecs(in: "2160p[hevc,h264]"), [.hevc, .h264])
    }

    func testAnExactTierStandsForTheLimitThatHoldsIt() {
        XCTAssertEqual(DownloadResolution.limit(forExactFormat: YtDlpEngine.videoTierFormatSelector(height: 2160)), .upTo2160p)
        XCTAssertEqual(DownloadResolution.limit(forExactFormat: YtDlpEngine.videoTierFormatSelector(height: 804)), .upTo1080p)
        XCTAssertEqual(DownloadResolution.limit(forExactFormat: YtDlpEngine.videoTierFormatSelector(height: 4320)), .best)
        XCTAssertNil(DownloadResolution.limit(forExactFormat: "best"))
        XCTAssertNil(DownloadResolution.limit(forExactFormat: "audio"))
    }

    private struct Video {
        let width: Int
        let height: Int
        let codec: String

        typealias Branch = (takesSmallest: Bool, filters: [(Video) -> Bool])

        static func choose(_ selector: String, from videos: [Video]) -> Video? {
            choose(branches(of: selector), from: videos)
        }

        static func choose(_ branches: [Branch], from videos: [Video]) -> Video? {
            let byArea = { (a: Video, b: Video) in a.width * a.height < b.width * b.height }
            for branch in branches {
                let matching = videos.filter { video in branch.filters.allSatisfy { $0(video) } }
                if let video = branch.takesSmallest ? matching.min(by: byArea) : matching.max(by: byArea) {
                    return video
                }
            }
            return nil
        }

        static func branches(of selector: String) -> [Branch] {
            selector.components(separatedBy: "/").compactMap { branch in
                let picture = branch.components(separatedBy: "+")[0]
                guard picture.contains("v*") else { return nil }
                return (picture.hasPrefix("w"), picture.matches(of: #/\[([^\]]+)\]/#).map { filter($0.1) })
            }
        }

        private static func filter(_ text: Substring) -> (Video) -> Bool {
            let families = ["av0?1": "av01", "hev1|": "hev1", "avc|": "avc1"]
            if text.hasPrefix("vcodec~=") {
                let prefix = families.first { text.contains($0.key) }?.value ?? "?"
                return { $0.codec.hasPrefix(prefix) }
            }
            guard let match = text.firstMatch(of: #/^(width|height)(<=\??|>)(\d+)$/#), let limit = Int(match.3) else {
                XCTFail("unknown filter \(text)")
                return { _ in false }
            }
            let isWidth = match.1 == "width", isLower = match.2 == ">"
            return { video in
                let value = isWidth ? video.width : video.height
                return isLower ? value > limit : value <= limit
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
                XCTAssertEqual(task.quality, DownloadResolution.upTo720p.identifier(preferring: [.h264]))
            }
        }
    }

    // MARK: Existing videos

    private let exact1080 = YtDlpEngine.videoTierFormatSelector(height: 1080)

    private func options(_ format: DownloadFormatChoice, _ resolution: DownloadResolution) -> LibraryProcessingConfiguration {
        LibraryProcessingConfiguration(
            outputFormat: format.outputFormat.rawValue,
            quality: resolution.identifier(preferring: format.preferredCodecs)
        )
    }

    func testReturningToTheFirstChoicesChangesNothing() {
        for original in [
            LibraryProcessingConfiguration(),
            LibraryProcessingConfiguration(outputFormat: "original", quality: exact1080),
            LibraryProcessingConfiguration(outputFormat: "original", quality: "bv*[height<=720]+ba/b[height<=720]"),
            options(.automatic, .upTo1080p), options(.mp4H264, .best),
        ] {
            for isFinished in [true, false] {
                let same = original.choosing(
                    format: original.formatChoice, resolution: original.resolutionChoice, isFinished: isFinished
                )
                XCTAssertEqual(same.outputFormat, original.outputFormat)
                XCTAssertEqual(same.quality, original.quality)
            }
        }
    }

    func testConvertingAFinishedVideoDoesNotDownloadItAgain() {
        for original in [
            LibraryProcessingConfiguration(outputFormat: "original", quality: exact1080),
            options(.automatic, .upTo1080p), options(.original, .best), options(.mp4H264, .best),
        ] {
            for format in [DownloadFormatChoice.mp4H264, .mp4H265, .mkv] {
                let new = original.choosing(format: format, resolution: original.resolutionChoice, isFinished: true)
                XCTAssertEqual(new.quality, original.quality)
                XCTAssertEqual(new.outputFormat, format.outputFormat.rawValue)
            }
        }
    }

    func testAVideoYetToBeDownloadedAsksForTheChosenFormat() {
        let waiting = options(.automatic, .upTo1080p)
        XCTAssertEqual(
            waiting.choosing(format: .mp4H264, resolution: .upTo1080p, isFinished: false).quality,
            DownloadResolution.upTo1080p.identifier(preferring: [.h264])
        )
        XCTAssertEqual(
            waiting.choosing(format: .mp4H264, resolution: .upTo720p, isFinished: true).quality,
            DownloadResolution.upTo720p.identifier(preferring: [.h264]),
            "another resolution is downloaded again, so it can be asked for in the right format"
        )
        XCTAssertEqual(
            waiting.choosing(format: .original, resolution: .upTo1080p, isFinished: true).quality,
            DownloadResolution.upTo1080p.identifier()
        )
    }

    func testAutomaticKeepsTheSizeOfAnExactFormat() {
        for (height, expected) in [(1080, DownloadResolution.upTo1080p), (804, .upTo1080p), (2160, .upTo2160p), (4320, .best)] {
            let original = LibraryProcessingConfiguration(
                outputFormat: "original", quality: YtDlpEngine.videoTierFormatSelector(height: height)
            )
            XCTAssertNil(original.resolutionChoice)
            let new = original.choosing(format: .automatic, resolution: nil, isFinished: true)
            XCTAssertEqual(new.quality.flatMap(DownloadResolution.init(identifier:)), expected)
        }
    }

    // MARK: Progress

    func testProgressCountsTheFilesActuallyChosen() {
        func percent(after line: String) -> Double? {
            let tracker = YtDlpEngine.DownloadProgressTracker(expectedMediaDownloads: 2)
            YtDlpEngine.handleOutputLine(line, state: tracker) { _ in }
            return tracker.normalizedPercent(80)
        }
        XCTAssertEqual(try XCTUnwrap(percent(after: "[info] one: Downloading 1 format(s): mp4")), 80, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(percent(after: "[info] id: Downloading 1 format(s): 137+140")), 40, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(percent(after: "[info] id: Downloading subtitles: en")), 40, accuracy: 0.01)
    }

    func testASubtitleDoesNotCountAsDownloadProgress() {
        let tracker = YtDlpEngine.DownloadProgressTracker(expectedMediaDownloads: 2)
        let reported = Reported()
        for line in [
            "[info] x: Downloading 1 format(s): mux",
            "[download] Destination: /tmp/a [x].en.srt", "MGP|100.0%|1MiB/s|0",
            "[download] Destination: /tmp/a [x].mp4", "MGP| 10.0%|1MiB/s|9", "MGP| 50.0%|1MiB/s|5",
        ] {
            YtDlpEngine.handleOutputLine(line, state: tracker) { reported.values.append($0.percent ?? -1) }
        }
        XCTAssertEqual(reported.values, [10, 50])
    }

    private final class Reported: @unchecked Sendable { var values: [Double] = [] }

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

        try await Transcoder().relabelHEVC(file: url, control: nil)
        let stillRejected = await EmbeddedPlayback.needsHEVCRelabel(url)
        XCTAssertFalse(stillRejected)
        let playback = await EmbeddedPlayback.examine(url)
        XCTAssertEqual(playback, .supported)
    }

    func testRelabellingKeepsEverySoundtrackAndSubtitle() async throws {
        guard let ffmpeg = FFmpegBurner.locateAnyFFmpeg() else {
            throw XCTSkip("needs ffmpeg")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tracks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let picture = folder.appendingPathComponent("picture.mp4")
        try await writeHEVC(to: picture)
        let subtitle = folder.appendingPathComponent("a.srt")
        try "1\n00:00:00,000 --> 00:00:00,090\nHi\n".write(to: subtitle, atomically: true, encoding: .utf8)
        let file = folder.appendingPathComponent("video.mp4")
        let (status, tail) = try await YtDlpEngine.runStreaming(
            ProcessSpec(executable: URL(fileURLWithPath: ffmpeg), arguments: [
                "-nostdin", "-y", "-i", picture.path,
                "-f", "lavfi", "-t", "0.1", "-i", "sine=440", "-f", "lavfi", "-t", "0.1", "-i", "sine=880",
                "-i", subtitle.path, "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s",
                "-c:v", "copy", "-tag:v", "hev1", "-c:a", "aac", "-c:s", "mov_text", file.path,
            ], environment: YtDlpEngine.subprocessEnvironment()),
            program: "ffmpeg",
            options: ProcessRunOptions(stopPolicy: .interruptThenKill(grace: 3, scope: .directChildren))
        ) { _ in }
        XCTAssertEqual(status, 0, tail)
        let before = await EmbeddedPlayback.needsHEVCRelabel(file)
        XCTAssertTrue(before)

        try await Transcoder().relabelHEVC(file: file, control: nil)

        let after = await EmbeddedPlayback.needsHEVCRelabel(file)
        XCTAssertFalse(after)
        let tracks = try await AVURLAsset(url: file).load(.tracks).map(\.mediaType)
        XCTAssertEqual(tracks.filter { $0 == .audio }.count, 2)
        XCTAssertEqual(tracks.filter { $0 == .subtitle || $0 == .text }.count, 1)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("transcoding") }
        XCTAssertEqual(leftovers, [])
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
