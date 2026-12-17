import AVFoundation
import CoreImage
import MediaToolbox
import MoongateRemoteCore
import SwiftUI

/// What the upright player's background is made of (`Ambience`): the
/// colours of the frame on screen, taken every few seconds, the cover's
/// until the first frame, and how loud the sound is now.
@MainActor
@Observable
final class PlayerAmbience {
    /// `Ambience.side`² colours, top row first; nil until a cover or a frame gave some.
    private(set) var palette: [Ambience.RGB]?
    @ObservationIgnored private var previous: [Ambience.RGB]?
    @ObservationIgnored private var changedAt = Date.distantPast
    @ObservationIgnored private var hasPictureColours = false
    @ObservationIgnored let level = SoundLevel()
    @ObservationIgnored private var output: AVPlayerItemVideoOutput?
    @ObservationIgnored private weak var item: AVPlayerItem?
    @ObservationIgnored private var tapTask: Task<Void, Never>?

    nonisolated private static let context = CIContext(options: [.cacheIntermediates: false])

    /// The colours at `date`, easing from the last ones to the new.
    func colours(at date: Date) -> [Ambience.RGB]? {
        guard let palette else { return nil }
        guard let previous else { return palette }
        return Ambience.blend(previous, palette, elapsed: date.timeIntervalSince(changedAt))
    }

    /// A new item: frames come from it, and its sound is listened to.
    func attach(to item: AVPlayerItem) {
        if let output, let old = self.item { old.remove(output) }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(output)
        self.output = output
        self.item = item
        level.reset()
        tapTask?.cancel()
        let level = level
        tapTask = Task { [weak self] in
            guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first,
                  let mix = SoundLevel.mix(listeningTo: track, level: level)
            else { return }
            guard !Task.isCancelled, self?.item === item else { return }
            item.audioMix = mix
        }
    }

    func detach() {
        tapTask?.cancel()
        if let output, let item { item.remove(output) }
        output = nil
    }

    /// The colours of the frame on screen now; nothing when there is no new one.
    func sample() async {
        guard let output, let item, item.status == .readyToPlay,
              let buffer = output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil)
        else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        guard let grid = await Task.detached(priority: .utility, operation: { Self.grid(of: image) }).value else { return }
        hasPictureColours = true
        show(grid)
    }

    /// Another video takes this one's place on screen, from 接着看: it
    /// starts from the colours on screen now and eases to its own as they
    /// come. From black, the whole page went dark for most of a second.
    func continueFrom(_ other: PlayerAmbience) {
        guard palette == nil, let colours = other.colours(at: Date()) else { return }
        palette = colours
        previous = nil
    }

    /// Until a frame gives colours, the cover's.
    func useCover(_ cover: UIImage) async {
        guard !hasPictureColours, let cg = cover.cgImage else { return }
        let image = CIImage(cgImage: cg)
        guard let grid = await Task.detached(priority: .utility, operation: { Self.grid(of: image) }).value,
              !hasPictureColours
        else { return }
        show(grid)
    }

    private func show(_ grid: [Ambience.RGB]) {
        let shaped = grid.map(Ambience.shaped)
        let now = Date()
        // The first time, from the black the player opens on.
        previous = colours(at: now) ?? shaped.map { _ in Ambience.RGB(r: 0, g: 0, b: 0) }
        changedAt = now
        palette = shaped
    }

    /// The picture made small with care, then averaged cell by cell.
    nonisolated private static func grid(of image: CIImage) -> [Ambience.RGB]? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, extent.width.isFinite, extent.height.isFinite else { return nil }
        let size = 24
        let scale = Double(size) / extent.height
        let small = image
            .applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scale,
                kCIInputAspectRatioKey: extent.height / extent.width,
            ])
        let bounds = CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(size), height: CGFloat(size))
        var bitmap = [UInt8](repeating: 0, count: size * size * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        bitmap.withUnsafeMutableBytes { bytes in
            context.render(small, toBitmap: bytes.baseAddress!, rowBytes: size * 4, bounds: bounds, format: .RGBA8, colorSpace: space)
        }
        return Ambience.grid(rgba: bitmap, width: size, height: size)
    }
}

