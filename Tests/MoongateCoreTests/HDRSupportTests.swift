import XCTest
@testable import MoongateCore

final class HDRSupportTests: XCTestCase {

    func testReplacingMKVMapsAllAudioSubtitleAndAttachmentStreams() {
        let plan = Transcoder.plan(format: .mkv, inputPath: "movie.MKV", outputPath: "staged.mkv",
                                   sourceVCodec: "hevc", sourceIsHDR: true, x265Available: false)
        XCTAssertEqual(plan.ffmpegArgs, ["-y", "-i", "movie.MKV", "-map", "0", "-c", "copy", "staged.mkv"])
        XCTAssertTrue(plan.isRemux)
        XCTAssertFalse(plan.dropsHDR)
    }

    func testBurnKeepsOptionalAudioOnlyWithAnUnambiguousVideoIndex() {
        let old = ["-y", "-i", "my video.mkv", "-vf", "subtitles=subs.ass"]
        XCTAssertEqual(FFmpegBurner.burnInputArgs(videoPath: "my video.mkv", videoFilter: "subtitles=subs.ass", videoIndex: 2),
                       old + ["-map", "0:2", "-map", "0:a?"])
        XCTAssertEqual(FFmpegBurner.burnInputArgs(videoPath: "my video.mkv", videoFilter: "subtitles=subs.ass", videoIndex: nil), old)
    }

    func testBurnProbeKeepsTheKnownPictureButDoesNotOverrideAmbiguousAutomaticSelection() throws {
        let cover: [String: Any] = ["codec_type": "video", "index": 0, "codec_name": "mjpeg", "disposition": ["attached_pic": 1]]
        let audio: [String: Any] = ["codec_type": "audio", "index": 1]
        let motion: [String: Any] = ["codec_type": "video", "index": 2, "codec_name": "hevc",
                                     "width": 1920, "height": 1080, "color_transfer": "smpte2084",
                                     "disposition": ["attached_pic": 0, "timed_thumbnails": 0]]
        let another: [String: Any] = ["codec_type": "video", "index": 3, "codec_name": "h264",
                                      "width": 1280, "height": 720,
                                      "disposition": ["attached_pic": 0, "timed_thumbnails": 0, "default": 1]]
        let timedPreview: [String: Any] = ["codec_type": "video", "index": 3, "width": 160, "height": 90,
                                           "disposition": ["attached_pic": 0, "timed_thumbnails": 1]]
        let partial: [String: Any] = ["codec_type": "video", "index": 3, "height": 720]
        let chosen = try XCTUnwrap(FFmpegBurner.unambiguousVideoStream(in: [cover, audio, motion]))
        XCTAssertEqual(chosen["index"] as? Int, 2)
        XCTAssertEqual(chosen["color_transfer"] as? String, "smpte2084")
        XCTAssertNil(FFmpegBurner.unambiguousVideoStream(in: [cover, audio]))
        XCTAssertNil(FFmpegBurner.unambiguousVideoStream(in: [cover, audio, partial]))
        XCTAssertNil(FFmpegBurner.unambiguousVideoStream(in: [cover, motion, timedPreview]))
        XCTAssertNil(FFmpegBurner.unambiguousVideoStream(in: [cover, motion, another]))
    }

    func testBurnAACFallbackPreservesKnownCompatibleAudioOnlyForAMuxerRejection() throws {
        let streams: [[String: Any]] = [
            ["codec_type": "audio", "index": 5, "codec_name": "aac"],
            ["codec_type": "video", "index": 1, "codec_name": "h264"],
            ["codec_type": "audio", "index": 4, "codec_name": "wmav2"],
            ["codec_type": "audio", "index": 0, "codec_name": "aac"],
        ]
        let known = FFmpegBurner.aacCopyOrdinals(in: streams)
        XCTAssertEqual(known, [0, 2], "Use mapped audio position, not absolute or enumeration-order index")
        let rejection = "[mp4] Could not find tag for codec wmav2 in stream #2, codec not currently supported in container"
        let fallback = ["-c:a", "aac", "-b:a", "192k"]
        XCTAssertEqual(FFmpegBurner.burnAudioArgs(.copy, aacCopyOrdinals: known, priorError: ""), ["-c:a", "copy"])
        XCTAssertEqual(FFmpegBurner.burnAudioArgs(.preserveAACOnContainerFailure, aacCopyOrdinals: known, priorError: rejection),
                       fallback + ["-c:a:0", "copy", "-c:a:2", "copy"])
        XCTAssertNil(FFmpegBurner.burnAudioArgs(.preserveAACOnContainerFailure, aacCopyOrdinals: [], priorError: rejection))
        for unrelated in ["No such filter: subtitles", "Error while opening video encoder",
                          "Permission denied", "Invalid data found when processing input", ""] {
            XCTAssertNil(FFmpegBurner.burnAudioArgs(.preserveAACOnContainerFailure, aacCopyOrdinals: known, priorError: unrelated))
        }
        XCTAssertEqual(FFmpegBurner.burnAudioArgs(.convertAll, aacCopyOrdinals: known, priorError: rejection), fallback)
    }

