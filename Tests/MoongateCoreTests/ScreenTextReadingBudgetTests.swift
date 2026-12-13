import XCTest
@testable import Moongate
@testable import MoongateCore

final class ScreenTextReadingBudgetTests: XCTestCase {
    private typealias Box = ScreenTextBox
    private typealias Item = ScreenTextDocument.Item

    private let layout = SubtitleLayout(aspect: 16.0 / 9.0)

    private func item(
        _ id: String,
        _ translation: String,
        start: Double,
        end: Double,
        importance: Int? = 2,
        box: Box = Box(x: 0.2, y: 0.4, width: 0.2, height: 0.05),
        reason: ScreenTextDocument.Reason = .important,
        userEdited: Bool = false
    ) -> Item {
        Item(
            id: id, start: start, end: end, box: box, original: "TEXT", translation: translation,
            decision: .shown, reason: reason, importance: importance, userEdited: userEdited
        )
    }

    /// The seven shown items of a real check (a fast product montage,
    /// 2026-12-13): each on screen for 1.5 s, two or three at once, with
    /// 31, 37.3 and 28.3 units of reading against a budget of 18.
    private var montage: [Item] {
        [
            item("t22", "能用高中生懂的方式解释超音速飞机吗", start: 16, end: 17.5, importance: 3,
                 box: Box(x: 0.4250, y: 0.2696, width: 0.5609, height: 0.1008)),
            item("t23", "当然，用高中水平讲讲超音速飞机", start: 16, end: 17.5, importance: 2,
                 box: Box(x: 0.0686, y: 0.5038, width: 0.7711, height: 0.0611)),
            item("t55", "票：正在查余票，4:30或7:30，感兴趣吗？好，订2张，就7:30", start: 29.5, end: 31, importance: 3,
                 box: Box(x: 0.5850, y: 0.1333, width: 0.1723, height: 0.4135)),
            item("t56", "浏览器 正在选座…", start: 29.5, end: 31, importance: 2,
                 box: Box(x: 0.4528, y: 0.3445, width: 0.0667, height: 0.1814)),
            item("t57", "找到两个好座位！正在算总价…", start: 29.5, end: 31, importance: 2,
                 box: Box(x: 0.1420, y: 0.5803, width: 0.2111, height: 0.2153)),
            item("t65", "女士抽褶娃娃款吊带衫，S码 / UNIQLO", start: 35.5, end: 37, importance: 2,
                 box: Box(x: 0.4944, y: 0.4348, width: 0.1484, height: 0.1212)),
            item("t66", "这款吊带衫采用喇叭形荷叶边下摆", start: 35.5, end: 37, importance: 2,
                 box: Box(x: 0.4341, y: 0.6687, width: 0.1274, height: 0.1235)),
        ]
    }

    private func load(_ text: String) -> Double { ScreenTextReadingBudget.load(text) }

    // MARK: Load

    func testReadingLoadCountsCJKWholeOtherLettersAThirdAndPunctuationNothing() {
        XCTAssertEqual(ScreenTextConstants.standard.readingUnitsPerSecond, 12)
        XCTAssertEqual(load("营业中"), 3)
        XCTAssertEqual(load("こんにちは"), 5, accuracy: 1e-12)
        XCTAssertEqual(load("안녕"), 2, accuracy: 1e-12)
        XCTAssertEqual(load("Seated"), 2, accuracy: 1e-12, "a Latin word of six letters")
        XCTAssertEqual(load("，。！？…/ ：  -"), 0)
        // 15 Chinese characters and 10 digits.
        XCTAssertEqual(load("票：正在查余票，4:30或7:30，感兴趣吗？好，订2张，就7:30"), 15 + 10.0 / 3, accuracy: 1e-12)
        XCTAssertEqual(ScreenTextReadingBudget.budget(seconds: 1.5), 18)
    }

    // MARK: The real montage

