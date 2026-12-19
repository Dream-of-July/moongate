import Foundation

// MARK: - 默认烧录器

public func makeBurner() -> any SubtitleBurner {
    FFmpegBurner()
}

// MARK: - FFmpegBurner

/// ffmpeg subtitles 滤镜硬烧录字幕：按源编码选择 H.264/HEVC，默认优先画质。
/// 可选 scale 缩放到 maxHeight（避开 4K60 的 H.264 编码上限、又快又小）。
public struct FFmpegBurner: SubtitleBurner {

    public init() {}

    #if os(Windows)
    /// Windows：沿 PATH 找 ffmpeg.exe（官方 full 构建自带 libass）。
    private static func locate(_ name: String) -> String? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        if name == "ffmpeg", let custom = env["MOONGATE_BURN_FFMPEG_PATH"],
           !custom.isEmpty, fm.isExecutableFile(atPath: custom) {
            return custom
        }
        let exe = name.lowercased().hasSuffix(".exe") ? name : name + ".exe"
        let pathValue = env.first { $0.key.lowercased() == "path" }?.value ?? ""
        for dir in pathValue.split(separator: ";") {
            let candidate = String(dir) + "\\" + exe
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
    #else
    // 烧录需要带 libass 的 ffmpeg（subtitles 滤镜）。Homebrew 镜像的 ffmpeg 可能是
    // 无 libass 的精简版，因此优先找 keg-only 的 ffmpeg-full，并在选择时验证能力。
    // 候选顺序来自 ComponentLocator（托管 → Homebrew 的 ffmpeg-full → Homebrew bin → /usr/bin → PATH）；
    // MOONGATE_BURN_FFMPEG_PATH 在下面单独优先处理，所以这里不含环境变量那一项。
    private static func searchPaths(
        locator: ComponentLocator = .standard
    ) -> [String] {
        locator.candidates(for: .subtitleRendererFFmpeg)
            .filter { $0.source != .environmentOverride }
            .map(\.path)
    }

    private static func locate(_ name: String) -> String? {
        if name == "ffmpeg" {
            return locateSubtitleRendererFFmpeg()
        }
        return ComponentLocator.standard.locate(.named(name))?.path
    }

    internal static func locateSubtitleRendererFFmpeg(
        candidates: [String] = searchPaths(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileIsExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        supportsSubtitleRendering: (String) -> Bool = ffmpegSupportsSubtitleRendering
    ) -> String? {
        if let custom = environment["MOONGATE_BURN_FFMPEG_PATH"],
           !custom.isEmpty, fileIsExecutable(custom), supportsSubtitleRendering(custom) {
            return custom
        }
        for path in candidates where fileIsExecutable(path) && supportsSubtitleRendering(path) {
            return path
        }
        return nil
    }

    /// 探测某个编码器是否可用（`ffmpeg -encoders` 含该名）。结果按 ffmpeg 路径缓存。
    private static let encoderCacheLock = NSLock()
    nonisolated(unsafe) private static var encoderCache: [String: Set<String>] = [:]

    static func encoderAvailable(_ encoder: String, ffmpeg: String) -> Bool {
        encoderCacheLock.lock()
        if let cached = encoderCache[ffmpeg] {
            encoderCacheLock.unlock()
            return cached.contains(encoder)
        }
        encoderCacheLock.unlock()

        // A probe that cannot start or does not finish in time is not cached: the next call asks again.
        guard let text = probe(ffmpeg, ["-hide_banner", "-encoders"])?.text else { return false }
        var found: Set<String> = []
        for token in ["libx265", "libx264", "libsvtav1", "hevc_videotoolbox", "h264_videotoolbox"] where text.contains(token) {
            found.insert(token)
        }
        encoderCacheLock.lock()
        encoderCache[ffmpeg] = found
        encoderCacheLock.unlock()
        return found.contains(encoder)
    }

    internal static func filterListHasSubtitleRenderer(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains { line in
            line.range(
                of: #"^\s*[TSC\.]+\s+subtitles\s"#,
                options: .regularExpression
            ) != nil
        }
    }

    private static func ffmpegSupportsSubtitleRendering(_ path: String) -> Bool {
        guard let result = probe(path, ["-hide_banner", "-filters"]), result.status == 0 else { return false }
        return filterListHasSubtitleRenderer(result.text)
    }

    /// How long a capability query (`-encoders`, `-filters`) may take before it counts as failed.
    static let probeTimeout: TimeInterval = 15

    /// Runs a short ffmpeg capability query on `ProcessRunner` and returns its exit status and
    /// output (stdout, then stderr). nil when ffmpeg cannot be started or does not finish within
    /// `timeout`: a hung ffmpeg is killed and treated like one that is not there.
    /// Synchronous because its callers are; the wait itself is bounded as well, so a caller is
    /// never held longer than the timeout plus the runner's EOF grace.
    internal static func probe(
        _ ffmpeg: String,
        _ arguments: [String],
        timeout: TimeInterval = probeTimeout,
        runner: any ProcessRunning = ProcessRunner()
    ) -> (status: Int32, text: String)? {
        let result = CapabilityProbeResult()
        let done = DispatchSemaphore(value: 0)
        let eofGrace: TimeInterval = 2
        let task = Task.detached(priority: .userInitiated) {
            defer { done.signal() }
            guard let outcome = try? await runner.run(
                ProcessSpec(executable: URL(fileURLWithPath: ffmpeg), arguments: arguments),
                options: ProcessRunOptions(
                    lineStreams: [],
                    collectStdout: true,
                    stderrTailBytes: 256 * 1024,
                    timeout: timeout,
                    stopPolicy: .killTree,
                    eofGrace: eofGrace
                ),
                onLine: { _, _ in }
            ), outcome.endReason == .exited, !outcome.signaled else { return }
            result.set((outcome.status, String(decoding: outcome.stdout ?? Data(), as: UTF8.self) + outcome.stderrTail))
        }
        if done.wait(timeout: .now() + timeout + eofGrace + 3) == .timedOut {
            task.cancel()
            return nil
        }
        return result.value
    }

    private final class CapabilityProbeResult: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: (status: Int32, text: String)?
        var value: (status: Int32, text: String)? { lock.withLock { stored } }
        func set(_ value: (status: Int32, text: String)) { lock.withLock { stored = value } }
    }
    #endif

    /// 平台中文字体：macOS 苹方，Windows 微软雅黑。
    static var chineseFontName: String { SubtitleLayout.fontName }

    public func burn(
        video: URL,
        subtitle: URL,
        maxHeight: Int?,
        backend: EncodeBackend = .auto,
        alwaysH264: Bool = false,
        control: TaskControlToken?,
        outputTag: String? = nil,
        subtitleFontScale: Double = 1.0,
        subtitleAlignment: Int = 2,
        subtitleColorBGRHex: String = "FFFFFF",
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await burn(
            video: video, subtitle: subtitle,
            maxHeight: maxHeight, backend: backend, alwaysH264: alwaysH264,
            control: control, outputTag: outputTag,
            subtitleFontScale: subtitleFontScale,
            subtitleAlignment: subtitleAlignment,
            subtitleColorBGRHex: subtitleColorBGRHex,
            overlay: nil,
            progress: progress
        )
    }

    /// `overlay` 非空时，画面译文（定位行）与名词注释随字幕一起压进画面；nil 时与旧方法逐字节一致。
    public func burn(
        video: URL,
        subtitle: URL,
        maxHeight: Int?,
        backend: EncodeBackend,
        alwaysH264: Bool,
        control: TaskControlToken?,
        outputTag: String?,
        subtitleFontScale: Double,
        subtitleAlignment: Int,
        subtitleColorBGRHex: String,
        overlay: BurnOverlay?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard let ffmpeg = Self.locate("ffmpeg") else {
            throw MoongateError.burnFailed(Self.libassMissingMessage)
        }
        if control?.isCancelled == true { throw MoongateError.cancelled }

        // 1. ffprobe 取时长、码率、源尺寸与编码（取不到不阻塞烧录，只影响进度与缩放/码率）
        let probe = await Self.probe(video: video)

        // 「最大 1080p」语义按短边算：横屏限高、竖屏限宽。
        // 旧规则只看高度，竖屏 1080×1920 会被压成 608×1080（短边掉到 608）。
        let isPortrait: Bool = {
            guard let w = probe.width, let h = probe.height else { return false }
            return w < h
        }()
        let sourceShortSide: Int? = {
            guard let h = probe.height else { return probe.width }
            guard let w = probe.width else { return h }
            return min(w, h)
        }()
        // 缩放目标：maxHeight 非空且源短边更大时把短边缩到 maxHeight，否则保持源。
        let targetShortSide: Int? = {
            guard let maxHeight, maxHeight > 0, let short = sourceShortSide,
                  short > maxHeight else { return nil }
            return maxHeight
        }()
        // 编码器选择需要在计算缩放码率上限前完成：AV1/VP9 这类高效源默认转 HEVC，
        // 强制 H.264 时使用更高质量参数，不能照搬源码率封顶。
        let x265Available = Self.encoderAvailable("libx265", ffmpeg: ffmpeg)
        let hevcVTAvailable = Self.encoderAvailable("hevc_videotoolbox", ffmpeg: ffmpeg)
        let h264VTAvailable = Self.encoderAvailable("h264_videotoolbox", ffmpeg: ffmpeg)
        let sourceCodec = Self.normalizedVideoCodec(probe.codecName)
        let outputCodec = Self.preferredBurnOutputCodec(
            sourceCodec: sourceCodec,
            isHDR: probe.isHDR,
            alwaysH264: alwaysH264,
            x265Available: x265Available,
            hevcVTAvailable: hevcVTAvailable
        )
        // -maxrate 上限只用于缩放场景。不缩放时走纯 CRF / VideoToolbox -q:v，避免低码率 AV1
        // 以近似码率转成 H.264 后严重糊掉。
        let maxrateK: Int? = targetShortSide.map {
            Self.maxrateK(
                sourceBitRateBPS: probe.bitRateBPS,
                sourceHeight: sourceShortSide,
                targetHeight: $0,
                sourceCodec: sourceCodec,
                outputCodec: outputCodec
            )
        }

        // 2. 临时目录：字幕转成 subs.ass 并把 ffmpeg 工作目录设到这里，
        //    规避 subtitles 滤镜对路径里冒号/引号/中文的转义问题。
        //    用 ASS 而非 SRT 是为了双语两种字号：中文（首行）正常字号，原文（次行）更小。
        let fm = FileManager.default
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-burn-\(UUID().uuidString)", isDirectory: true)
        // 缩放滤镜：-2 让另一边自动按比例取偶数，避免 H.264 要求偶数边长报错。
        // 横屏限高（scale=-2:H）、竖屏限宽（scale=W:-2）。
        let scaleFilter = targetShortSide.map { isPortrait ? "scale=\($0):-2" : "scale=-2:\($0)" }
        let filter: String
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let srtText = try String(contentsOf: subtitle, encoding: .utf8)
            // 字幕坐标系/字号按视频长宽比自适应（缩放不改变比例，用源尺寸即可）
            let aspect: Double = {
                guard let w = probe.width, let h = probe.height, w > 0, h > 0 else {
                    return 16.0 / 9.0
                }
                return Double(w) / Double(h)
            }()
            let render = Self.subtitleRender(
                srtText: srtText,
                aspect: aspect,
                fontScale: subtitleFontScale,
                alignment: subtitleAlignment,
                primaryColorBGRHex: subtitleColorBGRHex,
                overlay: overlay,
                document: Self.subtitleDocument(beside: subtitle)
            )
            if render.copiesSRT {
                // 解析不出来就按原样走 SRT + force_style 的老路。外观设置也带上（见 srtForceStyleFilter）。
                try fm.copyItem(at: subtitle, to: tempDir.appendingPathComponent(Self.srtFileName))
            }
            if let ass = render.ass {
                try ass.write(
                    to: tempDir.appendingPathComponent(Self.assFileName),
                    atomically: true, encoding: .utf8
                )
            }
            let subtitleFilter = render.filter
            // 先缩放再烧字幕：字幕按目标分辨率渲染，清晰度与位置都正确。
            // 同一条 -vf filterchain 用逗号连接。
            if let scaleFilter {
                filter = scaleFilter + "," + subtitleFilter
            } else {
                filter = subtitleFilter
            }
        } catch let error as MoongateError {
            try? fm.removeItem(at: tempDir)
            throw error
        } catch {
            try? fm.removeItem(at: tempDir)
            throw MoongateError.burnFailed("\(CoreL10n.text(en: "Couldn’t prepare the temporary subtitle file", zhHans: "没能准备字幕的临时文件", zhHant: "沒能準備字幕的暫存檔"))：\(error.localizedDescription)")
        }
        defer { try? fm.removeItem(at: tempDir) }

        // 3. 滤镜与参数
        // 编码器选择：按 后端 / 源编码 / HDR / 是否强制 H.264 决定用硬件还是软件、何种编码。
        // 硬件（VideoToolbox）通常更快、更省电；兼容路径同体积画质更稳但更慢。
        // 候选链：主选（按后端）+ 同编码的软件回退。硬件编码失败时退到软件**同一种编码**，
        // 保证「选了 HEVC 就输出 HEVC」，绝不降级成 H.264。
        let candidates = Self.selectVideoEncoderChain(
            backend: backend,
            alwaysH264: alwaysH264,
            sourceCodec: sourceCodec,
            isHDR: probe.isHDR,
            colorPrimaries: probe.colorPrimaries,
            colorTransfer: probe.colorTransfer,
            colorSpace: probe.colorSpace,
            maxrateK: maxrateK,
            x265Available: x265Available,
            hevcVTAvailable: hevcVTAvailable,
            h264VTAvailable: h264VTAvailable
        )

        // 4. 跑 ffmpeg，stdout 的 -progress 输出换算进度。
        //    onStart 登记 pid 到 control：暂停时向 ffmpeg 进程树发 SIGSTOP/SIGCONT。
        let totalSeconds = probe.duration
        func run(_ arguments: [String]) async throws -> (status: Int32, stderrTail: String) {
            do {
                defer { control?.setActivePID(0) }
                return try await YtDlpEngine.runStreaming(
                    ProcessSpec(
                        executable: URL(fileURLWithPath: ffmpeg),
                        arguments: arguments,
                        environment: YtDlpEngine.subprocessEnvironment(),
                        currentDirectory: tempDir
                    ),
                    program: "ffmpeg",
                    options: ProcessRunOptions(
                        lineStreams: [.stdout],
                        stderrTailBytes: 16 * 1024,
                        // ffmpeg 的 -progress 每约 0.5s 必有输出；2 分钟静默 = 真挂死。
                        stallTimeout: 120,
                        isSuspended: { control?.isPaused ?? false },
                        stopPolicy: .interruptThenKill(grace: 3, scope: .directChildren),
                        stallStopPolicy: .kill(scope: .directChildren),
                        trimsUnterminatedLastLine: true,
                        eofGrace: 5,
                        onStart: { pid in
                            if control?.isCancelled == true {
                                // 启动瞬间已取消：立即终止进程树。
                                TaskControlToken.signalTree(pid, SIGKILL)
                            } else {
                                control?.setActivePID(pid)
                            }
                        }
                    )
                ) { line in
                    if let fraction = Self.parseProgress(line: line, totalSeconds: totalSeconds) {
                        progress(fraction)
                    }
                }
            } catch is ProcessStalledError {
                throw MoongateError.burnFailed(CoreL10n.text(
                    en: "Burning in the subtitles made no progress for 2 minutes, so it was stopped. You can try again.",
                    zhHans: "压字幕 2 分钟没有进展，已停止，可以重试。",
                    zhHant: "壓字幕 2 分鐘沒有進展，已停止，可以重試。"
                ))
            }
        }

        // 字幕滤镜缺失（libass）这类错误换编码器也修不好：命中即终止，不浪费后续重编码。
        func isUnfixable(_ stderrTail: String) -> Bool {
            let lower = stderrTail.lowercased()
            return lower.contains("error parsing filterchain")
                || lower.contains("no such filter")
                || lower.contains("no such file")
        }

        // 依次尝试候选编码；每个候选先 copy 音轨，失败（且非取消/非不可修复）再用 aac 音轨。
        // 视频编码层失败（如硬件 VideoToolbox 对该输入报错）→ 进入下一个候选（软件同编码）。
        var status: Int32 = -1
        var stderrTail = ""
        outer: for selection in candidates {
            let videoFilter = selection.filterPrefix + filter + selection.filterSuffix
            let head = Self.burnInputArgs(videoPath: video.path, videoFilter: videoFilter, videoIndex: probe.mappedVideoIndex)
            func tail(audio: [String]) -> [String] {
                audio + selection.colorArgs + ["-movflags", "+faststart", "-nostats", "-progress", "pipe:1", "out.mp4"]
            }

            for attempt in BurnAudioAttempt.allCases {
                if control?.isCancelled == true { throw MoongateError.cancelled }
                try Task.checkCancellation()
                guard let audio = Self.burnAudioArgs(attempt, aacCopyOrdinals: probe.aacCopyOrdinals,
                                                     priorError: stderrTail) else { continue }
                try? fm.removeItem(at: tempDir.appendingPathComponent("out.mp4"))
                (status, stderrTail) = try await run(head + selection.encoderArgs + tail(audio: audio))
                control?.setActivePID(0)
                if status == 0 { break outer }
                if control?.isCancelled == true { throw MoongateError.cancelled }
                // 字幕滤镜不可修复：换音轨/换编码都没用，直接终止。
                if isUnfixable(stderrTail) { break outer }
                // copy 音轨失败常因音频编码不进 mp4 容器：用 aac 再试（同候选）。
            }
            // 本候选 copy/aac 都失败：若还有软件回退候选，进入下一轮用同编码软件重试。
        }

        guard status == 0 else {
            // 取消归一化：onStart 在取消时 SIGKILL 了进程树，ffmpeg 以非 0 退出，
            // 这里识别为取消（抛 cancelled）而不是 burnFailed，避免误报「烧录失败」。
            if control?.isCancelled == true { throw MoongateError.cancelled }
            let lower = stderrTail.lowercased()
            if lower.contains("error parsing filterchain") || lower.contains("no such filter") {
                throw MoongateError.burnFailed(Self.libassMissingMessage)
            }
            throw MoongateError.burnFailed(Self.lastLine(of: stderrTail))
        }
        let produced = tempDir.appendingPathComponent("out.mp4")
        guard fm.fileExists(atPath: produced.path) else {
            throw MoongateError.burnFailed(CoreL10n.text(
                en: "ffmpeg finished but didn’t make a video file.",
                zhHans: "ffmpeg 结束了，但没有生成视频文件。",
                zhHant: "ffmpeg 結束了，但沒有產生影片檔。"
            ))
        }
        progress(1)
        return try Self.publishCompletedVideo(
            produced, beside: video, tag: outputTag ?? CoreL10n.t(L.Queue.subtitleVersionTag), control: control
        )
    }

