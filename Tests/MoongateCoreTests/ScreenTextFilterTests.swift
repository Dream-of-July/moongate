import XCTest
@testable import MoongateCore

final class ScreenTextFilterTests: XCTestCase {
    private typealias Box = ScreenTextBox
    private typealias Reason = ScreenTextDocument.Reason

    private let middle = Box(x: 0.3, y: 0.4, width: 0.3, height: 0.06)

    private func track(
        _ text: String,
        _ start: Double = 10,
        _ end: Double = 13,
        box: Box? = nil,
        drift: ScreenTextTrack.Drift = .init()
    ) -> ScreenTextTrack {
        ScreenTextTrack(text: text, start: start, end: end, box: box ?? middle, drift: drift)
    }

    private func context(
        target: String? = "zh-Hans",
        source: String? = "en",
        duration: Double = 100,
        speech: [ScreenTextFilter.SpeechCue] = []
    ) -> ScreenTextFilter.Context {
        .init(videoDuration: duration, aspect: 16.0 / 9.0, targetLanguage: target, sourceLanguage: source, speech: speech)
    }

    private func reason(_ track: ScreenTextTrack, _ context: ScreenTextFilter.Context? = nil) -> Reason? {
        ScreenTextFilter.candidates(from: [track], context: context ?? self.context())[0].hiddenReason
    }

    // MARK: Nothing is deleted

    func testEveryTrackComesBackInOrder() {
        let tracks = [track("GRAND OPENING"), track("12:30"), track("Fresh bread daily", 20, 20.5)]
        let candidates = ScreenTextFilter.candidates(from: tracks, context: context())
        XCTAssertEqual(candidates.map(\.track), tracks)
        XCTAssertEqual(candidates.map(\.hiddenReason), [nil, .notWords, .tooShort])
        XCTAssertEqual(candidates.map(\.isHidden), [false, true, true])
    }

    // MARK: Duration and size

    func testBriefTextIsTooShort() {
        XCTAssertEqual(reason(track("GRAND OPENING", 0, 1.19)), .tooShort)
        XCTAssertNil(reason(track("GRAND OPENING", 0, 1.2)))
    }

    func testSmallTextIsTooSmall() {
        XCTAssertEqual(reason(track("GRAND OPENING", box: Box(x: 0.3, y: 0.4, width: 0.3, height: 0.024))), .tooSmall)
        XCTAssertNil(reason(track("GRAND OPENING", box: Box(x: 0.3, y: 0.4, width: 0.3, height: 0.025))))
        // Two lines in a box 4 % high are 2 % each.
        XCTAssertEqual(reason(track("GRAND\nOPENING", box: Box(x: 0.3, y: 0.4, width: 0.3, height: 0.04))), .tooSmall)
        XCTAssertNil(reason(track("GRAND\nOPENING", box: Box(x: 0.3, y: 0.4, width: 0.3, height: 0.06))))
    }

    func testVerticalTextIsMeasuredAcross() {
        // 3 % of the width is 5.3 % of the height in 16:9: tall enough.
        let column = Box(x: 0.5, y: 0.2, width: 0.03, height: 0.4)
        let english = context(target: "en", source: "ja")
        let candidate = ScreenTextFilter.candidates(from: [track("営業中", box: column)], context: english)[0]
        XCTAssertTrue(candidate.vertical)
        XCTAssertNil(candidate.hiddenReason)
        XCTAssertEqual(reason(track("営業中", box: Box(x: 0.5, y: 0.2, width: 0.012, height: 0.4)), english), .tooSmall)

        XCTAssertFalse(ScreenTextFilter.candidates(from: [track("GRAND OPENING")], context: context())[0].vertical)
        XCTAssertFalse(ScreenTextMetrics.isVertical(box: column, text: "I", aspect: 16.0 / 9.0), "one character is not a column")
        // Square in pixels although taller than wide as fractions.
        XCTAssertFalse(ScreenTextMetrics.isVertical(box: Box(x: 0, y: 0, width: 0.1, height: 0.3), text: "ABC", aspect: 16.0 / 9.0))
    }

    // MARK: Content

