import AVFoundation
import AppKit
import CoreImage
import ImageIO
import MoongateCore
import SwiftUI

/// The large picture at the top of the home page and of a video's page: a
/// frame from the middle of the downloaded video, not the site's cover,
/// which is small (640 px) and often carries its own large title.
/// Until the frame is there, the cover shows blurred across the whole area
/// rather than black. A portrait frame stands whole on a blurred copy of
/// itself. Without a frame the cover stands in at its own size, sharp, on
/// its blurred copy, never stretched to the window.
struct HeroPicture: View {
    let coverURL: URL?
    let videoFileURL: URL?
    /// Kept clear at the bottom for the title and the buttons, so a cover
    /// shown at its own size sits above them.
    var bottomInset: CGFloat = 0
    /// The home page's silent video over the picture, when it plays.
    var preview: HeroVideoPreview? = nil
    @State private var frame: HeroFrame?
    @State private var failed = false
    @State private var cover: HeroCover?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var coverRequest: ThumbnailCoverRequest {
        ThumbnailCoverRequest(remoteURL: coverURL, videoFileURL: videoFileURL)
    }

    var body: some View {
        GeometryReader { area in
            let width = HeroFrameLoader.pixelWidth(points: area.size.width, scale: displayScale)
            HeroPictureLayers(
                frame: frame,
                // A cover already blurred for this video shows at once, so
                // turning the home page's picture never flashes black.
                cover: cover ?? coverRequest.memoryKey.flatMap { HeroCoverCache.shared.cover(for: $0) },
                showsCover: failed,
                bottomInset: bottomInset,
                preview: preview
            )
            .frame(width: area.size.width, height: area.size.height)
            .task(id: HeroFrameRequest(videoFileURL: videoFileURL, pixelWidth: width)) {
                await load(width: width)
            }
        }
        .clipped()
        .task(id: coverRequest) { await loadCover() }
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

    /// The grid's cover (already in memory when a card showed it), and a
    /// blurred copy of it made once and kept.
    private func loadCover() async {
        let request = coverRequest
        guard let key = request.memoryKey else { return }
        if let kept = HeroCoverCache.shared.cover(for: key) {
            cover = kept
            return
        }
        let image: NSImage
        if let cached = ThumbnailImageCache.shared.image(for: key) {
            image = cached
        } else {
            guard let decoded = try? await ThumbnailImageLoader.loadCover(request), !Task.isCancelled else { return }
            ThumbnailImageCache.shared.insert(decoded.image, for: key)
            image = decoded.image
        }
        let backdrop = await HeroBackdrop.blurred(image)
        guard !Task.isCancelled else { return }
        let loaded = HeroCover(image: image, backdrop: backdrop)
        HeroCoverCache.shared.insert(loaded, for: key)
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { cover = loaded }
    }
}

/// What the large picture draws from what has loaded so far; on its own so
/// each state can be drawn in a test. Every image sits in an overlay of the
/// area, so a filled one never makes the area larger than it is.
struct HeroPictureLayers: View {
    let frame: HeroFrame?
    let cover: HeroCover?
    /// No frame could be read: the cover stands in, at its own size.
    let showsCover: Bool
    var bottomInset: CGFloat = 0
    var preview: HeroVideoPreview? = nil

    var body: some View {
        Color.black
            .overlay {
                if let backdrop {
                    Image(nsImage: backdrop)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .opacity(HeroBackdrop.opacity)
                }
            }
            .overlay {
                if let frame {
                    if frame.isPortrait {
                        // Whole, on the blurred copy of itself, not cut to a strip.
                        Image(nsImage: frame.image).resizable().scaledToFit()
                    } else {
                        Image(nsImage: frame.image).resizable().scaledToFill()
                    }
                } else if showsCover, let cover {
                    naturalCover(cover.image)
                }
            }
            .overlay {
                // Over a wide frame only: a portrait one is shown whole.
                if let preview, let frame, !frame.isPortrait {
                    HeroVideoLayer(preview: preview)
                }
            }
    }