    func testBurnDoesNotGuessAACOrdinalsWithMissingOrDuplicateMetadata() {
        let aac: [String: Any] = ["codec_type": "audio", "index": 2, "codec_name": "aac"]
        let unknown: [String: Any] = ["codec_type": "audio", "index": 3]
        let duplicate: [String: Any] = ["codec_type": "audio", "index": 2, "codec_name": "wmav2"]
        let anotherAAC: [String: Any] = ["codec_type": "audio", "index": 4, "codec_name": "aac"]
        XCTAssertEqual(FFmpegBurner.aacCopyOrdinals(in: [aac]), [])
        XCTAssertEqual(FFmpegBurner.aacCopyOrdinals(in: [aac, unknown]), [])
        XCTAssertEqual(FFmpegBurner.aacCopyOrdinals(in: [aac, duplicate]), [])
        XCTAssertEqual(FFmpegBurner.aacCopyOrdinals(in: [aac, anotherAAC]), [])
    }

    // MARK: DynamicRange 解析

    func testDynamicRangeParsing() {
        XCTAssertEqual(DynamicRange(ytDlpValue: "SDR"), .sdr)
        XCTAssertEqual(DynamicRange(ytDlpValue: "HDR10"), .hdr10)
        XCTAssertEqual(DynamicRange(ytDlpValue: "HDR10+"), .hdr10)
        XCTAssertEqual(DynamicRange(ytDlpValue: "DV"), .dolbyVision)
        XCTAssertEqual(DynamicRange(ytDlpValue: "Dolby Vision"), .dolbyVision)
        XCTAssertEqual(DynamicRange(ytDlpValue: nil), .sdr)
        XCTAssertTrue(DynamicRange.hdr10.isHDR)
        XCTAssertFalse(DynamicRange.sdr.isHDR)
    }

    // MARK: -f 选择器 HDR 偏好

    func testHDRPreferenceInjectsDynamicRangeConstraintWithFallback() throws {
        let base = YtDlpEngine.videoTierFormatSelector(height: 2160)
        let hdr = YtDlpEngine.applyHDRPreference(to: base, preferHDR: true)
        let branches = hdr.split(separator: "/").map(String.init)

        // Prefer HDR inside the selected tier, then keep that tier before lower-resolution HDR fallback.
        XCTAssertEqual(branches, [
            "bv*[dynamic_range!=SDR][height=2160]+ba",
            "bv*[height=2160]+ba",
            "b[height=2160]",
            "bv*[dynamic_range!=SDR][height<=2160]+ba",
            "bv*[height<=2160]+ba",
            "b[height<=2160]",
        ])
    }

    /// yt-dlp reads "a/b/…" one recursion level per "/" and fails at about 330
    /// (RecursionError) once it has to walk far down. 4K "Automatic" with HDR used
    /// to produce 410 flat alternatives.
    func testHDRPreferenceKeepsEveryAutomaticSelectorReadableByTheDownloader() throws {
        let codecPreferences: [[VideoCodecFamily]] = [
            [], [.h264], [.hevc],
            VideoCodecFamily.playable(decodesAV1: true),
            VideoCodecFamily.playable(decodesAV1: false),
        ]
        for resolution in DownloadResolution.allCases {
            for codecs in codecPreferences {
                let base = resolution.selector(preferring: codecs)
                let hdr = YtDlpEngine.applyHDRPreference(to: base, preferHDR: true)
                let label = resolution.identifier(preferring: codecs)
                XCTAssertLessThan(Self.longestChain(in: hdr), 290, label)
                // Same alternatives, same order, whether grouped or not.
                XCTAssertEqual(Self.ungrouped(hdr), Self.flatHDR(base), label)
            }
        }
    }

    func testHDR4KAutomaticSelectorIsGroupedIntoShortChains() throws {
        let base = DownloadResolution.ytDlpSelector(for: "2160p[av1,hevc,h264]")
        let hdr = YtDlpEngine.applyHDRPreference(to: base, preferHDR: true)
        let flat = Self.flatHDR(base)

        XCTAssertGreaterThanOrEqual(flat.count, 400, "the case that broke yt-dlp")
        XCTAssertTrue(hdr.hasPrefix("(bv*[dynamic_range!=SDR]"))
        XCTAssertTrue(hdr.hasSuffix("wv*+ba/w)"))
        let groups = hdr.dropFirst().dropLast().components(separatedBy: ")/(")
        XCTAssertEqual(groups.count, (flat.count + 63) / 64)
        XCTAssertTrue(groups.allSatisfy { $0.components(separatedBy: "/").count <= 64 })
        XCTAssertLessThan(Self.longestChain(in: hdr), 80)
    }

