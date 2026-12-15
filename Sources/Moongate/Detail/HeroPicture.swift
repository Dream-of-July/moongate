import AVFoundation
import AppKit
import ImageIO
import MoongateCore
import SwiftUI

/// The large picture at the top of the home page and of a video's page: a
/// frame from the middle of the downloaded video, not the site's cover,
/// which is small (640 px) and often carries its own large title. Until the
/// frame is there the area stays black; without a frame the cover stands in.
struct HeroPicture: View {
    let coverURL: URL?
    let videoFileURL: URL?
    @State private var frame: HeroFrame?
    @State private var failed = false
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { area in
            let width = HeroFrameLoader.pixelWidth(points: area.size.width, scale: displayScale)
            Color.black
                .overlay { picture }
                .task(id: HeroFrameRequest(videoFileURL: videoFileURL, pixelWidth: width)) {
                    await load(width: width)
                }
        }
        .clipped()
    }

    @ViewBuilder
    private var picture: some View {
        if let frame {
            if frame.isPortrait {
                // A portrait video is shown whole, on black, rather than cut to a strip.
                Image(nsImage: frame.image).resizable().scaledToFit()
            } else {
                Image(nsImage: frame.image).resizable().scaledToFill()
            }
        } else if failed {
            VideoThumbnail(
                url: coverURL, cornerRadius: 0, placeholderFont: .largeTitle,
                videoFileURL: videoFileURL, showsProgressWhileLoading: false
            )
        }
    }

    private func load(width: Int) async {
        guard let videoFileURL else {
            failed = true
            return
        }
        do {
            let loaded = try await HeroFrameLoader.load(videoFileURL, pixelWidth: width)
            try Task.checkCancellation()
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                frame = loaded
                failed = false
            }
        } catch is CancellationError {
            return
        } catch {
            if frame == nil { failed = true }
        }
    }
}

private struct HeroFrameRequest: Hashable {
    let videoFileURL: URL?
    let pixelWidth: Int
}

/// A decoded large picture.
struct HeroFrame: @unchecked Sendable {
    let image: NSImage
    let isPortrait: Bool
}

/// Takes and keeps the large pictures. The system decoder reads H.264 and
/// H.265; AV1 and VP9 go through ffmpeg, as the on-screen text step does.
/// Each picture is kept on disk with the covers, at one of a few widths.
enum HeroFrameLoader {
    /// The widths a picture is made at, so a window resized by a few points
    /// finds the one already made. 3840 is the most a screen needs.
    static let widths = [1280, 1920, 2560, 3840]

    static func pixelWidth(points: CGFloat, scale: CGFloat) -> Int {
        let needed = Int((points * max(scale, 1)).rounded(.up))
        return widths.first { $0 >= needed } ?? widths[widths.count - 1]
    }

    /// The middle of the video: past intros and logos, before the credits.
    static func frameTime(forDuration seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return seconds / 2
    }

    static func load(
        _ fileURL: URL,
        pixelWidth: Int,
        diskCache: CoverDiskCache = .shared,
        limiter: CoverWorkLimiter = .frames
    ) async throws -> HeroFrame {
        let modifiedAt = try await Task.detached(priority: .utility) {
            let values = try fileURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values.isRegularFile == true else { throw CocoaError(.fileNoSuchFile) }
            return values.contentModificationDate ?? .distantPast
        }.value
        let key = CoverCacheKey.heroFrame(fileURL: fileURL, modifiedAt: modifiedAt, pixelWidth: pixelWidth)
        if let data = await diskCache.data(for: key), let frame = await decode(data) { return frame }
        guard !FailedFrames.shared.contains(key) else { throw CocoaError(.fileReadCorruptFile) }

        let image: ThumbnailCGImage
        do {
            image = try await limiter.run {
                if let frame = try? await systemFrame(fileURL, pixelWidth: pixelWidth) {
                    return ThumbnailCGImage(frame)
                }
                try Task.checkCancellation()
                guard let ffmpeg = ComponentLocator.standard.locate(.ffmpeg) else { throw FrameError.noFFmpeg }
                guard let frame = await ffmpegFrame(fileURL, ffmpeg: ffmpeg, pixelWidth: pixelWidth) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return ThumbnailCGImage(frame)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if remembersFailure(error) { FailedFrames.shared.insert(key) }
            throw error
        }
        let encoded = await Task.detached(priority: .utility) {
            CoverImageCodec.encode(image.image, quality: 0.85)
        }.value
        if let encoded { await diskCache.store(encoded, for: key) }
        return HeroFrame(
            image: NSImage(cgImage: image.image, size: .zero),
            isPortrait: image.image.height > image.image.width
        )
    }

    private static func decode(_ data: Data) async -> HeroFrame? {
        let image = await Task.detached(priority: .utility) { () -> ThumbnailCGImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [
                      kCGImageSourceShouldCacheImmediately: true,
                  ] as CFDictionary) else { return nil }
            return ThumbnailCGImage(image)
        }.value
        guard let image else { return nil }
        return HeroFrame(
            image: NSImage(cgImage: image.image, size: .zero),
            isPortrait: image.image.height > image.image.width
        )
    }

    private static func systemFrame(_ fileURL: URL, pixelWidth: Int) async throws -> CGImage {
        let asset = AVURLAsset(url: fileURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.isDecodable) else { throw CocoaError(.fileReadCorruptFile) }
        let duration = try await asset.load(.duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pixelWidth, height: pixelWidth)
        // A nearby keyframe is as good a picture and much quicker to decode.
        let tolerance = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let time = CMTime(seconds: frameTime(forDuration: duration.seconds), preferredTimescale: 600)
        try Task.checkCancellation()
        return try await generator.image(at: time).image
    }

    enum FrameError: Error {
        /// ffmpeg is not installed yet: the cover stands in for now.
        case noFFmpeg
    }

    /// A file that cannot be decoded fails the same way every time, so it is
    /// not tried again this session. Missing ffmpeg is not the file's fault:
    /// once the components are installed the picture is tried again.
    static func remembersFailure(_ error: Error) -> Bool {
        if case FrameError.noFFmpeg? = error as? FrameError { return false }
        return true
    }

    /// For a picture the system cannot decode.
    private static func ffmpegFrame(_ fileURL: URL, ffmpeg: ComponentLocator.Location, pixelWidth: Int) async -> CGImage? {
        let duration = (try? await AVURLAsset(url: fileURL).load(.duration).seconds) ?? 0
        let outcome = try? await ProcessRunner().run(
            ProcessSpec(
                executable: URL(fileURLWithPath: ffmpeg.path),
                arguments: ffmpegArguments(fileURL, at: frameTime(forDuration: duration), pixelWidth: pixelWidth)
            ),
            options: ProcessRunOptions(lineStreams: [], collectStdout: true, timeout: 30, stopPolicy: .killTree)
        )
        guard let data = outcome?.stdout, !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// One frame as a JPEG on stdout, its long side at most `pixelWidth`.
    static func ffmpegArguments(_ fileURL: URL, at seconds: Double, pixelWidth: Int) -> [String] {
        [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-ss", String(format: "%.3f", max(0, seconds)),
            "-i", fileURL.standardizedFileURL.path,
            "-map", "0:v:0", "-frames:v", "1",
            "-vf", "scale=w='if(gte(iw,ih),min(\(pixelWidth),iw),-2)':h='if(gte(iw,ih),-2,min(\(pixelWidth),ih))'",
            "-f", "image2pipe", "-c:v", "mjpeg", "-q:v", "3", "-",
        ]
    }
}