    func testOnlyOneLabelOfEachCrowdedMomentOfARealMontageIsLeft() {
        let items = montage
        let hidden = ScreenTextReadingBudget.overBudget(items: items, candidates: Array(items.indices))
        XCTAssertEqual(Set(hidden.map { items[$0].id }), ["t23", "t55", "t57", "t66"])

        let plan = ScreenTextPlacement.plan(items: items, layout: layout, subtitles: [])
        XCTAssertEqual(plan.labels.map(\.itemID), ["t22", "t56", "t65"])
        for held in plan.items where ["t23", "t55", "t57", "t66"].contains(held.id) {
            XCTAssertEqual(held.decision, .hidden, held.id)
            XCTAssertEqual(held.reason, .tooShort, held.id)
            XCTAssertNil(held.placement, held.id)
            XCTAssertNotNil(held.translation, "the translation is kept")
        }
        // Every moment left fits its 1.5 s.
        for label in plan.labels {
            let together = plan.labels.filter { $0.start < label.end && label.start < $0.end }
            let total = together.reduce(0.0) { sum, drawn in
                sum + load(items.first { $0.id == drawn.itemID }?.translation ?? "")
            }
            XCTAssertLessThanOrEqual(total, 18, label.itemID)
        }
        XCTAssertEqual(ScreenTextPlacement.plan(items: plan.items, layout: layout, subtitles: []), plan)
    }

    func testWhyEachOfTheMontageGoesOrStays() {
        let items = montage
        let loads = items.map { load($0.translation ?? "") }
        // 16–17.5: 17 + 14 > 18; the question (importance 3) stays, the answer (2) goes.
        XCTAssertEqual(loads[0], 17)
        XCTAssertEqual(loads[1], 14)
        // 29.5–31: the ticket chat alone is 18.3, one digit over its 1.5 s,
        // so it goes although it matters most; of the two left, of importance 2
        // both, the longer (12) goes and the browser line (7) stays.
        XCTAssertEqual(loads[2], 15 + 10.0 / 3, accuracy: 1e-12)
        XCTAssertGreaterThan(loads[2], ScreenTextReadingBudget.budget(seconds: 1.5))
        XCTAssertEqual(loads[3], 7)
        XCTAssertEqual(loads[4], 12)
        // 35.5–37: both of importance 2; the longer (15 against 13.3) goes.
        XCTAssertEqual(loads[5], 11 + 7.0 / 3, accuracy: 1e-12)
        XCTAssertEqual(loads[6], 15)
    }

    func testOneTakenOutOnTheWayComesBackWhenItFitsAgain() {
        // The person's 11 units leave room for 7: the short one of importance 2
        // goes first, then the long one of 3 is still too much and goes too;
        // after that the short one fits again.
        let items = [
            item("mine", String(repeating: "我", count: 11), start: 0, end: 1.5, userEdited: true),
            item("long", String(repeating: "长", count: 17), start: 0, end: 1.5, importance: 3),
            item("short", String(repeating: "短", count: 7), start: 0, end: 1.5, importance: 2),
        ]
        XCTAssertEqual(ScreenTextReadingBudget.overBudget(items: items, candidates: [0, 1, 2]), [1])
    }

    // MARK: Single labels

    func testALabelTooLongForItsOwnTimeIsHidden() {
        let long = String(repeating: "长", count: 20)
        let brief = ScreenTextPlacement.plan(items: [item("a", long, start: 0, end: 1.5)], layout: layout)
        XCTAssertEqual(brief.items[0].decision, .hidden)
        XCTAssertEqual(brief.items[0].reason, .tooShort)
        XCTAssertTrue(brief.labels.isEmpty)

        // Two seconds are 24 units: it stays.
        let longer = ScreenTextPlacement.plan(items: [item("a", long, start: 0, end: 2)], layout: layout)
        XCTAssertEqual(longer.items[0].decision, .shown)
        XCTAssertEqual(longer.labels.map(\.itemID), ["a"])
    }

    func testALongLabelBesideALongerGroupIsStillMeasuredByItsOwnTime() {
        // A five-second sign and, in its last 1.5 s, a long caption: the group
        // has 60 units, but the caption alone cannot be read in 1.5 s.
        let items = [
            item("sign", "营业中", start: 0, end: 5, box: Box(x: 0.2, y: 0.1, width: 0.2, height: 0.05)),
            item("caption", String(repeating: "长", count: 20), start: 3.5, end: 5),
        ]
        let hidden = ScreenTextReadingBudget.overBudget(items: items, candidates: [0, 1])
        XCTAssertEqual(hidden, [1])
    }

    // MARK: The person's choices

