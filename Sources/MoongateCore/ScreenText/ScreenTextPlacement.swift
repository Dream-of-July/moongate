import Foundation

/// Where the translation of one on-screen text is drawn.
public struct ScreenTextLabel: Sendable, Equatable {
    public var itemID: String
    public var start: Double
    public var end: Double
    public var side: ScreenTextDocument.Placement
    /// The translation as drawn, one or two lines.
    public var lines: [String]
    /// Font size in script units (`SubtitleLayout.points` converts them).
    public var fontSize: Int
    /// The point the label hangs on, as fractions of the picture.
    public var anchorX: Double
    public var anchorY: Double
    /// Which point of the label sits on the anchor, as an ASS numpad alignment
    /// (4 middle-left, 6 middle-right, 8 top-centre, 2 bottom-centre, 7 and 9
    /// the top corners).
    public var alignment: Int
    /// The room the label takes, as fractions of the picture.
    public var frame: ScreenTextBox

    public init(
        itemID: String,
        start: Double,
        end: Double,
        side: ScreenTextDocument.Placement,
        lines: [String],
        fontSize: Int,
        anchorX: Double,
        anchorY: Double,
        alignment: Int,
        frame: ScreenTextBox
    ) {
        self.itemID = itemID
        self.start = start
        self.end = end
        self.side = side
        self.lines = lines
        self.fontSize = fontSize
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.alignment = alignment
        self.frame = frame
    }
}

/// Decides where each translation goes, and which ones are left out so the
/// picture is not covered: the player and the burner draw the same labels.
public enum ScreenTextPlacement {
    public struct Plan: Sendable, Equatable {
        /// The items as given, with the decision, reason and side of every item
        /// that was considered.
        public var items: [ScreenTextDocument.Item]
        /// One label per item that is drawn, by start time.
        public var labels: [ScreenTextLabel]

        public func labels(at time: Double) -> [ScreenTextLabel] {
            guard time.isFinite else { return [] }
            return labels.filter { $0.start <= time && time < $0.end }
        }
    }

    /// Considers every shown item that has a translation, the most important
    /// and longest first. An item with no free place becomes hidden with
    /// `noRoom`, one over the limits hidden with `capExceeded`. Items an
    /// earlier plan hid for those two reasons are considered again, so planning
    /// twice gives the same result.
    public static func plan(
        items: [ScreenTextDocument.Item],
        layout: SubtitleLayout,
        constants: ScreenTextConstants = .standard
    ) -> Plan {
        var items = items
        let considered = items.indices.filter { index in
            let item = items[index]
            guard item.isShown || item.reason == .noRoom || item.reason == .capExceeded else { return false }
            return !translationLines(item.translation).isEmpty && item.box.isUsable
                && item.start.isFinite && item.end.isFinite && item.end > item.start
        }
        let ranked = considered.sorted { lhs, rhs in
            let (a, b) = (items[lhs], items[rhs])
            if (a.importance ?? 0) != (b.importance ?? 0) { return (a.importance ?? 0) > (b.importance ?? 0) }
            if a.duration != b.duration { return a.duration > b.duration }
            if a.start != b.start { return a.start < b.start }
            return lhs < rhs
        }

        var labels: [ScreenTextLabel] = []
        for index in ranked {
            let item = items[index]
            let overlapsInTime = { (start: Double, end: Double) in start < item.end && item.start < end }
            let obstacles = items.enumerated()
                .filter { $0.offset != index && $0.element.box.isUsable && overlapsInTime($0.element.start, $0.element.end) }
                .map(\.element.box)
                + labels.filter { overlapsInTime($0.start, $0.end) }.map(\.frame)

            guard let label = label(for: item, obstacles: obstacles, layout: layout, constants: constants) else {
                items[index].decision = .hidden
                items[index].reason = .noRoom
                items[index].placement = nil
                continue
            }
            guard !exceedsLimits(start: item.start, end: item.end, drawn: labels, constants: constants) else {
                items[index].decision = .hidden
                items[index].reason = .capExceeded
                items[index].placement = nil
                continue
            }
            if !item.isShown {
                items[index].decision = .shown
                items[index].reason = .important
            }
            items[index].placement = label.side
            labels.append(label)
        }
        labels.sort { $0.start != $1.start ? $0.start < $1.start : $0.itemID < $1.itemID }
        return Plan(items: items, labels: labels)
    }

