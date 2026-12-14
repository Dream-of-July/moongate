import Foundation

/// The thresholds of reading text out of a video's frames. Per the speed test
/// (accurate recognition costs about 0.2 s a frame, far more than decoding):
/// every frame that is sampled is compared cheaply, and only some are read.
public struct ScreenTextRecognitionSettings: Sendable, Equatable {
    /// Part of the cache key: bump it when the same video would give other tracks.
    /// 2: a track lasts until the frame after the last one it was seen in.
    /// 3: a text read under `ScreenTextConstants.minimumConfidence` stays when
    /// it was read again (tracks of version 2 lack such name cards).
    /// 4: pieces of one text back to back in one place are one track
    /// (`ScreenTextConstants.joinBoxIoU`).
    public static let recogniserVersion = 4

    /// Seconds between sampled frames (2 a second).
    public var sampleInterval = 0.5
    /// Frames read at the same time, with the same result. Vision leaves most
    /// of the machine idle while it reads one frame. Measured back to back on
    /// an M1 Max, 240 s of 1080p, 157 readings: one at a time 30 s, two 17 s,
    /// three 12 s; with twelve busy processes beside it (load 26 to 80) one
    /// 32 s, three 15 s. More gains little: decoding then takes as long.
    public var concurrentRecognitions = 3
    /// Text is read at most this often, and only when the picture changed.
    public var recognitionInterval = 1.5
    /// While the last reading found text, it is read again at least this often.
    public var forcedIntervalWithText = 4.0
    /// With no text and no change, it is still read this often, so small text
    /// appearing on a still picture is not missed for good.
    public var forcedIntervalIdle = 8.0
    /// Frames are scaled down so their long side is at most this many pixels.
    public var maximumLongSide = 960
    /// The grid of mean brightness a frame is compared by.
    public var gridColumns = 32
    public var gridRows = 18
    /// A cell changed when its brightness (0–255) moved more than this.
    public var cellChangeThreshold = 12
    /// The picture changed when at least this share of the cells changed.
    public var changedCellShare = 0.01
    /// Mean brightness difference of the cells under a text from which the
    /// text is taken to have appeared or gone between two readings.
    public var regionChangeThreshold = 6.0
    /// Smallest text Vision looks for, as a share of the picture height.
    public var minimumTextHeight = 0.02
    /// Readings of one text at two times: at least this similar …
    public var matchTextSimilarity = 0.8
    /// … with boxes overlapping at least this much (IoU).
    public var matchBoxIoU = 0.5

    public init() {}

    public static let standard = ScreenTextRecognitionSettings()

    var cellCount: Int { gridColumns * gridRows }
}

/// One line read in one frame.
public struct ScreenTextFrameLine: Sendable, Equatable {
    public var text: String
    public var box: ScreenTextBox
    public var confidence: Double

    public init(text: String, box: ScreenTextBox, confidence: Double) {
        self.text = text
        self.box = box
        self.confidence = confidence
    }
}

/// Decides which sampled frames are read, and fills in the frames that were
/// not: a text read at two readings is taken to be there in between, a text
/// that came or went is followed over the frames in between by the brightness
/// of the cells under it. Pure: the same frames always give the same result.
///
/// Start and end times are therefore as precise as the sampling (0.5 s) where
/// the cells under the text visibly change, and as precise as the readings
/// (up to `recognitionInterval`) where they do not, such as a caption over a
/// moving picture.
public struct ScreenTextSampler: Sendable {
    public let settings: ScreenTextRecognitionSettings
    public private(set) var observations: [ScreenTextObservation] = []
    /// How many frames were read.
    public private(set) var recognitionCount = 0

    private struct Reading: Sendable {
        var time: Double
        var grid: [UInt8]
        var lines: [ScreenTextFrameLine]
    }

    private var last: Reading?
    private var pending: [(time: Double, grid: [UInt8])] = []

    public init(settings: ScreenTextRecognitionSettings = .standard) {
        self.settings = settings
    }

    /// Whether the frame at `time` should be read. `grid` is its brightness
    /// grid, row by row from the top.
    public func shouldRecognise(time: Double, grid: [UInt8]) -> Bool {
        guard let last else { return true }
        return Self.decision(
            time: time, grid: grid, lastTime: last.time, lastGrid: last.grid, settings: settings
        ).resolve(lastHadText: !last.lines.isEmpty)
    }

    /// Whether a frame is read, given the last frame that was read.
    public enum Decision: Sendable, Equatable {
        case read
        case skip
        /// Read only when the last reading found text: the caller needs that
        /// reading's result first.
        case readIfLastHadText

        public func resolve(lastHadText: Bool) -> Bool {
            switch self {
            case .read: return true
            case .skip: return false
            case .readIfLastHadText: return lastHadText
            }
        }
    }

