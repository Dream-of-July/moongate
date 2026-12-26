import AppKit
import AVFoundation
import MoongateCore
import SwiftUI
import Synchronization

/// The subtitle settings the burned video uses, applied to soft subtitles.
struct SubtitleOverlayAppearance: Equatable, Sendable {
    var fontScale: Double = 1.0
    var alignment: Int = SubtitleLayout.bottomAlignment
    var colorBGRHex: String = "FFFFFF"

    init(fontScale: Double = 1.0, alignment: Int = SubtitleLayout.bottomAlignment, colorBGRHex: String = "FFFFFF") {
        self.fontScale = fontScale
        self.alignment = alignment
        self.colorBGRHex = colorBGRHex
    }

    init(settings: AppSettings) {
        self.init(
            fontScale: settings.subtitleFontScale.multiplier,
            alignment: settings.subtitlePosition.assAlignment,
            colorBGRHex: settings.subtitleColor.assBGRHex
        )
    }

    /// ASS colours are blue-green-red: "00FFFF" is yellow.
    var fillRGB: (red: Double, green: Double, blue: Double) {
        let hex = colorBGRHex.count == 6 ? colorBGRHex : "FFFFFF"
        func channel(_ offset: Int) -> Double {
            let start = hex.index(hex.startIndex, offsetBy: offset)
            let end = hex.index(start, offsetBy: 2)
            return Double(Int(hex[start ..< end], radix: 16) ?? 255) / 255
        }
        return (channel(4), channel(2), channel(0))
    }
}

/// Soft subtitles laid out like the burned ones, in points for the picture as
/// drawn on screen. Pure, so the size math is tested without a window.
struct SubtitleOverlayFrame: Equatable {
    struct Line: Equatable {
        let role: SubtitleLayout.LineRole
        let text: String
        let fontName: String
        let pointSize: Double
        let outlineWidth: Double
        let fillOpacity: Double
        let outlineOpacity: Double
    }

    let lines: [Line]
    let horizontalMargin: Double
    let verticalMargin: Double
    let alignsTop: Bool

    /// nil when there is nothing to draw. `glossedTranslation` is the cue's
    /// translation with a term's explanation in it; it takes the place of the
    /// translation where one is shown, and changes nothing else.
    static func make(
        cue: SubtitleDocument.Cue?,
        mode: SubtitleDisplayMode,
        appearance: SubtitleOverlayAppearance,
        videoSize: CGSize?,
        renderedSize: CGSize,
        increasedContrast: Bool = false,
        glossedTranslation: String? = nil
    ) -> SubtitleOverlayFrame? {
        guard let cue, mode != .off, renderedSize.width > 0, renderedSize.height > 0 else { return nil }
        let layout = appearance.layout(videoSize: videoSize ?? renderedSize)
        var text = mode.text(for: cue)
        if let glossedTranslation, mode.showsGlosses, cue.shownTranslation != nil, text.translation != nil {
            text.translation = glossedTranslation
        }
        let height = Double(renderedSize.height)
        let lines = layout.lines(translation: text.translation, original: text.original).map { line in
            Line(
                role: line.role,
                text: line.text,
                fontName: line.fontName,
                pointSize: layout.points(Double(line.size), renderedHeight: height)
                    * libassFontSizeScale(fontName: line.fontName),
                // Increase Contrast thickens the outline and drops the fade.
                outlineWidth: layout.points(line.outlineWidth, renderedHeight: height) * (increasedContrast ? 1.6 : 1),
                fillOpacity: increasedContrast ? 1 : line.fillOpacity,
                outlineOpacity: increasedContrast ? 1 : line.outlineOpacity
            )
        }
        guard !lines.isEmpty else { return nil }
        return SubtitleOverlayFrame(
            lines: lines,
            horizontalMargin: layout.points(Double(layout.marginH), renderedHeight: height),
            verticalMargin: layout.points(Double(layout.marginV), renderedHeight: height),
            alignsTop: layout.alignment == SubtitleLayout.topAlignment
        )
    }

    /// libass reads an ASS `Fontsize` as the height of a whole line (the
    /// font's ascent plus descent), not as the em size. PingFang's line is
    /// 1.4 em, so drawing the ASS value as a point size came out 1.4 times
    /// larger than the burned subtitle. Returns em per ASS size unit.
    static func libassFontSizeScale(fontName: String) -> Double {
        if let cached = fontScaleCache.withLock({ $0[fontName] }) { return cached }
        let font = CTFontCreateWithName(fontName as CFString, 100, nil)
        let line = Double(CTFontGetAscent(font) + CTFontGetDescent(font))
        let scale = line > 0 ? 100 / line : 1
        fontScaleCache.withLock { $0[fontName] = scale }
        return scale
    }

    private static let fontScaleCache = Mutex<[String: Double]>([:])

