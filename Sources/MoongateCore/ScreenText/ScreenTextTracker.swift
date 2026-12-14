import Foundation

/// One line of text the recogniser found in one frame.
public struct ScreenTextObservation: Sendable, Equatable {
    /// Seconds into the video; lines of one frame share the same time.
    public var time: Double
    public var text: String
    public var box: ScreenTextBox
    /// 0–1.
    public var confidence: Double
    /// false when this frame was not read itself: the sampler took the line
    /// to be there from the readings around it. Only frames that were read
    /// count as sightings of an unsure text
    /// (`ScreenTextConstants.lowConfidenceMinimumSightings`).
    public var wasRead: Bool

    public init(time: Double, text: String, box: ScreenTextBox, confidence: Double, wasRead: Bool = true) {
        self.time = time
        self.text = text
        self.box = box
        self.confidence = confidence
        self.wasRead = wasRead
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
    ///
    /// Texts the recogniser is unsure of (under `minimumConfidence`, down to
    /// `lowConfidenceFloor`) are kept when they were read again: every line
    /// is first followed on its own, and the unsure lines of a text that
    /// were read in fewer than `lowConfidenceMinimumSightings` frames are
    /// dropped before anything is grouped, even when the text was read sure
    /// in other frames, so a single unsure reading cannot widen, join or
    /// reword any text. A track with no line at `minimumConfidence` that was
    /// read in fewer frames is dropped as well.
    ///
    /// Pieces of one text that follow each other in one place are joined
    /// last (`joined(_:constants:)`).
    public static func tracks(
        from observations: [ScreenTextObservation],
        constants: ScreenTextConstants = .standard,
        frameInterval: Double = 0
    ) -> [ScreenTextTrack] {
        let usable = observations.filter {
            $0.time.isFinite && $0.confidence.isFinite && $0.confidence >= constants.lowConfidenceFloor
                && $0.box.isUsable && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var unrepeated = Set<Int>()
        for builder in link(usable, groupingLines: false, constants: constants) {
            let unsure = builder.members.filter { usable[$0].confidence < constants.minimumConfidence }
            if unsure.filter({ usable[$0].wasRead }).count < constants.lowConfidenceMinimumSightings {
                unrepeated.formUnion(unsure)
            }
        }
        let repeated = usable.indices.filter { !unrepeated.contains($0) }.map { usable[$0] }

        let extra = frameInterval.isFinite ? max(0, frameInterval) : 0
        return joined(link(repeated, groupingLines: true, constants: constants), constants: constants)
            .filter { !$0.isUnsure(constants) }
            .map { $0.track(extendedBy: extra) }
            .sorted {
                $0.start != $1.start ? $0.start < $1.start
                    : $0.box.y != $1.box.y ? $0.box.y < $1.box.y : $0.box.x < $1.box.x
            }
    }

    /// Follows the blocks of each frame over the frames. `groupingLines`
    /// false makes every line a block of its own.
    private static func link(
        _ observations: [ScreenTextObservation],
        groupingLines: Bool,
        constants: ScreenTextConstants
    ) -> [Builder] {
        let frames = Dictionary(grouping: observations.indices, by: { observations[$0].time }).sorted { $0.key < $1.key }

        var builders: [Builder] = []
        for (time, indices) in frames {
            let found = groupingLines
                ? blocks(in: indices.map { (index: $0, line: observations[$0]) }, constants: constants)
                : indices.map { Block(observations[$0], index: $0, minimumConfidence: constants.minimumConfidence) }.sorted {
                    $0.box.y != $1.box.y ? $0.box.y < $1.box.y : $0.box.x < $1.box.x
                }
            // Every pairing of a block with a track that is still open, best
            // first; a block with a line the recogniser is sure of before
            // one without, so an unsure reading never takes a sure text's
            // track away from it.
            var pairings: [(sure: Bool, score: Double, block: Int, builder: Int)] = []
            for (builderIndex, builder) in builders.enumerated()
            where time - builder.lastTime <= constants.linkMaximumGap {
                for (blockIndex, block) in found.enumerated() {
                    // Where both have a sure line, those lines are compared:
                    // an unsure line coming or going beside a sure text
                    // changes the block's box, not the text.
                    let overlap = if let anchor = block.anchorBox, let last = builder.lastAnchorBox {
                        anchor.intersectionOverUnion(last)
                    } else {
                        block.box.intersectionOverUnion(builder.lastBox)
                    }
                    guard overlap >= constants.linkBoxIoU else { continue }
                    let similarity = linkSimilarity(block, builder, constants: constants)
                    guard similarity >= constants.linkTextSimilarity else { continue }
                    let sure = block.bestConfidence >= constants.minimumConfidence
                    pairings.append((sure, similarity + overlap, blockIndex, builderIndex))
                }
            }
            pairings.sort {
                $0.sure != $1.sure ? $0.sure
                    : $0.score != $1.score ? $0.score > $1.score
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
        return builders
    }

    /// How alike a block and a track's reading are. A block that has a line
    /// more or less than the reading (one frame caught the second line of a
    /// question, the next did not) is the same text when every line of the
    /// shorter one is in the longer one.
    private static func linkSimilarity(_ block: Block, _ builder: Builder, constants: ScreenTextConstants) -> Double {
        similarity(block.text, block.normalizedText, builder.reading, builder.normalizedReading, constants: constants)
    }

    /// `linkSimilarity` of two texts, each with its `ScreenTextMetrics.normalized` form.
    private static func similarity(
        _ text: String, _ normalized: [Character],
        _ otherText: String, _ otherNormalized: [Character],
        constants: ScreenTextConstants
    ) -> Double {
        let whole = ScreenTextMetrics.similarity(normalized, otherNormalized)
        guard whole < constants.linkTextSimilarity else { return whole }
        let blockLines = text.split(separator: "\n").map(String.init)
        let readingLines = otherText.split(separator: "\n").map(String.init)
        guard blockLines.count != readingLines.count, !blockLines.isEmpty, !readingLines.isEmpty else { return whole }
        let (fewer, more) = blockLines.count < readingLines.count ? (blockLines, readingLines) : (readingLines, blockLines)
        let contained = fewer.allSatisfy { line in
            more.contains { ScreenTextMetrics.similarity(line, $0) >= constants.linkTextSimilarity }
        }
        return contained ? constants.linkTextSimilarity : whole
    }

    /// Joins tracks of one text that follow each other in one place: the
    /// later one starts after the earlier one's last sample, within
    /// `linkMaximumGap`, with a reading as alike as linking asks
    /// (`linkSimilarity`) and its first block over the earlier one's last
    /// (`joinBoxIoU`). Linking compares the sure lines of blocks where both
    /// have some, so a block whose second line turns sure or unsure from
    /// one frame to the next starts a new track in the same place. The same
    /// text elsewhere, or there at the same time, stays apart. Chains are
    /// joined: tracks are taken in the order they start, and each joins the
    /// best of the tracks before it, already joined, it follows.
    private static func joined(_ builders: [Builder], constants: ScreenTextConstants) -> [Builder] {
        let order = builders.indices.sorted {
            builders[$0].firstTime != builders[$1].firstTime ? builders[$0].firstTime < builders[$1].firstTime : $0 < $1
        }
        var result: [Builder] = []
        for index in order {
            let piece = builders[index]
            var best: (score: Double, target: Int)?
            for (target, earlier) in result.enumerated() {
                let gap = piece.firstTime - earlier.lastTime
                guard gap > 0, gap <= constants.linkMaximumGap else { continue }
                let overlap = piece.firstBox.intersectionOverUnion(earlier.lastBox)
                guard overlap >= constants.joinBoxIoU else { continue }
                let alike = similarity(
                    piece.reading, piece.normalizedReading, earlier.reading, earlier.normalizedReading,
                    constants: constants
                )
                guard alike >= constants.linkTextSimilarity else { continue }
                if best.map({ alike + overlap > $0.score }) ?? true { best = (alike + overlap, target) }
            }
            if let best { result[best.target].append(piece) } else { result.append(piece) }
        }
        return result
    }

    // MARK: Blocks

    struct Block {
        var text: String
        var normalizedText: [Character]
        var box: ScreenTextBox
        /// Mean of the lines.
        var confidence: Double
        /// The surest line's.
        var bestConfidence: Double
        /// Around the lines at `minimumConfidence`; nil when there are none.
        var anchorBox: ScreenTextBox?
        /// Whether the frame was read (not filled in by the sampler).
        var wasRead: Bool
        /// Indices of the lines in the observations being linked.
        var members: [Int]

        init(_ line: ScreenTextObservation, index: Int, minimumConfidence: Double) {
            self.init(lines: [(index, line)], minimumConfidence: minimumConfidence)
        }

        init(lines: [(index: Int, line: ScreenTextObservation)], minimumConfidence: Double) {
            text = lines.map { $0.line.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
            normalizedText = ScreenTextMetrics.normalized(text)
            box = lines.dropFirst().reduce(lines[0].line.box) { $0.union($1.line.box) }
            confidence = lines.map(\.line.confidence).reduce(0, +) / Double(lines.count)
            bestConfidence = lines.map(\.line.confidence).max() ?? 0
            let sure = lines.filter { $0.line.confidence >= minimumConfidence }
            anchorBox = sure.first.map { first in sure.dropFirst().reduce(first.line.box) { $0.union($1.line.box) } }
            wasRead = lines.contains { $0.line.wasRead }
            members = lines.map(\.index)
        }
    }

    /// Lines of one frame that belong together (a chat bubble, a sign with
    /// several lines), each group as one block. Lines the recogniser is sure
    /// of are grouped first, as if no other line were there; an unsure line
    /// then joins at most one of those groups, so it never makes one block of
    /// two sure texts.
    static func blocks(
        in lines: [(index: Int, line: ScreenTextObservation)],
        constants: ScreenTextConstants
    ) -> [Block] {
        let ordered = lines.sorted {
            $0.line.box.y != $1.line.box.y ? $0.line.box.y < $1.line.box.y : $0.line.box.x < $1.line.box.x
        }
        let sure = ordered.map { $0.line.confidence >= constants.minimumConfidence }
        var group = Array(ordered.indices)
        /// Per root: whether its group has a sure line.
        var hasSure = sure
        func root(_ index: Int) -> Int {
            var index = index
            while group[index] != index { index = group[index] }
            return index
        }
        for sureOnly in [true, false] {
            for first in ordered.indices {
                for second in ordered.indices where second > first {
                    // Pairs of sure lines are joined in the first round, every other pair in the second.
                    guard (sure[first] && sure[second]) == sureOnly else { continue }
                    let upper = ordered[first].line.box
                    let lower = ordered[second].line.box
                    let gap = max(0, max(upper.y, lower.y) - min(upper.maxY, lower.maxY))
                    guard gap < constants.blockLineGapRatio * min(upper.height, lower.height),
                          upper.horizontalOverlap(lower) > 0 else { continue }
                    let (a, b) = (root(first), root(second))
                    guard a != b, sureOnly || !(hasSure[a] && hasSure[b]) else { continue }
                    group[max(a, b)] = min(a, b)
                    hasSure[min(a, b)] = hasSure[a] || hasSure[b]
                }
            }
        }
        var members: [Int: [(index: Int, line: ScreenTextObservation)]] = [:]
        for index in ordered.indices { members[root(index), default: []].append(ordered[index]) }
        return members.keys.sorted().map { Block(lines: members[$0] ?? [], minimumConfidence: constants.minimumConfidence) }
    }

    // MARK: Tracks

    private struct Builder {
        var samples: [ScreenTextTrack.Sample] = []
        /// Each sample's `Block.anchorBox`.
        var anchors: [ScreenTextBox?] = []
        var confidences: [Double] = []
        /// The surest line of any sample.
        var bestConfidence = 0.0
        /// Samples of frames that were read.
        var readCount = 0
        /// Indices of every line taken in.
        var members: [Int] = []
        /// Lines of each sample's block.
        var lineCounts: [Int] = []
        /// Confidence each reading collected, and when it was first seen.
        var readings: [String: (weight: Double, order: Int)] = [:]
        var reading = ""
        var normalizedReading: [Character] = []

        var firstTime: Double { samples[0].time }
        var firstBox: ScreenTextBox { samples[0].box }
        var lastTime: Double { samples[samples.count - 1].time }
        var lastBox: ScreenTextBox { samples[samples.count - 1].box }
        var lastAnchorBox: ScreenTextBox? { anchors[anchors.count - 1] }

        init(_ block: Block, at time: Double) {
            add(block, at: time)
        }

        mutating func add(_ block: Block, at time: Double) {
            samples.append(ScreenTextTrack.Sample(time: time, box: block.box))
            anchors.append(block.anchorBox)
            confidences.append(block.confidence)
            bestConfidence = max(bestConfidence, block.bestConfidence)
            if block.wasRead { readCount += 1 }
            members += block.members
            lineCounts.append(ScreenTextMetrics.lineCount(block.text))
            let entry = readings[block.text] ?? (0, readings.count)
            readings[block.text] = (entry.weight + block.confidence, entry.order)
            chooseReading()
        }

        /// Takes in a track that starts after this one's last sample, as if
        /// its blocks had been added one by one.
        mutating func append(_ later: Builder) {
            samples += later.samples
            anchors += later.anchors
            confidences += later.confidences
            bestConfidence = max(bestConfidence, later.bestConfidence)
            readCount += later.readCount
            members += later.members
            lineCounts += later.lineCounts
            for (text, entry) in later.readings.sorted(by: { $0.value.order < $1.value.order }) {
                let existing = readings[text] ?? (0, readings.count)
                readings[text] = (existing.weight + entry.weight, existing.order)
            }
            chooseReading()
        }

        /// The reading with the most confidence collected; on a tie, the one seen first.
        private mutating func chooseReading() {
            let best = readings.max {
                $0.value.weight != $1.value.weight ? $0.value.weight < $1.value.weight : $0.value.order > $1.value.order
            }
            if let best, best.key != reading {
                reading = best.key
                normalizedReading = ScreenTextMetrics.normalized(best.key)
            }
        }

        /// No line at `minimumConfidence`, and read in too few frames.
        func isUnsure(_ constants: ScreenTextConstants) -> Bool {
            bestConfidence < constants.minimumConfidence && readCount < constants.lowConfidenceMinimumSightings
        }

        func track(extendedBy frameInterval: Double) -> ScreenTextTrack {
            let boxes = samples.map(\.box)
            let median = Self.median(boxes)
            // Movement is measured on the sure lines where there are some, so
            // an unsure line coming and going does not make a text move, and
            // on the whole blocks, so a line turning sure (the sure lines'
            // box takes it in) does not either: the stiller of the two counts.
            // This holds for every track, joined from pieces or linked whole.
            let anchored = zip(boxes, anchors).map { $1 ?? $0 }
            let centre = min(Self.centreDrift(anchored), Self.centreDrift(boxes))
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

        /// The median of every side.
        private static func median(_ boxes: [ScreenTextBox]) -> ScreenTextBox {
            ScreenTextBox(
                x: ScreenTextMetrics.median(boxes.map(\.x)),
                y: ScreenTextMetrics.median(boxes.map(\.y)),
                width: ScreenTextMetrics.median(boxes.map(\.width)),
                height: ScreenTextMetrics.median(boxes.map(\.height))
            )
        }

        /// The farthest a centre is from the median box's.
        private static func centreDrift(_ boxes: [ScreenTextBox]) -> Double {
            let middle = median(boxes)
            return boxes.map { max(abs($0.midX - middle.midX), abs($0.midY - middle.midY)) }.max() ?? 0
        }
    }
}
