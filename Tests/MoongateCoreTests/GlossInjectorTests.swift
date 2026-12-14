import XCTest
@testable import MoongateCore

final class GlossInjectorTests: XCTestCase {
    private typealias Gloss = ScreenTextDocument.Gloss
    private typealias Key = SubtitleDocument.CueKey

    /// 16:9: 37 Chinese characters fit on a line.
    private let layout = SubtitleLayout(aspect: 16.0 / 9.0)

    private func gloss(
        _ term: String = "山姆·奥特曼",
        _ text: String = "OpenAI CEO",
        id: String = "g",
        cue: Int = 0,
        start: Double = 0,
        verified: Bool = true,
        removed: Bool = false
    ) -> Gloss {
        Gloss(
            id: id, term: term, gloss: text, sources: ["https://example.com"],
            cueKey: Key(index: cue, start: start), verified: verified, userRemoved: removed
        )
    }

    private func inject(_ gloss: Gloss, _ translation: String, duration: Double = 3) -> GlossInjector.Outcome {
        GlossInjector.inject(gloss, into: translation, cueDuration: duration, layout: layout)
    }

    private func han(_ count: Int, _ character: Character = "字") -> String {
        String(repeating: character, count: count)
    }

    // MARK: One cue

    func testTheGlossFollowsTheFirstOccurrenceOfTheTerm() {
        XCTAssertEqual(layout.cjkWrapCapacity, 37)
        XCTAssertEqual(
            inject(gloss(), "山姆·奥特曼今天宣布了新计划"),
            .injected("山姆·奥特曼（OpenAI CEO）今天宣布了新计划")
        )
        XCTAssertEqual(
            inject(gloss(), "他说山姆·奥特曼会来，山姆·奥特曼没来"),
            .injected("他说山姆·奥特曼（OpenAI CEO）会来，山姆·奥特曼没来")
        )
        XCTAssertEqual(inject(gloss(), "我见过山姆·奥特曼"), .injected("我见过山姆·奥特曼（OpenAI CEO）"))
    }

    func testATranslationWithoutCJKGetsOrdinaryBrackets() {
        XCTAssertEqual(
            inject(gloss("Sam Altman"), "Today sam altman announced a plan"),
            .injected("Today sam altman (OpenAI CEO) announced a plan")
        )
    }

    func testATermIsNotFoundInsideALongerWord() {
        let ai = gloss("AI", "artificial intelligence")
        XCTAssertEqual(inject(ai, "He said it was fine"), .deferred(.termNotFound))
        XCTAssertEqual(inject(ai, "He said AI was fine"), .injected("He said AI (artificial intelligence) was fine"))
        XCTAssertEqual(inject(ai, "He said ai was fine"), .injected("He said ai (artificial intelligence) was fine"))
        XCTAssertEqual(inject(ai, "It's AI's turn, AI."), .injected("It's AI (artificial intelligence)'s turn, AI."))
        XCTAssertEqual(
            inject(gloss("Go", "a board game"), "Google plays Go well"),
            .injected("Google plays Go (a board game) well")
        )
        XCTAssertEqual(inject(gloss("Go", "a board game"), "Google plays well"), .deferred(.termNotFound))
        XCTAssertEqual(inject(gloss("5G", "mobile network"), "The 15G plan"), .deferred(.termNotFound))

        // Next to Chinese characters the term stands alone.
        XCTAssertEqual(
            inject(gloss("AI", "人工智能"), "OpenAI发布了新的AI模型"),
            .injected("OpenAI发布了新的AI（人工智能）模型")
        )
        XCTAssertEqual(inject(gloss("AI", "人工智能"), "OpenAI发布了新模型"), .deferred(.termNotFound))
        // Chinese terms have no word edges to respect.
        XCTAssertEqual(inject(gloss("微软", "美国软件公司"), "我在微软亚洲研究院"), .injected("我在微软（美国软件公司）亚洲研究院"))
        // An exact match elsewhere wins over another case earlier on.
        XCTAssertEqual(
            inject(gloss("Go", "a board game"), "Let's go and play Go"),
            .injected("Let's go and play Go (a board game)")
        )
    }

    func testAMovedGlossSkipsCuesThatOnlyContainTheLetters() {
        var all = cues([2: "AI is here", 4: "He said it again", 6: "Then AI came back"])
        all[2].end = all[2].start + 1
        let ai = gloss("AI", "artificial intelligence", id: "ai", cue: 2, start: 10)
        let plan = GlossInjector.plan(cues: all, glosses: [ai], layout: layout)
        XCTAssertEqual(plan.assignments, [at(6): .init(glossID: "ai", text: "Then AI (artificial intelligence) came back")])
        XCTAssertEqual(plan.unplaced, [:])

        all[6].translation = "Then it left"
        let nowhere = GlossInjector.plan(cues: all, glosses: [ai], layout: layout)
        XCTAssertEqual(nowhere.assignments, [:])
        XCTAssertEqual(nowhere.unplaced, ["ai": .tooBrief])
    }

