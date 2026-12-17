import AVFoundation
import MediaToolbox
import MoongateStream
import os
import PhoneWhisper
import Speech

/// Pull decoded PCM from this item's audio track only. Never open a
/// microphone, record system output, or save a second copy of the video.
@MainActor
final class StreamSpeech {
    private var task: Task<Void, Never>?
    private weak var item: AVPlayerItem?
    private var mix: AVAudioMix?
    private var job: UUID?

    func stop() {
        if let job { SpeechJobs.shared.finish(job); self.job = nil }
        task?.cancel()
        task = nil
        if let mix, item?.audioMix === mix { item?.audioMix = nil }
        mix = nil
        item = nil
    }

    func resetAfterSeek(_ current: AVPlayerItem, session: StreamSession) {
        guard item === current else { return }
        start(current, session: session)
    }

    private func runWhisper(_ model: SpeechModel, language: String, queue: PCMQueue,
                            item: AVPlayerItem, session: StreamSession) async throws {
        let jobs = SpeechJobs.shared
        guard let token = jobs.begin("实时转写 · \(model.name)", stop: { [weak self, weak session] in
            self?.stop()
            session?.notice("本次播放已停止本机识别")
        }) else {
            session.notice("有其他本机任务正在处理，请稍后再试。")
            return
        }
        job = token
        defer { jobs.finish(token); if job == token { job = nil } }
        do {
            session.notice("正在载入 \(model.name)…")
            let decoder = try await SpeechDecoder.load(model, file: SpeechJobs.file(model), language: language)
            try Task.checkCancellation()
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1) else {
                throw RecognitionFailure.audio
            }
            let (windows, sink) = AsyncStream.makeStream(of: SpeechWindows.Window.self, bufferingPolicy: .bufferingNewest(2))
            let feeder = Task.detached(priority: .userInitiated) {
                defer { sink.finish() }
                var windows = SpeechWindows()
                await queue.convert(format) { pcm, time in
                    guard let data = pcm.floatChannelData?[0] else { return }
                    let block = UnsafeBufferPointer(start: data, count: Int(pcm.frameLength))
                    for window in windows.append(block, at: time) { sink.yield(window) }
                }
                if !Task.isCancelled, let tail = windows.finish() { sink.yield(tail) }
            }
            defer { feeder.cancel() }
            session.notice("正在用 \(model.name) 识别语音…")
            for await window in windows {
                try Task.checkCancellation()
                let segments = try await decoder.recognize(window.samples, live: true)
                try Task.checkCancellation()
                guard self.item === item, job == token else { return }
                for segment in segments {
                    session.receive(segment.text, at: window.start + segment.start)
                }
            }
        } catch {
            if !Task.isCancelled {
                let message = SpeechJobs.describe(error)
                session.notice(message)
                jobs.finish(token, message: message, error: true)
            }
        }
    }

    func start(_ item: AVPlayerItem, session: StreamSession) {
        stop()
        guard UserDefaults.standard.bool(forKey: "localSpeech") else { return }
        guard session.entry.url.pathExtension.lowercased() != "m3u8" else {
            session.notice("这段在线流没有可读取的字幕轨")
            return
        }
        self.item = item
        let id = UserDefaults.standard.string(forKey: "speechLocale") ?? "en-US"
        task = Task { [weak self, weak session] in
            do {
                // Wait for a series of scrubs to settle before attaching a new tap.
                try await Task.sleep(for: .milliseconds(300))
                guard let track = try await item.asset.loadTracks(withMediaType: .audio).first,
                      let tap = PCMQueue.makeTap(), !Task.isCancelled else {
                    session?.notice("视频没有可供本机识别的音轨")
                    return
                }
                let queue = PCMQueue.storage(tap)
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.audioTapProcessor = tap
                let mix = AVMutableAudioMix()
                mix.inputParameters = [parameters]
                item.audioMix = mix
                self?.mix = item.audioMix
                if let model = SpeechJobs.selected, let session {
                    try await self?.runWhisper(model, language: id, queue: queue, item: item, session: session)
                    return
                }
                guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: id)) else {
                    session?.notice("当前语音模型不可用")
                    return
                }
                let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
                guard await AssetInventory.status(forModules: [module]) == .installed,
                      let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
                    session?.notice("请在设置中下载对应语言的语音模型")
                    return
                }
                let analyzer = SpeechAnalyzer(modules: [module])
                let (input, sink) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(16))
                try await analyzer.start(inputSequence: input)
                let feeder = Task.detached(priority: .userInitiated) {
                    await queue.feed(format, into: sink)
                }
                defer {
                    feeder.cancel()
                    sink.finish()
                    Task { await analyzer.cancelAndFinishNow() }
                }
                session?.notice("正在本机识别语音…")
                var previous = ""
                var partial = false
                for try await result in module.results {
                    try Task.checkCancellation()
                    let line = String(result.text.characters)
                    guard !line.isEmpty, line != previous || result.isFinal else { continue }
                    previous = line
                    // Volatile hypotheses evolve in place. Only final speech
                    // goes to a metered provider.
                    if session?.entry.translation.isCloud == true && !result.isFinal { previous = ""; continue }
                    session?.receive(line, at: item.currentTime().seconds, replacingPartial: partial)
                    partial = !result.isFinal
                    if result.isFinal { previous = "" }
                }
            } catch {
                if !Task.isCancelled { session?.notice("本机识别未能启动，请检查语音模型和视频音轨。") }
            }
        }
    }
}

