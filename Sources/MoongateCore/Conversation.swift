#if os(macOS)
import CoreML
import CryptoKit
import Foundation

/// FluidInference legacy exports of pyannote segmentation-3.0 (MIT) and
/// wespeaker-voxceleb-resnet34-LM (CC BY 4.0). No embeddings leave this job.
public enum Conversation {
    public static let source = "https://huggingface.co/FluidInference/speaker-diarization-coreml"
    static let revision = "7eab74f3463c736418d0eb10296261ae581146c9"
    static let manifest = """
    pyannote_segmentation.mlmodelc/analytics/coremldata.bin b379db0541b35344a34bb7540783ae704c11599bbed5aa8bbbda11c20ad215ee
    pyannote_segmentation.mlmodelc/coremldata.bin 4a450ea1b053b9eb7eef0cab6971018076600840c7e246d064e7c5387f456c98
    pyannote_segmentation.mlmodelc/metadata.json 44e1fa36d6abafacf688beccad99f7569394248d8bb41545829997c67668c08c
    pyannote_segmentation.mlmodelc/model.mil 97f2dec6f83e80bf4247b98e13c2dde19f92c05820ef08068bbf554488d70bdd
    pyannote_segmentation.mlmodelc/weights/weight.bin 0266f4ad4d843ecf31ef9220ad6b80616b3ec64a4404b64f3ea0371554e236ec
    wespeaker_v2.mlmodelc/analytics/coremldata.bin d2b1fcde6121aea3ff0e14c1dc50d09dacb0314a2e89156353c31804230a422f
    wespeaker_v2.mlmodelc/coremldata.bin 6feb2472a71fa9d8a84020c85206138a4f6261c565c9884bf518d59dd5838da7
    wespeaker_v2.mlmodelc/metadata.json ddc4858b4051254098015cd0b97080149839d697faf7b036f933190e70b26758
    wespeaker_v2.mlmodelc/model.mil 2850f775d6ba659f01f616fed77ce6a45a25de3eb7e4bf3a4b07b658be4e13dd
    wespeaker_v2.mlmodelc/weights/weight.bin 34004f6798d35cad7071e2fdc67e63faaa782f53697e1cb49bcb452cf81ae151
    """
    public static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("月之门/Conversation/" + revision)
    }
    static func files() -> [(String,String)] {
        manifest.split(separator: "\n").map { row in
            let fields = row.split(separator: " ")
            return (String(fields[0]),String(fields[1]))
        }
    }
    static func valid(_ url: URL, _ digest: String) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest
    }
    public static func install(at root: URL = folder) async throws {
        let manager = FileManager.default
        for (name, hash) in files() {
            let target = root.appendingPathComponent(name)
            if valid(target, hash) { continue }
            let url = URL(string: source + "/resolve/" + revision + "/" + name)!
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  SHA256.hash(data: data).map({ String(format:"%02x",$0) }).joined() == hash else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
        }
    }

    public struct Turn: Sendable {
        public var start, end: Double
        public let voice: Int
    }

    private struct Tracker {
        var centers = [[Float]]()
        func normalized(_ x: [Float]) -> [Float]? {
            let norm = sqrt(x.reduce(0) { $0 + $1 * $1 })
            guard norm.isFinite, norm > 0.0001 else { return nil }
            return x.map { $0 / norm }
        }
        mutating func assign(_ raw: [Float], excluding used: Set<Int>) -> Int? {
            guard let vector = normalized(raw) else { return nil }
            let available = centers.indices.filter { !used.contains($0) }
            var best: Int?
            var score: Float = 0.46
            for i in available {
                let cosine = zip(vector, centers[i]).reduce(Float.zero) { $0 + $1.0 * $1.1 }
                if cosine > score { score = cosine; best = i }
            }
            if let best {
                centers[best] = normalized(zip(centers[best],vector).map { 3 * $0 + $1 }) ?? vector
                return best
            }
            guard centers.count < 4 else { return nil }
            centers.append(vector)
            return centers.count - 1
        }
    }

    public static func analyze(_ media: URL, ffmpeg: URL, root: URL = folder, cancelled: () -> Bool = { false }) throws -> [Turn] {
        guard files().allSatisfy({ valid(root.appendingPathComponent($0.0),$0.1) }) else { throw CocoaError(.fileReadCorruptFile) }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        let segmentation = try MLModel(contentsOf: root.appendingPathComponent("pyannote_segmentation.mlmodelc"), configuration: config)
        let embedding = try MLModel(contentsOf: root.appendingPathComponent("wespeaker_v2.mlmodelc"), configuration: config)
        let task = Process()
        let pipe = Pipe()
        task.executableURL = ffmpeg
        task.arguments = ["-nostdin","-v","error","-i",media.path,"-vn","-ac","1","-ar","16000","-f","f32le","pipe:1"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        defer { if task.isRunning { task.terminate() } }
        var tracker = Tracker()
        var turns = [Turn]()
        var offset = 0.0
        while true {
            try Task.checkCancellation()
            if cancelled() { throw CancellationError() }
            let block = pipe.fileHandleForReading.readData(ofLength: 640000)
            if block.isEmpty { break }
            let duration = Double(block.count) / 64000
            try autoreleasepool {
                let audio = try MLMultiArray(shape: [1,1,160000], dataType: .float32)
                let waveform = try MLMultiArray(shape: [3,160000], dataType: .float32)
                let mask = try MLMultiArray(shape: [3,589], dataType: .float32)
                memset(audio.dataPointer,0,640000)
                block.copyBytes(to: audio.dataPointer.assumingMemoryBound(to: UInt8.self), count: block.count)
                for i in 0..<3 { memcpy(waveform.dataPointer.advanced(by: 640000*i),audio.dataPointer,640000) }
                let prediction = try segmentation.prediction(from: MLDictionaryFeatureProvider(dictionary:["audio":audio]))
                guard let logits = prediction.featureValue(for:"segments")?.multiArrayValue, logits.count == 589*7 else { throw CocoaError(.fileReadCorruptFile) }
                var labels = [Int]()
                var counts = [0,0,0]
                for f in 0..<589 {
                    let cls = (0..<7).max { logits[f*7+$0].floatValue < logits[f*7+$1].floatValue }!
                    let speaker = cls >= 1 && cls <= 3 && Double(f)*10/589 < duration ? cls-1 : -1
                    labels.append(speaker)
                    if speaker >= 0 { counts[speaker] += 1 }
                    for i in 0..<3 { mask[i*589+f] = i == speaker ? 1 : 0 }
                }
                guard counts.max()! >= 32 else { return }
                let result = try embedding.prediction(from: MLDictionaryFeatureProvider(dictionary:["waveform":waveform,"mask":mask]))
                guard let vectors = result.featureValue(for:"embedding")?.multiArrayValue, vectors.count == 768 else { throw CocoaError(.fileReadCorruptFile) }
                var ids = [Int:Int]()
                for i in counts.indices.sorted(by: { counts[$0] > counts[$1] }) where counts[i] >= 32 {
                    ids[i] = tracker.assign((0..<256).map { vectors[i*256+$0].floatValue }, excluding:Set(ids.values))
                }
                appendObservedTurns(labels.map { ids[$0] }, offset: offset, duration: duration, into: &turns)
            }
            offset += duration
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
        return turns
    }
}
#endif

#if os(macOS)
extension Conversation {
    @TaskLocal static var current = [Turn]()

    /// Coalesce adjacent cells, never across a cell that the segmenter left
    /// silent/overlapping or whose anonymous role could not be established.
    /// Keep the same model grid and end clamp as the extraction loop.
    static func appendObservedTurns(_ roles: [Int?], offset: Double, duration: Double, into turns: inout [Turn]) {
        var mayContinue = true
        for (frame, role) in roles.enumerated() {
            let start = offset + Double(frame) * 10 / 589
            let end = min(offset + duration, start + 10.0 / 589)
            guard let role, role >= 0, end > start else {
                mayContinue = false
                continue
            }
            // Across blocks, only floating-point rounding of a shared
            // boundary is allowed; a missing model cell is about 17 ms.
            if mayContinue, let last = turns.last, last.voice == role,
               abs(start - last.end) <= 1e-9 {
                turns[turns.count - 1].end = end
            } else {
                turns.append(Turn(start: start, end: end, voice: role))
            }
            mayContinue = true
        }
    }

    /// Only label a cue when one speaker dominates. Never guess overlaps.
    static func speaker(_ turns: [Turn], from start: Double, to end: Double) -> Int? {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
        var low = 0, high = turns.count
        while low < high {
            let mid = (low + high) / 2
            if turns[mid].end <= start { low = mid + 1 } else { high = mid }
        }
        var scores = [Int:Double]()
        for turn in turns.dropFirst(low) {
            if turn.start >= end { break }
            guard turn.voice >= 0, turn.start.isFinite, turn.end.isFinite, turn.end > turn.start else { continue }
            let overlap = min(end, turn.end) - max(start, turn.start)
            if overlap > 0 { scores[turn.voice, default: 0] += overlap }
        }
        // Dominance among known fragments is not sufficient if those
        // fragments cover only a sliver of the complete cue.
        let duration = end - start
        guard let best = scores.max(by: { $0.value < $1.value }),
              best.value >= min(0.22, duration * 0.5),
              best.value >= duration * 0.25,
              best.value >= scores.values.reduce(0, +) * 0.7 else { return nil }
        return best.key
    }

    static func scan(_ url: URL, ffmpeg: URL, control: @escaping @Sendable () -> Bool) async throws -> [Turn] {
        let worker = Task.detached(priority: .utility) {
            try analyze(url, ffmpeg: ffmpeg, cancelled: control)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    static func save(_ turns: [Turn], beside srt: URL) throws {
        guard Set(turns.lazy.map(\.voice).filter { $0 >= 0 }).count > 1 else { return }
        let url = SubtitleDocument.sidecarURL(forTranslatedSubtitle:srt)
        let original = try Data(contentsOf:url)
        guard let doc = SubtitleDocument.decode(original) else { return }
        var cues = doc.cues
        for index in cues.indices {
            let cue = cues[index]
            cues[index].voice = speaker(turns,from:cue.start,to:cue.end)
        }
        let annotated = SubtitleDocument(targetLanguage:doc.targetLanguage,style:doc.style,cues:cues,lyricsReference:doc.lyricsReference)
        guard try Data(contentsOf:url) == original else { return }
        try annotated.encodedData().write(to:url,options:.atomic)
    }
}
#endif