    func testUnverifiedOrRemovedGlossesAreNeverInjected() {
        let text = "山姆·奥特曼今天宣布了新计划"
        XCTAssertEqual(inject(gloss(verified: false), text), .deferred(.notInjectable))
        XCTAssertEqual(inject(gloss(removed: true), text), .deferred(.notInjectable))
        XCTAssertEqual(inject(gloss("山姆·奥特曼", "  "), text), .deferred(.notInjectable))
        XCTAssertEqual(inject(gloss(" ", "OpenAI CEO"), text), .deferred(.notInjectable))
    }

    func testAGlossOfMoreThanOneLineIsNeverInjected() {
        let text = "山姆·奥特曼今天宣布了新计划"
        for broken in ["Open\rAI CEO", "Open\nAI CEO", "Open\u{2028}AI", "Open\u{2029}AI", "Open\u{85}AI", "Open\u{0}AI"] {
            XCTAssertEqual(inject(gloss("山姆·奥特曼", broken), text), .deferred(.notInjectable), broken.debugDescription)
        }
        XCTAssertEqual(inject(gloss("山姆\r·奥特曼", "CEO"), "山姆\r·奥特曼来了"), .deferred(.notInjectable))
        // Space around it is only trimmed, as before.
        XCTAssertEqual(inject(gloss("山姆·奥特曼", " OpenAI CEO\r\n"), text), .injected("山姆·奥特曼（OpenAI CEO）今天宣布了新计划"))

        let plan = GlossInjector.plan(
            cues: [.init(key: Key(index: 0, start: 0), start: 0, end: 3, translation: text)],
            glosses: [gloss("山姆·奥特曼", "Open\rAI CEO")], layout: layout
        )
        XCTAssertTrue(plan.assignments.isEmpty)
        XCTAssertEqual(plan.unplaced, ["g": .notInjectable])
    }

    /// A burned bilingual cue tells its lines apart by script: a Chinese line
    /// that gains kana or hangul would be drawn as a line of the original.
    func testAGlossMayNotTurnAChineseLineIntoAnotherScript() {
        let nintendo = gloss("任天堂", "にんてんどう，游戏公司")
        XCTAssertEqual(inject(nintendo, "他在任天堂工作"), .deferred(.changesScript))
        XCTAssertEqual(inject(gloss("三星", "삼성，韩国公司"), "他在三星工作"), .deferred(.changesScript))
        XCTAssertEqual(inject(nintendo, "他在任天堂工作\n已经十年了"), .deferred(.changesScript))
        // Without kana the same gloss goes in.
        XCTAssertEqual(inject(gloss("任天堂", "游戏公司"), "他在任天堂工作"), .injected("他在任天堂（游戏公司）工作"))
        // A translation that is not Chinese has no such role to lose.
        XCTAssertEqual(
            inject(gloss("Nintendo", "任天堂"), "He works at Nintendo"),
            .injected("He works at Nintendo (任天堂)")
        )
        XCTAssertEqual(
            inject(gloss("任天堂", "ゲーム会社"), "彼は任天堂で働いています"),
            .injected("彼は任天堂（ゲーム会社）で働いています")
        )
    }

    func testTheCueHasToSayTheTermAndLastLongEnough() {
        XCTAssertEqual(inject(gloss(), "今天宣布了新计划"), .deferred(.termNotFound))
        XCTAssertEqual(inject(gloss(), "山姆·奥特曼来了", duration: 1.49), .deferred(.tooBrief))
        XCTAssertEqual(inject(gloss(), "山姆·奥特曼来了", duration: 1.5), .injected("山姆·奥特曼（OpenAI CEO）来了"))
    }

    func testATermTheTranslationAlreadyExplainsIsLeftAlone() {
        XCTAssertEqual(inject(gloss(), "山姆·奥特曼（OpenAI 首席执行官）来了"), .deferred(.alreadyAnnotated))
        XCTAssertEqual(inject(gloss("Sam Altman"), "Sam Altman (CEO) is here"), .deferred(.alreadyAnnotated))
    }

