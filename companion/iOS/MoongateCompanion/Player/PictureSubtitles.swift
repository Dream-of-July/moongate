import AVFoundation
import CoreImage
import CoreText
import MoongateRemoteCore
import UIKit

/// The subtitles drawn into the picture itself, for the small window. The
/// system's Picture in Picture shows only what the player renders, not the
/// subtitle layer the app draws over it, so while the small window is up the
/// item gets a video composition that draws the cue into every frame
/// (`PlayerController.showSubtitlesInPicture`). In the app the picture is
/// left alone and the app's own layer shows the subtitles.
///
/// The composition calls `draw` on a queue of its own; the content it reads
/// is set from the main actor, behind a lock. Each cue is drawn once and kept
/// until the next one.
final class PictureSubtitles: @unchecked Sendable {
    private struct Content {
        var subtitles: RemoteSubtitles?
        var mode: SubtitleMode = .off
        var scale: Double = 1
        var originalLanguage: String?
        var translationLanguage: String?
        /// Bumped on every change, so a cue drawn from older content is not kept.
        var showsScreenText = true
        var generation = 0
    }

    private struct Drawn {
        var key: String
        var image: CIImage?
    }

    private let lock = NSLock()
    private var content = Content()
    private var drawn: Drawn?
    private var labelImages: [RemoteScreenLabel: CIImage] = [:]
    private var labelExtent: CGSize = .zero

    func update(subtitles: RemoteSubtitles?, mode: SubtitleMode, scale: Double, originalLanguage: String?, translationLanguage: String?, showsScreenText: Bool = true) {
        lock.withLock {
            content = Content(
                subtitles: subtitles, mode: mode, scale: scale,
                originalLanguage: originalLanguage, translationLanguage: translationLanguage,
                showsScreenText: showsScreenText, generation: content.generation + 1
            )
            drawn = nil
            labelImages.removeAll()
        }
    }

    /// The frame with the cue at `seconds` drawn over it, centred near the
    /// bottom; the frame itself between cues and with subtitles off.
    func draw(over picture: CIImage, at seconds: Double) -> CIImage {
        let extent = picture.extent
        guard extent.width > 0, extent.height > 0, extent.width.isFinite, extent.height.isFinite else { return picture }
        let state: (Content, Drawn?) = lock.withLock { (self.content, self.drawn) }
        let (content, cached) = state
        guard let subtitles = content.subtitles else { return picture }
        var picture = picture
        if content.showsScreenText, let labels = subtitles.screenLabels {
            for label in labels where label.visible(at: seconds) {
                let layout = PictureSubtitleLayout(width: extent.width, height: extent.height, scale: 1)
                let line = Line(text: label.text, isSecondary: false, language: content.translationLanguage)
                let cachedImage = lock.withLock { labelExtent == extent.size ? labelImages[label] : nil }
                guard let image = cachedImage ?? Self.render([line], layout: layout) else { continue }
                if cachedImage == nil {
                    lock.withLock {
                        guard self.content.generation == content.generation else { return }
                        if labelExtent != extent.size || labelImages.count >= 12 { labelImages.removeAll() }
                        labelExtent = extent.size
                        labelImages[label] = image
                    }
                }
                let imageSize = image.extent.size
                let labelWidth = CGFloat(label.width)
                let labelHeight = CGFloat(label.height)
                let widthScale = extent.width * labelWidth / imageSize.width
                let heightScale = extent.height * labelHeight / imageSize.height
                let scale = min(widthScale, heightScale)
                let centerX = CGFloat(label.x) + labelWidth / 2
                let centerY = CGFloat(label.y) + labelHeight / 2
                let x = extent.minX + extent.width * centerX - imageSize.width * scale / 2
                let y = extent.maxY - extent.height * centerY - imageSize.height * scale / 2
                picture = image.transformed(by: CGAffineTransform(translationX: x, y: y).scaledBy(x: scale, y: scale))
                    .composited(over: picture).cropped(to: extent)
            }
        }
        guard let index = subtitles.index(at: seconds) else { return picture }
        let layout = PictureSubtitleLayout(width: extent.width, height: extent.height, scale: content.scale)
        let key = "\(content.generation)|\(index)|\(Int(extent.width))x\(Int(extent.height))"
        let overlay: CIImage?
        if let cached, cached.key == key {
            overlay = cached.image
        } else {
            let cue = subtitles.cues[index]
            let lines: [Line] = content.mode.lines(for: cue).map { (line: SubtitleLine) -> Line in
                Line(
                    text: line.text,
                    isSecondary: line.role != SubtitleLine.Role.main,
                    language: line.text == cue.displayOriginal ? content.originalLanguage : content.translationLanguage
                )
            }
            overlay = Self.render(lines, layout: layout)
            lock.withLock {
                if self.content.generation == content.generation { drawn = Drawn(key: key, image: overlay) }
            }
        }
        guard let overlay else { return picture }
        let x = extent.minX + ((extent.width - overlay.extent.width) / 2).rounded()
        let y = extent.minY + layout.bottomMargin - Self.boxPadding(layout).vertical
        return overlay
            .transformed(by: CGAffineTransform(translationX: x, y: y))
            .composited(over: picture)
            .cropped(to: extent)
    }