    /// Publish only this attempt's private completed output. This cannot undo
    /// a concurrent Stop that arrives after the final synchronous checkpoint.
    static func publishCompletedVideo(_ produced: URL, beside video: URL, tag: String, control: TaskControlToken?) throws -> URL {
        // Move beside the video; retain the existing space-separated collision suffix.
        let stem = video.deletingPathExtension().lastPathComponent
        let directory = video.deletingLastPathComponent()
        let destination = UniqueFilename.url(
            in: directory, stem: "\(stem)\(tag)", ext: "mp4", separator: " "
        )
        // An encoder can exit successfully even after the queue has stopped.
        // Keep its bytes in the private temporary directory in that case.
        if control?.isCancelled == true { throw MoongateError.cancelled }
        try Task.checkCancellation()
        do {
            try FileManager.default.moveItem(at: produced, to: destination)
        } catch {
            throw MoongateError.burnFailed("\(CoreL10n.text(en: "Couldn’t move the finished video", zhHans: "没能移动生成的视频", zhHant: "沒能移動產生的影片"))：\(error.localizedDescription)")
        }
        return destination
    }

    /// Only make the stream maps explicit when the moving picture is known.
    /// The optional audio map keeps both multi-language and silent videos.
    static func burnInputArgs(videoPath: String, videoFilter: String, videoIndex: Int?) -> [String] {
        let args = ["-y", "-i", videoPath, "-vf", videoFilter]
        guard let videoIndex, videoIndex >= 0 else { return args }
        return args + ["-map", "0:\(videoIndex)", "-map", "0:a?"]
    }