    func testNumbersAndPunctuationAreNotWords() {
        for text in ["12:30", "2024-05-01", "50% OFF!!", "★★★★☆", "1,299.00"] {
            XCTAssertEqual(reason(track(text)), .notWords, text)
        }
        for text in ["Room 101", "GRAND OPENING", "Gate B12 closes soon"] {
            XCTAssertNil(reason(track(text)), text)
        }
    }

    func testLinksHandlesAndHashtagsAreNotWords() {
        for text in ["www.example.com", "https://example.com/watch", "example.com/page", "@moongate", "#vlog #daily", "@moongate example.org"] {
            XCTAssertEqual(reason(track(text)), .notWords, text)
        }
        for text in ["Follow @moongate today", "Mr. Smith", "e.g. this"] {
            XCTAssertNotEqual(reason(track(text)), .notWords, text)
        }
    }

    func testOnlyAPlausibleDomainIsABareLink() {
        // Words run together at a dot are not addresses.
        for token in ["Mr.Smith", "St.Louis", "e.g.", "i.e", "3.5mm", "end.Next", "end.So", "v2.0", "No.1", "U.S.A."] {
            XCTAssertFalse(ScreenTextFilter.isLinkOrHandle(token), token)
        }
        for text in ["Mr.Smith", "St.Louis", "end.Next"] {
            XCTAssertNotEqual(reason(track(text)), .notWords, text)
        }
        // Real addresses, in any case and with a path.
        for token in [
            "openai.com", "bbc.co.uk", "x.ai", "OpenAI.com", "BBC.CO.UK", "bilibili.tv", "moongate.app",
            "example.com/page", "news.example.org", "my-site.io", "shop.de",
        ] {
            XCTAssertTrue(ScreenTextFilter.isLinkOrHandle(token), token)
        }
        for text in ["openai.com", "bbc.co.uk", "x.ai"] {
            XCTAssertEqual(reason(track(text)), .notWords, text)
        }
    }

    // MARK: Language

    func testTextTheViewerCanAlreadyReadIsHidden() {
        XCTAssertEqual(reason(track("欢迎光临")), .alreadyTargetLanguage)
        XCTAssertEqual(reason(track("東京駅")), .alreadyTargetLanguage, "Han alone reads as Chinese")
        XCTAssertNil(reason(track("いらっしゃいませ")))
        XCTAssertNil(reason(track("東京へようこそ")), "kana makes it Japanese")
        XCTAssertNil(reason(track("환영합니다")))
        XCTAssertNil(reason(track("iPhone 16 发布")), "mostly another script")
        XCTAssertNil(reason(track("欢迎光临"), context(target: nil)))
        XCTAssertNil(reason(track("欢迎光临"), context(target: "tlh")), "no rule for the language")
    }

    func testHanAloneOnAJapaneseVideoIsNotTakenForChinese() {
        for target in ["zh-Hans", "zh-Hant"] {
            let japanese = context(target: target, source: "ja")
            for text in ["立入禁止", "営業中", "非常口", "東京駅"] {
                XCTAssertNil(reason(track(text), japanese), "\(text) → \(target)")
                XCTAssertFalse(ScreenTextFilter.isInTargetLanguage(text, target: target, source: "ja"), text)
            }
            XCTAssertNil(reason(track("東京へようこそ"), japanese))
        }
        // Other videos keep the rule: Han alone is Chinese.
        XCTAssertEqual(reason(track("欢迎光临"), context(target: "zh-Hans", source: "en")), .alreadyTargetLanguage)
        XCTAssertEqual(reason(track("欢迎光临"), context(target: "zh-Hans", source: "ko")), .alreadyTargetLanguage)
        XCTAssertEqual(reason(track("欢迎光临"), context(target: "zh-Hans", source: nil)), .alreadyTargetLanguage)
    }