    /// The label of one item, clear of `obstacles` (every other text on screen
    /// while the item is, and the labels already placed), or nil when there is
    /// no place for it even at the smallest size.
    public static func label(
        for item: ScreenTextDocument.Item,
        obstacles: [ScreenTextBox],
        layout: SubtitleLayout,
        constants: ScreenTextConstants = .standard
    ) -> ScreenTextLabel? {
        let lines = translationLines(item.translation)
        guard !lines.isEmpty else { return nil }
        var arrangements = [lines]
        if lines.count == 1, constants.maximumLabelLines >= 2, let wrapped = twoLines(lines[0]) {
            arrangements.append(wrapped)
        }

        let box = item.box
        let sides: [ScreenTextDocument.Placement] = box.midX > constants.leftFirstCentre
            ? [.left, .right, .below, .above]
            : [.right, .left, .below, .above]
        let width = Double(layout.playResX)
        let height = Double(layout.playResY)
        let largest = fontSize(for: item, layout: layout, constants: constants)

        for size in stride(from: largest, through: constants.minimumLabelSize, by: -1) {
            let gapX = constants.labelGap * Double(size) / width
            let gapY = constants.labelGap * Double(size) / height
            for side in sides {
                for arrangement in arrangements {
                    let outline = 2 * SubtitleLayout.outlineWidth
                    let labelWidth = ((arrangement.map { textWidth($0, constants: constants) }.max() ?? 0) * Double(size) + outline) / width
                    let labelHeight = (Double(arrangement.count) * Double(size) * constants.labelLineHeight + outline) / height
                    let anchorX: Double
                    let anchorY: Double
                    let alignment: Int
                    let origin: (x: Double, y: Double)
                    switch side {
                    case .right:
                        anchorX = box.maxX + gapX
                        anchorY = item.vertical ? box.y : box.midY
                        alignment = item.vertical ? 7 : 4
                        origin = (anchorX, item.vertical ? anchorY : anchorY - labelHeight / 2)
                    case .left:
                        anchorX = box.x - gapX
                        anchorY = item.vertical ? box.y : box.midY
                        alignment = item.vertical ? 9 : 6
                        origin = (anchorX - labelWidth, item.vertical ? anchorY : anchorY - labelHeight / 2)
                    case .below:
                        anchorX = box.midX
                        anchorY = box.maxY + gapY
                        alignment = 8
                        origin = (anchorX - labelWidth / 2, anchorY)
                    case .above:
                        anchorX = box.midX
                        anchorY = box.y - gapY
                        alignment = 2
                        origin = (anchorX - labelWidth / 2, anchorY - labelHeight)
                    }
                    let frame = ScreenTextBox(x: origin.x, y: origin.y, width: labelWidth, height: labelHeight)
                    guard isFree(frame, obstacles: obstacles, layout: layout, constants: constants) else { continue }
                    return ScreenTextLabel(
                        itemID: item.id,
                        start: item.start,
                        end: item.end,
                        side: side,
                        lines: arrangement,
                        fontSize: size,
                        anchorX: anchorX,
                        anchorY: anchorY,
                        alignment: alignment,
                        frame: frame
                    )
                }
            }
        }
        return nil
    }

    // MARK: Size