    enum BurnAudioAttempt: CaseIterable {
        case copy, preserveAACOnContainerFailure, convertAll
    }

    static func burnAudioArgs(_ attempt: BurnAudioAttempt, aacCopyOrdinals: [Int], priorError: String) -> [String]? {
        let convert = ["-c:a", "aac", "-b:a", "192k"]
        switch attempt {
        case .copy:
            return ["-c:a", "copy"]
        case .convertAll:
            return convert
        case .preserveAACOnContainerFailure:
            // Video is already encoded to an MP4-compatible codec in this
            // path. Only an explicit muxer copy rejection merits a third try.
            guard !aacCopyOrdinals.isEmpty,
                  priorError.lowercased().split(whereSeparator: \.isNewline).contains(where: {
                      $0.contains("could not find tag for codec ")
                          && $0.contains("codec not currently supported in container")
                  }) else { return nil }
            return convert + aacCopyOrdinals.flatMap { ["-c:a:\($0)", "copy"] }
        }
    }

    // MARK: ffprobe

    /// With '-map 0:a?' the output's audio ordinals are the input audio
    /// streams' index order, even when a video or subtitle is interleaved.
    /// Only retain already compatible AAC from a fully identified mixed list.
    static func aacCopyOrdinals(in streams: [[String: Any]]) -> [Int] {
        let audio = streams.filter { ($0["codec_type"] as? String) == "audio" }
        guard audio.count > 1 else { return [] }
        var indexed: [(index: Int, codec: String)] = []
        for stream in audio {
            guard let index = stream["index"] as? Int, index >= 0,
                  let codec = stream["codec_name"] as? String, !codec.isEmpty else { return [] }
            indexed.append((index, codec))
        }
        guard Set(indexed.map(\.index)).count == indexed.count else { return [] }
        indexed.sort { $0.index < $1.index }
        let aac = indexed.enumerated().compactMap { $0.element.codec == "aac" ? $0.offset : nil }
        return aac.count < indexed.count ? aac : []
    }