    func testJapaneseAndKoreanTargets() {
        XCTAssertEqual(reason(track("東京へようこそ"), context(target: "ja", source: "en")), .alreadyTargetLanguage)
        XCTAssertEqual(reason(track("東京駅"), context(target: "ja", source: "en")), .alreadyTargetLanguage)
        XCTAssertNil(reason(track("欢迎光临"), context(target: "ja", source: "zh-Hans")), "Chinese on a Chinese video")
        XCTAssertNil(reason(track("欢迎光临"), context(target: "ja", source: nil)))
        XCTAssertEqual(reason(track("환영합니다"), context(target: "ko", source: "en")), .alreadyTargetLanguage)
        XCTAssertNil(reason(track("欢迎光临"), context(target: "ko", source: "zh")))
    }

    func testASharedScriptOnlyCountsWhenTheVideoUsesAnotherOne() {
        XCTAssertEqual(reason(track("SONY Store"), context(target: "en", source: "ja")), .alreadyTargetLanguage)
        XCTAssertNil(reason(track("BOULANGERIE"), context(target: "en", source: "fr")), "French is not English")
        XCTAssertNil(reason(track("BOULANGERIE"), context(target: "en", source: nil)))
        XCTAssertNil(reason(track("営業中"), context(target: "en", source: "ja")))
        XCTAssertEqual(reason(track("Привет"), context(target: "ru", source: "en")), .alreadyTargetLanguage)
        XCTAssertNil(reason(track("Привіт"), context(target: "ru", source: "uk")))
    }

    // MARK: Speech

    func testTextThatRepeatsWhatIsSaidIsHidden() {
        let said = ScreenTextFilter.SpeechCue(start: 11, end: 13, text: "Hello world, welcome!")
        XCTAssertEqual(reason(track("Hello world welcome"), context(speech: [said])), .duplicateOfSpeech)
        XCTAssertNil(reason(track("GRAND OPENING"), context(speech: [said])))
    }

    func testOnlySpeechWithinASecondCounts() {
        let shown = track("Hello world welcome", 10, 13)
        let cue = { (start: Double, end: Double) in
            self.context(speech: [.init(start: start, end: end, text: "Hello world welcome")])
        }
        XCTAssertEqual(reason(shown, cue(14, 16)), .duplicateOfSpeech, "starts one second after")
        XCTAssertNil(reason(shown, cue(14.1, 16)))
        XCTAssertEqual(reason(shown, cue(7, 9)), .duplicateOfSpeech, "ended one second before")
        XCTAssertNil(reason(shown, cue(7, 8.9)))
    }

    func testSpeechSimilarityThreshold() {
        // 6 of 10 characters agree: exactly 0.6.
        let cue = ScreenTextFilter.SpeechCue(start: 10, end: 13, text: "abcdefwxyz")
        XCTAssertEqual(reason(track("abcdefghij"), context(speech: [cue])), .duplicateOfSpeech)
        XCTAssertNil(reason(track("abcdeqghij"), context(speech: [cue])))
    }

    func testABandOfBurnedInSubtitlesIsHiddenWithoutAnySpeech() {
        let band = Box(x: 0.2, y: 0.77, width: 0.6, height: 0.06)
        let lines = { (count: Int) in
            (0..<count).map { self.track("Caption about topic \(Self.word($0))", Double($0) * 2, Double($0) * 2 + 1.9, box: band) }
        }
        let sign = track("GRAND OPENING", 5, 9)

        let thirty = ScreenTextFilter.candidates(from: lines(30) + [sign], context: context(duration: 600))
        XCTAssertEqual(thirty.dropLast().map(\.hiddenReason), Array(repeating: .duplicateOfSpeech, count: 30))
        XCTAssertNil(thirty.last?.hiddenReason, "a text at another height is not part of the band")

        let twentyNine = ScreenTextFilter.candidates(from: lines(29), context: context(duration: 600))
        XCTAssertEqual(twentyNine.map(\.hiddenReason), Array(repeating: nil, count: 29))
    }

    func testTheSameTextThirtyTimesIsNotABand() {
        let band = Box(x: 0.2, y: 0.77, width: 0.6, height: 0.06)
        let repeated = (0..<30).map { track("Tonight at nine", Double($0) * 20, Double($0) * 20 + 2, box: band) }
        let candidates = ScreenTextFilter.candidates(from: repeated, context: context(duration: 6000))
        XCTAssertFalse(candidates.contains { $0.hiddenReason == .duplicateOfSpeech })
    }

