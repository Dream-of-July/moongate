import Foundation

/// One line of text the recogniser found in one frame.
public struct ScreenTextObservation: Sendable, Equatable {
    /// Seconds into the video; lines of one frame share the same time.
    public var time: Double
    public var text: String
    public var box: ScreenTextBox
    /// 0–1.
    public var confidence: Double

    public init(time: Double, text: String, box: ScreenTextBox, confidence: Double) {
        self.time = time
        self.text = text
        self.box = box
        self.confidence = confidence
    }
}

/// One text followed over the frames it was seen in.
public struct ScreenTextTrack: Sendable, Equatable {
    public struct Sample: Sendable, Equatable {
        public var time: Double
        public var box: ScreenTextBox

        public init(time: Double, box: ScreenTextBox) {
            self.time = time
            self.box = box
        }
    }

    /// How much the text moved while it was on screen.
    public struct Drift: Sendable, Equatable {
        /// The farthest a sample's centre is from the median centre, as a share
        /// of the picture (the larger of the horizontal and vertical shares).
        public var centre: Double
        /// Tallest sample against the shortest, minus one.
        public var heightChange: Double

        public init(centre: Double = 0, heightChange: Double = 0) {
            self.centre = centre
            self.heightChange = heightChange
        }
    }

    /// The reading most samples agree on, weighted by confidence. Lines of a
    /// block are joined with "\n".
    public var text: String
    /// Time of the first frame the text was seen in, and of the last one plus
    /// the time a sampled frame stands for (see `ScreenTextTracker.tracks`).
    public var start: Double
    public var end: Double
    /// Median of the sample boxes.
    public var box: ScreenTextBox
    public var samples: [Sample]
    public var drift: Drift
    public var meanConfidence: Double

    public init(
        text: String,
        start: Double,
        end: Double,
        box: ScreenTextBox,
        samples: [Sample] = [],
        drift: Drift = Drift(),
        meanConfidence: Double = 1
    ) {
        self.text = text
        self.start = start
        self.end = end
        self.box = box
        self.samples = samples
        self.drift = drift
        self.meanConfidence = meanConfidence
    }

    public var duration: Double { max(0, end - start) }
}