    func testHDRPreferenceLeavesShortSelectorsFlat() {
        let base = DownloadResolution.ytDlpSelector(for: "1080p[hevc]")
        let hdr = YtDlpEngine.applyHDRPreference(to: base, preferHDR: true)
        XCTAssertFalse(hdr.contains("(bv*"))
        XCTAssertEqual(hdr.components(separatedBy: "/"), Self.flatHDR(base))
    }

    /// What `applyHDRPreference` means: every video branch tried as HDR first.
    private static func flatHDR(_ selector: String) -> [String] {
        selector.components(separatedBy: "/").flatMap { branch -> [String] in
            let hdr = branch.replacingOccurrences(of: "bv*", with: "bv*[dynamic_range!=SDR]")
            return hdr == branch ? [branch] : [hdr, branch]
        }
    }

    /// Alternatives with group parentheses removed (parentheses inside "[…]"
    /// filters, such as codec patterns, are kept).
    private static func ungrouped(_ selector: String) -> [String] {
        var text = ""
        var bracketDepth = 0
        for character in selector {
            if character == "[" { bracketDepth += 1 }
            if character == "]" { bracketDepth -= 1 }
            if bracketDepth == 0, character == "(" || character == ")" { continue }
            text.append(character)
        }
        return text.components(separatedBy: "/")
    }

    /// The longest run of "/" alternatives yt-dlp has to nest through: the
    /// alternatives at the top level plus the longest run inside one group.
    private static func longestChain(in selector: String) -> Int {
        var bracketDepth = 0
        var groupDepth = 0
        var topLevel = 1
        var inGroup = 1
        var longestInGroup = 0
        for character in selector {
            switch character {
            case "[": bracketDepth += 1
            case "]": bracketDepth -= 1
            case "(" where bracketDepth == 0:
                groupDepth += 1
                inGroup = 1
            case ")" where bracketDepth == 0:
                groupDepth -= 1
                longestInGroup = max(longestInGroup, inGroup)
            case "/" where bracketDepth == 0:
                if groupDepth == 0 { topLevel += 1 } else { inGroup += 1 }
            default: break
            }
        }
        return topLevel + longestInGroup
    }

    func testHDRPreferenceOffReturnsSelectorUnchanged() {
        let base = "bv*+ba/b"
        XCTAssertEqual(YtDlpEngine.applyHDRPreference(to: base, preferHDR: false), base)
    }

    func testVideoTierSelectorPrefersExactHeightBeforeLowerFallback() throws {
        let selector = YtDlpEngine.videoTierFormatSelector(height: 2160)

        XCTAssertEqual(
            selector,
            "bv*[height=2160]+ba/b[height=2160]/bv*[height<=2160]+ba/b[height<=2160]"
        )
        XCTAssertLessThan(
            try XCTUnwrap(selector.range(of: "[height=2160]")).lowerBound,
            try XCTUnwrap(selector.range(of: "[height<=2160]")).lowerBound,
            "The 4K row must try exact 2160p before any <=2160 fallback, or yt-dlp may resolve it to 1080p."
        )
    }

    func testTopVideoTierUsesExactHeightBoundSelectorFor4K() throws {
        let source = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateCore")
            .appendingPathComponent("Engine.swift"))