    /// A portrait frame's own blurred copy; otherwise the cover's, which is
    /// what shows while the frame loads.
    private var backdrop: NSImage? {
        if let frame, frame.isPortrait { return frame.backdrop ?? cover?.backdrop }
        return cover?.backdrop
    }

    /// The cover no larger than its own pixels, so a 640 px picture is never
    /// blown up to the window; centred above the room kept for the words.
    private func naturalCover(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(maxWidth: image.size.width, maxHeight: image.size.height)
            .clipShape(.rect(cornerRadius: Radius.cover, style: .continuous))
            .shadow(color: .black.opacity(0.45), radius: 24, y: 8)
            .padding(.horizontal, Layout.contentInset * 2)
            .padding(.top, Layout.contentInset)
            .padding(.bottom, bottomInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct HeroFrameRequest: Hashable {
    let videoFileURL: URL?
    let pixelWidth: Int
}

/// A decoded large picture. `backdrop`: a portrait frame's blurred copy.
struct HeroFrame: @unchecked Sendable {
    let image: NSImage
    let isPortrait: Bool
    var backdrop: NSImage? = nil
}

/// A video's cover and its blurred copy.
struct HeroCover {
    let image: NSImage
    let backdrop: NSImage?
}

/// Blurred covers made for the large picture, so turning the home page's
/// picture back and forth does not blur the same cover again. A few dozen
/// small images at most.
@MainActor
final class HeroCoverCache {
    static let shared = HeroCoverCache()
    private let covers: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.countLimit = 24
        return cache
    }()

    private final class Box {
        let cover: HeroCover
        init(_ cover: HeroCover) { self.cover = cover }
    }

    func cover(for url: URL) -> HeroCover? { covers.object(forKey: url as NSURL)?.cover }
    func insert(_ cover: HeroCover, for url: URL) { covers.setObject(Box(cover), forKey: url as NSURL) }
}

/// The soft copy of a picture behind the large picture. It is made tiny and
/// drawn many times larger, which does most of the blurring, so it costs
/// next to nothing and is made once per picture, off the main thread.
enum HeroBackdrop {
    /// The long side of the blurred copy, in pixels.
    static let pixelSize: CGFloat = 96
    /// How much of it shows over black: quieter than the picture itself.
    static let opacity: Double = 0.65
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func blurred(_ image: CGImage) -> CGImage? {
        let input = CIImage(cgImage: image)
        let long = max(input.extent.width, input.extent.height)
        guard long > 0 else { return nil }
        let scale = min(1, pixelSize / long)
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = small.extent.integral
        let blurred = small.clampedToExtent()
            .applyingGaussianBlur(sigma: 4)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.15])
            .cropped(to: extent)
        return context.createCGImage(blurred, from: extent)
    }

    @MainActor
    static func blurred(_ image: NSImage) async -> NSImage? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let source = ThumbnailCGImage(cgImage)
        let result = await Task.detached(priority: .utility) { () -> ThumbnailCGImage? in
            HeroBackdrop.blurred(source.image).map(ThumbnailCGImage.init)
        }.value
        return result.map { NSImage(cgImage: $0.image, size: .zero) }
    }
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
        return await frame(image)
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
        return await frame(image)
    }

    /// A portrait frame also gets its blurred copy, to stand on.
    private static func frame(_ image: ThumbnailCGImage) async -> HeroFrame {
        let isPortrait = image.image.height > image.image.width
        var backdrop: ThumbnailCGImage?
        if isPortrait {
            backdrop = await Task.detached(priority: .utility) {
                HeroBackdrop.blurred(image.image).map(ThumbnailCGImage.init)
            }.value
        }
        return HeroFrame(
            image: NSImage(cgImage: image.image, size: .zero),
            isPortrait: isPortrait,
            backdrop: backdrop.map { NSImage(cgImage: $0.image, size: .zero) }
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