/// Turns what the recogniser saw frame by frame into texts with a start, an
/// end and a place. Pure: the same observations always give the same tracks.
public enum ScreenTextTracker {
    /// - Parameter frameInterval: seconds between sampled frames. A text seen
    ///   in one frame is on screen until about the next one, so a track ends
    ///   this long after its last sample: a text seen in three frames half a
    ///   second apart lasts 1.5 s, not 1 s. 0 ends a track at its last sample.
    public static func tracks(
        from observations: [ScreenTextObservation],
        constants: ScreenTextConstants = .standard,
        frameInterval: Double = 0
    ) -> [ScreenTextTrack] {
        let usable = observations.filter {
            $0.time.isFinite && $0.confidence.isFinite && $0.confidence >= constants.minimumConfidence
                && $0.box.isUsable && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let frames = Dictionary(grouping: usable, by: \.time).sorted { $0.key < $1.key }

        var builders: [Builder] = []
        for (time, lines) in frames {
            let found = blocks(in: lines, constants: constants)
            // Every pairing of a block with a track that is still open, best first.
            var pairings: [(score: Double, block: Int, builder: Int)] = []
            for (builderIndex, builder) in builders.enumerated()
            where time - builder.lastTime <= constants.linkMaximumGap {
                for (blockIndex, block) in found.enumerated() {
                    let overlap = block.box.intersectionOverUnion(builder.lastBox)
                    guard overlap >= constants.linkBoxIoU else { continue }
                    let similarity = linkSimilarity(block, builder, constants: constants)
                    guard similarity >= constants.linkTextSimilarity else { continue }
                    pairings.append((similarity + overlap, blockIndex, builderIndex))
                }
            }
            pairings.sort {
                $0.score != $1.score ? $0.score > $1.score
                    : $0.builder != $1.builder ? $0.builder < $1.builder : $0.block < $1.block
            }
            var takenBlocks = Set<Int>()
            var takenBuilders = Set<Int>()
            for pairing in pairings
            where !takenBlocks.contains(pairing.block) && !takenBuilders.contains(pairing.builder) {
                takenBlocks.insert(pairing.block)
                takenBuilders.insert(pairing.builder)
                builders[pairing.builder].add(found[pairing.block], at: time)
            }
            for (index, block) in found.enumerated() where !takenBlocks.contains(index) {
                builders.append(Builder(block, at: time))
            }
        }

        let extra = frameInterval.isFinite ? max(0, frameInterval) : 0
        return builders.map { $0.track(extendedBy: extra) }.sorted {
            $0.start != $1.start ? $0.start < $1.start
                : $0.box.y != $1.box.y ? $0.box.y < $1.box.y : $0.box.x < $1.box.x
        }
    }

    /// How alike a block and a track's reading are. A block that has a line
    /// more or less than the reading (one frame caught the second line of a
    /// question, the next did not) is the same text when every line of the
    /// shorter one is in the longer one.
    private static func linkSimilarity(_ block: Block, _ builder: Builder, constants: ScreenTextConstants) -> Double {
        let whole = ScreenTextMetrics.similarity(block.normalizedText, builder.normalizedReading)
        guard whole < constants.linkTextSimilarity else { return whole }
        let blockLines = block.text.split(separator: "\n").map(String.init)
        let readingLines = builder.reading.split(separator: "\n").map(String.init)
        guard blockLines.count != readingLines.count, !blockLines.isEmpty, !readingLines.isEmpty else { return whole }
        let (fewer, more) = blockLines.count < readingLines.count ? (blockLines, readingLines) : (readingLines, blockLines)
        let contained = fewer.allSatisfy { line in
            more.contains { ScreenTextMetrics.similarity(line, $0) >= constants.linkTextSimilarity }
        }
        return contained ? constants.linkTextSimilarity : whole
    }

    // MARK: Blocks

    struct Block {
        var text: String
        var normalizedText: [Character]
        var box: ScreenTextBox
        var confidence: Double
    }

    /// Lines of one frame that belong together (a chat bubble, a sign with
    /// several lines), each group as one block.
    static func blocks(in lines: [ScreenTextObservation], constants: ScreenTextConstants) -> [Block] {
        let ordered = lines.sorted {
            $0.box.y != $1.box.y ? $0.box.y < $1.box.y : $0.box.x < $1.box.x
        }
        var group = Array(ordered.indices)
        func root(_ index: Int) -> Int {
            var index = index
            while group[index] != index { index = group[index] }
            return index
        }
        for first in ordered.indices {
            for second in ordered.indices where second > first {
                let upper = ordered[first].box
                let lower = ordered[second].box
                let gap = max(0, max(upper.y, lower.y) - min(upper.maxY, lower.maxY))
                guard gap < constants.blockLineGapRatio * min(upper.height, lower.height),
                      upper.horizontalOverlap(lower) > 0 else { continue }
                let (a, b) = (root(first), root(second))
                if a != b { group[max(a, b)] = min(a, b) }
            }
        }
        var members: [Int: [ScreenTextObservation]] = [:]
        for index in ordered.indices { members[root(index), default: []].append(ordered[index]) }
        return members.keys.sorted().map { key in
            let lines = members[key] ?? []
            let text = lines.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
            return Block(
                text: text,
                normalizedText: ScreenTextMetrics.normalized(text),
                box: lines.dropFirst().reduce(lines[0].box) { $0.union($1.box) },
                confidence: lines.map(\.confidence).reduce(0, +) / Double(lines.count)
            )
        }
    }

    // MARK: Tracks

    private struct Builder {
        var samples: [ScreenTextTrack.Sample] = []
        var confidences: [Double] = []
        /// Lines of each sample's block.
        var lineCounts: [Int] = []
        /// Confidence each reading collected, and when it was first seen.
        var readings: [String: (weight: Double, order: Int)] = [:]
        var reading = ""
        var normalizedReading: [Character] = []

        var lastTime: Double { samples[samples.count - 1].time }
        var lastBox: ScreenTextBox { samples[samples.count - 1].box }

        init(_ block: Block, at time: Double) {
            add(block, at: time)
        }

        mutating func add(_ block: Block, at time: Double) {
            samples.append(ScreenTextTrack.Sample(time: time, box: block.box))
            confidences.append(block.confidence)
            lineCounts.append(ScreenTextMetrics.lineCount(block.text))
            let entry = readings[block.text] ?? (0, readings.count)
            readings[block.text] = (entry.weight + block.confidence, entry.order)
            let best = readings.max {
                $0.value.weight != $1.value.weight ? $0.value.weight < $1.value.weight : $0.value.order > $1.value.order
            }
            if let best, best.key != reading {
                reading = best.key
                normalizedReading = ScreenTextMetrics.normalized(best.key)
            }
        }

        func track(extendedBy frameInterval: Double) -> ScreenTextTrack {
            let boxes = samples.map(\.box)
            let median = ScreenTextBox(
                x: ScreenTextMetrics.median(boxes.map(\.x)),
                y: ScreenTextMetrics.median(boxes.map(\.y)),
                width: ScreenTextMetrics.median(boxes.map(\.width)),
                height: ScreenTextMetrics.median(boxes.map(\.height))
            )
            let centre = boxes.map { max(abs($0.midX - median.midX), abs($0.midY - median.midY)) }.max() ?? 0
            // Growth is compared among samples with as many lines: a block that
            // caught one line more is taller without having grown.
            let heightChange = Dictionary(grouping: zip(boxes, lineCounts), by: \.1).values.map { group in
                let heights = group.map(\.0.height)
                let shortest = heights.min() ?? 0
                return shortest > 0 ? (heights.max() ?? shortest) / shortest - 1 : 0
            }.max() ?? 0
            return ScreenTextTrack(
                text: reading,
                start: samples[0].time,
                end: lastTime + frameInterval,
                box: median,
                samples: samples,
                drift: ScreenTextTrack.Drift(centre: centre, heightChange: heightChange),
                meanConfidence: confidences.reduce(0, +) / Double(confidences.count)
            )
        }
    }
}
