import Foundation

/// Which translations would be on screen too briefly to be read.
///
/// A viewer reads one label at a time, at
/// `ScreenTextConstants.readingUnitsPerSecond`, and each label only while it
/// is on screen. The labels can all be read so when every stretch of time,
/// from a label appearing to a label leaving, has room for the labels that
/// are on screen only within it: a label alone must fit its own time, labels
/// that appear and leave together must fit that time, and a label on screen
/// for long does not lend its time to short ones that come and go beside it
/// (it can be read before or after them). Over budget, labels are taken out
/// the least important first, then the longest to read, from the shortest
/// stretch that is over, until every stretch fits; one taken out on the way
/// that fits again afterwards comes back. Labels the person showed or
/// changed are never taken out, though their load still counts.
enum ScreenTextReadingBudget {
    /// Reading units of a translation: see `ScreenTextConstants.readingUnitsPerSecond`.
    static func load(_ text: String, constants: ScreenTextConstants = .standard) -> Double {
        text.reduce(0) { total, character in
            if SubtitleLayout.isCJKChar(character) { return total + 1 }
            if character.isLetter || character.isNumber { return total + constants.latinReadingUnit }
            return total
        }
    }

    /// The units a viewer reads in `seconds`.
    static func budget(seconds: Double, constants: ScreenTextConstants = .standard) -> Double {
        max(0, seconds) * constants.readingUnitsPerSecond
    }

