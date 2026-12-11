import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Writes a video's cover to a temporary JPEG for a notification. Covers are
/// often WebP, which notification attachments do not accept.
enum NotificationCover {
    /// Returns nil when the cover is missing or takes too long: the
    /// notification matters more than its picture.
    static func file(for source: URL, timeout: Duration = .seconds(5)) async -> URL? {
        await withTaskGroup(of: URL?.self) { group in
            group.addTask {
                guard let image = try? await ThumbnailImageLoader.loadImage(for: source).image else { return nil }
                return writeJPEG(image)
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func writeJPEG(_ image: NSImage) -> URL? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-cover-\(UUID().uuidString).jpg")
        guard let destination = CGImageDestinationCreateWithURL(
            file as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return file
    }
}