    func testLabelsThePersonShowedOrChangedAreNeverHidden() {
        var items = montage
        // The person retranslated t57 and showed t66 themselves.
        items[4].userEdited = true
        items[6].reason = .userShown
        items[6].userEdited = true
        let plan = ScreenTextPlacement.plan(items: items, layout: layout, subtitles: [])
        let decisions = Dictionary(uniqueKeysWithValues: plan.items.map { ($0.id, $0.decision) })
        XCTAssertEqual(decisions["t57"], .shown)
        XCTAssertEqual(decisions["t66"], .shown)
        XCTAssertEqual(plan.items.first { $0.id == "t66" }?.reason, .userShown)
        // Their reading still counts: the others of their moment make room.
        // 29.5–31: t57 (12) leaves 6 units, less than t56 (7).
        XCTAssertEqual(decisions["t56"], .hidden)
        XCTAssertEqual(decisions["t55"], .hidden)
        XCTAssertEqual(decisions["t65"], .hidden)
        XCTAssertEqual(plan.labels.map(\.itemID), ["t22", "t57", "t66"])

        // One the person chose stays even when it alone is too long.
        var long = item("a", String(repeating: "长", count: 30), start: 0, end: 1.5, reason: .userShown)
        long.userEdited = true
        XCTAssertEqual(ScreenTextPlacement.plan(items: [long], layout: layout).labels.map(\.itemID), ["a"])
    }

    func testAHeldBackLabelComesBackWhenThePersonHidesTheOneBesideIt() {
        let plan = ScreenTextPlacement.plan(items: montage, layout: layout, subtitles: [])
        guard let document = ScreenTextDocument(targetLanguage: "zh-Hans", items: plan.items).settingItem("t22", shown: false) else {
            return XCTFail("hiding t22 changes the document")
        }
        let again = ScreenTextPlacement.plan(items: document.items, layout: layout, subtitles: [])
        XCTAssertEqual(again.items.first { $0.id == "t23" }?.decision, .shown)
        XCTAssertEqual(again.items.first { $0.id == "t23" }?.reason, .important)
        XCTAssertEqual(again.labels.map(\.itemID), ["t23", "t56", "t65"])
        // The burner draws the same labels from the saved decisions.
        XCTAssertEqual(
            BurnOverlay.make(document: document, cues: [], includeScreenText: true, includeGlosses: false)?
                .labels(layout: layout, subtitles: []),
            again.labels
        )
    }

    func testAnEditedShorterTranslationIsMeasuredAgain() {
        // Too long for 1.5 s, then shortened by the person in the list's
        // editor. The row has a translation, so Return saves it without the
        // "show" the editor adds only for rows that had none.
        let plan = ScreenTextPlacement.plan(items: [item("a", String(repeating: "长", count: 20), start: 0, end: 1.5)], layout: layout)
        XCTAssertEqual(plan.items[0].reason, .tooShort)
        let document = ScreenTextDocument(targetLanguage: "zh-Hans", items: plan.items)
        let draft = ScreenTextEditDraft(row: .item(0), itemID: "a", translation: plan.items[0].translation ?? "")
        XCTAssertFalse(draft.showsAfterSave)
        let edit = ScreenTextEditorEnd.submit.edit(for: draft, text: "短译文")
        XCTAssertEqual(edit, .setItemTranslation(id: "a", text: "短译文", show: false))
        guard let edited = edit?.applied(to: document) else { return XCTFail("the edit changes the document") }
        XCTAssertTrue(edited.items[0].userEdited)
        XCTAssertTrue(ScreenTextPlacement.isWanted(edited.items[0]), "still the placement's to decide")
        let list = ScreenTextList.make(document: edited, showsAll: false)
        XCTAssertEqual(list.items.map(\.isOn), [true], "the row's switch stays on")

        let again = ScreenTextPlacement.plan(items: edited.items, layout: layout)
        XCTAssertEqual(again.labels.map(\.itemID), ["a"])
        XCTAssertEqual(again.items[0].decision, .shown)
        let replanned = ScreenTextList.make(document: edited, planned: again.items, showsAll: false)
        XCTAssertEqual(replanned.items.map(\.isDrawn), [true])
        XCTAssertEqual(replanned.items.map(\.whyKey), [nil])

        // Edited, it is the person's: shown even when still too long.
        let stillLong = ScreenTextEditorEnd.submit.edit(for: draft, text: String(repeating: "改", count: 20))?
            .applied(to: document)
        XCTAssertEqual(ScreenTextPlacement.plan(items: stillLong?.items ?? [], layout: layout).labels.map(\.itemID), ["a"])

        // Typed for a row that had no translation, which also shows it.
        let shown = ScreenTextEdit.setItemTranslation(id: "a", text: "短译文", show: true).applied(to: document)
        XCTAssertEqual(ScreenTextPlacement.plan(items: shown?.items ?? [], layout: layout).labels.map(\.itemID), ["a"])
    }