        XCTAssertFalse(
            source.contains("? \"bv*+ba/b\""),
            "The visible 2160p/4K tier must not use an unbounded best-video selector, which can resolve to 1080p."
        )
        XCTAssertTrue(source.contains("videoTierFormatSelector(height: height)"))
    }

    // MARK: vcodec 简称

    func testShortVCodec() {
        XCTAssertEqual(YtDlpEngine.shortVCodec("vp9.2"), "vp9")
        XCTAssertEqual(YtDlpEngine.shortVCodec("av01.0.09M.10.0.110.09"), "av1")
        XCTAssertEqual(YtDlpEngine.shortVCodec("avc1.64002A"), "h264")
        XCTAssertEqual(YtDlpEngine.shortVCodec("hev1.2.4"), "h265")
    }

    // MARK: HDR 烧录编码参数

    func testHDRBurnVideoArgsCarryHDR10Metadata() {
        let args = FFmpegBurner.hdrVideoArgs(
            colorPrimaries: "bt2020",
            colorTransfer: "smpte2084",
            colorSpace: "bt2020nc",
            maxrateK: 12000
        )
        let joined = args.joined(separator: " ")
        XCTAssertTrue(joined.contains("libx265"))
        XCTAssertTrue(joined.contains("yuv420p10le"))
        XCTAssertTrue(joined.contains("colorprim=bt2020"))
        XCTAssertTrue(joined.contains("transfer=smpte2084"))
        XCTAssertTrue(joined.contains("colormatrix=bt2020nc"))
        XCTAssertTrue(joined.contains("hdr-opt=1"))
        XCTAssertTrue(args.contains("12000k"))
    }

    func testHDRBurnVideoArgsFallBackToBT2020WhenColorMissing() {
        let args = FFmpegBurner.hdrVideoArgs(
            colorPrimaries: nil, colorTransfer: nil, colorSpace: nil, maxrateK: 8000
        )
        let joined = args.joined(separator: " ")
        XCTAssertTrue(joined.contains("colorprim=bt2020"))
        XCTAssertTrue(joined.contains("transfer=smpte2084"))
    }

    // MARK: 转码计划

    func testRemuxSameCodecToMkvUsesCopyAndKeepsHDR() {
        let plan = Transcoder.plan(
            format: .mkv, inputPath: "in.webm", outputPath: "out.mkv",
            sourceVCodec: "vp9", sourceIsHDR: true, x265Available: true
        )
        XCTAssertTrue(plan.isRemux)
        XCTAssertFalse(plan.dropsHDR)
        XCTAssertTrue(plan.ffmpegArgs.contains("copy"))
        XCTAssertEqual(plan.outputExtension, "mkv")
    }

    func testTranscodeToH264FromHDRTonemapsAndDropsHDR() {
        let plan = Transcoder.plan(
            format: .mp4H264, inputPath: "in.webm", outputPath: "out.mp4",
            sourceVCodec: "vp9", sourceIsHDR: true, x265Available: true
        )
        XCTAssertFalse(plan.isRemux)
        XCTAssertTrue(plan.dropsHDR)
        let joined = plan.ffmpegArgs.joined(separator: " ")
        XCTAssertTrue(joined.contains("libx264"))
        XCTAssertTrue(joined.contains("tonemap"))
    }

    func testTranscodeToH265FromHDRKeepsHDRWhenX265Available() {
        let plan = Transcoder.plan(
            format: .mp4H265, inputPath: "in.webm", outputPath: "out.mp4",
            sourceVCodec: "vp9", sourceIsHDR: true, x265Available: true
        )
        XCTAssertFalse(plan.dropsHDR)
        let joined = plan.ffmpegArgs.joined(separator: " ")
        XCTAssertTrue(joined.contains("libx265"))
        XCTAssertTrue(joined.contains("yuv420p10le"))
        XCTAssertTrue(joined.contains("transfer=smpte2084"))
    }

    func testTranscodeToH265FromHDRDropsHDRWhenX265Unavailable() {
        let plan = Transcoder.plan(
            format: .mp4H265, inputPath: "in.webm", outputPath: "out.mp4",
            sourceVCodec: "vp9", sourceIsHDR: true, x265Available: false
        )
        XCTAssertTrue(plan.dropsHDR)
    }

    func testTranscodeExecutionGuardsH265WhenNoEncoderIsAvailable() throws {
        let source = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateCore")
            .appendingPathComponent("Transcoder.swift"))

        XCTAssertTrue(source.contains("format == .mp4H265"))
        XCTAssertTrue(source.contains("!hevcVT"))
        XCTAssertTrue(source.contains("!x265"))
        XCTAssertTrue(source.contains("不能转成 H.265"))
    }

    func testTranscodeExecutionProbesActualHDRBeforePlanning() throws {
        let source = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateCore")
            .appendingPathComponent("Transcoder.swift"))

        XCTAssertTrue(source.contains("probeVideoHDRStatus(file: inputFile) ?? sourceIsHDR"))
        let probeRange = try XCTUnwrap(source.range(of: "probeVideoHDRStatus(file: inputFile) ?? sourceIsHDR"))
        let planRange = try XCTUnwrap(source.range(of: "let probePlan = Self.plan("))
        XCTAssertLessThan(probeRange.lowerBound, planRange.lowerBound)

        let queue = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateCore")
            .appendingPathComponent("Pipeline")
            .appendingPathComponent("PipelineRunner.swift"))
        XCTAssertTrue(queue.contains("requestedHDRFallback = request.preferHDR"),
                      "转码回退必须读取已冻结的处理快照，而不是运行中可变的 QueueItem。")
        XCTAssertTrue(queue.contains("sourceIsHDRFallback: requestedHDRFallback"))
        XCTAssertFalse(queue.contains("sourceIsHDR: current.request.preferHDR"))
    }

    func testTranscodeAndBurnClearActivePIDWithDefer() throws {
        let transcoder = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateCore")
            .appendingPathComponent("Transcoder.swift"))
        XCTAssertTrue(transcoder.contains("defer { control?.setActivePID(0) }"))

        let burner = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateCore")
            .appendingPathComponent("Burner.swift"))
        XCTAssertTrue(burner.contains("defer { control?.setActivePID(0) }"))
    }

    func testRemuxAlreadyH264ToMp4IsCopy() {
        let plan = Transcoder.plan(
            format: .mp4H264, inputPath: "in.mp4", outputPath: "out.mp4",
            sourceVCodec: "h264", sourceIsHDR: false, x265Available: true
        )
        XCTAssertTrue(plan.isRemux)
        XCTAssertTrue(plan.ffmpegArgs.contains("copy"))
    }

    func testOriginalFormatNeedsNoProcessing() {
        XCTAssertFalse(Transcoder.needsProcessing(.original))
        XCTAssertTrue(Transcoder.needsProcessing(.mp4H265))
    }

    // MARK: - 编码器选择矩阵（硬件 / 软件 × 源编码 × HDR × 强制H264）

    private func select(
        backend: EncodeBackend,
        alwaysH264: Bool = false,
        sourceCodec: String? = "h264",
        isHDR: Bool = false,
        maxrateK: Int? = 6000,
        x265: Bool = true,
        hevcVT: Bool = true,
        h264VT: Bool = true
    ) -> FFmpegBurner.VideoEncoderSelection {
        FFmpegBurner.selectVideoEncoder(
            backend: backend, alwaysH264: alwaysH264, sourceCodec: sourceCodec, isHDR: isHDR,
            colorPrimaries: nil, colorTransfer: nil, colorSpace: nil, maxrateK: maxrateK,
            x265Available: x265, hevcVTAvailable: hevcVT, h264VTAvailable: h264VT
        )
    }

    func testAutoSDRHEVCSourceUsesHardwareHEVC() {
        let s = select(backend: .auto, sourceCodec: "hevc")
        XCTAssertTrue(s.encoderArgs.contains("hevc_videotoolbox"))
        XCTAssertTrue(s.encoderArgs.contains("hvc1"))
        XCTAssertFalse(s.encoderArgs.contains("libx265"))
    }

    func testSoftwareSDRHEVCSourceUsesLibx265() {
        let s = select(backend: .software, sourceCodec: "hevc")
        XCTAssertTrue(s.encoderArgs.contains("libx265"))
        XCTAssertFalse(s.encoderArgs.contains("hevc_videotoolbox"))
    }

    func testAutoSDRH264SourceUsesHardwareH264() {
        let s = select(backend: .auto, sourceCodec: "h264")
        XCTAssertTrue(s.encoderArgs.contains("h264_videotoolbox"))
    }

    func testAutoSDRAV1SourceUsesHardwareHEVCForQuality() {
        let s = select(backend: .auto, sourceCodec: "av1")
        XCTAssertTrue(s.encoderArgs.contains("hevc_videotoolbox"))
        XCTAssertTrue(s.encoderArgs.contains("hvc1"))
        XCTAssertFalse(s.encoderArgs.contains("h264_videotoolbox"))
    }

    func testSoftwareSDRVP9SourceUsesLibx265ForQuality() {
        let s = select(backend: .software, sourceCodec: "vp9")
        XCTAssertTrue(s.encoderArgs.contains("libx265"))
        XCTAssertFalse(s.encoderArgs.contains("libx264"))
    }

    func testAlwaysH264ForcesH264EvenForHEVCSource() {
        let hw = select(backend: .auto, alwaysH264: true, sourceCodec: "hevc")
        XCTAssertTrue(hw.encoderArgs.contains("h264_videotoolbox"))
        let sw = select(backend: .software, alwaysH264: true, sourceCodec: "hevc")
        XCTAssertTrue(sw.encoderArgs.contains("libx264"))
    }

    func testAlwaysH264ForEfficientSourcesUsesHighQualityWithoutNoScaleCap() {
        let hw = select(
            backend: .auto,
            alwaysH264: true,
            sourceCodec: "av1",
            maxrateK: nil
        )
        XCTAssertTrue(hw.encoderArgs.contains("h264_videotoolbox"))
        XCTAssertTrue(hw.encoderArgs.contains("-q:v"))
        XCTAssertTrue(hw.encoderArgs.contains("75"))
        XCTAssertFalse(hw.encoderArgs.contains("-b:v"))
        XCTAssertFalse(hw.encoderArgs.contains("-maxrate"))

        let sw = select(
            backend: .software,
            alwaysH264: true,
            sourceCodec: "vp9",
            maxrateK: nil
        )
        XCTAssertTrue(sw.encoderArgs.contains("libx264"))
        XCTAssertTrue(sw.encoderArgs.contains("-crf"))
        XCTAssertTrue(sw.encoderArgs.contains("18"))
        XCTAssertFalse(sw.encoderArgs.contains("-maxrate"))
    }

    func testHDRAutoUsesHardwareMain10WithColorMetadata() {
        let s = select(backend: .auto, isHDR: true)
        XCTAssertTrue(s.encoderArgs.contains("hevc_videotoolbox"))
        XCTAssertTrue(s.encoderArgs.contains("main10"))
        XCTAssertTrue(s.encoderArgs.contains("p010le"))
        // 硬件 HDR 必须显式带色彩元数据，否则输出 trc/prim 为 unknown。
        XCTAssertTrue(s.colorArgs.contains("smpte2084"))
        XCTAssertTrue(s.colorArgs.contains("bt2020"))
        XCTAssertTrue(s.filterSuffix.contains("p010le"))
    }

    func testHDRSoftwareUsesLibx265TenBit() {
        let s = select(backend: .software, isHDR: true)
        XCTAssertTrue(s.encoderArgs.contains("libx265"))
        XCTAssertTrue(s.encoderArgs.contains("yuv420p10le"))
        XCTAssertTrue(s.filterSuffix.contains("yuv420p10le"))
    }

    func testHDRPlusAlwaysH264TonemapsToSDR() {
        let s = select(backend: .auto, alwaysH264: true, isHDR: true)
        XCTAssertTrue(s.filterPrefix.contains("tonemap"))
        XCTAssertTrue(s.encoderArgs.contains("h264_videotoolbox"))
    }

    func testHardwarePreferredButUnavailableFallsBackToSoftware() {
        // 想用硬件但 VideoToolbox HEVC 不可用 → 回退 libx265。
        let s = select(backend: .auto, sourceCodec: "hevc", hevcVT: false)
        XCTAssertTrue(s.encoderArgs.contains("libx265"))
    }

    func testHDRHardwareUnavailableFallsBackToLibx265TenBit() {
        let s = select(backend: .hardware, isHDR: true, hevcVT: false)
        XCTAssertTrue(s.encoderArgs.contains("libx265"))
        XCTAssertTrue(s.encoderArgs.contains("yuv420p10le"))
    }

    // MARK: - Transcoder 硬件路径

    func testTranscodeH265HardwareUsesVideotoolbox() {
        let plan = Transcoder.plan(
            format: .mp4H265, inputPath: "in.webm", outputPath: "out.mp4",
            sourceVCodec: "vp9", sourceIsHDR: false, x265Available: true,
            backend: .auto, hevcVTAvailable: true, h264VTAvailable: true
        )
        XCTAssertTrue(plan.ffmpegArgs.contains("hevc_videotoolbox"))
        XCTAssertFalse(plan.ffmpegArgs.contains("libx265"))
    }

    func testTranscodeH265HardwareUsesVideotoolboxInputAccelerationWhenFilterless() {
        let plan = Transcoder.plan(
            format: .mp4H265, inputPath: "in.webm", outputPath: "out.mp4",
            sourceVCodec: "vp9", sourceIsHDR: false, x265Available: true,
            backend: .auto, hevcVTAvailable: true, h264VTAvailable: true
        )
        let joined = plan.ffmpegArgs.joined(separator: " ")
        XCTAssertTrue(joined.contains("-hwaccel videotoolbox"))
        XCTAssertEqual(plan.accelerationReport.family, .videoToolbox)
        XCTAssertTrue(plan.accelerationReport.usesHardwareDecode)
        XCTAssertTrue(plan.accelerationReport.usesHardwareEncode)
        XCTAssertNil(plan.accelerationReport.compatibilityNotice)
    }

    func testTranscodeHDRToH264KeepsCpuTonemapFilterOnCompatibleInputPath() {
        let plan = Transcoder.plan(
            format: .mp4H264, inputPath: "in.webm", outputPath: "out.mp4",
            sourceVCodec: "vp9", sourceIsHDR: true, x265Available: true,
            backend: .auto, hevcVTAvailable: true, h264VTAvailable: true
        )
        let joined = plan.ffmpegArgs.joined(separator: " ")
        XCTAssertFalse(joined.contains("-hwaccel videotoolbox"))
        XCTAssertEqual(
            plan.accelerationReport.compatibilityNotice,
            PipelineAccelerationReport.compatibilityModeNotice
        )
        XCTAssertFalse(
            PipelineAccelerationReport.compatibilityModeNotice.localizedCaseInsensitiveContains("CPU")
        )
    }

    func testTranscodeH265HardwareHDRKeepsHDRMain10() {
        let plan = Transcoder.plan(
            format: .mp4H265, inputPath: "in.webm", outputPath: "out.mp4",
            sourceVCodec: "vp9", sourceIsHDR: true, x265Available: true,
            backend: .auto, hevcVTAvailable: true, h264VTAvailable: true
        )
        XCTAssertFalse(plan.dropsHDR)
        let joined = plan.ffmpegArgs.joined(separator: " ")
        XCTAssertTrue(joined.contains("hevc_videotoolbox"))
        XCTAssertTrue(joined.contains("main10"))
        XCTAssertTrue(joined.contains("smpte2084"))
    }

    func testTranscodeH265SoftwareBackendStillUsesLibx265() {
        let plan = Transcoder.plan(
            format: .mp4H265, inputPath: "in.webm", outputPath: "out.mp4",
            sourceVCodec: "vp9", sourceIsHDR: true, x265Available: true,
            backend: .software, hevcVTAvailable: true, h264VTAvailable: true
        )
        XCTAssertTrue(plan.ffmpegArgs.contains("libx265"))
        XCTAssertFalse(plan.dropsHDR)
    }

    func testTranscodeDefaultBackendUnchangedPreservesLibx265() {
        // 不传 backend（默认 .software）：保持旧行为，便于其余既有断言不变。
        let plan = Transcoder.plan(
            format: .mp4H265, inputPath: "in.webm", outputPath: "out.mp4",
            sourceVCodec: "vp9", sourceIsHDR: false, x265Available: true
        )
        XCTAssertTrue(plan.ffmpegArgs.contains("libx265"))
    }

    // MARK: - 编码回退链（硬件失败 → 软件同编码，绝不降级）

    private func chain(
        backend: EncodeBackend,
        sourceCodec: String? = "h264",
        isHDR: Bool = false,
        alwaysH264: Bool = false,
        x265: Bool = true,
        hevcVT: Bool = true,
        h264VT: Bool = true
    ) -> [FFmpegBurner.VideoEncoderSelection] {
        FFmpegBurner.selectVideoEncoderChain(
            backend: backend, alwaysH264: alwaysH264, sourceCodec: sourceCodec, isHDR: isHDR,
            colorPrimaries: nil, colorTransfer: nil, colorSpace: nil, maxrateK: nil,
            x265Available: x265, hevcVTAvailable: hevcVT, h264VTAvailable: h264VT
        )
    }

    func testHardwareHEVCChainFallsBackToLibx265SameCodec() {
        let c = chain(backend: .auto, sourceCodec: "hevc")
        XCTAssertEqual(c.count, 2, "硬件主选 + 软件回退")
        XCTAssertTrue(c[0].encoderArgs.contains("hevc_videotoolbox"))
        // 回退仍是 HEVC（libx265），绝不降级成 H.264。
        XCTAssertTrue(c[1].encoderArgs.contains("libx265"))
        XCTAssertFalse(c[1].encoderArgs.contains("libx264"))
    }

    func testHardwareHDRChainFallbackKeepsHDRTenBit() {
        let c = chain(backend: .auto, isHDR: true)
        XCTAssertEqual(c.count, 2)
        XCTAssertTrue(c[0].encoderArgs.contains("hevc_videotoolbox"))
        XCTAssertTrue(c[1].encoderArgs.contains("libx265"))
        XCTAssertTrue(c[1].encoderArgs.contains("yuv420p10le"), "HDR 回退仍保 10-bit")
    }

    func testSoftwareBackendChainHasNoHardwareCandidate() {
        let c = chain(backend: .software, sourceCodec: "hevc")
        XCTAssertEqual(c.count, 1)
        XCTAssertTrue(c[0].encoderArgs.contains("libx265"))
    }

    func testHardwareUnavailableChainHasSingleSoftwareCandidate() {
        // 想用硬件但 VT 不可用：主选已落到软件，回退与主选相同 → 不重复，只一个候选。
        let c = chain(backend: .auto, sourceCodec: "hevc", hevcVT: false)
        XCTAssertEqual(c.count, 1)
        XCTAssertTrue(c[0].encoderArgs.contains("libx265"))
    }

    // MARK: - 码率封顶（避免压制后体积过度膨胀）

    func testSoftwareScaledEncodeCanUseMaxrateCap() {
        let args = FFmpegBurner.sdrH264VideoArgs(maxrateK: 6000)
        XCTAssertTrue(args.contains("-crf"))
        XCTAssertTrue(args.contains("-maxrate"))
        XCTAssertTrue(args.contains("6000k"))
    }

    func testSoftwareMissingProbeFallsBackToPureCRF() {
        let args = FFmpegBurner.sdrH264VideoArgs(maxrateK: nil)
        XCTAssertTrue(args.contains("-crf"))
        XCTAssertFalse(args.contains("-maxrate"), "探测不到尺寸/码率时保留 CRF 兜底")
    }

    func testHardwareEncodersUseBitrateCapWhenProvided() {
        let h264 = FFmpegBurner.hwH264VideoArgs(maxrateK: 6000)
        XCTAssertTrue(h264.contains("-b:v"))
        XCTAssertTrue(h264.contains("6000k"))
        XCTAssertFalse(h264.contains("-q:v"))

        let hevc = FFmpegBurner.hwHEVCVideoArgs(maxrateK: 8000)
        XCTAssertTrue(hevc.contains("-b:v"))
        XCTAssertTrue(hevc.contains("8000k"))
        XCTAssertFalse(hevc.contains("-q:v"))
    }

    func testBurnerOnlyComputesMaxrateWhenScaling() throws {
        let source = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateCore")
            .appendingPathComponent("Burner.swift"))

        XCTAssertTrue(source.contains("let maxrateK: Int? = targetShortSide.map"))
        XCTAssertFalse(source.contains("let capShortSide = targetShortSide ?? sourceShortSide"))
        XCTAssertFalse(source.contains("capShortSide.map"))
    }

    func testScaledCodecAwareMaxrateKeepsFloorForAV1ToH264() {
        let maxrate = FFmpegBurner.maxrateK(
            sourceBitRateBPS: 569_000,
            sourceHeight: 1080,
            targetHeight: 1080,
            sourceCodec: "av1",
            outputCodec: "h264"
        )
        XCTAssertGreaterThanOrEqual(maxrate, 3000)
    }

    func testScaledCodecAwareMaxrateKeepsFloorForAV1ToHEVC() {
        let maxrate = FFmpegBurner.maxrateK(
            sourceBitRateBPS: 569_000,
            sourceHeight: 1080,
            targetHeight: 1080,
            sourceCodec: "av1",
            outputCodec: "hevc"
        )
        XCTAssertGreaterThanOrEqual(maxrate, 1800)
    }

    func testNormalizedVideoCodecAliases() {
        // ffprobe 会给出各种 codec 串；归一化必须把别名映射到统一名，否则编码器/码率决策会错分类。
        for raw in ["hevc", "h265", "hev1", "hvc1", "HEVC", "hev1.1.6.L93"] {
            XCTAssertEqual(FFmpegBurner.normalizedVideoCodec(raw), "hevc", "\(raw) 应归一为 hevc")
        }
        for raw in ["avc", "avc1", "h264", "H264"] {
            XCTAssertEqual(FFmpegBurner.normalizedVideoCodec(raw), "h264", "\(raw) 应归一为 h264")
        }
        XCTAssertEqual(FFmpegBurner.normalizedVideoCodec("av01"), "av1")
        XCTAssertEqual(FFmpegBurner.normalizedVideoCodec("vp09"), "vp9")
        XCTAssertNil(FFmpegBurner.normalizedVideoCodec(""))
        XCTAssertNil(FFmpegBurner.normalizedVideoCodec(nil))
        // 未知 codec 原样透传（小写、取首段）。
        XCTAssertEqual(FFmpegBurner.normalizedVideoCodec("mpeg4"), "mpeg4")
    }

    func testMaxrateCapsAtTierRegardlessOfHugeSource() {
        // 1080p tier = 6000K。即便源码率极高（20Mbps）× 扩张系数，也必须被 tier 封顶，防止转码产物膨胀。
        let maxrate = FFmpegBurner.maxrateK(
            sourceBitRateBPS: 20_000_000,
            sourceHeight: 1080,
            targetHeight: 1080,
            sourceCodec: "h264",
            outputCodec: "h264"
        )
        XCTAssertEqual(maxrate, 6000, "1080p 应被 tier 6000K 封顶")
    }

    func testMaxrateFallsBackToTierWhenSourceBitrateUnknown() {
        // 无源码率信息 → 用该分辨率 tier 值（不猜、不放飞）。720p tier = 3000K。
        let maxrate = FFmpegBurner.maxrateK(
            sourceBitRateBPS: nil,
            sourceHeight: 720,
            targetHeight: 720,
            sourceCodec: "av1",
            outputCodec: "h264"
        )
        XCTAssertEqual(maxrate, 3000, "无源码率时应回落到 720p tier 3000K")
    }

    func testMaxrateAppliesCodecExpansionBetweenFloorAndTier() {
        // av1→h264 扩张 4×。源 1000K × 4 = 4000K，落在 1080p floor 与 tier(6000) 之间 → 取 4000（体现扩张）。
        let maxrate = FFmpegBurner.maxrateK(
            sourceBitRateBPS: 1_000_000,
            sourceHeight: 1080,
            targetHeight: 1080,
            sourceCodec: "av1",
            outputCodec: "h264"
        )
        XCTAssertEqual(maxrate, 4000, "av1→h264 应对源码率施加 4× 扩张（1000K→4000K）")
    }

    func testHEVCSoftwareNoScaleIsPureCRF() {
        let args = FFmpegBurner.sdrHEVCVideoArgs(maxrateK: nil)
        XCTAssertFalse(args.contains("-maxrate"))
        XCTAssertTrue(args.contains("libx265"))
    }

    func testHDRSoftwareNoScaleIsPureCRF() {
        let args = FFmpegBurner.hdrVideoArgs(
            colorPrimaries: nil, colorTransfer: nil, colorSpace: nil, maxrateK: nil
        )
        XCTAssertFalse(args.contains("-maxrate"))
        XCTAssertTrue(args.contains("yuv420p10le"))
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
