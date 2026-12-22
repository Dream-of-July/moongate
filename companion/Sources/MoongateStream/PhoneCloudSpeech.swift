import AVFoundation
import MoongateRemoteCore
import NaturalLanguage

/// Only the address and model cross the settings boundary. The Keychain
/// adapter adds authorization after rechecking the approved revision.
public struct PhoneSpeechEndpoint: Codable, Equatable, Sendable {
    public let url: URL
    public let model: String

    public init(address: String, model: String) throws {
        var base = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        let suffix = "/audio/transcriptions"
        let full = base.hasSuffix(suffix)
        if full { base.removeLast(suffix.count) }
        let validated = try SubtitleEndpoint(service: .openAI, address: base, model: model).validated()
        guard !base.hasSuffix("/chat/completions"),
              !validated.model.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let endpoint = full ? URL(string: base + suffix)
                : try validated.url(models: true).deletingLastPathComponent().appendingPathComponent("audio/transcriptions")
        else { throw SubtitleEndpoint.Problem.address }
        url = endpoint
        self.model = validated.model
    }
}

public struct PhoneCloudSpeech: Sendable {
    public let endpoint: PhoneSpeechEndpoint
    public let revision: UUID
    public typealias Send = @Sendable (URLRequest) async throws -> (Data, Int)
    private let send: Send

    public init(endpoint: PhoneSpeechEndpoint, revision: UUID, send: @escaping Send) {
        self.endpoint = endpoint
        self.revision = revision
        self.send = send
    }

    enum Progress: Sendable { case extracting(Double), recognizing(Double) }

    // Bound memory to one mono PCM window, with no video data or file metadata.
    // Timestamped models can take a longer window. JSON-only models use the
    // actual start and end of a short window if the server omits segment times.
    private static let bytesPerSecond = 16_000 * 2
    private var verbose: Bool { endpoint.model.lowercased() == "whisper-1" }

