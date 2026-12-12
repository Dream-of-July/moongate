import Foundation

/// A rectangle in the picture: fractions of its width and height, origin at
/// the top-left corner.
public struct ScreenTextBox: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var area: Double { max(0, width) * max(0, height) }

    /// Finite, with a size, and not wholly outside the picture.
    public var isUsable: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && width > 0 && height > 0
            && maxX > 0 && maxY > 0 && x < 1 && y < 1
    }

    public func union(_ other: ScreenTextBox) -> ScreenTextBox {
        let minX = min(x, other.x)
        let minY = min(y, other.y)
        return ScreenTextBox(
            x: minX,
            y: minY,
            width: max(maxX, other.maxX) - minX,
            height: max(maxY, other.maxY) - minY
        )
    }

    public func horizontalOverlap(_ other: ScreenTextBox) -> Double {
        max(0, min(maxX, other.maxX) - max(x, other.x))
    }

    public func verticalOverlap(_ other: ScreenTextBox) -> Double {
        max(0, min(maxY, other.maxY) - max(y, other.y))
    }

    /// True when the two share more than an edge.
    public func intersects(_ other: ScreenTextBox) -> Bool {
        horizontalOverlap(other) > Self.touchTolerance && verticalOverlap(other) > Self.touchTolerance
    }

    /// Intersection over union, 0 when either box is empty.
    public func intersectionOverUnion(_ other: ScreenTextBox) -> Double {
        let intersection = horizontalOverlap(other) * verticalOverlap(other)
        let union = area + other.area - intersection
        return union > 0 ? intersection / union : 0
    }

    /// Rounding noise of two boxes laid edge to edge.
    static let touchTolerance = 1e-9
}

/// Text comparisons shared by tracking, filtering and placement.
public enum ScreenTextMetrics {
    /// Lower case, without whitespace: what two readings of one text share.
    public static func normalized(_ text: String) -> [Character] {
        Array(text.lowercased().filter { !$0.isWhitespace })
    }

    /// 1 for the same text, 0 for nothing in common: one minus the Levenshtein
    /// distance over the longer length, after `normalized`.
    public static func similarity(_ lhs: String, _ rhs: String) -> Double {
        similarity(normalized(lhs), normalized(rhs))
    }

    public static func similarity(_ lhs: [Character], _ rhs: [Character]) -> Double {
        let longest = max(lhs.count, rhs.count)
        guard longest > 0 else { return 1 }
        return 1 - Double(levenshtein(lhs, rhs)) / Double(longest)
    }

    public static func levenshtein(_ lhs: [Character], _ rhs: [Character]) -> Int {
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }
        var previous = Array(0...rhs.count)
        var current = [Int](repeating: 0, count: rhs.count + 1)
        for (row, left) in lhs.enumerated() {
            current[0] = row + 1
            for (column, right) in rhs.enumerated() {
                let substitution = previous[column] + (left == right ? 0 : 1)
                current[column + 1] = min(substitution, previous[column + 1] + 1, current[column] + 1)
            }
            swap(&previous, &current)
        }
        return previous[rhs.count]
    }

    /// Lines of a block, top to bottom (columns for vertical text).
    public static func lineCount(_ text: String) -> Int {
        max(1, text.split(separator: "\n", omittingEmptySubsequences: true).count)
    }

    /// Vertical writing: clearly taller than wide in pixels, with more than a
    /// single character. `aspect` is the picture's width over its height.
    public static func isVertical(
        box: ScreenTextBox,
        text: String,
        aspect: Double,
        constants: ScreenTextConstants = .standard
    ) -> Bool {
        guard box.width > 0, aspect.isFinite, aspect > 0 else { return false }
        let characters = text.filter { !$0.isWhitespace }.count
        return characters >= constants.verticalMinimumCharacters
            && box.height / (box.width * aspect) > constants.verticalAspectRatio
    }

    /// Height of one glyph as a share of the picture height.
    public static func glyphHeight(
        box: ScreenTextBox,
        text: String,
        aspect: Double,
        constants: ScreenTextConstants = .standard
    ) -> Double {
        let lines = Double(lineCount(text))
        if isVertical(box: box, text: text, aspect: aspect, constants: constants) {
            // A glyph of vertical text is as tall as its column is wide.
            return box.width * aspect / lines
        }
        return box.height / lines
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
