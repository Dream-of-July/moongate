import AVFoundation
import CoreGraphics
import Observation

/// Small pictures of an open file for the scrubber's preview. One is made at
/// a time and only the newest place waits, so a fast pointer never queues
/// work; the last picture stays until the next one is ready. A place without
/// a picture shows the words alone, and the next place is tried again.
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
    /// No picture at this place: the preview shows only the words, until a
    /// picture is made again.
    private(set) var isUnavailable = false
    /// This many places without one picture: the file gives none.
    private static let triesWithoutPicture = 3
    @ObservationIgnored private let make: Maker
    @ObservationIgnored private var made: [Int: CGImage] = [:]
    @ObservationIgnored private var order: [Int] = []
    @ObservationIgnored private(set) var failed: Set<Int> = []
    /// The place under the pointer; nil while no preview shows.
    @ObservationIgnored private var current: Int?
    @ObservationIgnored private var wanted: Int?
    @ObservationIgnored private var isWorking = false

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
        guard seconds.isFinite, seconds >= 0 else { return }
        let key = Int((seconds / Self.step).rounded(.down))
        current = key
        wanted = nil
        if let ready = made[key] {
            present(ready)
        } else if failed.contains(key) || (made.isEmpty && failed.count >= Self.triesWithoutPicture) {
            present(nil)
        } else {
            wanted = key
            work()
        }
    }

    /// The pointer left: the next preview does not begin with an old picture.
    func hide() {
        current = nil
        wanted = nil
        image = nil
    }

    private func present(_ picture: CGImage?) {
        image = picture
        isUnavailable = picture == nil
    }

    private func work() {
        guard !isWorking, let key = wanted else { return }
        wanted = nil
        isWorking = true
        Task {
            let picture = await make(Double(key) * Self.step)
            isWorking = false
            if let picture { keep(picture, key) } else { failed.insert(key) }
            // While the pointer moves on, the pictures on the way still show;
            // one that comes late does not replace the picture of its place.
            if key == current {
                present(picture)
            } else if let picture, wanted != nil {
                present(picture)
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