    // MARK: Drawing

    private struct Line {
        var text: String
        var isSecondary: Bool
        var language: String?
    }

    /// The dark box's room around the text.
    private static func boxPadding(_ layout: PictureSubtitleLayout) -> (horizontal: Double, vertical: Double) {
        ((layout.mainFontSize * 0.32).rounded(), (layout.mainFontSize * 0.14).rounded())
    }

    /// White text on a dark see-through box, as the system draws subtitles,
    /// the translation above the original, each wrapped and centred; nil
    /// with nothing to draw. The small window shrinks the frame to a sixth:
    /// an edge and a shadow blurred into the glyphs there (the shadow of
    /// the edge fell on the fill and the text looked hollow) and white text
    /// over a white wall could not be read. A box reads over any picture.
    private static func render(_ lines: [Line], layout: PictureSubtitleLayout) -> CIImage? {
        let lines = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !lines.isEmpty else { return nil }
        let (padX, padY) = boxPadding(layout)
        let setters = lines.map { line -> (CTFramesetter, CGSize) in
            let setter = CTFramesetterCreateWithAttributedString(attributed(line, layout: layout))
            let size = CTFramesetterSuggestFrameSizeWithConstraints(
                setter, CFRange(), nil, CGSize(width: layout.maxWidth, height: .greatestFiniteMagnitude), nil
            )
            return (setter, CGSize(width: ceil(size.width), height: ceil(size.height)))
        }
        let textWidth = setters.map(\.1.width).max() ?? 0
        let textHeight = setters.map(\.1.height).reduce(0, +) + layout.lineGap * Double(setters.count - 1)
        let width = Int(textWidth + padX * 2)
        let height = Int(textHeight + padY * 2)
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        // Core Graphics counts from the bottom: the first line goes on top.
        var top = Double(height) - padY
        var rects: [CGRect] = []
        for (_, size) in setters {
            rects.append(CGRect(x: padX + (textWidth - size.width) / 2, y: top - size.height, width: size.width, height: size.height))
            top -= size.height + layout.lineGap
        }
        // One box per line, filled at once, so where two meet it is no darker.
        let boxes = CGMutablePath()
        for rect in rects {
            let box = rect.insetBy(dx: -padX, dy: -padY)
            let radius = min(layout.mainFontSize * 0.22, box.height / 2)
            boxes.addRoundedRect(in: box, cornerWidth: radius, cornerHeight: radius)
        }
        context.addPath(boxes)
        context.setFillColor(UIColor.black.withAlphaComponent(0.6).cgColor)
        context.fillPath()
        for ((setter, _), rect) in zip(setters, rects) {
            let frame = CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: rect, transform: nil), nil)
            CTFrameDraw(frame, context)
        }
        guard let image = context.makeImage() else { return nil }
        return CIImage(cgImage: image)
    }

    private static func attributed(_ line: Line, layout: PictureSubtitleLayout) -> CFAttributedString {
        let size = line.isSecondary ? layout.secondaryFontSize : layout.mainFontSize
        let font = UIFont.systemFont(ofSize: size, weight: .semibold) as CTFont
        var alignment = CTTextAlignment.center
        let paragraph = withUnsafeMutablePointer(to: &alignment) { pointer in
            var setting = CTParagraphStyleSetting(
                spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: pointer
            )
            return CTParagraphStyleCreate(&setting, 1)
        }
        var attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: UIColor.white.withAlphaComponent(line.isSecondary ? 0.85 : 1).cgColor,
            kCTParagraphStyleAttributeName: paragraph,
        ]
        // Japanese kanji in Japanese forms, not Chinese ones.
        if let language = line.language { attributes[kCTLanguageAttributeName] = language as CFString }
        return CFAttributedStringCreate(nil, line.text as CFString, attributes as CFDictionary)!
    }
}

extension PictureSubtitles {
    /// A composition that runs every frame of `asset` through `draw`.
    func composition(for asset: AVAsset) async -> AVVideoComposition? {
        try? await AVVideoComposition.videoComposition(with: asset) { [self] request in
            request.finish(with: draw(over: request.sourceImage, at: request.compositionTime.seconds), context: nil)
        }
    }
}
