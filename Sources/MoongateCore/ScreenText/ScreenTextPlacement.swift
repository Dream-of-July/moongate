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
    /// A subtitle cue, which labels keep clear of while it is on screen.
    public struct Subtitle: Sendable, Equatable {
        public enum Text: Sendable, Equatable {
            /// The text of a subtitle file as it is burned: simplified-Chinese
            /// lines are the translation, the others the original.
            case burned(String)
            /// Known roles; nil (or empty) for a language that is not shown.
            case roles(translation: String?, original: String?)
        }

        public var start: Double
        public var end: Double
        public var text: Text

        public init(start: Double, end: Double, text: Text) {
            self.start = start
            self.end = end
            self.text = text
        }
    }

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

    /// Considers every shown item that has a translation: the ones the person
    /// showed or changed first, then the most important and longest. Labels
    /// that could not be read in the time they are on screen
    /// (`ScreenTextReadingBudget`) are hidden first, with `tooShort`. Then an
    /// item with no free place becomes hidden with `noRoom`, one over the
    /// limits hidden with `capExceeded`. Items an earlier plan hid for those
    /// three reasons are considered again, so planning twice gives the same
    /// result, and an item held back comes back once the person hides
    /// another beside it.
    ///
    /// What the person showed or changed is never taken out for the reading
    /// time or the limits, though it counts against them for the others; only
    /// a lack of room leaves it out of this plan (the document keeps their
    /// choice, so the next plan tries again). A shown item with no
    /// translation to draw is hidden as `notSelected`.
    ///
    /// Labels keep clear of the `subtitles` on screen with them, line by line,
    /// so a caption in a corner beside short subtitle lines gets a label and
    /// one beside long lines does not. With nil (subtitles not known) the
    /// whole width of the subtitle side is kept free.
    public static func plan(
        items: [ScreenTextDocument.Item],
        layout: SubtitleLayout,
        subtitles: [Subtitle]? = nil,
        constants: ScreenTextConstants = .standard
    ) -> Plan {
        var items = items
        // Shown with nothing to draw: the selection and the person's switch
        // never leave an item so, a file from elsewhere may.
        for index in items.indices where items[index].isShown && !hasDrawableTranslation(items[index]) {
            items[index].decision = .hidden
            items[index].reason = .notSelected
            items[index].placement = nil
        }
        let subtitleRooms = subtitles.map { subtitles in
            subtitles.filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }.map {
                (start: $0.start, end: $0.end, boxes: subtitleBoxes($0.text, layout: layout, constants: constants))
            }
        }
        let considered = items.indices.filter { index in
            let item = items[index]
            guard isWanted(item) else { return false }
            return hasDrawableTranslation(item) && item.box.isUsable
                && item.start.isFinite && item.end.isFinite && item.end > item.start
        }
        let unreadable = ScreenTextReadingBudget.overBudget(items: items, candidates: considered, constants: constants)
        for index in unreadable {
            items[index].decision = .hidden
            items[index].reason = .tooShort
            items[index].placement = nil
        }
        let ranked = considered.filter { !unreadable.contains($0) }.sorted { lhs, rhs in
            let (a, b) = (items[lhs], items[rhs])
            if isThePersons(a) != isThePersons(b) { return isThePersons(a) }
            if (a.importance ?? 0) != (b.importance ?? 0) { return (a.importance ?? 0) > (b.importance ?? 0) }
            if a.duration != b.duration { return a.duration > b.duration }
            if a.start != b.start { return a.start < b.start }
            return lhs < rhs
        }

        var labels: [ScreenTextLabel] = []
        for index in ranked {
            let item = items[index]
            let overlapsInTime = { (start: Double, end: Double) in start < item.end && item.start < end }
            let others = items.enumerated()
                .filter { $0.offset != index && $0.element.box.isUsable && overlapsInTime($0.element.start, $0.element.end) }
                .map(\.element.box)
            let pieces = others.filter { isPiece($0, of: item.box) }
            let obstacles = others.filter { !isPiece($0, of: item.box) }
                + labels.filter { overlapsInTime($0.start, $0.end) }.map(\.frame)

            let subtitleRoom = subtitleRooms.map { rooms in
                rooms.filter { overlapsInTime($0.start, $0.end) }.flatMap(\.boxes)
            }
            guard let label = label(
                for: item, obstacles: obstacles, pieces: pieces, layout: layout,
                subtitleRoom: subtitleRoom, constants: constants
            ) else {
                items[index].decision = .hidden
                items[index].reason = .noRoom
                items[index].placement = nil
                continue
            }
            guard isThePersons(item)
                || !exceedsLimits(start: item.start, end: item.end, drawn: labels, constants: constants) else {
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

    /// The person showed or changed it: placed before the others, and never
    /// held back for the reading time (`ScreenTextReadingBudget`) or the limits.
    static func isThePersons(_ item: ScreenTextDocument.Item) -> Bool {
        item.userEdited || item.reason == .userShown
    }

    /// A translation with something to draw: printable, not only white space.
    public static func hasDrawableTranslation(_ item: ScreenTextDocument.Item) -> Bool {
        let translation = item.translation ?? ""
        return !translationLines(translation).isEmpty && !ScreenTextSelector.sanitisedTranslation(translation).isEmpty
    }

    /// Shown, or held back only by the placement itself (no room, over the
    /// limits, too much to read in the time): the items a plan considers,
    /// decided again each time.
    public static func isWanted(_ item: ScreenTextDocument.Item) -> Bool {
        item.isShown || item.reason == .noRoom || item.reason == .capExceeded
            || ScreenTextReadingBudget.wasHeldBack(item)
    }

    /// The label of one item, clear of `obstacles` (every other text on screen
    /// while the item is, and the labels already placed), or nil when there is
    /// no place for it even at the smallest size.
    ///
    /// `pieces` are other texts on the same line that touch the item: pieces
    /// of the same text read apart ("THE ECO" and "IOMIS"). The label goes
    /// beside all of them, not between them.
    ///
    /// `subtitleRoom` is the room of the subtitle lines on screen with the
    /// item (`subtitleBoxes`); nil keeps the whole subtitle band free.
    public static func label(
        for item: ScreenTextDocument.Item,
        obstacles: [ScreenTextBox],
        pieces: [ScreenTextBox] = [],
        layout: SubtitleLayout,
        subtitleRoom: [ScreenTextBox]? = nil,
        constants: ScreenTextConstants = .standard
    ) -> ScreenTextLabel? {
        let lines = translationLines(item.translation)
        guard !lines.isEmpty else { return nil }
        var arrangements = [lines]
        if lines.count == 1, constants.maximumLabelLines >= 2, let wrapped = twoLines(lines[0]) {
            arrangements.append(wrapped)
        }

        let box = pieces.reduce(item.box) { $0.union($1) }
        let sides: [ScreenTextDocument.Placement] = box.midX > constants.leftFirstCentre
            ? [.left, .right, .below, .above]
            : [.right, .left, .below, .above]
        // Above and below, the label is centred on the text. Only when no side
        // has room that way is it lined up with the text's outer edge: a
        // caption in a corner then keeps its label in that corner.
        let outerEdge: HorizontalEdge = box.midX < 0.5 ? .left : .right
        let spots: [(side: ScreenTextDocument.Placement, edge: HorizontalEdge?)] = sides.map { ($0, nil) }
            + sides.filter { $0 == .below || $0 == .above }.map { ($0, outerEdge) }
        let width = Double(layout.playResX)
        let height = Double(layout.playResY)
        let largest = fontSize(for: item, layout: layout, constants: constants)

        for size in stride(from: largest, through: constants.minimumLabelSize, by: -1) {
            let gapX = constants.labelGap * Double(size) / width
            let gapY = constants.labelGap * Double(size) / height
            for (side, edge) in spots {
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
                        anchorY = box.maxY + gapY
                        switch edge {
                        case nil: (anchorX, alignment) = (box.midX, 8)
                        case .left: (anchorX, alignment) = (box.x, 7)
                        case .right: (anchorX, alignment) = (box.maxX, 9)
                        }
                        origin = (Self.left(of: anchorX, width: labelWidth, edge: edge), anchorY)
                    case .above:
                        anchorY = box.y - gapY
                        switch edge {
                        case nil: (anchorX, alignment) = (box.midX, 2)
                        case .left: (anchorX, alignment) = (box.x, 1)
                        case .right: (anchorX, alignment) = (box.maxX, 3)
                        }
                        origin = (Self.left(of: anchorX, width: labelWidth, edge: edge), anchorY - labelHeight)
                    }
                    let frame = ScreenTextBox(x: origin.x, y: origin.y, width: labelWidth, height: labelHeight)
                    guard isFree(
                        frame, obstacles: obstacles, layout: layout, subtitleRoom: subtitleRoom, constants: constants
                    ) else { continue }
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

    enum HorizontalEdge {
        case left, right
    }

    /// The left side of a label hung on `anchorX`: centred, or with the given
    /// edge on the anchor.
    private static func left(of anchorX: Double, width: Double, edge: HorizontalEdge?) -> Double {
        switch edge {
        case nil: return anchorX - width / 2
        case .left: return anchorX
        case .right: return anchorX - width
        }
    }

    /// A box no taller than `box`, on its line and next to it, or nearly: a
    /// piece of the same text that was read on its own.
    static func isPiece(_ other: ScreenTextBox, of box: ScreenTextBox) -> Bool {
        guard box.height > 0, other.height > 0, other.height <= box.height * 1.25,
              box.verticalOverlap(other) >= 0.5 * other.height else { return false }
        let gap = max(other.x - box.maxX, box.x - other.maxX)
        return gap <= 0.5 * box.height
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
        subtitleRoom: [ScreenTextBox]? = nil,
        constants: ScreenTextConstants
    ) -> Bool {
        let tolerance = ScreenTextBox.touchTolerance
        guard frame.x >= -tolerance, frame.y >= -tolerance,
              frame.maxX <= 1 + tolerance, frame.maxY <= 1 + tolerance else { return false }
        if let subtitleRoom {
            guard !subtitleRoom.contains(where: frame.intersects) else { return false }
        } else {
            guard !frame.intersects(subtitleBand(layout: layout, constants: constants)) else { return false }
        }
        return !obstacles.contains(where: frame.intersects)
    }

    /// The room subtitles own on their side of the picture when it is not
    /// known what they say: the whole width.
    static func subtitleBand(layout: SubtitleLayout, constants: ScreenTextConstants) -> ScreenTextBox {
        let height = min(1, max(0, constants.subtitleBandHeight))
        return ScreenTextBox(
            x: 0,
            y: layout.alignment == SubtitleLayout.topAlignment ? 0 : 1 - height,
            width: 1,
            height: height
        )
    }

    /// The room each line of a subtitle takes, as `SubtitleLayout` lays it
    /// out: wrapped, centred, stacked from the margin on the subtitle side,
    /// with `subtitleClearance` around it. Widths are the estimate subtitles
    /// are wrapped with.
    public static func subtitleBoxes(
        _ text: Subtitle.Text,
        layout: SubtitleLayout,
        constants: ScreenTextConstants = .standard
    ) -> [ScreenTextBox] {
        let lines: [SubtitleLayout.Line]
        switch text {
        case .burned(let text):
            lines = layout.burnedLines(SubtitleLayout.splitLines(text.replacingOccurrences(of: "\r", with: "\n")))
        case .roles(let translation, let original):
            lines = layout.lines(translation: translation, original: original)
        }
        let width = Double(layout.playResX)
        let height = Double(layout.playResY)
        let outline = 2 * SubtitleLayout.outlineWidth
        let fromTop = layout.alignment == SubtitleLayout.topAlignment
        // The edge of the line nearest the margin, moving away from it.
        var edge = Double(layout.marginV)
        var boxes: [ScreenTextBox] = []
        for line in fromTop ? lines : lines.reversed() {
            let size = Double(line.size)
            let clearance = constants.subtitleClearance * size
            let lineWidth = textWidth(line.text, constants: constants) * size + outline + 2 * clearance
            let lineHeight = size * constants.subtitleLineHeight + outline
            let top = fromTop ? edge : height - edge - lineHeight
            let boxWidth = min(width, lineWidth) / width
            boxes.append(ScreenTextBox(
                x: 0.5 - boxWidth / 2,
                y: (top - clearance) / height,
                width: boxWidth,
                height: (lineHeight + 2 * clearance) / height
            ))
            edge += lineHeight
        }
        return boxes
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