    /// As tall as the source text, within the limits: from the line height of
    /// horizontal text, from the column width of vertical text.
    static func fontSize(
        for item: ScreenTextDocument.Item,
        layout: SubtitleLayout,
        constants: ScreenTextConstants
    ) -> Int {
        let lines = Double(ScreenTextMetrics.lineCount(item.original))
        let units = item.vertical
            ? item.box.width * Double(layout.playResX) / lines
            : item.box.height * Double(layout.playResY) / lines
        guard units.isFinite else { return constants.minimumLabelSize }
        // Limited before the conversion: a box from a damaged file can be
        // larger than any Int.
        let limited = min(Double(constants.maximumLabelSize), max(Double(constants.minimumLabelSize), units))
        return Int(limited.rounded())
    }

    /// Width of a line in ems.
    static func textWidth(_ line: String, constants: ScreenTextConstants) -> Double {
        line.reduce(0) { $0 + (isWide($1) ? 1 : constants.latinGlyphWidth) }
    }

    /// CJK characters and full-width punctuation take a whole em.
    static func isWide(_ character: Character) -> Bool {
        SubtitleLayout.isCJKChar(character) || character.unicodeScalars.contains {
            (0x3000...0x303F).contains($0.value) || (0xFF00...0xFF60).contains($0.value)
                || (0xFFE0...0xFFE6).contains($0.value)
        }
    }

    // MARK: Lines

    /// At most two lines. More than two are joined into one, which is then
    /// wrapped where it fits.
    static func translationLines(_ translation: String?) -> [String] {
        let lines = SubtitleLayout.splitLines((translation ?? "").replacingOccurrences(of: "\r", with: "\n"))
        guard lines.count > 2 else { return lines }
        let separator = lines.contains(where: SubtitleLayout.containsCJK) ? "" : " "
        return [lines.joined(separator: separator)]
    }

    /// The line broken in two by the rules subtitles are wrapped with, nil
    /// when it is too short to break.
    static func twoLines(_ line: String) -> [String]? {
        let count = line.count
        let half = (count + 1) / 2
        let isCJK = SubtitleLayout.containsCJK(line)
        let smallest = max(isCJK ? 6 : 12, half)
        guard smallest < count else { return nil }
        for capacity in smallest..<count {
            let wrapped = isCJK
                ? SubtitleLayout.wrapCJKLine(line, capacity: capacity)
                : SubtitleLayout.wrapLatinLine(line, capacity: capacity)
            if wrapped.count == 2 { return wrapped }
        }
        return nil
    }

    // MARK: Room

    static func isFree(
        _ frame: ScreenTextBox,
        obstacles: [ScreenTextBox],
        layout: SubtitleLayout,
        constants: ScreenTextConstants
    ) -> Bool {
        let tolerance = ScreenTextBox.touchTolerance
        guard frame.x >= -tolerance, frame.y >= -tolerance,
              frame.maxX <= 1 + tolerance, frame.maxY <= 1 + tolerance else { return false }
        // Subtitles own a band on their side of the picture.
        if layout.alignment == SubtitleLayout.topAlignment {
            guard frame.y >= constants.subtitleBandHeight - tolerance else { return false }
        } else {
            guard frame.maxY <= 1 - constants.subtitleBandHeight + tolerance else { return false }
        }
        return !obstacles.contains(where: frame.intersects)
    }

    // MARK: Limits

    /// Whether one more label over `start`–`end` would be too many at once or
    /// too many within a minute.
    static func exceedsLimits(
        start: Double,
        end: Double,
        drawn: [ScreenTextLabel],
        constants: ScreenTextConstants
    ) -> Bool {
        // The number on screen only rises where a label starts.
        let moments = [start] + drawn.map(\.start).filter { $0 > start && $0 < end }
        for moment in moments {
            let onScreen = drawn.filter { $0.start <= moment && moment < $0.end }.count
            if onScreen + 1 > constants.maximumSimultaneousLabels { return true }
        }
        let starts = drawn.map(\.start) + [start]
        for windowStart in starts where windowStart <= start && windowStart > start - 60 {
            let inWindow = starts.filter { $0 >= windowStart && $0 < windowStart + 60 }.count
            if inWindow > constants.maximumLabelsPerMinute { return true }
        }
        return false
    }
}