    /// Whether the planner hid `item` for this rule before: hidden as
    /// `tooShort` with a translation and a verdict of the model. Texts the
    /// filter finds too short are never shown to the model, so they have no
    /// importance, even when the person typed a translation for one. A
    /// held-back label the person retranslated is still one: it is then
    /// theirs, so the next plan shows it.
    static func wasHeldBack(_ item: ScreenTextDocument.Item) -> Bool {
        item.decision == .hidden && item.reason == .tooShort && item.importance != nil
            && !(item.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The indices among `candidates` (indices of `items`, each with a
    /// translation and a positive duration) to hide so every stretch fits.
    static func overBudget(
        items: [ScreenTextDocument.Item],
        candidates: [Int],
        constants: ScreenTextConstants = .standard
    ) -> Set<Int> {
        // By index, so the loops below need not copy items.
        var loads = [Double](repeating: 0, count: items.count)
        var importances = [Int](repeating: 0, count: items.count)
        var isKept = [Bool](repeating: false, count: items.count)
        var hidden = [Bool](repeating: false, count: items.count)
        let starts = items.map(\.start)
        let ends = items.map(\.end)
        for index in candidates {
            loads[index] = load(items[index].translation ?? "", constants: constants)
            importances[index] = items[index].importance ?? 0
            isKept[index] = items[index].userEdited || items[index].reason == .userShown
        }
        // A tiny slack keeps a label exactly at its budget from failing on rounding.
        let fits = { (load: Double, seconds: Double) in load <= budget(seconds: seconds, constants: constants) + 1e-9 }

        for index in candidates where !isKept[index] && !fits(loads[index], ends[index] - starts[index]) {
            hidden[index] = true
        }

        // The one to take out first: least important, then longest to read,
        // then the later one, so the result does not depend on the order given.
        let takenOutFirst = { (a: Int, b: Int) -> Bool in
            if importances[a] != importances[b] { return importances[a] < importances[b] }
            if loads[a] != loads[b] { return loads[a] > loads[b] }
            if starts[a] != starts[b] { return starts[a] > starts[b] }
            return a > b
        }

        // Taking a label out only makes stretches lighter: a stretch that fits
        // keeps fitting, so the shortest one over budget is found once, in
        // order, rather than after every label taken out. A stretch left with
        // only labels the person chose stays over budget: those are never
        // taken out.
        let grouped = groups(of: candidates.filter { !hidden[$0] }, items: items).map {
            Stretches(group: $0, starts: starts, ends: ends)
        }
        var takenOut: [(index: Int, group: Int)] = []
        for (number, stretches) in grouped.enumerated() {
            var over: [(start: Double, end: Double)] = []
            stretches.visit(loads: loads, hidden: hidden, isKept: isKept) { start, end, load, removable in
                if removable, !fits(load, end - start) { over.append((start, end)) }
                return true
            }
            over.sort { ($0.end - $0.start, $0.start) < ($1.end - $1.start, $1.start) }
            for stretch in over {
                while true {
                    var total = 0.0
                    var next: Int?
                    stretches.within(stretch.start, stretch.end) { index in
                        guard !hidden[index] else { return }
                        total += loads[index]
                        if !isKept[index], next.map({ takenOutFirst(index, $0) }) ?? true { next = index }
                    }
                    guard let next, !fits(total, stretch.end - stretch.start) else { break }
                    hidden[next] = true
                    takenOut.append((next, number))
                }
            }
        }

        // Taking out in that order can go further than needed (a long label
        // of importance 3 after a short one of 2): what fits again comes back,
        // the most important and shortest first.
        for (index, number) in takenOut.sorted(by: { takenOutFirst($1.index, $0.index) }) {
            hidden[index] = false
            let (start, end) = (starts[index], ends[index])
            var fitsAgain = true
            grouped[number].visit(loads: loads, hidden: hidden, isKept: isKept, startingBy: start) { from, to, load, _ in
                if to >= end, !fits(load, to - from) { fitsAgain = false }
                return fitsAgain
            }
            if !fitsAgain { hidden[index] = true }
        }
        return Set(candidates.filter { hidden[$0] })
    }

    /// The stretches of one group of labels: from a label's start to a
    /// label's end after it, holding the labels wholly within. Stretches that
    /// reach across a gap between groups need no check: what they hold is the
    /// sum of what the groups on either side hold.
    private struct Stretches {
        /// Every item's start and end, by index.
        let starts: [Double]
        let ends: [Double]
        let byStart: [Int]
        let byEnd: [Int]
        /// The group's starts, each once, in order.
        let firstTimes: [Double]

        init(group: [Int], starts: [Double], ends: [Double]) {
            self.starts = starts
            self.ends = ends
            byStart = group.sorted { starts[$0] != starts[$1] ? starts[$0] < starts[$1] : $0 < $1 }
            byEnd = group.sorted { ends[$0] != ends[$1] ? ends[$0] < ends[$1] : $0 < $1 }
            var firstTimes: [Double] = []
            for index in byStart where firstTimes.last != starts[index] { firstTimes.append(starts[index]) }
            self.firstTimes = firstTimes
        }

        /// Calls `body` with each label wholly within `start`...`end`.
        func within(_ start: Double, _ end: Double, _ body: (Int) -> Void) {
            var low = 0
            var high = byStart.count
            while low < high {
                let middle = (low + high) / 2
                if starts[byStart[middle]] < start { low = middle + 1 } else { high = middle }
            }
            for index in byStart[low...] {
                if starts[index] >= end { break }
                if ends[index] <= end { body(index) }
            }
        }

        /// Calls `body` with each stretch that starts by `latest`, the reading
        /// load of the labels not hidden wholly within it, and whether any of
        /// those may be taken out, until `body` returns false. The latest
        /// starts come first: the stretches closest around a label are the
        /// likeliest to be over.
        func visit(
            loads: [Double],
            hidden: [Bool],
            isKept: [Bool],
            startingBy latest: Double = .infinity,
            _ body: (_ start: Double, _ end: Double, _ load: Double, _ removable: Bool) -> Bool
        ) {
            for start in firstTimes.reversed() where start <= latest {
                var load = 0.0
                var removable = false
                var end: Double?
                // Labels that leave together end one stretch.
                for index in byEnd where starts[index] >= start && !hidden[index] {
                    if let end, ends[index] != end, !body(start, end, load, removable) { return }
                    load += loads[index]
                    removable = removable || !isKept[index]
                    end = ends[index]
                }
                if let end, !body(start, end, load, removable) { return }
            }
        }
    }

    /// `indices` grouped by overlap in time, each group by start.
    static func groups(of indices: [Int], items: [ScreenTextDocument.Item]) -> [[Int]] {
        let sorted = indices.sorted { items[$0].start != items[$1].start ? items[$0].start < items[$1].start : $0 < $1 }
        var groups: [[Int]] = []
        var groupEnd = -Double.infinity
        for index in sorted {
            let item = items[index]
            if !groups.isEmpty, item.start < groupEnd {
                groups[groups.count - 1].append(index)
                groupEnd = max(groupEnd, item.end)
            } else {
                groups.append([index])
                groupEnd = item.end
            }
        }
        return groups
    }
}