    /// FFmpeg auto-selection ranks more than resolution; ffprobe doesn't
    /// expose the packet-presence scoring flag. Keep the existing auto path
    /// for multiple picture choices, ambiguous video metadata, or cover only.
    static func unambiguousVideoStream(in streams: [[String: Any]]) -> [String: Any]? {
        var selection: [String: Any]?
        for stream in streams {
            guard let type = stream["codec_type"] as? String else { return nil }
            guard type == "video" else { continue }
            guard let disposition = stream["disposition"] as? [String: Int],
                  let attached = disposition["attached_pic"], attached == 0 || attached == 1 else {
                return nil
            }
            if attached == 1 { continue }
            guard disposition["timed_thumbnails"] == 0, selection == nil,
                  let index = stream["index"] as? Int, index >= 0,
                  let width = int(stream["width"]), width > 0,
                  let height = int(stream["height"]), height > 0 else {
                return nil
            }
            selection = stream
        }
        return selection
    }

    private struct ProbeResult {
        var mappedVideoIndex: Int?
        var aacCopyOrdinals: [Int] = []
        var duration: Double?
        var bitRateBPS: Double?
        var width: Int?
        var height: Int?
        var colorTransfer: String?
        var colorPrimaries: String?
        var colorSpace: String?
        var codecName: String?

        /// 是否 HDR：传递函数为 PQ(smpte2084) 或 HLG(arib-std-b67)。
        var isHDR: Bool {
            let t = (colorTransfer ?? "").lowercased()
            return t.contains("smpte2084") || t.contains("arib-std-b67") || t.contains("pq") || t.contains("hlg")
        }
    }

