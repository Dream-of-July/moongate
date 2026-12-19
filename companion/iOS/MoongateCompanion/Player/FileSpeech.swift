import AVFoundation
import MoongateRemoteCore
import PhoneWhisper

/// Decode only the saved audio track, in bounded windows. Long quiet gaps
/// keep their source time. A selected kept source enters only by its owned snapshot.
enum FileSpeech {
    static func decode(_ source: KeptSpeechSource, model: SpeechModel, weights: URL, language: String,
                       stillSelected: @escaping @MainActor @Sendable () -> Bool,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> [RemoteCue] {
        try await source.withSnapshot { url in
            guard await stillSelected() else { throw KeptSpeechSource.Failure.changed }
            return try await decodeURL(url, model: model, weights: weights, language: language, progress: progress)
        }
    }

    // For existing playback copies and an admitted kept source on a volume
    // without descriptor clones. This returns ordinary cues, not custody.
    static func decodeUnprovenLocalFile(_ url: URL, model: SpeechModel, weights: URL, language: String,
                                   progress: @escaping @Sendable (Double) -> Void) async throws -> [RemoteCue] {
        try await decodeURL(url, model: model, weights: weights, language: language, progress: progress)
    }

    private static func decodeURL(_ url: URL, model: SpeechModel, weights: URL, language: String,
                                  progress: @escaping @Sendable (Double) -> Void) async throws -> [RemoteCue] {
        guard url.isFileURL else { throw RecognitionFailure.audio }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw RecognitionFailure.audio }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw RecognitionFailure.audio }
        let decoder = try await SpeechDecoder.load(model, file: weights, language: language)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw RecognitionFailure.audio }
        reader.add(output)
        guard reader.startReading() else { throw RecognitionFailure.audio }
        defer { reader.cancelReading() }
        var samples: [Float] = []
        var origin = 0.0
        var cues: [RemoteCue] = []
        func flush(_ count: Int) async throws {
            let segments = try await decoder.recognize(Array(samples.prefix(count)))
            for segment in segments {
                let start = max(origin + segment.start, cues.last?.end ?? 0)
                let end = min(duration, origin + segment.end)
                if end > start { cues.append(RemoteCue(start: start, end: end, original: segment.text)) }
            }
            samples.removeFirst(count)
            origin += Double(count) / 16000
            progress(origin / duration)
        }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let data = CMSampleBufferGetDataBuffer(sample) else { throw RecognitionFailure.audio }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard time.isFinite else { throw RecognitionFailure.audio }
            if abs(time - origin - Double(samples.count) / 16000) > 0.1, !samples.isEmpty {
                try await flush(samples.count)
            }
            if samples.isEmpty { origin = time }
            let size = CMBlockBufferGetDataLength(data)
            guard size > 0, size.isMultiple(of: 4), size <= 16_000 * 4 * 30 else { throw RecognitionFailure.audio }
            let previous = samples.count
            samples.append(contentsOf: repeatElement(0, count: size / 4))
            let status = samples.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: size,
                                           destination: raw.baseAddress!.advanced(by: previous * 4))
            }
            guard status == kCMBlockBufferNoErr else { throw RecognitionFailure.audio }
            if samples.count >= 25 * 16000 {
                // Split at the quietest 80 ms near the end rather than
                // blindly chopping a word at a fixed 25-second boundary.
                try await flush(quietCut(samples))
            }
        }
        guard reader.status == .completed else { throw RecognitionFailure.audio }
        if !samples.isEmpty { try await flush(samples.count) }
        guard !cues.isEmpty else { throw RecognitionFailure.silence }
        return cues
    }

    private static func quietCut(_ samples: [Float]) -> Int {
        var cut = 24 * 16000
        var best = Float.infinity
        for offset in stride(from: 20 * 16000, through: 25 * 16000 - 1280, by: 1280) {
            let energy = samples[offset..<(offset + 1280)].reduce(Float.zero) { $0 + $1 * $1 }
            if energy <= best { best = energy; cut = offset + 640 }
        }
        return cut
    }
}
