import Foundation

/// Geometry is delivered after a player can already display a replacement.
/// An equal URL is not ownership of the current native item's picture.
public enum PresentationSizeSample {
    public static func read(from observed: AnyObject, current: AnyObject?, _ sample: () -> CGSize) -> CGSize? {
        guard observed === current else { return nil }
        let size = sample()
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              (size.width / size.height).isFinite, size.width / size.height > 0 else { return nil }
        return size
    }
}