/// Bounded PCM handoff. Prepare allocates a fixed pool. The rendering
/// callback only copies the current block or drops it if the queue is busy.
private final class PCMQueue: @unchecked Sendable {
    private struct Pool {
        var buffers: [AVAudioPCMBuffer] = []
        var timestamps: [Double] = []
        var finished = false
        var head = 0
        var count = 0
    }
    private let pool = OSAllocatedUnfairLock(initialState: Pool())

    static func storage(_ tap: MTAudioProcessingTap) -> PCMQueue {
        Unmanaged<PCMQueue>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }

    static func makeTap() -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: nil,
            init: { _, _, pointer in pointer.pointee = Unmanaged.passRetained(PCMQueue()).toOpaque() },
            finalize: { tap in Unmanaged<PCMQueue>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, frames, description in
                guard frames > 0, frames <= 65536, let format = AVAudioFormat(streamDescription: description) else { return }
                let buffers = (0..<12).compactMap { _ in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) }
                PCMQueue.storage(tap).pool.withLock { $0 = Pool(buffers: buffers, timestamps: Array(repeating: 0, count: buffers.count)) }
            },
            unprepare: nil,
            process: { tap, frames, _, list, written, flags in
                var range = CMTimeRange.invalid
                let result = MTAudioProcessingTapGetSourceAudio(tap, frames, list, flags, &range, written)
                guard result == noErr else { written.pointee = 0; return }
                let queue = PCMQueue.storage(tap)
                if written.pointee > 0 { queue.push(list, frames: written.pointee, time: range.start.seconds) }
                if flags.pointee & kMTAudioProcessingTapFlag_EndOfStream != 0 {
                    queue.pool.withLock { $0.finished = true }
                }
            }
        )
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(nil, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr else { return nil }
        return tap
    }

    private func push(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, time: Double) {
        _ = pool.withLockIfAvailable { p in
            guard p.count < p.buffers.count else { return }
            let index = (p.head + p.count) % p.buffers.count
            let dst = p.buffers[index]
            p.timestamps[index] = time
            guard frames <= dst.frameCapacity else { return }
            dst.frameLength = AVAudioFrameCount(frames)
            let src = UnsafeMutableAudioBufferListPointer(list)
            let out = UnsafeMutableAudioBufferListPointer(dst.mutableAudioBufferList)
            guard src.count == out.count else { return }
            for index in src.indices {
                guard let from = src[index].mData, let to = out[index].mData,
                      src[index].mDataByteSize >= out[index].mDataByteSize else { return }
                memcpy(to, from, Int(out[index].mDataByteSize))
            }
            p.count += 1
        }
    }

    private func take() -> (AVAudioPCMBuffer, Double)? {
        pool.withLock { p in
            guard p.count > 0 else { return nil }
            let time = p.timestamps[p.head]
            let block = p.buffers[p.head]
            guard let replacement = AVAudioPCMBuffer(pcmFormat: block.format, frameCapacity: block.frameCapacity) else { return nil }
            p.buffers[p.head] = replacement
            p.head = (p.head + 1) % p.buffers.count
            p.count -= 1
            return (block, time)
        }
    }

    func feed(_ format: AVAudioFormat, into sink: AsyncStream<AnalyzerInput>.Continuation) async {
        await convert(format) { pcm, _ in sink.yield(AnalyzerInput(buffer: pcm)) }
        sink.finish()
    }

    func convert(_ format: AVAudioFormat, consume: (AVAudioPCMBuffer, Double) -> Void) async {
        var converter: AVAudioConverter?
        while !Task.isCancelled {
            guard let (block, time) = take() else {
                if pool.withLock({ $0.finished && $0.count == 0 }) { break }
                try? await Task.sleep(for: .milliseconds(12))
                continue
            }
            if converter?.inputFormat != block.format { converter = AVAudioConverter(from: block.format, to: format) }
            let frames = ceil(Double(block.frameLength) * format.sampleRate / block.format.sampleRate) + 32
            guard let converter, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { continue }
            let consumed = OSAllocatedUnfairLock(initialState: false)
            let status = converter.convert(to: pcm, error: nil) { _, state in
                if consumed.withLock({ used in defer { used = true }; return used }) { state.pointee = .noDataNow; return nil }
                state.pointee = .haveData
                return block
            }
            if status != .error && pcm.frameLength > 0 { consume(pcm, time) }
        }
    }
}