    func testTextsShownTogetherAreNotABand() {
        // Thirty different labels at one height, all on screen at once (a table row).
        let row = (0..<30).map {
            track("Label \(Self.word($0))", 0, 20, box: Box(x: 0.03 * Double($0), y: 0.5, width: 0.025, height: 0.05))
        }
        let candidates = ScreenTextFilter.candidates(from: row, context: context(duration: 600))
        XCTAssertFalse(candidates.contains { $0.hiddenReason == .duplicateOfSpeech })
    }

    func testALongLastingTextAtTheHeightOfTheSubtitlesDoesNotHideTheBand() {
        let band = Box(x: 0.2, y: 0.77, width: 0.6, height: 0.06)
        let lines = (0..<30).map {
            track("Caption about topic \(Self.word($0))", Double($0) * 2 + 5, Double($0) * 2 + 6.9, box: band)
        }
        // A caption that stays at that height for most of the video, from
        // before the subtitles start or from among them.
        for start in [0.0, 20.0] {
            let caption = track("BREAKING NEWS LIVE", start, 590, box: Box(x: 0.25, y: 0.775, width: 0.5, height: 0.05))
            let candidates = ScreenTextFilter.candidates(from: [caption] + lines, context: context(duration: 600))
            XCTAssertEqual(
                candidates.dropFirst().map(\.hiddenReason), Array(repeating: .duplicateOfSpeech, count: 30), "from \(start)"
            )
            XCTAssertNotEqual(candidates[0].hiddenReason, .duplicateOfSpeech, "it is not a subtitle line")
        }
    }

    // MARK: Watermarks

    private let corner = Box(x: 0.85, y: 0.03, width: 0.1, height: 0.03)

    func testASmallTextInACornerForMostOfTheVideoIsAWatermark() {
        XCTAssertEqual(reason(track("MOON TV", 0, 40, box: corner)), .watermark)
        XCTAssertNil(reason(track("MOON TV", 0, 39, box: corner)), "under 40 % of the video")
        XCTAssertNil(reason(track("MOON TV", 0, 40, box: corner), context(duration: 0)), "unknown length")
    }

    func testAWatermarkBrokenUpByCutsIsAddedUp() {
        let pieces = [track("MOON TV", 0, 25, box: corner), track("MOON TV", 40, 60, box: corner), track("NEWS", 70, 80, box: corner)]
        let candidates = ScreenTextFilter.candidates(from: pieces, context: context())
        XCTAssertEqual(candidates.map(\.hiddenReason), [.watermark, .watermark, nil])
    }

    func testWatermarksAreSmallAndNearAnEdge() {
        XCTAssertNil(reason(track("MOON TV", 0, 90, box: Box(x: 0.45, y: 0.5, width: 0.1, height: 0.03))), "in the middle")
        XCTAssertNil(reason(track("MOON TV", 0, 90, box: Box(x: 0.8, y: 0.03, width: 0.15, height: 0.05))), "5 % high is not small")
        // The centre has to be within 12 % of an edge: 11 % is, 15 % is not.
        XCTAssertEqual(reason(track("MOON TV", 0, 90, box: Box(x: 0.45, y: 0.87, width: 0.1, height: 0.04))), .watermark)
        XCTAssertNil(reason(track("MOON TV", 0, 90, box: Box(x: 0.45, y: 0.83, width: 0.1, height: 0.04))))
    }

    func testAWatermarkIsCalledAWatermarkEvenWhenTiny() {
        XCTAssertEqual(reason(track("moon.tv", 0, 90, box: Box(x: 0.85, y: 0.03, width: 0.1, height: 0.02))), .watermark)
    }

    // MARK: Branding

    /// Where "HUGE*" sat in a real talk-show video: bottom right, 5.7 % high.
    private let brandCorner = Box(x: 0.8393, y: 0.894, width: 0.1148, height: 0.057)

