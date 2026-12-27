import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

// Host-side synthetic fixture only; not a member of any app or UI-test target.
private enum FixtureError: Error { case setup, encode, end, unexpectedMedia }
private let width = 320, height = 180
/// `transcript` as a second argument: a longer clip with a bilingual
/// transcript, for the tests of reading along.
private let withTranscript = CommandLine.arguments.dropFirst(2).first == "transcript"
private let fps: Int32 = withTranscript ? 8 : 24
private let duration = withTranscript ? 180 : 59
private let epoch: Double = 1_735_689_600

private struct KeptVideo: Encodable {
    struct File: Encodable {
        enum Role: String, Encodable { case original }
        struct Track: Encodable {
            enum Codec: String, Encodable { case h264 }
            let codec = Codec.h264
            let width: Int
            let height: Int
        }
        let id = "moongate-ci-original"
        let name = "fixture.mp4"
        let role = Role.original
        let size: Int64
        let container = "mp4"
        let video: Track
    }
    struct Item: Encodable {
        enum State: String, Encodable { case ready }
        let id = "moongate-ci-local-clip"
        let title = "Moongate CI Local Clip"
        let addedAt = epoch
        let updatedAt = epoch
        let isPinned = false
        let tags: [String] = []
        let duration: Double
        let state = State.ready
        let files: [File]
        struct SubtitleTrack: Encodable { let originalLanguage: String?; let targetLanguage: String? }
        let subtitleTracks: [SubtitleTrack] = withTranscript ? [.init(originalLanguage: "en", targetLanguage: "zh-Hans")] : []
        let hasScreenText = false
    }
    struct Subtitles: Encodable {
        struct Cue: Encodable { let start: Double; let end: Double; let original: String; let translation: String }
        let originalLanguage = "en"
        let targetLanguage = "zh-Hans"
        let cues: [Cue]
    }
    let item: Item
    let file: File
    let subtitles: Subtitles?
    let fileName = "fixture.mp4"
    let savedAt = epoch // RemoteJSON uses secondsSince1970.
}

/// A cue every two seconds, each numbered, every sixth long enough to wrap.
private func numberedCues() -> KeptVideo.Subtitles {
    .init(cues: (0..<duration / 2).map { index in
        let long = index % 6 == 5
        return .init(
            start: Double(index * 2), end: Double(index * 2) + 1.8,
            original: "Line \(index)" + (long ? " goes on for a good while so that it has to wrap over several lines of the page" : " of the clip"),
            translation: "第 \(index) 句" + (long ? "，这一句特意写得很长，好让它在竖屏的字幕稿里折成好几行来检查位置" : "字幕")
        )
    })
}

private func bars(_ order: [Int]) throws -> CVPixelBuffer {
    var result: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: String]] as CFDictionary
    guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                              attributes, &result) == kCVReturnSuccess,
          let buffer = result, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
        throw FixtureError.setup
    }
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw FixtureError.setup }
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    for y in 0..<height {
        for x in 0..<width {
            let i = y * stride + 4 * x, channel = order[min(2, x * 3 / width)]
            bytes[i] = channel == 2 ? 240 : 24
            bytes[i + 1] = channel == 1 ? 240 : 24
            bytes[i + 2] = channel == 0 ? 240 : 24
            bytes[i + 3] = 255
        }
    }
    return buffer
}

private func generate(in output: URL) throws {
    let movie = output.appendingPathComponent("fixture.mp4")
    let record = output.appendingPathComponent("download.json")
    let fm = FileManager.default
    guard !fm.fileExists(atPath: movie.path), !fm.fileExists(atPath: record.path) else {
        throw FixtureError.setup
    }
    let writer = try AVAssetWriter(outputURL: movie, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: Int(fps)],
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    let early = try bars([0, 1, 2])
    let middle = try bars([2, 0, 1])
    let late = try bars([1, 2, 0])
    guard writer.canAdd(input) else { throw FixtureError.setup }
    writer.add(input)
    guard writer.startWriting() else { throw FixtureError.encode }
    writer.startSession(atSourceTime: .zero)
    let frameCount = duration * Int(fps)
    let deadline = ProcessInfo.processInfo.systemUptime + 40
    for frame in 0..<frameCount {
        while writer.status == .writing, !input.isReadyForMoreMediaData,
              ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        // Pause at 2–9 seconds, then each +10 lands well inside its own phase.
        let second = Double(frame) / Double(fps)
        let picture = second < 10.5 ? early : second < 20.5 ? middle : late
        guard writer.status == .writing, ProcessInfo.processInfo.systemUptime < deadline,
              adaptor.append(picture, withPresentationTime: CMTime(value: Int64(frame), timescale: fps)) else {
            writer.cancelWriting()
            throw FixtureError.encode
        }
    }
    writer.endSession(atSourceTime: CMTime(value: Int64(frameCount), timescale: fps))
    input.markAsFinished()
    let finished = DispatchSemaphore(value: 0)
    writer.finishWriting { finished.signal() }
    guard finished.wait(timeout: .now() + 10) == .success, writer.status == .completed else {
        throw FixtureError.end
    }
    let asset = AVURLAsset(url: movie)
    let size = try movie.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard size > 0, size < 10_000_000,
          abs(asset.duration.seconds - Double(duration)) < 0.08,
          asset.tracks(withMediaType: .audio).isEmpty,
          let track = asset.tracks(withMediaType: .video).first,
          track.naturalSize.width == CGFloat(width), track.naturalSize.height == CGFloat(height) else {
        throw FixtureError.unexpectedMedia
    }
    let file = KeptVideo.File(size: Int64(size), video: .init(width: width, height: height))
    let item = KeptVideo.Item(duration: Double(duration), files: [file])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(KeptVideo(item: item, file: file, subtitles: withTranscript ? numberedCues() : nil)).write(to: record, options: .withoutOverwriting)
}

do {
    guard CommandLine.arguments.count == (withTranscript ? 3 : 2) else { throw FixtureError.setup }
    try generate(in: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
} catch {
    FileHandle.standardError.write(Data("Could not generate the bounded synthetic playback clip: \(error)\n".utf8))
    exit(1)
}