    /// 收集 ffprobe 的多行 JSON 输出（onLine 回调线程并发追加）。
    private final class LineSink: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        func append(_ line: String) {
            lock.lock()
            lines.append(line)
            lock.unlock()
        }

        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return lines.joined(separator: "\n")
        }
    }

    private static func probe(video: URL) async -> ProbeResult {
        guard let ffprobe = locate("ffprobe") else { return ProbeResult() }
        let sink = LineSink()
        guard let (status, _) = try? await YtDlpEngine.runStreaming(
            ProcessSpec(
                executable: URL(fileURLWithPath: ffprobe),
                arguments: ["-v", "quiet", "-print_format", "json", "-show_format", "-show_streams", video.path],
                environment: YtDlpEngine.subprocessEnvironment()
            ),
            program: "ffprobe",
            // No stall watchdog and no timeout, as before.
            options: ProcessRunOptions(
                lineStreams: [.stdout],
                stderrTailBytes: 16 * 1024,
                stopPolicy: .interruptThenKill(grace: 3, scope: .directChildren),
                trimsUnterminatedLastLine: true,
                eofGrace: 5
            ),
            onLine: { sink.append($0) }
        ), status == 0,
        let object = try? JSONSerialization.jsonObject(with: Data(sink.text.utf8)),
        let dict = object as? [String: Any] else { return ProbeResult() }

        var result = ProbeResult()
        if let format = dict["format"] as? [String: Any] {
            result.duration = double(format["duration"])
            result.bitRateBPS = double(format["bit_rate"])
        }
        if let streams = dict["streams"] as? [[String: Any]] {
            let mapped = unambiguousVideoStream(in: streams)
            result.mappedVideoIndex = mapped?["index"] as? Int
            if result.mappedVideoIndex != nil {
                result.aacCopyOrdinals = aacCopyOrdinals(in: streams)
            }
            if let videoStream = mapped ?? streams.first(where: { ($0["codec_type"] as? String) == "video" }) {
                result.width = int(videoStream["width"])
                result.height = int(videoStream["height"])
                result.codecName = videoStream["codec_name"] as? String
                result.colorTransfer = videoStream["color_transfer"] as? String
                result.colorPrimaries = videoStream["color_primaries"] as? String
                result.colorSpace = videoStream["color_space"] as? String
                if result.bitRateBPS == nil {
                    result.bitRateBPS = double(videoStream["bit_rate"])
                }
            }
        }
        return result
    }

    /// HDR 保真烧录的视频编码参数：libx265 10-bit + HDR10 色彩元数据透传。
    /// 字幕仍是 SDR 白字，叠在 BT.2020/PQ 画面上由 subtitles 滤镜处理。
    /// maxrateK 非 nil 时封顶码率（仅缩放场景）；nil 时纯 CRF（保持源分辨率，画质一致）。
    static func hdrVideoArgs(
        colorPrimaries: String?,
        colorTransfer: String?,
        colorSpace: String?,
        maxrateK: Int?
    ) -> [String] {
        let prim = (colorPrimaries?.isEmpty == false) ? colorPrimaries! : "bt2020"
        let trc = (colorTransfer?.isEmpty == false) ? colorTransfer! : "smpte2084"
        let mtx = (colorSpace?.isEmpty == false) ? colorSpace! : "bt2020nc"
        let x265Params = [
            "hdr-opt=1",
            "repeat-headers=1",
            "colorprim=\(prim)",
            "transfer=\(trc)",
            "colormatrix=\(mtx)",
        ].joined(separator: ":")
        return [
            "-c:v", "libx265", "-crf", "20", "-preset", "medium",
            "-pix_fmt", "yuv420p10le",
            "-x265-params", x265Params,
            "-tag:v", "hvc1",
        ] + maxrateFlags(maxrateK)
    }

    /// SDR 的 HEVC 源烧字幕：libx265 8-bit，保住编码不降级到 H.264。
    /// maxrateK 非 nil 时封顶码率（仅缩放场景）；nil 时纯 CRF。不带任何 HDR 色彩元数据。
    static func sdrHEVCVideoArgs(maxrateK: Int?) -> [String] {
        [
            "-c:v", "libx265", "-crf", "20", "-preset", "medium",
            "-pix_fmt", "yuv420p",
            "-tag:v", "hvc1",
        ] + maxrateFlags(maxrateK)
    }

    /// -maxrate/-bufsize 参数：仅缩放场景（maxrateK 非 nil）才封顶；nil 时为空（纯 CRF）。
    private static func maxrateFlags(_ maxrateK: Int?) -> [String] {
        guard let maxrateK else { return [] }
        return ["-maxrate", "\(maxrateK)k", "-bufsize", "\(maxrateK * 2)k"]
    }

    // MARK: - 编码器选择（硬件 / 软件 × 源编码 × HDR）

    /// 一次编码所需的全部参数：编码器/像素格式（encoderArgs）、字幕滤镜前后缀
    /// （filterPrefix/Suffix，用于 HDR 10-bit 转换或 tonemap→SDR）、以及色彩元数据参数（colorArgs，
    /// 硬件路径需显式带上才能写出正确 HDR10 元数据）。
    struct VideoEncoderSelection: Equatable {
        var encoderArgs: [String]
        var filterPrefix: String
        var filterSuffix: String
        var colorArgs: [String]
    }

    /// VideoToolbox 恒定质量模式的 q 值（0...100，越高画质越好/文件越大）。
    /// 选高画质档（视觉接近无损）：实测同源下体积与 libx265 medium 相当或略大，4K 快数倍且不发热。
    static let videoToolboxQuality = 65
    static let videoToolboxHighQuality = 75

    static func normalizedVideoCodec(_ raw: String?) -> String? {
        let token = (raw ?? "")
            .lowercased()
            .split { $0 == "." || $0 == " " || $0 == "_" || $0 == "-" }
            .first
            .map(String.init) ?? ""
        switch token {
        case "hevc", "h265", "hev1", "hvc1":
            return "hevc"
        case "avc", "avc1", "h264":
            return "h264"
        case "av01", "av1":
            return "av1"
        case "vp09", "vp9":
            return "vp9"
        case "":
            return nil
        default:
            return token
        }
    }

    private static func codecPrefersHEVCBurn(_ codec: String?) -> Bool {
        switch normalizedVideoCodec(codec) {
        case "hevc", "av1", "vp9":
            return true
        default:
            return false
        }
    }

    private static func isEfficientSourceCodec(_ codec: String?) -> Bool {
        switch normalizedVideoCodec(codec) {
        case "hevc", "av1", "vp9":
            return true
        default:
            return false
        }
    }

    private static func preferredBurnOutputCodec(
        sourceCodec: String?,
        isHDR: Bool,
        alwaysH264: Bool,
        x265Available: Bool,
        hevcVTAvailable: Bool
    ) -> String {
        if alwaysH264 { return "h264" }
        if isHDR { return (hevcVTAvailable || x265Available) ? "hevc" : "h264" }
        if codecPrefersHEVCBurn(sourceCodec), hevcVTAvailable || x265Available {
            return "hevc"
        }
        return "h264"
    }

    /// 选择视频编码参数。纯函数，便于单测覆盖整个矩阵。
    /// 决策顺序：HDR → 强制 H.264（兼容）→ 自动质量（HEVC/AV1/VP9 走 HEVC，H.264 走 H.264）。
    /// 每一类再按 backend + 硬件可用性在 VideoToolbox / libx 间选择。
    static func selectVideoEncoder(
        backend: EncodeBackend,
        alwaysH264: Bool,
        sourceCodec: String?,
        isHDR: Bool,
        colorPrimaries: String?,
        colorTransfer: String?,
        colorSpace: String?,
        maxrateK: Int?,
        x265Available: Bool,
        hevcVTAvailable: Bool,
        h264VTAvailable: Bool
    ) -> VideoEncoderSelection {
        let wantHardware = backend.prefersHardware
        let normalizedSourceCodec = normalizedVideoCodec(sourceCodec)

        // 1) HDR：保 HDR 时输出 HEVC 10-bit；强制 H.264 时只能 tonemap→SDR。
        if isHDR && !alwaysH264 {
            if wantHardware && hevcVTAvailable {
                // 硬件 HEVC main10 + 显式色彩元数据透传（实测 mastering-display / max-cll 会被保留）。
                return VideoEncoderSelection(
                    encoderArgs: hwHDRVideoArgs(maxrateK: maxrateK),
                    filterPrefix: "",
                    filterSuffix: ",format=p010le",
                    colorArgs: hdrColorArgs(colorPrimaries: colorPrimaries, colorTransfer: colorTransfer, colorSpace: colorSpace)
                )
            }
            if x265Available {
                return VideoEncoderSelection(
                    encoderArgs: hdrVideoArgs(colorPrimaries: colorPrimaries, colorTransfer: colorTransfer, colorSpace: colorSpace, maxrateK: maxrateK),
                    filterPrefix: "",
                    filterSuffix: ",format=yuv420p10le",
                    colorArgs: []
                )
            }
            // 既无硬件 HEVC 也无 libx265：tonemap 成 SDR 再编码（画质降级，但仍能烧录）。
            return tonemappedSDRSelection(
                wantHardware: wantHardware, h264VTAvailable: h264VTAvailable, maxrateK: maxrateK
            )
        }

        // 2) HDR 源但用户强制 H.264：先 tonemap 成 SDR 再编码。
        if isHDR && alwaysH264 {
            return tonemappedSDRSelection(
                wantHardware: wantHardware, h264VTAvailable: h264VTAvailable, maxrateK: maxrateK
            )
        }

        // 3) SDR：自动质量优先。HEVC/AV1/VP9 统一输出 HEVC；兼容模式强制 H.264。
        let keepHEVC = codecPrefersHEVCBurn(normalizedSourceCodec) && !alwaysH264
        if keepHEVC {
            if wantHardware && hevcVTAvailable {
                return VideoEncoderSelection(encoderArgs: hwHEVCVideoArgs(maxrateK: maxrateK), filterPrefix: "", filterSuffix: "", colorArgs: [])
            }
            if x265Available {
                return VideoEncoderSelection(encoderArgs: sdrHEVCVideoArgs(maxrateK: maxrateK), filterPrefix: "", filterSuffix: "", colorArgs: [])
            }
            // 没有任何 HEVC 编码器：退回 H.264。
        }
        // H.264（强制、或源非 HEVC、或无 HEVC 编码器可用）。
        let highQualityH264 = isEfficientSourceCodec(normalizedSourceCodec)
        if wantHardware && h264VTAvailable {
            return VideoEncoderSelection(
                encoderArgs: hwH264VideoArgs(maxrateK: maxrateK, highQuality: highQualityH264),
                filterPrefix: "",
                filterSuffix: "",
                colorArgs: []
            )
        }
        return VideoEncoderSelection(
            encoderArgs: sdrH264VideoArgs(maxrateK: maxrateK, highQuality: highQualityH264),
            filterPrefix: "",
            filterSuffix: "",
            colorArgs: []
        )
    }

    /// 选择编码候选链：主选 + 同编码的软件回退。保证「用户/源决定的编码」最终一定能产出——
    /// 硬件 VideoToolbox 对个别输入会编码失败，此时回退到软件 libx265/libx264（**仍是同一种编码**，
    /// 只换后端，绝不把 HEVC 降成 H.264）。烧录循环依次尝试，命中即停。
    /// 主选已是软件、或硬件与软件选择一致（如硬件不可用时主选已落到软件）时只返回一个候选，不重复跑。
    static func selectVideoEncoderChain(
        backend: EncodeBackend,
        alwaysH264: Bool,
        sourceCodec: String?,
        isHDR: Bool,
        colorPrimaries: String?,
        colorTransfer: String?,
        colorSpace: String?,
        maxrateK: Int?,
        x265Available: Bool,
        hevcVTAvailable: Bool,
        h264VTAvailable: Bool
    ) -> [VideoEncoderSelection] {
        let primary = selectVideoEncoder(
            backend: backend, alwaysH264: alwaysH264, sourceCodec: sourceCodec, isHDR: isHDR,
            colorPrimaries: colorPrimaries, colorTransfer: colorTransfer, colorSpace: colorSpace,
            maxrateK: maxrateK, x265Available: x265Available,
            hevcVTAvailable: hevcVTAvailable, h264VTAvailable: h264VTAvailable
        )
        guard backend.prefersHardware else { return [primary] }
        // 软件回退：同样的输入但强制 software 后端——选出的编码与主选同种（HEVC↔libx265、H.264↔libx264），
        // 仅当它与主选真正不同（即主选确实走了硬件）时才追加，避免硬件不可用时的重复重编码。
        let softwareFallback = selectVideoEncoder(
            backend: .software, alwaysH264: alwaysH264, sourceCodec: sourceCodec, isHDR: isHDR,
            colorPrimaries: colorPrimaries, colorTransfer: colorTransfer, colorSpace: colorSpace,
            maxrateK: maxrateK, x265Available: x265Available,
            hevcVTAvailable: hevcVTAvailable, h264VTAvailable: h264VTAvailable
        )
        return softwareFallback.encoderArgs == primary.encoderArgs ? [primary] : [primary, softwareFallback]
    }

    /// HDR→SDR tonemap 后的编码选择（硬件 H.264 优先，否则软件 libx264）。
    private static func tonemappedSDRSelection(
        wantHardware: Bool, h264VTAvailable: Bool, maxrateK: Int?
    ) -> VideoEncoderSelection {
        let prefix = "zscale=t=linear:npl=100,tonemap=hable,zscale=t=bt709:m=bt709:r=tv,format=yuv420p,"
        let encoder = (wantHardware && h264VTAvailable) ? hwH264VideoArgs(maxrateK: maxrateK) : sdrH264VideoArgs(maxrateK: maxrateK)
        return VideoEncoderSelection(encoderArgs: encoder, filterPrefix: prefix, filterSuffix: "", colorArgs: [])
    }

    /// 软件 SDR H.264：libx264 + CRF 恒定质量 + maxrate 封顶（体积不超源）。
    static func sdrH264VideoArgs(maxrateK: Int?, highQuality: Bool = false) -> [String] {
        ["-c:v", "libx264", "-crf", highQuality ? "18" : "20", "-preset", "medium", "-pix_fmt", "yuv420p"]
            + maxrateFlags(maxrateK)
    }

    /// 硬件 H.264（VideoToolbox 恒定质量）。
    static func hwH264VideoArgs(maxrateK: Int?, highQuality: Bool = false) -> [String] {
        let quality = highQuality ? videoToolboxHighQuality : videoToolboxQuality
        return ["-c:v", "h264_videotoolbox"] + hardwareQualityOrBitrateArgs(maxrateK: maxrateK, quality: quality) + ["-pix_fmt", "yuv420p"]
    }

    /// 硬件 HEVC（VideoToolbox 恒定质量）SDR。
    static func hwHEVCVideoArgs(maxrateK: Int?) -> [String] {
        ["-c:v", "hevc_videotoolbox"] + hardwareQualityOrBitrateArgs(maxrateK: maxrateK) + ["-pix_fmt", "yuv420p", "-tag:v", "hvc1"]
    }

    /// 硬件 HEVC main10（VideoToolbox）HDR：10-bit p010le，色彩元数据由 colorArgs 单独透传。
    static func hwHDRVideoArgs(maxrateK: Int?) -> [String] {
        ["-c:v", "hevc_videotoolbox", "-profile:v", "main10"] + hardwareQualityOrBitrateArgs(maxrateK: maxrateK) + [
         "-pix_fmt", "p010le", "-tag:v", "hvc1"]
    }

    private static func hardwareQualityOrBitrateArgs(maxrateK: Int?, quality: Int = videoToolboxQuality) -> [String] {
        guard let maxrateK else { return ["-q:v", "\(quality)"] }
        return ["-b:v", "\(maxrateK)k"] + maxrateFlags(maxrateK)
    }

    /// HDR10 色彩元数据参数（硬件路径需显式带上，否则输出 trc/prim 为 unknown）。
    /// 缺源色彩信息时回退 BT.2020 / PQ / BT.2020nc。
    static func hdrColorArgs(colorPrimaries: String?, colorTransfer: String?, colorSpace: String?) -> [String] {
        let prim = (colorPrimaries?.isEmpty == false) ? colorPrimaries! : "bt2020"
        let trc = (colorTransfer?.isEmpty == false) ? colorTransfer! : "smpte2084"
        let mtx = (colorSpace?.isEmpty == false) ? colorSpace! : "bt2020nc"
        return ["-color_primaries", prim, "-color_trc", trc, "-colorspace", mtx]
    }

    private static func int(_ any: Any?) -> Int? {
        if let number = any as? NSNumber { return number.intValue }
        if let string = any as? String { return Int(string) }
        return nil
    }
    private static func double(_ any: Any?) -> Double? {
        if let number = any as? NSNumber { return number.doubleValue }
        if let string = any as? String { return Double(string) }
        return nil
    }

    // MARK: 进度与参数

    /// 计算缩放场景的 -maxrate k 值（CRF/质量编码下仅作封顶，防高复杂度片段码率失控、体积膨胀）。
    /// 仅在用户开启「缩放到 1080p」时使用：按目标分辨率档位封顶，并按源/目标编码效率给低码率源补地板。
    /// 不缩放场景不调用本函数（走纯 CRF / -q:v，无上限）。
    /// 档位上限：2160p≈16000，1440p≈10000，1080p≈6000，720p≈3000，480p≈1500。
    static func maxrateK(
        sourceBitRateBPS: Double?,
        sourceHeight _: Int?,
        targetHeight: Int,
        sourceCodec: String?,
        outputCodec: String
    ) -> Int {
        let sourceK: Int? = {
            guard let bps = sourceBitRateBPS, bps > 0 else { return nil }
            return Int(bps / 1000 * bitrateExpansionMultiplier(sourceCodec: sourceCodec, outputCodec: outputCodec))
        }()
        let tierK = bitrateForHeight(targetHeight)
        let floorK = bitrateFloorForHeight(targetHeight, outputCodec: outputCodec)
        return min(tierK, sourceK.map { max($0, floorK) } ?? tierK)
    }

    private static func bitrateExpansionMultiplier(sourceCodec: String?, outputCodec: String) -> Double {
        let source = normalizedVideoCodec(sourceCodec)
        let output = normalizedVideoCodec(outputCodec) ?? outputCodec.lowercased()
        switch (source, output) {
        case ("av1", "h264"), ("vp9", "h264"):
            return 4.0
        case ("hevc", "h264"):
            return 2.5
        case ("av1", "hevc"), ("vp9", "hevc"):
            return 2.5
        case ("h264", "h264"):
            return 1.5
        case ("h264", "hevc"):
            return 1.2
        default:
            return output == "h264" ? 2.0 : 1.5
        }
    }

    private static func bitrateForHeight(_ height: Int) -> Int {
        switch height {
        case 1801...:  return 16000   // 4K (2160p) 及以上
        case 1201...1800: return 10000 // 1440p
        case 901...1200:  return 6000  // 1080p
        case 601...900:   return 3000  // 720p
        default:          return 1500  // 480p 及以下
        }
    }

    private static func bitrateFloorForHeight(_ height: Int, outputCodec: String) -> Int {
        let output = normalizedVideoCodec(outputCodec) ?? outputCodec.lowercased()
        let hevc = output == "hevc"
        switch height {
        case 1801...:
            return hevc ? 8000 : 12000
        case 1201...1800:
            return hevc ? 5000 : 7000
        case 901...1200:
            return hevc ? 1800 : 3000
        case 601...900:
            return hevc ? 1000 : 1600
        default:
            return hevc ? 600 : 900
        }
    }

    /// 解析 -progress pipe:1 输出。out_time_ms 与 out_time_us 的值都是微秒。
    private static func parseProgress(line: String, totalSeconds: Double?) -> Double? {
        guard let total = totalSeconds, total > 0 else { return nil }
        for prefix in ["out_time_ms=", "out_time_us="] where line.hasPrefix(prefix) {
            let value = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            guard let microseconds = Double(value) else { return nil }
            return min(max((microseconds / 1_000_000) / total, 0), 1)
        }
        return nil
    }

    /// 转码用：定位任意可用的（带编码器的）ffmpeg。复用字幕渲染版定位（ffmpeg-full）。
    static func locateAnyFFmpeg() -> String? {
        locate("ffmpeg")
    }

    /// 转码用：解析 ffmpeg -progress 行的完成比例。
    static func parseProgressFraction(line: String, totalSeconds: Double?) -> Double? {
        parseProgress(line: line, totalSeconds: totalSeconds)
    }

    /// 转码用：探测时长（秒），用于进度换算。
    static func probeDurationSeconds(file: URL) async -> Double? {
        await probe(video: file).duration
    }

    static func probeVideoShape(file: URL) async -> (codec: String?, width: Int?, height: Int?) {
        let result = await probe(video: file)
        return (result.codecName, result.width, result.height)
    }

    /// 转码用：探测下载产物的实际动态范围。nil 表示 ffprobe 无法判断。
    static func probeVideoHDRStatus(file: URL) async -> Bool? {
        let result = await probe(video: file)
        if result.codecName == nil, result.width == nil, result.height == nil, result.colorTransfer == nil {
            return nil
        }
        return result.isHDR
    }

    /// 转码用：探测实际视频编码短名（h264/h265/vp9/av1…），让「已是目标编码」时走 remux 而非重编码。
    static func probeVideoCodec(file: URL) async -> String? {
        let raw = (await probe(video: file).codecName ?? "").lowercased()
        switch raw {
        case "hevc", "h265": return "h265"
        case "avc", "avc1", "h264": return "h264"
        case "": return nil
        default: return raw
        }
    }

    private static func lastLine(of stderr: String) -> String {
        let lines = stderr.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let fallback = CoreL10n.text(en: "Unknown error", zhHans: "未知错误", zhHant: "未知錯誤")
        return String((lines.last ?? fallback).prefix(200))
    }

    private static var libassMissingMessage: String {
        CoreL10n.text(
            en: "The installed ffmpeg can’t burn in subtitles. Install the full version, then try again: brew install ffmpeg-full",
            zhHans: "现在的 ffmpeg 不能把字幕压进画面，请安装完整版后重试：brew install ffmpeg-full",
            zhHant: "目前的 ffmpeg 不能把字幕壓進畫面，請安裝完整版後重試：brew install ffmpeg-full"
        )
    }

    // MARK: ASS 生成（双语两级字号，按视频长宽比自适应）

    /// 原文不透明度（80%）对应的 ASS alpha，见 `SubtitleLayout.originalAlphaHex`。
    static let originalAlphaHex = SubtitleLayout.originalAlphaHex
    /// 中文译文填充不透明度（96%）对应的 ASS alpha，见 `SubtitleLayout.translationAlphaHex`。
    static let chineseAlphaHex = SubtitleLayout.translationAlphaHex

    /// 按视频长宽比推导的 ASS 布局参数。排版规则统一放在 `SubtitleLayout`，
    /// 播放器的软字幕与压制共用同一份，保证两者一致。
    typealias ASSLayout = SubtitleLayout

    /// SRT 解析不出 cue 时的兜底 ffmpeg 字幕滤镜（`subtitles=subs.srt:force_style=...`）。
    /// 把用户的字幕外观设置带上——字号按倍率缩放（基准 15，下限 8，非有限/非正回落 1.0）、
    /// Alignment 用位置、PrimaryColour 用颜色（ASS 的 &H00 前缀 + BGR）。抽成纯函数以便单测，
    /// 防止这条罕见路径再次静默丢弃外观设置（对齐 Windows 端兜底行为）。
    static func srtForceStyleFilter(fontScale: Double, alignment: Int, primaryColorBGRHex: String) -> String {
        let safeScale = fontScale.isFinite && fontScale > 0 ? fontScale : 1.0
        let forcedSize = max(8, Int((15.0 * safeScale).rounded()))
        return "subtitles=subs.srt:force_style="
            + "'FontName=\(chineseFontName),FontSize=\(forcedSize),"
            + "PrimaryColour=&H00\(primaryColorBGRHex),Alignment=\(alignment),"
            + "Outline=1,Shadow=0,MarginV=20'"
    }

    /// The subtitle document the translator wrote beside `subtitle`
    /// (`<stem>.subtitles.json`); nil when there is none or it cannot be read.
    /// Only its roles are used, and only for cues the file says as it does.
    static func subtitleDocument(beside subtitle: URL) -> SubtitleDocument? {
        (try? Data(contentsOf: SubtitleDocument.sidecarURL(forTranslatedSubtitle: subtitle)))
            .flatMap(SubtitleDocument.decode)
    }

    static let srtFileName = "subs.srt"
    static let assFileName = "subs.ass"

    /// 一次压制要写进临时目录的字幕文件，以及对应的 ffmpeg 滤镜。
    struct SubtitleRender: Equatable {
        /// `subs.ass` 的内容；nil 表示不写。
        var ass: String?
        /// 是否把原 SRT 原样拷成 `subs.srt`。
        var copiesSRT: Bool
        var filter: String
    }

    /// 决定字幕怎么进画面。`overlay` 为 nil（或没有可画的内容）时与旧逻辑完全一致：
    /// 解析得出 cue 走 ASS，解析不出走 SRT + force_style。
    /// 解析不出 cue 但有画面译文时，定位行只能靠 ASS：单独写一份只含定位行的 ASS；
    /// 原 SRT 不是空文件就照旧交给 libass（两个 subtitles 滤镜串联），不丢它本来能渲染的内容。
    static func subtitleRender(
        srtText: String,
        aspect: Double,
        fontScale: Double,
        alignment: Int,
        primaryColorBGRHex: String,
        overlay: BurnOverlay?,
        document: SubtitleDocument? = nil
    ) -> SubtitleRender {
        let cues = parseSRT(srtText)
        let assFilter = "subtitles=\(assFileName)"
        guard cues.isEmpty else {
            let ass = makeASS(
                cues: cues, aspect: aspect, fontScale: fontScale, alignment: alignment,
                primaryColorBGRHex: primaryColorBGRHex, overlay: overlay, document: document
            )
            return SubtitleRender(ass: ass, copiesSRT: false, filter: assFilter)
        }
        let fallback = srtForceStyleFilter(
            fontScale: fontScale, alignment: alignment, primaryColorBGRHex: primaryColorBGRHex
        )
        let layout = ASSLayout(aspect: aspect, fontScale: fontScale, alignment: alignment, primaryColorBGRHex: primaryColorBGRHex)
        guard let overlay, !screenTextLines(overlay.resolved(layout: layout), layout: layout).isEmpty else {
            return SubtitleRender(ass: nil, copiesSRT: true, filter: fallback)
        }
        let ass = makeASS(
            cues: [], aspect: aspect, fontScale: fontScale, alignment: alignment,
            primaryColorBGRHex: primaryColorBGRHex, overlay: overlay
        )
        if srtText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SubtitleRender(ass: ass, copiesSRT: false, filter: assFilter)
        }
        return SubtitleRender(ass: ass, copiesSRT: true, filter: fallback + "," + assFilter)
    }

    /// 画面译文的定位行（见 `ScreenTextASS`）。
    private static func screenTextLines(_ resolved: BurnOverlay.Resolved, layout: ASSLayout) -> [String] {
        ScreenTextASS.dialogueLines(for: resolved.labels, layout: layout)
    }

    /// 把 SRT 字幕转成 ASS：双语条目（首行含中日韩文字、其余行不含）首行用正常字号，
    /// 其余行（原文）用更小字号；普通条目整条统一字号。aspect = 视频宽/高。
    ///
    /// `overlay` 为 nil 时输出与加入画面翻译之前逐字节相同。非空时：名词注释先拼进对应 cue 的译文
    /// 再排版（`GlossInjector`）；画面译文作为定位行追加在字幕之后（第 1 层，压在字幕之上），
    /// 并多一条 `Screen` 样式。没有任何可画内容时同样逐字节不变。
    static func makeASS(
        cues: [SubtitleCue],
        aspect: Double = 16.0 / 9.0,
        fontScale: Double = 1.0,
        alignment: Int = 2,
        primaryColorBGRHex: String = "FFFFFF",
        overlay: BurnOverlay? = nil,
        document: SubtitleDocument? = nil
    ) -> String {
        let layout = ASSLayout(aspect: aspect, fontScale: fontScale, alignment: alignment, primaryColorBGRHex: primaryColorBGRHex)
        var cues = cues
        // Known roles from the subtitle document, for the cues the file says exactly as it does.
        var roles = SubtitleCueRoles.match(cues, document: document)
        var screenLines: [String] = []
        if let overlay, !overlay.isEmpty {
            let glossed = overlay.applyingGlosses(overlay.glossPlan(layout: layout), to: cues)
            roles = SubtitleCueRoles.afterGlosses(roles, before: cues, after: glossed)
            cues = glossed
            // Labels keep clear of the subtitle lines as burned, glosses included.
            // Without cues (a file burned as it is, or none) the whole band stays free.
            let labels = overlay.labels(
                layout: layout,
                subtitles: cues.isEmpty ? nil : BurnOverlay.subtitles(of: cues, roles: roles)
            )
            screenLines = ScreenTextASS.dialogueLines(for: labels, layout: layout)
        }
        // 只在有定位行时才多写一条样式。
        let screenStyle = screenLines.isEmpty ? "" : "\n" + ScreenTextASS.styleLine(layout: layout)
        var dialogues: [String] = []
        for (cue, role) in zip(cues, roles) {
            guard let start = assTimestamp(cue.start), let end = assTimestamp(cue.end) else {
                continue
            }
            // 双语条目：译文排上面（正常字号），原文排下面（80% 字号 + 80% 不透明度）。
            // 字幕文档里有这条的原文和译文时按它排；没有（外来 SRT、文件被改过）才按文字猜：
            // 判据是「简体中文」而非「含 CJK」（见 `SubtitleLayout.burnedLines`）。
            let laidOut: [ASSLayout.Line]
            func escapeDialogue(_ text: String) -> String {
                escapeASSText(CaptionSpeakerLabel.dialogue(text))
            }
            if let role {
                let escaped = { (lines: [String]) in lines.map(escapeDialogue).filter { !$0.isEmpty }.joined(separator: "\n") }
                laidOut = layout.lines(translation: escaped(role.translation), original: escaped(role.original))
                guard !laidOut.isEmpty else { continue }
            } else {
                let lines = cue.text
                    .components(separatedBy: "\n")
                    .map(escapeDialogue)
                    .filter { !$0.isEmpty }
                guard !lines.isEmpty else { continue }
                laidOut = layout.burnedLines(lines)
            }
            let zhLines = laidOut.filter { $0.role == .translation }.map(\.text)
            let otherLines = laidOut.filter { $0.role == .original }.map(\.text)
            let text: String
            if !zhLines.isEmpty, !otherLines.isEmpty {
                // 原文整体（字+描边）淡到 80% 不透明：\alpha 同时作用于 Primary/Outline/Back。
                text = zhLines.joined(separator: "\\N")
                    + "\\N{\\fs\(layout.originalSize)\\alpha&H\(Self.originalAlphaHex)&}"
                    + otherLines.joined(separator: "\\N")
            } else if !zhLines.isEmpty {
                text = zhLines.joined(separator: "\\N")
            } else {
                // 纯原文（无中文译文）条目：用原文字号显示（仍折行，避免溢出/乱断）。
                text = "{\\fs\(layout.originalSize)}" + otherLines.joined(separator: "\\N")
            }
            dialogues.append("Dialogue: 0,\(start),\(end),ZH,,0,0,0,,\(text)")
        }

        let header = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: \(layout.playResX)
        PlayResY: \(layout.playResY)
        WrapStyle: 2
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: ZH,\(chineseFontName),\(layout.chineseSize),&H\(chineseAlphaHex)\(layout.primaryColorBGRHex),&H00FFFFFF,&H00000000,&H7F000000,0,0,0,0,100,100,0,0,1,1,0,\(layout.alignment),\(layout.marginH),\(layout.marginH),\(layout.marginV),1\(screenStyle)

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        """
        return header + "\n" + (dialogues + screenLines).joined(separator: "\n") + "\n"
    }

    static func wrapCJKLine(_ line: String, capacity: Int) -> [String] {
        SubtitleLayout.wrapCJKLine(line, capacity: capacity)
    }

    static func wrapLatinLine(_ line: String, capacity: Int) -> [String] {
        SubtitleLayout.wrapLatinLine(line, capacity: capacity)
    }

    /// "00:01:02,500" → "0:01:02.50"（ASS 用厘秒）
    private static func assTimestamp(_ srt: String) -> String? {
        let normalized = srt.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ":")
        guard parts.count == 3,
              let h = Int(parts[0]),
              let m = Int(parts[1]) else { return nil }
        let secParts = parts[2].split(separator: ".")
        guard let s = Int(secParts.first ?? ""), s < 60, m < 60 else { return nil }
        let msString = secParts.count > 1 ? String(secParts[1].prefix(3)) : "0"
        let ms = Int(msString.padding(toLength: 3, withPad: "0", startingAt: 0)) ?? 0
        return String(format: "%d:%02d:%02d.%02d", h, m, s, ms / 10)
    }

    /// 是否「简体中文译文行」，见 `SubtitleLayout.isSimplifiedChineseLine`。
    static func isSimplifiedChineseLine(_ text: String) -> Bool {
        SubtitleLayout.isSimplifiedChineseLine(text)
    }

    static func wrapOriginalLines(_ rawLines: [String], layout: ASSLayout) -> [String] {
        layout.wrapOriginalLines(rawLines)
    }

    /// ASS 文本里 {} 是样式覆盖块定界符，替换为全角避免被解析
    /// （画面译文的定位行 `ScreenTextASS` 复用同一份转义）
    static func escapeASSText(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "{", with: "｛")
            .replacingOccurrences(of: "}", with: "｝")
            .replacingOccurrences(of: "\\", with: "＼")
            // 行内回车会让 libass 提前结束这一行（parseSRT 出来的字幕没有回车，纯防御）
            .replacingOccurrences(of: "\r", with: "")
    }
}