    func testOnlyHeldBackLabelsAreConsideredAgainNotTextsTheFilterFoundTooShort() {
        // Held back by the budget: the model judged it (it has an importance).
        let held = ScreenTextPlacement.plan(items: [item("a", String(repeating: "长", count: 20), start: 0, end: 1.5)], layout: layout).items[0]
        XCTAssertNotNil(held.importance)
        XCTAssertTrue(ScreenTextReadingBudget.wasHeldBack(held))
        var edited = held
        edited.userEdited = true
        XCTAssertTrue(ScreenTextReadingBudget.wasHeldBack(edited))
        // Hidden by the filter before the model was asked: no importance.
        var filtered = held
        filtered.importance = nil
        XCTAssertFalse(ScreenTextReadingBudget.wasHeldBack(filtered))
    }

    // MARK: Within budget

    func testLabelsWithinTheBudgetAreLeftAlone() {
        let items = [
            item("a", "营业中", start: 0, end: 1.5, box: Box(x: 0.2, y: 0.1, width: 0.2, height: 0.05)),
            item("b", "出口", start: 0, end: 1.5, box: Box(x: 0.2, y: 0.25, width: 0.2, height: 0.05)),
            item("c", "Open now 24h", start: 1, end: 2.5, box: Box(x: 0.2, y: 0.4, width: 0.2, height: 0.05)),
            item("d", String(repeating: "长", count: 18), start: 10, end: 11.5),
        ]
        XCTAssertTrue(ScreenTextReadingBudget.overBudget(items: items, candidates: Array(items.indices)).isEmpty)
        let plan = ScreenTextPlacement.plan(items: items, layout: layout)
        XCTAssertEqual(plan.items.map(\.decision), [.shown, .shown, .shown, .shown])
        XCTAssertEqual(plan.items.map(\.reason), Array(repeating: .important, count: 4))
        XCTAssertEqual(plan.labels.count, 4)
    }

    func testLabelsInAChainFitWhenEachCanBeReadInTurnInItsOwnTime() {
        let items = [
            item("a", "一", start: 0, end: 2),
            item("b", "二", start: 1.5, end: 3.5),
            item("c", "三", start: 3, end: 5),
            item("d", "四", start: 5, end: 6),
        ]
        XCTAssertEqual(ScreenTextReadingBudget.groups(of: [3, 2, 1, 0], items: items), [[0, 1, 2], [3]])
        // 19 units each, 1.58 s of reading: a in 0–1.58, b in 1.58–3.17,
        // c in 3.17–4.75, each while it is on screen. Every stretch fits:
        // 0–3.5 holds 38 of 42, 0–5 holds 57 of 60.
        let fitting = items.prefix(3).map { var i = $0; i.translation = String(repeating: "长", count: 19); return i }
        XCTAssertTrue(ScreenTextReadingBudget.overBudget(items: fitting, candidates: [0, 1, 2]).isEmpty)
        let crowded = items.prefix(3).enumerated().map { index, base -> Item in
            var i = base
            i.translation = String(repeating: "长", count: 21)
            i.importance = index == 1 ? 3 : 2
            return i
        }
        // 21 each: 0–3.5 and 1.5–5 hold 42 of 42, but 0–5 holds 63 of 60.
        // Of the two of importance 2, equally long, the later goes.
        XCTAssertEqual(ScreenTextReadingBudget.overBudget(items: crowded, candidates: [0, 1, 2]), [2])
    }

