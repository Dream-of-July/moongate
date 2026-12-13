import MoongateCore
import SwiftUI

// MARK: - Which labels are on screen

/// The planned labels of one video, sorted by start, with a lookup of the ones
/// on screen at a time. The time observer asks 30 times a second, so the
/// lookup is a binary search and the "did anything change" check allocates
/// nothing.
struct ScreenTextTimeline: Equatable, Sendable {
    struct Entry: Equatable, Sendable, Identifiable {
        /// Position in `labels`. Item ids come from a file and may repeat.
        let index: Int
        let label: ScreenTextLabel

        var id: Int { index }
    }

    let labels: [ScreenTextLabel]
    /// The latest end among `labels[0 ... index]`: where a walk back from the
    /// last started label may stop.
    private let latestEnd: [Double]

    static let empty = ScreenTextTimeline(labels: [])

    init(labels: [ScreenTextLabel]) {
        let usable = labels
            .filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
            .enumerated()
            .sorted { $0.element.start != $1.element.start ? $0.element.start < $1.element.start : $0.offset < $1.offset }
            .map(\.element)
        var latest = -Double.infinity
        self.labels = usable
        latestEnd = usable.map { label in
            latest = max(latest, label.end)
            return latest
        }
    }

    var isEmpty: Bool { labels.isEmpty }