/// How loud the video's sound is now, 0…1, measured as it plays by a tap
/// that only reads the samples: the sound itself is never changed.
final class SoundLevel: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    private var updated = Date.distantPast
    fileprivate var readsFloats = false

    /// Now, with the fall since the last buffer applied.
    var current: Double {
        lock.withLock { Ambience.envelope(previous: value, input: 0, elapsed: Date().timeIntervalSince(updated) - 0.05) }
    }

    func reset() {
        lock.withLock {
            heard = false
            value = 0
            updated = .distantPast
        }
    }

    private var heard = false

    fileprivate func push(rms: Double) {
        let loudness = Ambience.loudness(rms: rms)
        let now = Date()
        if !heard, loudness > 0 {
            heard = true
            PlaybackLog.note("背景：听到声音了")
        }
        lock.withLock {
            value = Ambience.envelope(previous: value, input: loudness, elapsed: now.timeIntervalSince(updated))
            updated = now
        }
    }

    /// An audio mix whose tap reports each buffer's loudness to `level`;
    /// nil when the tap cannot be made, and the sound plays as before.
    static func mix(listeningTo track: AVAssetTrack, level: SoundLevel) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(level).toOpaque(),
            init: { _, clientInfo, storage in storage.pointee = clientInfo },
            finalize: { tap in
                Unmanaged<SoundLevel>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let level = Unmanaged<SoundLevel>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let description = format.pointee
                level.readsFloats = description.mFormatID == kAudioFormatLinearPCM
                    && description.mFormatFlags & kAudioFormatFlagIsFloat != 0
                    && description.mBitsPerChannel == 32
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut) == noErr else { return }
                let level = Unmanaged<SoundLevel>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                guard level.readsFloats else { return }
                var sum = 0.0
                var count = 0
                for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                    guard let data = buffer.mData else { continue }
                    let samples = data.assumingMemoryBound(to: Float.self)
                    let n = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                    for i in 0..<n {
                        let s = Double(samples[i])
                        sum += s * s
                    }
                    count += n
                }
                if count > 0 { level.push(rms: (sum / Double(count)).squareRoot()) }
            }
        )
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr,
              let tap
        else {
            Unmanaged<SoundLevel>.fromOpaque(callbacks.clientInfo!).release()
            return nil
        }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }
}

/// The background behind the upright player: the picture's colours in a
/// mesh that flows slowly and swells a little with the sound, under a
/// darkening that keeps the text above it readable. Still with Reduce
/// Motion, in Low Power Mode and while the app is in the background.
struct AmbientBackdrop: View {
    let ambience: PlayerAmbience
    let isPlaying: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let still = reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled || scenePhase != .active
        ZStack {
            if still {
                if let palette = ambience.palette { mesh(palette, at: 0, swing: 0, swell: 0) }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    if let colours = ambience.colours(at: context.date) {
                        mesh(
                            colours, at: context.date.timeIntervalSinceReferenceDate, swing: 0.14,
                            swell: isPlaying ? ambience.level.current : 0
                        )
                    }
                }
            }
        }
        .overlay {
            LinearGradient(
                colors: [.black.opacity(0.15), .black.opacity(contrast == .increased ? 0.85 : 0.6)],
                startPoint: .top, endPoint: .bottom
            )
        }
    }

    private func mesh(_ colours: [Ambience.RGB], at time: Double, swing: Double, swell: Double) -> some View {
        MeshGradient(
            width: Ambience.side,
            height: Ambience.side,
            points: Ambience.meshPoints(at: time, swing: swing).map { SIMD2(Float($0.x), Float($0.y)) },
            colors: colours.map { Color(red: $0.r, green: $0.g, blue: $0.b) }
        )
        // Small on purpose: a hint of the sound, never a flash.
        .scaleEffect(1 + 0.03 * swell)
        .brightness(0.025 * swell)
    }
}