    func testTheResultHasToFitInTwoLines() {
        // 74 characters with the gloss: exactly two full lines, but the wrap
        // falls inside the brackets and neither side has room for them.
        let full = han(30) + "奥特曼" + han(30)
        let short = gloss("奥特曼", han(9, "注"))
        XCTAssertEqual(layout.lines(translation: full, original: nil).count, 2)
        XCTAssertEqual(inject(short, full), .deferred(.doesNotFit))

        // Three lines with it.
        let long = han(34) + "奥特曼" + han(34)
        XCTAssertEqual(layout.lines(translation: long, original: nil).count, 2)
        XCTAssertEqual(inject(short, long), .deferred(.doesNotFit))

        // Already two lines, the first one full.
        XCTAssertEqual(inject(short, han(33) + "奥特曼\n" + han(10)), .deferred(.doesNotFit))
        XCTAssertEqual(
            inject(short, han(20) + "奥特曼\n" + han(10)),
            .injected(han(20) + "奥特曼（" + han(9, "注") + "）\n" + han(10))
        )
    }

    func testTheBracketsAreNeverSplitOverTwoLines() throws {
        // 50 characters with the gloss; a balanced wrap would cut after 25,
        // in the middle of the brackets (they are characters 23 to 33).
        let before = han(20) + "奥特曼"
        let after = han(16, "后")
        let bracketed = "（" + han(9, "注") + "）"
        let naive = layout.lines(translation: before + bracketed + after, original: nil).map(\.text)
        XCTAssertEqual(naive.count, 2)
        XCTAssertFalse(naive.contains { $0.contains(bracketed) }, "the layout alone would split them")

        let outcome = inject(gloss("奥特曼", han(9, "注")), before + after)
        XCTAssertEqual(outcome, .injected(before + bracketed + "\n" + after))

        guard case .injected(let text) = outcome else { return XCTFail("not injected") }
        let lines = layout.lines(translation: text, original: nil).map(\.text)
        XCTAssertEqual(lines, [before + bracketed, after])
        // Both halves are still told to be the translation where lines are
        // sorted by script (the burner).
        XCTAssertTrue(lines.allSatisfy(SubtitleLayout.isSimplifiedChineseLine))
    }

    func testTheLineBreaksBeforeTheTermWhenThatIsWhatFits() {
        // 58 characters with the gloss: the wrap after 29 falls inside the
        // brackets, and a break after them would leave 24 + 3 + 11 = 38 on the
        // first line. Before the term it is 24 and 34.
        let start = han(24)
        let after = han(20, "后")
        let bracketed = "（" + han(9, "注") + "）"
        let naive = layout.lines(translation: start + "奥特曼" + bracketed + after, original: nil).map(\.text)
        XCTAssertFalse(naive.contains { $0.contains(bracketed) })
        XCTAssertEqual(
            inject(gloss("奥特曼", han(9, "注")), start + "奥特曼" + after),
            .injected(start + "\n奥特曼" + bracketed + after)
        )
    }

    func testABreakThatWouldLeaveALineWithoutChineseIsNotMade() {
        // The term and its gloss alone on a line, without a Chinese character,
        // would be taken for the original when burned.
        let text = han(12) + "OpenAI"
        let bracketed = "（AI research company）"
        let naive = layout.lines(translation: text + bracketed, original: nil).map(\.text)
        XCTAssertEqual(naive.count, 2)
        XCTAssertFalse(naive.contains { $0.contains(bracketed) }, "the layout breaks at a space inside the brackets")
        XCTAssertEqual(inject(gloss("OpenAI", "AI research company"), text), .deferred(.doesNotFit))
        // With Chinese after it the same break is fine.
        XCTAssertEqual(
            inject(gloss("OpenAI", "AI research company"), text + "发布了"),
            .injected(han(12) + "\nOpenAI" + bracketed + "发布了")
        )
    }

    func testEveryInjectedResultKeepsItsBracketsWhole() {
        let explanation = han(8, "注")
        var injected = 0
        for prefix in 0...40 {
            for suffix in [0, 5, 17, 30] {
                let text = han(prefix) + "奥特曼" + han(suffix, "后")
                guard case .injected(let result) = inject(gloss("奥特曼", explanation), text) else { continue }
                injected += 1
                let lines = layout.lines(translation: result, original: nil).map(\.text)
                XCTAssertLessThanOrEqual(lines.count, 2, "\(prefix)+\(suffix)")
                XCTAssertTrue(lines.contains { $0.contains("（\(explanation)）") }, "\(prefix)+\(suffix)")
                XCTAssertTrue(lines.allSatisfy { $0.count <= 37 }, "\(prefix)+\(suffix)")
                XCTAssertEqual(
                    result.replacingOccurrences(of: "\n", with: ""),
                    han(prefix) + "奥特曼（\(explanation)）" + han(suffix, "后")
                )
            }
        }
        XCTAssertGreaterThan(injected, 100)
    }