    /// Calls `body` with every label on screen at `time` (`start <= time <
    /// end`), the last started first.
    func forEachActive(at time: Double, _ body: (Int) -> Void) {
        guard time.isFinite else { return }
        // The first label that starts after `time`.
        var low = 0
        var high = labels.count
        while low < high {
            let mid = (low + high) / 2
            if labels[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        var index = low - 1
        while index >= 0, latestEnd[index] > time {
            if labels[index].end > time { body(index) }
            index -= 1
        }
    }

    /// The labels on screen at `time`, in start order.
    func activeIndices(at time: Double) -> [Int] {
        var result: [Int] = []
        forEachActive(at: time) { result.append($0) }
        result.reverse()
        return result
    }

    /// Whether `indices` (in start order) are exactly the labels on screen at
    /// `time`.
    func isActiveSet(_ indices: [Int], at time: Double) -> Bool {
        var remaining = indices.count
        var same = true
        forEachActive(at: time) { index in
            remaining -= 1
            if remaining < 0 || indices[remaining] != index { same = false }
        }
        return same && remaining == 0
    }

    func entries(_ indices: [Int]) -> [Entry] {
        indices.filter(labels.indices.contains).map { Entry(index: $0, label: labels[$0]) }
    }
}

// MARK: - Where they are drawn

/// The labels on screen, in points for the picture as drawn. Pure, so the
/// maths is tested without a window. Positions come from the plan
/// `ScreenTextPlacement` made; nothing is decided here.
struct ScreenTextOverlayFrame: Equatable {
    struct Label: Equatable, Identifiable {
        let id: Int
        let side: ScreenTextDocument.Placement
        let lines: [SubtitleOverlayFrame.Line]
        /// The point the label hangs on, from the picture's top-left corner.
        let anchor: CGPoint
        /// Which point of the label sits on the anchor.
        let unitAnchor: UnitPoint
        /// The room the plan kept for the label.
        let room: CGRect

        var lineAlignment: HorizontalAlignment {
            unitAnchor.x < 0.25 ? .leading : unitAnchor.x > 0.75 ? .trailing : .center
        }
    }

    var labels: [Label]

    static let empty = ScreenTextOverlayFrame(labels: [])
    /// A label is one or two lines, whatever the file says.
    static let maximumLines = 2
    /// Longer than any line the plan keeps; what is beyond is not drawn.
    static let maximumLineLength = 120

    static func make(
        entries: [ScreenTextTimeline.Entry],
        appearance: SubtitleOverlayAppearance,
        videoSize: CGSize?,
        renderedSize: CGSize,
        increasedContrast: Bool = false
    ) -> ScreenTextOverlayFrame {
        guard !entries.isEmpty, renderedSize.width > 0, renderedSize.height > 0 else { return .empty }
        let layout = appearance.layout(videoSize: videoSize ?? renderedSize)
        // The look of a translation line, as subtitles have it.
        guard let style = layout.lines(translation: "A", original: nil).first else { return .empty }
        let width = Double(renderedSize.width)
        let height = Double(renderedSize.height)
        let labels = entries.compactMap { entry -> Label? in
            let label = entry.label
            let texts = label.lines.map(displayText).filter { !$0.isEmpty }.prefix(maximumLines)
            guard !texts.isEmpty, label.fontSize > 0,
                  [label.anchorX, label.anchorY, label.frame.x, label.frame.y, label.frame.width, label.frame.height]
                  .allSatisfy(\.isFinite) else { return nil }
            let pointSize = layout.points(Double(label.fontSize), renderedHeight: height)
                * SubtitleOverlayFrame.libassFontSizeScale(fontName: style.fontName)
            let lines = texts.map { text in
                SubtitleOverlayFrame.Line(
                    role: .translation,
                    text: text,
                    fontName: style.fontName,
                    pointSize: pointSize,
                    outlineWidth: layout.points(style.outlineWidth, renderedHeight: height) * (increasedContrast ? 1.6 : 1),
                    fillOpacity: increasedContrast ? 1 : style.fillOpacity,
                    outlineOpacity: increasedContrast ? 1 : style.outlineOpacity
                )
            }
            return Label(
                id: entry.index,
                side: label.side,
                lines: lines,
                anchor: CGPoint(x: label.anchorX * width, y: label.anchorY * height),
                unitAnchor: unitAnchor(assAlignment: label.alignment),
                room: CGRect(
                    x: label.frame.x * width, y: label.frame.y * height,
                    width: label.frame.width * width, height: label.frame.height * height
                )
            )
        }
        return ScreenTextOverlayFrame(labels: labels)
    }

    /// ASS numpad alignment to the point of the label that sits on its anchor:
    /// 7 8 9 are the top, 4 5 6 the middle, 1 2 3 the bottom.
    static func unitAnchor(assAlignment: Int) -> UnitPoint {
        guard (1 ... 9).contains(assAlignment) else { return .center }
        let x = [0, 0.5, 1][(assAlignment - 1) % 3]
        let y = assAlignment >= 7 ? 0 : assAlignment >= 4 ? 0.5 : 1.0
        return UnitPoint(x: x, y: y)
    }

    /// The top-left corner of a label of `size` hung on `anchor`, moved as
    /// little as needed to stay inside a picture of `bounds`: text that turns
    /// out wider than planned never reaches the letterbox.
    static func origin(anchor: CGPoint, unitAnchor: UnitPoint, size: CGSize, in bounds: CGSize) -> CGPoint {
        let x = anchor.x - unitAnchor.x * size.width
        let y = anchor.y - unitAnchor.y * size.height
        return CGPoint(
            x: min(max(0, x), max(0, bounds.width - size.width)),
            y: min(max(0, y), max(0, bounds.height - size.height))
        )
    }

    /// Text from the file as it is drawn: one line, without control or
    /// formatting characters, and not endlessly long.
    static func displayText(_ text: String) -> String {
        let scalars = text.unicodeScalars.filter { scalar in
            // Joiners are part of emoji and of some scripts' spelling.
            if scalar.value == 0x200C || scalar.value == 0x200D { return true }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                return false
            default:
                return true
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        return String(cleaned.prefix(maximumLineLength))
    }

    /// 120 ms, as the burned labels fade; none with Reduce Motion.
    static func fadeAnimation(reduceMotion: Bool, constants: ScreenTextConstants = .standard) -> Animation? {
        reduceMotion ? nil : .linear(duration: Double(constants.labelFadeMilliseconds) / 1000)
    }
}

extension SubtitleOverlayAppearance {
    /// The layout subtitles and screen labels share for a picture of `size`;
    /// an unknown size is 16:9, as when burning.
    func layout(videoSize size: CGSize?) -> SubtitleLayout {
        SubtitleLayout(
            videoWidth: size.map { Double($0.width) },
            videoHeight: size.map { Double($0.height) },
            fontScale: fontScale,
            alignment: alignment,
            primaryColorBGRHex: colorBGRHex
        )
    }
}

// MARK: - Drawing

/// The translations of on-screen text, each beside its source. A layer of its
/// own under the subtitle, so a label coming or going does not redraw the cue.
struct ScreenTextLayer: View {
    let session: PlaybackSession
    let appearance: SubtitleOverlayAppearance
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let frame = ScreenTextOverlayFrame.make(
                entries: session.showsScreenText ? session.activeScreenLabels : [],
                appearance: appearance,
                videoSize: session.videoSize,
                renderedSize: proxy.size,
                increasedContrast: contrast == .increased
            )
            let fill = appearance.fillRGB
            ScreenTextLabelsView(frame: frame, fill: Color(red: fill.red, green: fill.green, blue: fill.blue))
                .animation(ScreenTextOverlayFrame.fadeAnimation(reduceMotion: reduceMotion), value: frame.labels.map(\.id))
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Draws a frame's labels over a picture that fills the view.
struct ScreenTextLabelsView: View {
    let frame: ScreenTextOverlayFrame
    let fill: Color

    var body: some View {
        ScreenTextLabelsLayout {
            ForEach(frame.labels) { label in
                VStack(alignment: label.lineAlignment, spacing: 0) {
                    ForEach(Array(label.lines.enumerated()), id: \.offset) { _, line in
                        OutlinedSubtitleLine(line: line, fill: fill)
                    }
                }
                // Each planned line stays one line; one that is wider than the
                // picture shrinks rather than wraps.
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .layoutValue(key: ScreenTextAnchorKey.self, value: ScreenTextAnchor(point: label.anchor, unit: label.unitAnchor))
                .transition(.opacity)
            }
        }
    }
}

struct ScreenTextAnchor: Equatable {
    var point: CGPoint
    var unit: UnitPoint
}

private struct ScreenTextAnchorKey: LayoutValueKey {
    static let defaultValue: ScreenTextAnchor? = nil
}

/// Hangs every label on its anchor, by the label's real size.
private struct ScreenTextLabelsLayout: SwiftUI.Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            guard let anchor = subview[ScreenTextAnchorKey.self] else { continue }
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let origin = ScreenTextOverlayFrame.origin(
                anchor: anchor.point, unitAnchor: anchor.unit, size: size, in: bounds.size
            )
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
        }
    }
}

// MARK: - Glosses

/// Which cue shows which term's explanation, for the player.
enum PlayerGlosses {
    /// A gloss is shown only when it was checked against at least one source
    /// and the person did not remove it.
    static func shown(_ glosses: [ScreenTextDocument.Gloss]) -> [ScreenTextDocument.Gloss] {
        glosses.filter { gloss in
            gloss.verified && !gloss.userRemoved
                && gloss.sources.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
    }

    /// The translation with its gloss, per cue, for the whole video: the plan
    /// `GlossInjector` makes over the translations as they are shown.
    static func texts(
        document: SubtitleDocument?,
        glosses: [ScreenTextDocument.Gloss],
        layout: SubtitleLayout
    ) -> [SubtitleDocument.CueKey: String] {
        let glosses = shown(glosses)
        guard let document, !glosses.isEmpty else { return [:] }
        let cues = document.cues.enumerated().compactMap { index, cue -> GlossInjector.Cue? in
            guard let translation = cue.shownTranslation, cue.start.isFinite, cue.end.isFinite else { return nil }
            return GlossInjector.Cue(
                key: SubtitleDocument.CueKey(index: index, start: cue.start),
                start: cue.start,
                end: cue.end,
                translation: translation
            )
        }
        return GlossInjector.plan(cues: cues, glosses: glosses, layout: layout).assignments.mapValues(\.text)
    }
}
