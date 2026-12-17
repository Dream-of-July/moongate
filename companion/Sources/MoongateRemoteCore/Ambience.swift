import Foundation

/// The upright player's background, as Music's behind Now Playing: the
/// picture's colours in a slowly flowing gradient that swells a little with
/// the sound. Pure, so the look can be tested; the app samples the frames
/// and the audio and draws.
public enum Ambience {
    public struct RGB: Equatable, Sendable {
        public var r: Double
        public var g: Double
        public var b: Double

        public init(r: Double, g: Double, b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }
    }

    /// Columns and rows of colours taken from the picture, and of the mesh.
    public static let side = 3

    /// The average of each cell of a `side`×`side` grid over an RGBA
    /// bitmap whose first row is the top of the picture; top row first.
    public static func grid(rgba: [UInt8], width: Int, height: Int) -> [RGB] {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else {
            return Array(repeating: RGB(r: 0, g: 0, b: 0), count: side * side)
        }
        var cells: [RGB] = []
        for row in 0..<side {
            for column in 0..<side {
                let x0 = column * width / side, x1 = max(x0 + 1, (column + 1) * width / side)
                let y0 = row * height / side, y1 = max(y0 + 1, (row + 1) * height / side)
                var sum = (0.0, 0.0, 0.0)
                var count = 0.0
                for y in y0..<min(y1, height) {
                    for x in x0..<min(x1, width) {
                        let i = (y * width + x) * 4
                        sum.0 += Double(rgba[i])
                        sum.1 += Double(rgba[i + 1])
                        sum.2 += Double(rgba[i + 2])
                        count += 1
                    }
                }
                let n = max(count, 1) * 255
                cells.append(RGB(r: sum.0 / n, g: sum.1 / n, b: sum.2 / n))
            }
        }
        return cells
    }

    /// A picture's colour made into background: richer, never so bright
    /// that white text over it is lost, nor so dark that the colour goes.
    /// Greys stay grey.
    public static func shaped(_ c: RGB) -> RGB {
        let high = max(c.r, c.g, c.b), low = min(c.r, c.g, c.b)
        let value = high
        let saturation = high > 0 ? (high - low) / high : 0
        let hue: Double
        if high == low {
            hue = 0
        } else if high == c.r {
            hue = ((c.g - c.b) / (high - low)).truncatingRemainder(dividingBy: 6) / 6
        } else if high == c.g {
            hue = ((c.b - c.r) / (high - low) + 2) / 6
        } else {
            hue = ((c.r - c.g) / (high - low) + 4) / 6
        }
        let richer = min(saturation * 1.35, 0.9)
        let level = min(max(value, 0.22), 0.62)
        return fromHSV(hue: hue < 0 ? hue + 1 : hue, saturation: richer, value: level)
    }

    private static func fromHSV(hue: Double, saturation s: Double, value v: Double) -> RGB {
        guard s > 0 else { return RGB(r: v, g: v, b: v) }
        let h = hue * 6
        let sector = Int(h) % 6
        let f = h - Double(Int(h))
        let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
        switch sector {
        case 0: return RGB(r: v, g: t, b: p)
        case 1: return RGB(r: q, g: v, b: p)
        case 2: return RGB(r: p, g: v, b: t)
        case 3: return RGB(r: p, g: q, b: v)
        case 4: return RGB(r: t, g: p, b: v)
        default: return RGB(r: v, g: p, b: q)
        }
    }

    /// From `from` to `to`, eased, over `duration` seconds since the change.
    public static func blend(_ from: [RGB], _ to: [RGB], elapsed: Double, duration: Double = 1.6) -> [RGB] {
        guard from.count == to.count, duration > 0 else { return to }
        let x = min(max(elapsed / duration, 0), 1)
        let t = x * x * (3 - 2 * x)
        return zip(from, to).map { a, b in
            RGB(r: a.r + (b.r - a.r) * t, g: a.g + (b.g - a.g) * t, b: a.b + (b.b - a.b) * t)
        }
    }

    /// How loud, 0…1, from the root mean square of a buffer of samples:
    /// -50 dB and below is quiet, -12 dB and above full.
    public static func loudness(rms: Double) -> Double {
        guard rms > 0, rms.isFinite else { return 0 }
        let decibels = 20 * log10(rms)
        return min(max((decibels + 50) / 38, 0), 1)
    }

    /// Breathes with the sound rather than beating with it: rises over about
    /// a third of a second and falls back over a second or two. Speech gets
    /// louder and quieter syllable by syllable; followed at once, the whole
    /// screen flickered while someone talked. Now it moves phrase by phrase.
    public static func envelope(previous: Double, input: Double, elapsed: Double) -> Double {
        let time = input > previous ? 0.35 : 0.9
        let keep = exp(-max(elapsed, 0) / time)
        return input + (previous - input) * keep
    }

    /// The mesh's points at `time` seconds, in 0…1, row by row. The corners
    /// stay put, the edge points slide along their edge, the middle one
    /// wanders: each on its own slow cycle, so the flow never repeats in a
    /// way the eye catches. `swing` 0 holds them still.
    public static func meshPoints(at time: Double, swing: Double) -> [(x: Double, y: Double)] {
        var points: [(x: Double, y: Double)] = []
        for row in 0..<side {
            for column in 0..<side {
                let x = Double(column) / Double(side - 1)
                let y = Double(row) / Double(side - 1)
                let i = Double(row * side + column)
                let dx = swing * sin(time * (0.21 + 0.037 * i) + i * 1.7)
                let dy = swing * cos(time * (0.17 + 0.029 * i) + i * 2.3)
                let movesX = row != 0 && row != side - 1 || column != 0 && column != side - 1
                let onSide = column == 0 || column == side - 1
                let onTopOrBottom = row == 0 || row == side - 1
                guard movesX else {
                    points.append((x, y))
                    continue
                }
                points.append((
                    x: onSide ? x : min(max(x + dx, 0.05), 0.95),
                    y: onTopOrBottom ? y : min(max(y + dy, 0.05), 0.95)
                ))
            }
        }
        return points
    }
}