    func testAShowsOwnMarkThatKeepsComingBackIsALogo() {
        // As the real check read it: too tall for a watermark, back after every cut.
        let pieces = [(0.0, 4.0), (6, 19.5), (20.5, 24.5), (27, 84.5), (93, 240)].map {
            track("HUGE*", $0.0, $0.1, box: brandCorner)
        }
        let context = self.context(duration: 240)
        XCTAssertEqual(
            ScreenTextFilter.candidates(from: [pieces[4]], context: context)[0].hiddenReason, nil,
            "seen once, however long, it is left to the model"
        )
        let candidates = ScreenTextFilter.candidates(from: pieces, context: context)
        XCTAssertEqual(candidates.map(\.hiddenReason), Array(repeating: .watermark, count: 5))
    }

    func testTheMarkPlusAWordIsTheShowsName() {
        let marks = [track("HUGE*", 0, 60, box: brandCorner), track("HUGE*", 93, 240, box: brandCorner)]
        let title = track("HUGE*\nCONVERSATIONS", 89.5, 92.5, box: Box(x: 0.161, y: 0.291, width: 0.741, height: 0.435))
        let longer = track("HUGE* NEWS OF THE WEEK", 100, 105)
        let other = track("SOURCE: META", 110, 114, box: Box(x: 0.05, y: 0.925, width: 0.086, height: 0.029))
        let candidates = ScreenTextFilter.candidates(from: marks + [title, longer, other], context: context(duration: 240))
        XCTAssertEqual(candidates.map(\.hiddenReason), [.watermark, .watermark, .watermark, nil, nil])
    }

    func testTheMarkGrownByAWordWhereTheMarkStandsIsTheShowsName() {
        let marks = [track("HUGE*", 0, 60, box: brandCorner), track("HUGE*", 93, 240, box: brandCorner)]
        // The corner mark with a word added, right-aligned where "HUGE*" sits,
        // in letters of the same size, long after the mark left.
        let variant = track("HUGE* LIVE", 70, 80, box: Box(x: 0.73, y: 0.894, width: 0.2241, height: 0.057))
        let candidates = ScreenTextFilter.candidates(from: marks + [variant], context: context(duration: 240))
        XCTAssertEqual(candidates.map(\.hiddenReason), [.watermark, .watermark, .watermark])

        // Where the mark stands but in letters far larger: not the mark grown by a word.
        let banner = track("HUGE* LIVE", 70, 80, box: Box(x: 0.5, y: 0.7, width: 0.48, height: 0.25))
        XCTAssertNil(ScreenTextFilter.candidates(from: marks + [banner], context: context(duration: 240))[2].hiddenReason)
    }

    func testAContentTitleElsewhereThatStartsWithTheMarkIsKept() {
        let marks = [track("HUGE*", 0, 60, box: brandCorner), track("HUGE*", 93, 240, box: brandCorner)]
        // A title card about the content in the middle of the picture, while
        // the corner mark is away but well clear of when it leaves or comes back.
        let interview = track("HUGE* INTERVIEW", 70, 75, box: Box(x: 0.2, y: 0.35, width: 0.6, height: 0.2))
        let candidates = ScreenTextFilter.candidates(from: marks + [interview], context: context(duration: 240))
        XCTAssertEqual(candidates.map(\.hiddenReason), [.watermark, .watermark, nil])

        // The same card as the title the mark gives way to, two seconds after it left: the show's name.
        let opening = track("HUGE* INTERVIEW", 62, 66, box: interview.box)
        XCTAssertEqual(
            ScreenTextFilter.candidates(from: marks + [opening], context: context(duration: 240))[2].hiddenReason,
            .watermark
        )
    }