    /// Prefer the actual layer rect. Discard a stale rect left by a resize.
    static func videoRect(videoBounds: CGRect?, videoSize: CGSize?, in bounds: CGRect) -> CGRect {
        if let rect = videoBounds, rect.width > 1, rect.height > 1,
           bounds.insetBy(dx: -1, dy: -1).contains(rect),
           videoSize == nil || abs(rect.width - bounds.width) < 1 || abs(rect.height - bounds.height) < 1 {
            return rect
        }
        if let videoSize, videoSize.width > 0, videoSize.height > 0 {
            return AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
        }
        return bounds
    }
}

// MARK: - Drawing

/// Everything drawn over the picture: the translations of on-screen text,
/// and the current cue above them. Each layer reads the session on its own,
/// so one changing does not redraw the other.
struct SubtitleOverlayView: View {
    let session: PlaybackSession
    let appearance: SubtitleOverlayAppearance
    /// Where the playback bar is; nil keeps the subtitle where it is set.
    var controls: PlayerControlsModel? = nil

    var body: some View {
        ZStack {
            ScreenTextLayer(session: session, appearance: appearance)
            SubtitleCueLayer(session: session, appearance: appearance, controls: controls)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The current cue. Redrawn only when the cue, the mode, its gloss or the
/// picture's size changes.
struct SubtitleCueLayer: View {
    let session: PlaybackSession
    let appearance: SubtitleOverlayAppearance
    var controls: PlayerControlsModel? = nil
    @State private var cueHeight: CGFloat = 0
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            if let frame = SubtitleOverlayFrame.make(
                cue: session.currentCue,
                mode: session.shownMode,
                appearance: appearance,
                videoSize: session.videoSize,
                renderedSize: proxy.size,
                increasedContrast: contrast == .increased,
                glossedTranslation: session.currentGlossedTranslation
            ) {
                let fill = appearance.fillRGB
                let lift = SubtitleClearance.lift(
                    bar: controls?.isVisible == true ? controls?.barFrame : nil,
                    alignsTop: frame.alignsTop,
                    bottom: (controls?.bottomLetterbox ?? 0) + frame.verticalMargin,
                    height: cueHeight
                )
                VStack(spacing: 0) {
                    ForEach(Array(frame.lines.enumerated()), id: \.offset) { _, line in
                        OutlinedSubtitleLine(line: line, fill: Color(red: fill.red, green: fill.green, blue: fill.blue))
                    }
                }
                .frame(maxWidth: max(0, proxy.size.width - frame.horizontalMargin * 2))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cueHeight = $0 }
                .padding(frame.alignsTop ? .top : .bottom, frame.verticalMargin + lift)
                .frame(
                    maxWidth: .infinity, maxHeight: .infinity,
                    alignment: frame.alignsTop ? .top : .bottom
                )
                .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: lift)
                .opacity(controls?.previewing == true ? 0 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: controls?.previewing)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Black outline around the fill, like libass draws `Outline=1`: copies of the
/// glyphs offset around a circle, faded as one layer so overlaps do not darken.
struct OutlinedSubtitleLine: View {
    let line: SubtitleOverlayFrame.Line
    let fill: Color

    var body: some View {
        let text = Text(line.text)
            .font(.custom(line.fontName, fixedSize: line.pointSize))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        ZStack {
            ZStack {
                let offsets = Self.offsets(radius: line.outlineWidth)
                ForEach(offsets.indices, id: \.self) { index in
                    text.foregroundStyle(.black).offset(x: offsets[index].width, y: offsets[index].height)
                }
            }
            .compositingGroup()
            .opacity(line.outlineOpacity)
            text.foregroundStyle(fill).opacity(line.fillOpacity)
        }
    }

    /// Enough directions that the outline has no visible gaps at its width.
    static func offsets(radius: Double) -> [CGSize] {
        guard radius > 0 else { return [] }
        let steps = radius > 2 ? 16 : 8
        var result: [CGSize] = (0 ..< steps).map { step in
            let angle = Double(step) / Double(steps) * 2 * .pi
            return CGSize(width: cos(angle) * radius, height: sin(angle) * radius)
        }
        if radius > 2 {
            result += (0 ..< 8).map { step in
                let angle = Double(step) / 8 * 2 * .pi
                return CGSize(width: cos(angle) * radius / 2, height: sin(angle) * radius / 2)
            }
        }
        return result
    }
}

/// Both rectangles use the bottom of the surface as their origin. The
/// centered cue and centered transport always overlap horizontally.
enum SubtitleClearance {
    static func lift(bar: CGRect?, alignsTop: Bool, bottom: CGFloat, height: CGFloat) -> CGFloat {
        guard !alignsTop, let bar, height > 0, bottom < bar.maxY, bottom + height > bar.minY else { return 0 }
        return bar.maxY + 12 - bottom
    }
}

final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
