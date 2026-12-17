import Foundation
import CryptoKit
import whisper
import os

public enum SpeechModel: String, CaseIterable, Sendable {
    case tiny = "tiny-q5_1"
    case tinyQ8 = "tiny-q8_0"
    case baseQ5 = "base-q5_1"
    case baseQ8 = "base-q8_0"
    case quantized = "small-q5_1"
    case smallQ8 = "small-q8_0"
    case english = "small.en-q5_1"
    case medium = "medium-q5_0"
    case turbo = "large-v3-turbo-q5_0"
    case largeQ5 = "large-v3-q5_0"
    case large = "large-v3"
    case base = "base"
    case small = "small"

    // Same pinned weights and relative speed classes as the Mac catalogue.
    private var traits: (label: String, speed: Int, bytes: Int64, digest: String) {
        switch self {
        case .tiny: ("Tiny · Q5", 4, 32_152_673, "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7")
        case .tinyQ8: ("Tiny · Q8", 4, 43_537_433, "c2085835d3f50733e2ff6e4b41ae8a2b8d8110461e18821b09a15c40c42d1cca")
        case .baseQ5: ("Base · Q5", 4, 59_707_625, "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898")
        case .baseQ8: ("Base · Q8", 4, 81_768_585, "c577b9a86e7e048a0b7eada054f4dd79a56bbfa911fbdacf900ac5b567cbb7d9")
        case .quantized: ("Small · Q5", 3, 190_085_487, "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb")
        case .smallQ8: ("Small · Q8", 3, 264_464_607, "49c8fb02b65e6049d5fa6c04f81f53b867b5ec9540406812c643f177317f779f")
        case .english: ("Small EN · Q5", 3, 190_098_681, "bfdff4894dcb76bbf647d56263ea2a96645423f1669176f4844a1bf8e478ad30")
        case .medium: ("Medium · Q5", 2, 539_212_467, "19fea4b380c3a618ec4723c3eef2eb785ffba0d0538cf43f8f235e7b3b34220f")
        case .turbo: ("Turbo · Q5", 3, 574_041_195, "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2")
        case .largeQ5: ("Large v3 · Q5", 1, 1_081_140_203, "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1")
        case .large: ("Large v3", 1, 3_095_033_483, "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2")
        case .base: ("Base", 4, 147951465, "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe")
        case .small: ("Small", 3, 487601967, "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b")
        }
    }

    public var label: String { traits.label }
    public var name: String { "Whisper " + label }
    public var speed: Int { traits.speed }
    public var bytes: Int64 { traits.bytes }
    private var digest: String { traits.digest }
    public var primary: Bool { [.tiny, .baseQ5, .quantized, .turbo].contains(self) }
    public var hasMemory: Bool {
        #if os(iOS) && !targetEnvironment(simulator)
        // Leave working memory for native inference, Metal and video frames.
        let extra: Int64 = bytes > 500_000_000 ? 1_200_000_000 : 550_000_000
        return os_proc_available_memory() > bytes + extra
        #else
        return true
        #endif
    }
    public var filename: String { "ggml-\(rawValue).bin" }
    public var source: URL {
        URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/\(filename)")!
    }

    public func verify(_ file: URL) throws {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
              Int64(size) == bytes else { throw RecognitionFailure.integrity }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let block = try handle.read(upToCount: 1 << 20), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
            throw RecognitionFailure.integrity
        }
    }
}

public enum RecognitionFailure: Error { case integrity, engine, audio, silence, thermal, memory }

/// Loading and inference may be inside synchronous native calls when a
/// seek or a cancellation arrives. Do not allocate another context until
/// the previous one has actually been freed.
actor DecoderGate {
    static let shared = DecoderGate()
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard held else { held = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty { held = false }
        else { waiting.removeFirst().resume() }
    }
}

/// One context per job. Only this actor can enter the C decoder.
public actor SpeechDecoder {
    public struct Segment: Sendable {
        public let start: Double
        public let end: Double
        public let text: String
    }

    private let context: OpaquePointer
    private let language: String

    public static func load(_ model: SpeechModel, file: URL, language: String) async throws -> SpeechDecoder {
        await DecoderGate.shared.acquire()
        do {
            try Task.checkCancellation()
            guard model.hasMemory else { throw RecognitionFailure.memory }
            try model.verify(file)
            try Task.checkCancellation()
            return try SpeechDecoder(file: file, language: model == .english ? "en" : language)
        } catch {
            await DecoderGate.shared.release()
            throw error
        }
    }

    private init(file: URL, language: String) throws {
        var options = whisper_context_default_params()
        #if targetEnvironment(simulator)
        options.use_gpu = false
        #endif
        guard let ptr = file.path.withCString({ whisper_init_from_file_with_params($0, options) }) else {
            throw RecognitionFailure.engine
        }
        context = ptr
        self.language = String(language.prefix(2)).lowercased()
    }

    deinit {
        whisper_free(context)
        Task { await DecoderGate.shared.release() }
    }

    /// 16 kHz mono float PCM. The timestamps returned by whisper.cpp are
    /// centiseconds, relative to this window. Never publish padding as speech.
    public func recognize(_ pcm: [Float], live: Bool = false) throws -> [Segment] {
        try Task.checkCancellation()
        guard ProcessInfo.processInfo.thermalState != .critical else { throw RecognitionFailure.thermal }
        guard pcm.count >= 3200, pcm.contains(where: { abs($0) > 0.001 }) else { return [] }
        guard pcm.count <= 480000 else { throw RecognitionFailure.audio }
        let duration = Double(pcm.count) / 16000
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.print_progress = false
        params.print_realtime = false
        params.print_special = false
        params.print_timestamps = false
        params.n_threads = Int32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount - 2)))
        params.no_context = true
        params.translate = false
        params.single_segment = live
        params.temperature_inc = 0
        params.greedy.best_of = 1
        let result = language.withCString { code in
            params.language = code
            return pcm.withUnsafeBufferPointer { whisper_full(context, params, $0.baseAddress, Int32($0.count)) }
        }
        try Task.checkCancellation()
        guard result == 0 else { throw RecognitionFailure.engine }
        var parts = [Segment]()
        for i in 0..<whisper_full_n_segments(context) {
            guard let raw = whisper_full_get_segment_text(context, i) else { continue }
            let line = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
            let start = max(0, Double(whisper_full_get_segment_t0(context, i)) / 100)
            let end = min(duration, Double(whisper_full_get_segment_t1(context, i)) / 100)
            guard !line.isEmpty, start < end else { continue }
            parts.append(Segment(start: start, end: end, text: line))
        }
        return parts
    }
}
