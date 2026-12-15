#if canImport(CDav1dShim)
import AVFoundation
import CoreGraphics

/// Where and how the decoded picture is drawn. AVPlayerItem.presentationSize
/// stays 0×0 for a track AVFoundation cannot decode, so the size comes from
/// the track: naturalSize (the coded picture, square pixels as stored)
/// transformed by preferredTransform (rotation from the display matrix).
public struct VideoGeometry: Equatable {
    public let naturalSize: CGSize
    public let preferredTransform: CGAffineTransform

    public init(naturalSize: CGSize, preferredTransform: CGAffineTransform) {
        self.naturalSize = naturalSize
        self.preferredTransform = preferredTransform
    }

    /// The upright picture size: what `presentationSize` would report.
    public var displaySize: CGSize {
        let rect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        return CGSize(width: abs(rect.width).rounded(), height: abs(rect.height).rounded())
    }

    /// The transform without its translation (rotation and mirroring only),
    /// in AVFoundation's convention: y points down.
    public var orientation: CGAffineTransform {
        CGAffineTransform(a: preferredTransform.a, b: preferredTransform.b,
                          c: preferredTransform.c, d: preferredTransform.d, tx: 0, ty: 0)
    }

    /// `orientation` for a layer in an ordinary macOS layer tree, where y
    /// points up: the same picture needs the mirror-image rotation there
    /// (F·T·F with F the vertical flip, which negates b and c).
    public var layerOrientation: CGAffineTransform {
        CGAffineTransform(a: preferredTransform.a, b: -preferredTransform.b,
                          c: -preferredTransform.c, d: preferredTransform.d, tx: 0, ty: 0)
    }

    public var isRotated: Bool { abs(preferredTransform.b) > 0.5 || abs(preferredTransform.c) > 0.5 }

    /// The aspect-fit rectangle of the upright picture inside `bounds`, like
    /// AVPlayerLayer's videoRect with `.resizeAspect`. The subtitle overlay
    /// should use this instead of `presentationSize` for these files.
    public func videoRect(in bounds: CGRect) -> CGRect {
        guard displaySize.width > 0, displaySize.height > 0 else { return bounds }
        return AVMakeRect(aspectRatio: displaySize, insideRect: bounds)
    }

    /// Layer bounds, position and transform for a layer that shows the coded
    /// (unrotated) picture with `.resize` gravity, so that after `transform`
    /// it fills `videoRect(in:)` upright. For a layer whose superlayer is not
    /// geometry-flipped (y up), which is what the renderer builds.
    public func layerLayout(in bounds: CGRect) -> (bounds: CGRect, position: CGPoint, transform: CGAffineTransform) {
        let fitted = videoRect(in: bounds)
        let scale = displaySize.width > 0 ? fitted.width / displaySize.width : 1
        let layerBounds = CGRect(x: 0, y: 0, width: naturalSize.width * scale, height: naturalSize.height * scale)
        return (layerBounds, CGPoint(x: fitted.midX, y: fitted.midY), layerOrientation)
    }
}
#endif