    func testAMarkReadInShortPiecesHasNotLeftBetweenThem() {
        // The corner mark read with breaks of 2.5 s (longer than a link, so
        // each piece is a track of its own) up to a minute in, then away, then back.
        let flicker = stride(from: 0.0, to: 60, by: 6.5).map { track("HUGE*", $0, $0 + 4, box: brandCorner) }
        let marks = flicker + [track("HUGE*", 93, 240, box: brandCorner)]
        let centre = Box(x: 0.2, y: 0.35, width: 0.6, height: 0.2)
        // A content title in the middle of the picture, in a break of the
        // reading: the mark has not left, so this is no title card it gives way to.
        let interview = track("HUGE* INTERVIEW", 30.3, 32.2, box: centre)
        let context = self.context(duration: 240)
        let candidates = ScreenTextFilter.candidates(from: marks + [interview], context: context)
        XCTAssertEqual(candidates.dropLast().map(\.hiddenReason), Array(repeating: .watermark, count: marks.count))
        XCTAssertNil(candidates.last?.hiddenReason)

        // Right after the last piece, when the mark really leaves: the show's name.
        let opening = track("HUGE* INTERVIEW", 63, 66, box: centre)
        XCTAssertEqual(ScreenTextFilter.candidates(from: marks + [opening], context: context).last?.hiddenReason, .watermark)
    }

    func testAGenericMarkDoesNotHideTheTextsThatStartWithIt() {
        // A "LIVE" bug in the corner for the whole news video, in two pieces,
        // too tall for a watermark.
        let corner = brandCorner
        let bug = [track("LIVE", 0, 120, box: corner), track("LIVE", 121, 240, box: corner)]
        // Content title cards that only start with the mark, shown while it is there.
        let results = track("LIVE RESULTS", 50, 55, box: Box(x: 0.3, y: 0.4, width: 0.4, height: 0.1))
        let alert = track("LIVE ALERT", 130, 134, box: Box(x: 0.3, y: 0.4, width: 0.4, height: 0.1))
        let candidates = ScreenTextFilter.candidates(from: bug + [results, alert], context: context(duration: 240))
        XCTAssertEqual(candidates.map(\.hiddenReason), [.watermark, .watermark, nil, nil])

        // A single letter that keeps coming back is no mark, nor is what starts with it.
        let letter = [track("A", 0, 120, box: corner), track("A", 121, 240, box: corner)]
        let title = track("A NIGHT", 120, 121, box: Box(x: 0.3, y: 0.4, width: 0.4, height: 0.1))
        XCTAssertEqual(
            ScreenTextFilter.candidates(from: letter + [title], context: context(duration: 240))
                .map { $0.hiddenReason == .watermark },
            [false, false, false]
        )
    }

    func testAShortTextThatComesBackRarelyIsNotAMark() {
        // "SOURCE: META" under five clips of a montage: 5 % of the video.
        let captions = [(8.0, 11.5), (18, 19.5), (22, 24.5), (33, 38), (60, 62)].map {
            track("* SOURCE: META", $0.0, $0.1, box: Box(x: 0.05, y: 0.925, width: 0.086, height: 0.029))
        }
        let candidates = ScreenTextFilter.candidates(from: captions, context: context(duration: 240))
        XCTAssertEqual(candidates.map(\.hiddenReason), Array(repeating: nil, count: 5))

        // Long texts are never a mark, nor is anything when the length is unknown.
        let slogan = (0..<4).map { track("Fresh bread baked here every single morning", Double($0) * 30, Double($0) * 30 + 20) }
        XCTAssertEqual(ScreenTextFilter.candidates(from: slogan, context: context()).compactMap(\.hiddenReason), [])
        let marks = [track("HUGE*", 0, 60, box: brandCorner), track("HUGE*", 93, 240, box: brandCorner)]
        XCTAssertEqual(ScreenTextFilter.candidates(from: marks, context: context(duration: 0)).compactMap(\.hiddenReason), [])
    }

    // MARK: Movement

    func testMovingTextIsHidden() {
        XCTAssertEqual(reason(track("GRAND OPENING", drift: .init(centre: 0.051, heightChange: 0))), .moving)
        XCTAssertEqual(reason(track("GRAND OPENING", drift: .init(centre: 0, heightChange: 0.31))), .moving)
        XCTAssertNil(reason(track("GRAND OPENING", drift: .init(centre: 0.05, heightChange: 0.3))), "small drift is pinned in place")
    }

    // MARK: Helpers

    /// A different word of letters for every number.
    private static func word(_ number: Int) -> String {
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        return String([letters[number % 26], letters[(number / 26) % 26], letters[(number * 7 + 3) % 26]])
            + String(repeating: String(letters[number % 26]), count: 3)
    }
}