    func testALongLabelDoesNotLendItsTimeToTheShortOnesBesideIt() {
        // A running heading from 16 to 40 s over the whole montage: its 24 s
        // are 288 units against about 101 in all, yet the moment at 29.5–31
        // still has only 1.5 s for what appears in it.
        var items = montage
        items.append(item("heading", "正在演示", start: 16, end: 40, importance: 2,
                          box: Box(x: 0.05, y: 0.02, width: 0.3, height: 0.05)))
        let hidden = ScreenTextReadingBudget.overBudget(items: items, candidates: Array(items.indices))
        XCTAssertEqual(Set(hidden.map { items[$0].id }), ["t23", "t55", "t57", "t66"])

        // Read in its first 1.5 s or between the moments, the heading itself fits.
        let plan = ScreenTextPlacement.plan(items: items, layout: layout, subtitles: [])
        XCTAssertEqual(Set(plan.labels.map(\.itemID)), ["t22", "t56", "t65", "heading"])

        // A heading as long as a moment's whole budget, on screen only for it.
        items[7].translation = String(repeating: "长", count: 18)
        items[7].end = 17.5
        // Of importance 2 both, the heading (18) goes before the answer (14);
        // the answer and the question (31) are still too much, and neither
        // fits again beside the question.
        let crowded = ScreenTextReadingBudget.overBudget(items: items, candidates: Array(items.indices))
        XCTAssertEqual(Set(crowded.map { items[$0].id }), ["heading", "t23", "t55", "t57", "t66"])
    }

    func testTheBudgetMatchesTakingOutOneAtATimeFromTheShortestStretchOver() {
        // The budget finds each stretch over once; this takes out one label at
        // a time, looking again at every stretch after each, as the rule reads.
        var seed: UInt64 = 0x5EED
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        for round in 0..<200 {
            let count = 2 + next(10)
            let items = (0..<count).map { index -> Item in
                let start = Double(next(16)) / 2
                var made = item(
                    "r\(index)", String(repeating: "字", count: 1 + next(16)),
                    start: start, end: start + Double(1 + next(8)) / 2, importance: 1 + next(3)
                )
                if next(6) == 0 { made.userEdited = true }
                return made
            }
            XCTAssertEqual(
                ScreenTextReadingBudget.overBudget(items: items, candidates: Array(items.indices)),
                referenceOverBudget(items), "round \(round)"
            )
        }
    }

    private func referenceOverBudget(_ items: [Item]) -> Set<Int> {
        let loads = items.map { load($0.translation ?? "") }
        let isKept = { (index: Int) in items[index].userEdited || items[index].reason == .userShown }
        let fits = { (load: Double, seconds: Double) in load <= seconds * 12 + 1e-9 }
        let first = { (a: Int, b: Int) -> Bool in
            let (x, y) = (items[a].importance ?? 0, items[b].importance ?? 0)
            if x != y { return x < y }
            if loads[a] != loads[b] { return loads[a] > loads[b] }
            if items[a].start != items[b].start { return items[a].start > items[b].start }
            return a > b
        }
        func over(_ hidden: Set<Int>) -> [(start: Double, end: Double, members: [Int])] {
            let shown = items.indices.filter { !hidden.contains($0) }
            var found: [(start: Double, end: Double, members: [Int])] = []
            for from in shown { for to in shown where items[to].end > items[from].start {
                let (start, end) = (items[from].start, items[to].end)
                let members = shown.filter { items[$0].start >= start && items[$0].end <= end }
                if !fits(members.reduce(0) { $0 + loads[$1] }, end - start) { found.append((start, end, members)) }
            } }
            return found
        }
        var hidden = Set(items.indices.filter { !isKept($0) && !fits(loads[$0], items[$0].duration) })
        var takenOut: [Int] = []
        while let stretch = over(hidden)
            .filter({ $0.members.contains { !isKept($0) } })
            .min(by: { ($0.end - $0.start, $0.start) < ($1.end - $1.start, $1.start) }),
            let next = stretch.members.filter({ !isKept($0) }).min(by: first) {
            hidden.insert(next)
            takenOut.append(next)
        }
        for index in takenOut.sorted(by: { first($1, $0) }) {
            hidden.remove(index)
            if over(hidden).contains(where: { $0.members.contains(index) }) { hidden.insert(index) }
        }
        return hidden
    }

    func testTextsTheFilterFoundTooShortAreNotConsidered() {
        // Hidden as too short before any translation: never drawn.
        let brief = Item(
            id: "f", start: 0, end: 1, box: Box(x: 0.2, y: 0.4, width: 0.2, height: 0.05), original: "OPEN",
            decision: .hidden, reason: .tooShort
        )
        XCTAssertFalse(ScreenTextPlacement.isWanted(brief))
        var typed = brief
        typed.translation = "营业中"
        typed.userEdited = true
        XCTAssertFalse(ScreenTextPlacement.isWanted(typed), "a translation the person typed does not show it")
        XCTAssertEqual(ScreenTextPlacement.plan(items: [typed], layout: layout).items, [typed])
    }
}
