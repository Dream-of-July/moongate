import Foundation

/// Which translations would be on screen too briefly to be read.
///
/// Labels that overlap in time form one group (a chain of overlaps is one
/// group); a group's reading load, the sum of its labels', must fit the time
/// from the first of them appearing to the last leaving, at
/// `ScreenTextConstants.readingUnitsPerSecond`. Each label must also fit its
/// own time on screen. Over budget, labels are taken out the least important
/// first, then the longest to read, until every group fits; one taken out on
/// the way that fits again afterwards comes back. Labels the person showed or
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
    /// `tooShort` with a translation the person did not touch. (Texts the
    /// filter finds too short are never translated, so they are not these.)
    static func wasHeldBack(_ item: ScreenTextDocument.Item) -> Bool {
        item.decision == .hidden && item.reason == .tooShort && !item.userEdited
            && !(item.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The indices among `candidates` (indices of `items`, each with a
    /// translation and a positive duration) to hide so every group fits.
    static func overBudget(
        items: [ScreenTextDocument.Item],
        candidates: [Int],
        constants: ScreenTextConstants = .standard
    ) -> Set<Int> {
        let loads = Dictionary(uniqueKeysWithValues: candidates.map {
            ($0, load(items[$0].translation ?? "", constants: constants))
        })
        let isKept = { (index: Int) in items[index].userEdited || items[index].reason == .userShown }
        // A tiny slack keeps a label exactly at its budget from failing on rounding.
        let fits = { (load: Double, seconds: Double) in load <= budget(seconds: seconds, constants: constants) + 1e-9 }

        var hidden: Set<Int> = []
        for index in candidates where !isKept(index) && !fits(loads[index] ?? 0, items[index].duration) {
            hidden.insert(index)
        }

        // The one to take out first: least important, then longest to read,
        // then the later one, so the result does not depend on the order given.
        let takenOutFirst = { (a: Int, b: Int) -> Bool in
            let (x, y) = (items[a], items[b])
            if (x.importance ?? 0) != (y.importance ?? 0) { return (x.importance ?? 0) < (y.importance ?? 0) }
            if loads[a] != loads[b] { return (loads[a] ?? 0) > (loads[b] ?? 0) }
            if x.start != y.start { return x.start > y.start }
            return a > b
        }

        // A group left with only labels the person chose stays over budget:
        // those are never taken out.
        var takenOut: [Int] = []
        while true {
            let remaining = candidates.filter { !hidden.contains($0) }
            let next = groups(of: remaining, items: items).lazy.compactMap { group -> Int? in
                let start = group.map { items[$0].start }.min() ?? 0
                let end = group.map { items[$0].end }.max() ?? 0
                guard !fits(group.reduce(0) { $0 + (loads[$1] ?? 0) }, end - start) else { return nil }
                return group.filter { !isKept($0) }.min(by: takenOutFirst)
            }.first
            guard let next else { break }
            hidden.insert(next)
            takenOut.append(next)
        }

        // Taking out in that order can go further than needed (a long label
        // of importance 3 after a short one of 2): what fits again comes back,
        // the most important and shortest first.
        for index in takenOut.sorted(by: { takenOutFirst($1, $0) }) {
            hidden.remove(index)
            let remaining = candidates.filter { !hidden.contains($0) }
            let fitsAgain = groups(of: remaining, items: items).first { $0.contains(index) }.map { group in
                let start = group.map { items[$0].start }.min() ?? 0
                let end = group.map { items[$0].end }.max() ?? 0
                return fits(group.reduce(0) { $0 + (loads[$1] ?? 0) }, end - start)
            } ?? false
            if !fitsAgain { hidden.insert(index) }
        }
        return hidden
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