    func testSeveralGlossesOfOneCue() {
        let first = gloss("奥特曼", "OpenAI CEO", id: "a")
        let second = gloss("微软", "美国软件公司", id: "b")
        let hidden = gloss("纳德拉", "微软 CEO", id: "c", verified: false)
        let absent = gloss("谷歌", "搜索公司", id: "d")
        let result = GlossInjector.inject(
            [first, second, hidden, absent], into: "奥特曼和微软的纳德拉见面", cueDuration: 4, layout: layout
        )
        XCTAssertEqual(result.text, "奥特曼（OpenAI CEO）和微软（美国软件公司）的纳德拉见面")
        XCTAssertEqual(result.injected, ["a", "b"])
        XCTAssertEqual(result.deferred, ["c": .notInjectable, "d": .termNotFound])
    }

    // MARK: Whole video

    /// One cue every 5 seconds, 3 seconds long.
    private func cues(_ texts: [Int: String], count: Int = 60) -> [GlossInjector.Cue] {
        (0..<count).map { index in
            let start = Double(index) * 5
            return GlossInjector.Cue(
                key: Key(index: index, start: start), start: start, end: start + 3,
                translation: texts[index] ?? "这一句没有要解释的词"
            )
        }
    }

    private func at(_ index: Int) -> Key { Key(index: index, start: Double(index) * 5) }

    func testEachTermIsExplainedInTheCueItsGlossNames() {
        let plan = GlossInjector.plan(
            cues: cues([2: "奥特曼来了", 12: "微软也来了", 13: "奥特曼又来了"]),
            glosses: [
                gloss("微软", "美国软件公司", id: "ms", cue: 12, start: 60),
                gloss("奥特曼", "OpenAI CEO", id: "sam", cue: 2, start: 10),
            ],
            layout: layout
        )
        XCTAssertEqual(plan.assignments, [
            at(2): .init(glossID: "sam", text: "奥特曼（OpenAI CEO）来了"),
            at(12): .init(glossID: "ms", text: "微软（美国软件公司）也来了"),
        ])
        XCTAssertEqual(plan.unplaced, [:])
        XCTAssertEqual(plan.text(for: at(2)), "奥特曼（OpenAI CEO）来了")
        XCTAssertNil(plan.text(for: at(13)), "only the first time")
    }

    func testAGlossThatDoesNotFitMovesToTheNextOccurrenceWithinAMinute() {
        let crowded = han(33) + "奥特曼" + han(38)
        let sam = gloss("奥特曼", "OpenAI CEO", id: "sam", cue: 2, start: 10)

        // Said again 35 seconds later.
        let plan = GlossInjector.plan(
            cues: cues([2: crowded, 5: "今天没有他", 9: "奥特曼来了", 12: "奥特曼走了"]), glosses: [sam], layout: layout
        )
        XCTAssertEqual(plan.assignments, [at(9): .init(glossID: "sam", text: "奥特曼（OpenAI CEO）来了")])
        XCTAssertEqual(plan.unplaced, [:])

        // Exactly a minute later still counts; 65 seconds later does not.
        let inTime = GlossInjector.plan(cues: cues([2: crowded, 14: "奥特曼来了"]), glosses: [sam], layout: layout)
        XCTAssertEqual(inTime.assignments[at(14)]?.glossID, "sam")
        let late = GlossInjector.plan(cues: cues([2: crowded, 15: "奥特曼来了"]), glosses: [sam], layout: layout)
        XCTAssertEqual(late.assignments, [:])
        XCTAssertEqual(late.unplaced, ["sam": .doesNotFit])
    }

    func testAGlossOfTheSameTermThatCannotBeShownDoesNotBlockALaterOne() {
        let crowded = han(33) + "奥特曼" + han(38)
        let plan = GlossInjector.plan(
            cues: cues([2: crowded, 30: "奥特曼来了"]),
            glosses: [
                gloss("奥特曼", "OpenAI CEO", id: "first", cue: 2, start: 10),
                gloss("奥特曼", "OpenAI 首席执行官", id: "second", cue: 30, start: 150),
            ],
            layout: layout
        )
        XCTAssertEqual(plan.assignments, [at(30): .init(glossID: "second", text: "奥特曼（OpenAI 首席执行官）来了")])
        XCTAssertEqual(plan.unplaced, ["first": .doesNotFit])
    }