    /// `heard` holds the windows already answered, by start time: those are
    /// not sent, or paid for, again. `keep` gets each new one.
    func transcribe(_ video: ImportedVideo, heard: [Double: [RemoteCue]] = [:],
                    keep: @MainActor @Sendable (Double, [RemoteCue]) -> Void = { _, _ in },
                    progress: @MainActor @Sendable (Progress) -> Void) async throws -> RemoteSubtitles {
        try Task.checkCancellation()
        let asset = PhoneVideoCopy.asset(video.url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { throw PhoneImportError.noAudio }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw PhoneImportError.noAudio }
        reader.add(output)
        guard reader.startReading() else { throw PhoneImportError.noAudio }
        defer { reader.cancelReading() }
        let limit = (verbose ? 60 : 8) * Self.bytesPerSecond
        var pcm = Data()
        var origin = 0.0
        var cues = [RemoteCue]()
        func flush() async throws {
            guard !pcm.isEmpty else { return }
            try Task.checkCancellation()
            guard video.isCurrent else { throw PhoneImportError.changed }
            let duration = Double(pcm.count) / Double(Self.bytesPerSecond)
            await progress(.recognizing(max(0, origin / video.duration)))
            let rows: [RemoteCue]
            if let ready = heard[origin] {
                rows = ready
            } else {
                rows = try await recognize(pcm, offset: origin, duration: duration, end: video.duration)
                await keep(origin, rows)
            }
            for var cue in rows {
                cue.start = max(cue.start, cues.last?.end ?? 0)
                if cue.start < cue.end { cues.append(cue) }
            }
            pcm.removeAll(keepingCapacity: true)
            origin += duration
            await progress(.extracting(min(1, origin / video.duration)))
        }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard time.isFinite, let block = CMSampleBufferGetDataBuffer(sample) else { throw PhoneImportError.noAudio }
            let count = CMBlockBufferGetDataLength(block)
            guard count > 0, count.isMultiple(of: 2) else { throw PhoneImportError.noAudio }
            if abs(time - origin - Double(pcm.count) / Double(Self.bytesPerSecond)) > 0.01 { try await flush() }
            if pcm.isEmpty { origin = time }
            var pos = 0
            while pos < count {
                let take = min(limit - pcm.count, count - pos)
                let old = pcm.count
                pcm.count += take
                let status = pcm.withUnsafeMutableBytes { bytes in
                    CMBlockBufferCopyDataBytes(block, atOffset: pos, dataLength: take,
                                               destination: bytes.baseAddress!.advanced(by: old))
                }
                guard status == kCMBlockBufferNoErr else { throw PhoneImportError.noAudio }
                pos += take
                if pcm.count == limit { try await flush() }
            }
        }
        guard reader.status == .completed else { throw PhoneImportError.noAudio }
        try await flush()
        guard !cues.isEmpty else { throw PhoneImportError.silence }
        let sample = cues.prefix(20).map(\.original).joined(separator: " ")
        return RemoteSubtitles(originalLanguage: NLLanguageRecognizer.dominantLanguage(for: sample)?.rawValue,
                               targetLanguage: nil, cues: cues)
    }

    func recognize(_ pcm: Data, offset: Double, duration: Double, end: Double) async throws -> [RemoteCue] {
        guard pcm.count <= 60 * Self.bytesPerSecond else { throw PhoneImportError.tooLarge }
        let boundary = "moongate-" + UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", endpoint.model)
        field("response_format", verbose ? "verbose_json" : "json")
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        func word<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { body.append(contentsOf: $0) }
        }
        body.append(Data("RIFF".utf8))
        word(UInt32(36 + pcm.count))
        body.append(Data("WAVEfmt ".utf8))
        word(UInt32(16)); word(UInt16(1)); word(UInt16(1))
        word(UInt32(16_000)); word(UInt32(Self.bytesPerSecond)); word(UInt16(2)); word(UInt16(16))
        body.append(Data("data".utf8))
        word(UInt32(pcm.count))
        body.append(pcm)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: endpoint.url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        try Task.checkCancellation()
        let response: (Data, Int)
        do { response = try await send(request) }
        catch let issue as PhoneImportError { throw issue }
        catch is CancellationError { throw CancellationError() }
        catch { try Task.checkCancellation(); throw PhoneImportError.network }
        try Task.checkCancellation()
        switch response.1 {
        case 200...299: break
        case 401, 403: throw PhoneImportError.authorization
        case 413: throw PhoneImportError.tooLarge
        case 408, 429, 500...599: throw PhoneImportError.network
        default: throw PhoneImportError.format
        }
        struct Response: Decodable {
            struct Segment: Decodable { let start, end: Double; let text: String }
            let text: String?
            let segments: [Segment]?
        }
        guard response.0.count <= 4_000_000, let reply = try? JSONDecoder().decode(Response.self, from: response.0) else {
            throw PhoneImportError.format
        }
        if let segments = reply.segments {
            var cues: [RemoteCue] = []
            for row in segments {
                let text = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard row.start >= 0, row.end >= row.start else { throw PhoneImportError.format }
                // Blank, zero-length and past-the-end segments are ordinary
                // near silence. One must not cost the rest of the video.
                guard row.start < duration, row.end > row.start, !text.isEmpty else { continue }
                let start = max(0, offset + row.start, cues.last?.end ?? 0)
                let stop = min(end, offset + min(row.end, duration))
                guard stop > start else { continue }
                cues.append(.init(start: start, end: stop, original: text))
            }
            if !segments.isEmpty || reply.text?.isEmpty != false { return cues }
        }
        guard let text = reply.text?.trimmingCharacters(in: .whitespacesAndNewlines) else { throw PhoneImportError.format }
        guard !text.isEmpty else { return [] }
        guard !verbose, min(end, offset + duration) > max(0, offset) else { throw PhoneImportError.format }
        return [.init(start: max(0, offset), end: min(end, offset + duration), original: text)]
    }
}
