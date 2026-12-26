import AVFoundation
import CoreGraphics
import Observation

/// Small pictures of an open file for the scrubber's preview. One is made at
/// a time and only the newest place waits, so a fast pointer never queues
/// work; the last picture stays until the next one is ready.
@MainActor
@Observable
final class PlayerPreviewFrames {
    typealias Maker = @Sendable (Double) async -> CGImage?

    /// Pictures this far apart are told apart; closer places share one.
    static let step = 0.5
    static let kept = 160
    /// Pixels: sharp at the largest preview on a Retina screen.
    private static let maximumSize = CGSize(width: 720, height: 720)

    private(set) var image: CGImage?
    /// This file gives no pictures: the preview shows only the words.
    private(set) var isUnavailable = false
    @ObservationIgnored private let make: Maker
    @ObservationIgnored private var made: [Int: CGImage] = [:]
    @ObservationIgnored private var order: [Int] = []
    @ObservationIgnored private var wanted: Int?
    @ObservationIgnored private var isWorking = false
    @ObservationIgnored private var isShowing = false

    init(make: @escaping Maker) { self.make = make }

    convenience init(url: URL) {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = Self.maximumSize
        let tolerance = CMTime(seconds: Self.step / 2, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let source = Source(generator: generator)
        self.init { await source.image(at: $0) }
    }

    func show(_ seconds: Double) {
        guard !isUnavailable, seconds.isFinite, seconds >= 0 else { return }
        isShowing = true
        let key = Int((seconds / Self.step).rounded(.down))
        if let ready = made[key] {
            wanted = nil
            image = ready
            return
        }
        wanted = key
        work()
    }

    /// The pointer left: the next preview does not begin with an old picture.
    func hide() {
        isShowing = false
        wanted = nil
        image = nil
    }

    private func work() {
        guard !isWorking, let key = wanted else { return }
        wanted = nil
        isWorking = true
        Task {
            let picture = await make(Double(key) * Self.step)
            isWorking = false
            if let picture {
                keep(picture, key)
                if isShowing { image = picture }
            } else if made.isEmpty {
                isUnavailable = true
                wanted = nil
                return
            }
            work()
        }
    }

    private func keep(_ picture: CGImage, _ key: Int) {
        made[key] = picture
        order.append(key)
        if order.count > Self.kept { made[order.removeFirst()] = nil }
    }

    private actor Source {
        let generator: AVAssetImageGenerator
        init(generator: AVAssetImageGenerator) { self.generator = generator }

        func image(at seconds: Double) async -> CGImage? {
            try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        }
    }
}