    /// The rule of `shouldRecognise`, without waiting for the last reading's
    /// lines: readings can then run while later frames are compared, and the
    /// result is the same as reading one frame after the other.
    public static func decision(
        time: Double,
        grid: [UInt8],
        lastTime: Double,
        lastGrid: [UInt8],
        settings: ScreenTextRecognitionSettings
    ) -> Decision {
        let elapsed = time - lastTime
        guard elapsed + 1e-6 >= settings.recognitionInterval else { return .skip }
        if changed(grid, lastGrid, settings: settings) { return .read }
        if elapsed + 1e-6 >= settings.forcedIntervalIdle { return .read }
        return elapsed + 1e-6 >= settings.forcedIntervalWithText ? .readIfLastHadText : .skip
    }

    /// Adds a sampled frame; `lines` is nil for a frame that was not read.
    public mutating func add(time: Double, grid: [UInt8], lines: [ScreenTextFrameLine]?) {
        guard let lines else {
            // Nothing to compare an unread frame with before the first reading.
            if last != nil { pending.append((time, grid)) }
            return
        }
        let reading = Reading(time: time, grid: grid, lines: lines)
        resolvePending(next: reading)
        recognitionCount += 1
        for line in lines { emit(line, at: time, wasRead: true) }
        last = reading
    }

    /// The video ended: the frames after the last reading are settled.
    public mutating func finish() {
        resolvePending(next: nil)
    }

    // MARK: Between two readings

    private mutating func resolvePending(next: Reading?) {
        defer { pending = [] }
        guard let previous = last, !pending.isEmpty else { return }
        let nextLines = next?.lines ?? []
        var matchedNext = Set<Int>()

        for line in previous.lines {
            let match = nextLines.indices.first { index in
                !matchedNext.contains(index) && Self.same(line, nextLines[index], settings: settings)
            }
            if let match {
                // Read before and after: there all along.
                matchedNext.insert(match)
                for frame in pending { emit(line, at: frame.time, wasRead: false) }
            } else {
                // Gone by the next reading: there until the cells under it change.
                for frame in pending {
                    guard Self.regionDifference(frame.grid, previous.grid, box: line.box, settings: settings)
                        <= settings.regionChangeThreshold else { break }
                    emit(line, at: frame.time, wasRead: false)
                }
            }
        }

        guard let next else { return }
        for (index, line) in next.lines.enumerated() where !matchedNext.contains(index) {
            // New at the next reading: there since the cells under it looked like this.
            for frame in pending.reversed() {
                guard Self.regionDifference(frame.grid, next.grid, box: line.box, settings: settings)
                    <= settings.regionChangeThreshold else { break }
                emit(line, at: frame.time, wasRead: false)
            }
        }
    }

    private mutating func emit(_ line: ScreenTextFrameLine, at time: Double, wasRead: Bool) {
        observations.append(ScreenTextObservation(
            time: time, text: line.text, box: line.box, confidence: line.confidence, wasRead: wasRead
        ))
    }

    // MARK: Comparisons

    static func same(
        _ lhs: ScreenTextFrameLine,
        _ rhs: ScreenTextFrameLine,
        settings: ScreenTextRecognitionSettings
    ) -> Bool {
        lhs.box.intersectionOverUnion(rhs.box) >= settings.matchBoxIoU
            && ScreenTextMetrics.similarity(lhs.text, rhs.text) >= settings.matchTextSimilarity
    }

    /// Whether enough cells changed for the picture to count as another one.
    static func changed(_ lhs: [UInt8], _ rhs: [UInt8], settings: ScreenTextRecognitionSettings) -> Bool {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return true }
        var cells = 0
        for index in lhs.indices where abs(Int(lhs[index]) - Int(rhs[index])) > settings.cellChangeThreshold {
            cells += 1
        }
        return Double(cells) / Double(lhs.count) >= settings.changedCellShare
    }

    /// Mean brightness difference of the cells a box covers.
    static func regionDifference(
        _ lhs: [UInt8],
        _ rhs: [UInt8],
        box: ScreenTextBox,
        settings: ScreenTextRecognitionSettings
    ) -> Double {
        guard lhs.count == settings.cellCount, rhs.count == settings.cellCount, box.isUsable else { return .infinity }
        let columns = settings.gridColumns
        let rows = settings.gridRows
        func cell(_ value: Double, _ count: Int) -> Int {
            min(count - 1, max(0, Int((value * Double(count)).rounded(.down))))
        }
        let firstColumn = cell(box.x, columns)
        let lastColumn = max(firstColumn, cell(box.maxX - 1e-9, columns))
        let firstRow = cell(box.y, rows)
        let lastRow = max(firstRow, cell(box.maxY - 1e-9, rows))
        var total = 0
        var count = 0
        for row in firstRow...lastRow {
            for column in firstColumn...lastColumn {
                let index = row * columns + column
                total += abs(Int(lhs[index]) - Int(rhs[index]))
                count += 1
            }
        }
        return count > 0 ? Double(total) / Double(count) : .infinity
    }
}