    func testACueTooBriefDefersToo() {
        var all = cues([2: "奥特曼来了", 4: "奥特曼说话了"])
        all[2].end = all[2].start + 1.2
        let sam = gloss("奥特曼", "OpenAI CEO", id: "sam", cue: 2, start: 10)
        let plan = GlossInjector.plan(cues: all, glosses: [sam], layout: layout)
        XCTAssertEqual(plan.assignments, [at(4): .init(glossID: "sam", text: "奥特曼（OpenAI CEO）说话了")])

        all[4].translation = "别的"
        let nowhere = GlossInjector.plan(cues: all, glosses: [sam], layout: layout)
        XCTAssertEqual(nowhere.assignments, [:])
        XCTAssertEqual(nowhere.unplaced, ["sam": .tooBrief])
    }

    func testGlossesAreAtLeast45SecondsApart() {
        // 微软 is first said 20 seconds after 奥特曼, then at 40 and at 55 seconds.
        let texts = [0: "奥特曼来了", 4: "微软来了", 8: "微软又来了", 11: "微软还在", 6: "谷歌来了"]
        let plan = GlossInjector.plan(
            cues: cues(texts),
            glosses: [
                gloss("奥特曼", "OpenAI CEO", id: "sam", cue: 0, start: 0),
                gloss("微软", "美国软件公司", id: "ms", cue: 4, start: 20),
                gloss("谷歌", "搜索公司", id: "g", cue: 6, start: 30),
            ],
            layout: layout
        )
        XCTAssertEqual(plan.assignments[at(0)]?.glossID, "sam")
        XCTAssertEqual(plan.assignments[at(11)], GlossInjector.Assignment(glossID: "ms", text: "微软（美国软件公司）还在"), "55 seconds in")
        XCTAssertEqual(plan.assignments.count, 2)
        // 谷歌 is only said once, 30 seconds after the first gloss.
        XCTAssertEqual(plan.unplaced, ["g": .tooClose])
    }

    func testAtMostTwentyGlossesAVideo() {
        // 22 terms, 50 seconds apart.
        var texts: [Int: String] = [:]
        var glosses: [Gloss] = []
        for number in 0..<22 {
            let term = "术语\(Self.letters[number])"
            texts[number * 10] = "这里讲到\(term)了"
            glosses.append(gloss(term, "解释", id: "g\(number)", cue: number * 10, start: Double(number) * 50))
        }
        let plan = GlossInjector.plan(cues: cues(texts, count: 230), glosses: glosses.reversed(), layout: layout)
        XCTAssertEqual(plan.assignments.count, 20)
        XCTAssertEqual(Set(plan.assignments.values.map(\.glossID)), Set((0..<20).map { "g\($0)" }), "the earliest twenty")
        XCTAssertEqual(plan.unplaced, ["g20": .limitReached, "g21": .limitReached])
    }

    func testGlossesThatCannotBeShownAreReported() {
        let plan = GlossInjector.plan(
            cues: cues([2: "奥特曼和微软来了", 30: "微软来了"]),
            glosses: [
                gloss("奥特曼", "OpenAI CEO", id: "unverified", cue: 2, start: 10, verified: false),
                gloss("奥特曼", "OpenAI CEO", id: "removed", cue: 2, start: 10, removed: true),
                gloss("微软", "美国软件公司", id: "moved", cue: 2, start: 10.5),
                gloss("微软", "美国软件公司", id: "gone", cue: 400, start: 2000),
                gloss("微软", "美国软件公司", id: "later", cue: 30, start: 150),
                gloss("微软", "另一种解释", id: "first", cue: 2, start: 10),
            ],
            layout: layout
        )
        XCTAssertEqual(plan.assignments, [at(2): .init(glossID: "first", text: "奥特曼和微软（另一种解释）来了")])
        XCTAssertEqual(plan.unplaced, [
            "unverified": .notInjectable,
            "removed": .notInjectable,
            // The cue at that position starts at another time: not the cue the gloss was made for.
            "moved": .cueNotFound,
            "gone": .cueNotFound,
            // The term is explained once, where it is said first.
            "later": .duplicateTerm,
        ])
    }

    func testNothingToDo() {
        XCTAssertEqual(GlossInjector.plan(cues: [], glosses: [gloss()], layout: layout).assignments, [:])
        XCTAssertEqual(GlossInjector.plan(cues: cues([:]), glosses: [], layout: layout), .init(assignments: [:], unplaced: [:]))
    }

    private static let letters = Array("甲乙丙丁戊己庚辛壬癸子丑寅卯辰巳午未申酉戌亥")
}
