import XCTest
@testable import MoongateCore

/// Synthetic lyrics only: every line here was written for these tests and is not
/// from any real song.
enum SyntheticLyrics {
    static let skyLines = [
        "星空の下で君を待ってる",
        "風が吹いて心が揺れる",
        "明日の空に願いをかけて",
        "光の道を二人で歩く",
        "涙のあとに虹がかかる",
        "遠い町から歌が聞こえる",
        "星空の下で君を待ってる",
        "夜が明けても忘れないで",
    ]

    static let rainLines = [
        "雨の日の午後にコーヒーを飲む",
        "窓の外で猫が眠ってる",
        "古い本を開いて読み返す",
        "時計の針がゆっくり進む",
        "傘をさして駅まで行こう",
        "雨上がりの道に水たまり",
        "夕方には晴れるといいな",
        "明かりをつけて夜を待つ",
    ]

    static let englishLines = [
        "we walk along the silver river",
        "and sing until the morning comes",
        "the lanterns glow above the harbor",
        "a quiet wind is calling home",
        "we walk along the silver river",
        "and count the stars that fall like rain",
    ]

    static func candidate(
        id: Int, track: String, artist: String = "Test Band", lines: [String], duration: Double? = nil
    ) -> LyricsCandidate {
        LyricsCandidate(
            id: id, trackName: track, artistName: artist, duration: duration,
            plainLyrics: lines.joined(separator: "\n")
        )
    }

    static func cues(_ texts: [String], step: Double = 4) -> [SubtitleCue] {
        texts.enumerated().map { offset, text in
            SubtitleCue(
                index: offset + 1,
                start: secondsToSRTTime(Double(offset) * step + 1),
                end: secondsToSRTTime(Double(offset) * step + 1 + step * 0.8),
                text: text
            )
        }
    }
}

final class LyricsQueryBuilderTests: XCTestCase {
    func testAnimeMusicVideoTitleTakesTheCornerBracketSongAndItsVersion() throws {
        let query = try XCTUnwrap(LyricsQueryBuilder.build(
            title: "TVアニメ『ほしぞら日記』ミュージックビデオ「そらのうた〜みんなで合唱ver.〜」",
            uploader: "ほしぞら日記 公式チャンネル"
        ))
        XCTAssertEqual(query.trackCandidates, ["そらのうた"])
        XCTAssertEqual(query.workTitle, "ほしぞら日記")
        XCTAssertEqual(query.versionHint, .chorus)
        XCTAssertFalse(query.isLikelyCover)
        XCTAssertEqual(query.artistCandidates.last, "ほしぞら日記")
        XCTAssertEqual(query.requests.first, LyricsQuery.Request(trackName: "そらのうた", artistName: "ほしぞら日記"))
        XCTAssertEqual(query.requests[1], LyricsQuery.Request(trackName: "そらのうた"))
        XCTAssertNotNil(query.requests[2].freeText)
        // The work title is never sent.
        XCTAssertFalse(query.requests.contains { $0.trackName == "ほしぞら日記" })
    }

    func testArtistDashSongOfficialVideoTriesBothOrders() throws {
        let query = try XCTUnwrap(LyricsQueryBuilder.build(
            title: "Silver Harbor - Lantern Song (Official Music Video) [4K]",
            uploader: "SilverHarborVEVO"
        ))
        XCTAssertEqual(query.trackCandidates, ["Lantern Song", "Silver Harbor"])
        XCTAssertEqual(query.artistCandidates, ["Silver Harbor", "Lantern Song"])
        XCTAssertEqual(query.requests[0], LyricsQuery.Request(trackName: "Lantern Song", artistName: "Silver Harbor"))
        XCTAssertEqual(query.requests[1], LyricsQuery.Request(trackName: "Silver Harbor", artistName: "Lantern Song"))
        XCTAssertEqual(query.requests[2].freeText, "Silver Harbor Lantern Song")
    }

    func testDashPairWithAFeaturedArtistStillTriesTheSwappedOrder() throws {
        let query = try XCTUnwrap(LyricsQueryBuilder.build(
            title: "Silver Harbor - Lantern Song feat. River Cole (Official Video)",
            uploader: nil
        ))
        XCTAssertEqual(query.trackCandidates, ["Lantern Song", "Silver Harbor"])
        XCTAssertEqual(query.requests[0], LyricsQuery.Request(trackName: "Lantern Song", artistName: "Silver Harbor"))
        XCTAssertEqual(query.requests[1], LyricsQuery.Request(trackName: "Silver Harbor", artistName: "Lantern Song"))
        XCTAssertEqual(query.requests[2].freeText, "Silver Harbor Lantern Song")
        for request in query.requests {
            XCTAssertFalse(request.artistName?.contains("feat") ?? false, "\(request)")
        }
    }

    func testFeaturedArtistsJoinTheArtists() throws {
        let query = try XCTUnwrap(LyricsQueryBuilder.build(
            title: "Night Lights feat. River Cole | Mona Day",
            uploader: nil
        ))
        XCTAssertEqual(query.trackCandidates, ["Night Lights"])
        XCTAssertEqual(query.artistCandidates, ["Mona Day", "River Cole"])
    }

    func testCoverDoesNotUseTheChannelAsArtist() throws {
        let query = try XCTUnwrap(LyricsQueryBuilder.build(
            title: "【歌ってみた】そらのうた／ほしの",
            uploader: "ほしの Channel"
        ))
        XCTAssertTrue(query.isLikelyCover)
        XCTAssertEqual(query.trackCandidates, ["そらのうた"])
        XCTAssertFalse(query.requests.contains { $0.artistName != nil })
        XCTAssertFalse(query.artistCandidates.contains("ほしの Channel"))
    }

    func testTopicChannelLosesItsSuffix() throws {
        let query = try XCTUnwrap(LyricsQueryBuilder.build(title: "Lantern Song", uploader: "Silver Harbor - Topic"))
        XCTAssertEqual(query.artistCandidates, ["Silver Harbor"])
        XCTAssertEqual(query.requests.first, LyricsQuery.Request(trackName: "Lantern Song", artistName: "Silver Harbor"))
    }

    func testTitleWithoutASongNameAsksNothing() {
        XCTAssertNil(LyricsQueryBuilder.build(title: "【MV】", uploader: "Somebody"))
        XCTAssertNil(LyricsQueryBuilder.build(title: "   ", uploader: nil))
        XCTAssertNil(LyricsQueryBuilder.build(title: "「〜〜」", uploader: nil))
    }

    func testRequestsNeverCarryMoreThanTitleAndChannel() throws {
        let query = try XCTUnwrap(LyricsQueryBuilder.build(
            title: "Lantern Song [abc123XYZ]", uploader: "Silver Harbor"
        ))
        for request in query.requests {
            let values = [request.trackName, request.artistName, request.freeText].compactMap { $0 }
            XCTAssertFalse(values.contains { $0.contains("abc123XYZ") }, "\(request)")
        }
    }
}

#if canImport(Darwin)
final class LyricsReadingNormalizerTests: XCTestCase {
    private let normalizer = TokenizerLyricsReadingNormalizer()

    private func units(_ text: String, _ language: String? = "ja") -> String {
        normalizer.reading(of: text, languageCode: language).unitString
    }

    func testKanjiAndKanaReadTheSame() {
        XCTAssertEqual(units("星"), units("ほし"))
        XCTAssertEqual(units("星空"), units("ほしぞら"))
        XCTAssertEqual(units("ホシ"), units("ほし"))
    }

    func testWidthPunctuationLongVowelsAndDoubledConsonantsFold() {
        XCTAssertEqual(units("ＡＢＣ１２３"), "abc123")
        XCTAssertEqual(units("星空！？"), units("星空"))
        XCTAssertEqual(units("とうきょう"), units("東京"))
        XCTAssertEqual(units("とうきょう"), "tokyo")
        XCTAssertEqual(units("がっこう"), units("がこ"))
        XCTAssertEqual(units("を"), units("お"))
    }

    func testLatinWordsStayAsWritten() {
        // Apple's Japanese transcription would read "Hello" as "harō".
        XCTAssertEqual(units("Hello", "ja"), units("hello", "en"))
        XCTAssertTrue(units("Hello", "ja").hasPrefix("hel"))
    }

    func testUnitsPointBackAtWholeWords() throws {
        let reading = normalizer.reading(of: "星空の下で", languageCode: "ja")
        XCTAssertFalse(reading.tokens.isEmpty)
        XCTAssertEqual(reading.units.count, reading.unitTokens.count)
        let firstToken = reading.unitTokens[0]
        XCTAssertEqual(reading.text(fromToken: firstToken, throughToken: firstToken), "星空")
        XCTAssertEqual(reading.text(fromToken: 0, throughToken: reading.tokens.count - 1), "星空の下で")
        XCTAssertEqual(normalizer.reading(of: "待ってる！", languageCode: "ja").trailingMarks(
            afterToken: normalizer.reading(of: "待ってる！", languageCode: "ja").tokens.count - 1
        ), "！")
    }
}

final class LyricsCandidateScorerTests: XCTestCase {
    private let scorer = LyricsCandidateScorer(normalizer: TokenizerLyricsReadingNormalizer())

    private func query(_ track: String = "星空の歌") -> LyricsQuery {
        LyricsQuery(trackCandidates: [track], artistCandidates: ["Test Band"], requests: [.init(trackName: track)])
    }

    /// Recognized text with mistakes a recognizer makes: kana for kanji, homophones.
    private let recognizedSky = [
        "ほしぞらの下で君を待ってる",
        "風が拭いて心が揺れる",
        "明日のそらにねがいを掛けて",
        "光の未知を二人で歩く",
        "涙のあとに虹がかかる",
        "遠い町から歌が聞こえる",
        "夜が明けても忘れないで",
    ]

    func testMisrecognizedSongIsAcceptedAsStrong() {
        let report = scorer.evaluate(
            cueTexts: recognizedSky,
            candidates: [SyntheticLyrics.candidate(id: 1, track: "星空の歌", lines: SyntheticLyrics.skyLines, duration: 180)],
            query: query(),
            languageCode: "ja",
            mediaDurationSeconds: 181
        )
        let evaluation = report.evaluations[0]
        XCTAssertEqual(evaluation.tier, .strong, "\(evaluation)")
        XCTAssertGreaterThan(evaluation.coverage, 0.8)
        XCTAssertFalse(evaluation.versionMismatch)
        XCTAssertEqual(report.best?.candidate.id, 1)
        XCTAssertEqual(report.best?.sourceValue, "lrclib:1")
    }

    func testUnrelatedLyricsAreRejected() {
        let report = scorer.evaluate(
            cueTexts: recognizedSky,
            candidates: [SyntheticLyrics.candidate(id: 2, track: "星空の歌", lines: SyntheticLyrics.rainLines)],
            query: query(),
            languageCode: "ja",
            mediaDurationSeconds: nil
        )
        XCTAssertNil(report.best)
        XCTAssertEqual(report.evaluations[0].rejection, .lowCoverage, "\(report.evaluations[0])")
    }

    func testHalfSungVersionIsAcceptedAndMarkedAsPossiblyDifferent() {
        let report = scorer.evaluate(
            cueTexts: Array(recognizedSky.prefix(5)),
            candidates: [SyntheticLyrics.candidate(id: 3, track: "星空の歌", lines: SyntheticLyrics.skyLines, duration: 240)],
            query: query(),
            languageCode: "ja",
            mediaDurationSeconds: 150
        )
        let evaluation = report.evaluations[0]
        XCTAssertNotNil(evaluation.tier, "\(evaluation)")
        XCTAssertTrue(evaluation.versionMismatch)
        XCTAssertEqual(report.best?.versionMismatch, true)
    }

    func testAnOfficialVideoWithAnOutroIsNotMarkedAsADifferentVersion() {
        // The video runs 15 s past the record (intro, outro, label card): the same version.
        let report = scorer.evaluate(
            cueTexts: recognizedSky,
            candidates: [SyntheticLyrics.candidate(id: 5, track: "星空の歌", lines: SyntheticLyrics.skyLines, duration: 215)],
            query: query(),
            languageCode: "ja",
            mediaDurationSeconds: 230
        )
        XCTAssertEqual(report.evaluations[0].tier, .strong, "\(report.evaluations[0])")
        XCTAssertEqual(report.evaluations[0].durationDifferenceSeconds, 15)
        XCTAssertFalse(report.evaluations[0].versionMismatch)
        XCTAssertEqual(report.best?.versionMismatch, false)

        // A title that names a version keeps the close check.
        var tvSize = query()
        tvSize.versionHint = .tvSize
        let named = scorer.evaluate(
            cueTexts: recognizedSky,
            candidates: [SyntheticLyrics.candidate(id: 5, track: "星空の歌", lines: SyntheticLyrics.skyLines, duration: 215)],
            query: tvSize,
            languageCode: "ja",
            mediaDurationSeconds: 230
        )
        XCTAssertTrue(named.evaluations[0].versionMismatch)
    }

    func testDifferentTitleIsAcceptedWhenTheContentIsStrong() {
        let report = scorer.evaluate(
            cueTexts: recognizedSky,
            candidates: [SyntheticLyrics.candidate(id: 4, track: "Completely Other Name", lines: SyntheticLyrics.skyLines)],
            query: query(),
            languageCode: "ja",
            mediaDurationSeconds: nil
        )
        XCTAssertLessThan(report.evaluations[0].titleSimilarity, 0.7)
        XCTAssertNotNil(report.best, "\(report.evaluations[0])")
    }

    func testEnglishSongIsAccepted() {
        let recognized = [
            "we walk along the silver liver",
            "and sing until the morning come",
            "the lanterns glow above the harbour",
            "a quiet wind is calling home",
            "and count the stars that fall like rain",
        ]
        let report = scorer.evaluate(
            cueTexts: recognized,
            candidates: [SyntheticLyrics.candidate(id: 5, track: "Silver River", lines: SyntheticLyrics.englishLines)],
            query: LyricsQuery(trackCandidates: ["Silver River"], artistCandidates: [], requests: []),
            languageCode: "en",
            mediaDurationSeconds: nil
        )
        XCTAssertEqual(report.best?.tier, .strong, "\(report.evaluations)")
    }

    func testOnlyTheClosestThreeCandidatesAreAligned() {
        let candidates = [
            SyntheticLyrics.candidate(id: 10, track: "a", lines: SyntheticLyrics.rainLines),
            SyntheticLyrics.candidate(id: 11, track: "b", lines: SyntheticLyrics.englishLines),
            SyntheticLyrics.candidate(id: 12, track: "星空の歌", lines: SyntheticLyrics.skyLines),
            SyntheticLyrics.candidate(id: 13, track: "c", lines: Array(SyntheticLyrics.skyLines.prefix(6)) + SyntheticLyrics.rainLines),
            SyntheticLyrics.candidate(id: 14, track: "d", lines: Array(SyntheticLyrics.skyLines.prefix(4)) + SyntheticLyrics.rainLines),
        ]
        let report = scorer.evaluate(
            cueTexts: recognizedSky, candidates: candidates, query: query(), languageCode: "ja", mediaDurationSeconds: nil
        )
        let prefiltered = report.evaluations.filter { $0.rejection == .prefiltered }.map(\.candidateID)
        XCTAssertEqual(Set(prefiltered), [10, 11])
        XCTAssertEqual(report.best?.candidate.id, 12)
    }

    func testInstrumentalDuplicateAndEmptyRecordsAreDropped() {
        var instrumental = SyntheticLyrics.candidate(id: 20, track: "星空の歌", lines: SyntheticLyrics.skyLines)
        instrumental.instrumental = true
        let empty = LyricsCandidate(id: 21, trackName: "星空の歌", artistName: "x")
        let real = SyntheticLyrics.candidate(id: 22, track: "星空の歌", lines: SyntheticLyrics.skyLines)
        let report = scorer.evaluate(
            cueTexts: recognizedSky, candidates: [instrumental, empty, real, real],
            query: query(), languageCode: "ja", mediaDurationSeconds: nil
        )
        XCTAssertEqual(report.evaluations.map(\.rejection), [.instrumental, .noLyrics, nil, .duplicate])
        XCTAssertEqual(report.best?.candidate.id, 22)
    }

    func testSyncedLyricsLoseTheirTimestamps() {
        let candidate = LyricsCandidate(
            id: 30, trackName: "x", artistName: "y",
            syncedLyrics: "[00:01.00] 星空の下で\n[00:05.50]<00:05.50> 君を待ってる\n[00:09.00] "
        )
        XCTAssertEqual(candidate.lyricLines, ["星空の下で", "君を待ってる"])
    }
}

final class LyricsCueAlignerTests: XCTestCase {
    private let normalizer = TokenizerLyricsReadingNormalizer()

    private func reference(_ lines: [String] = SyntheticLyrics.skyLines, tier: LyricsReferenceTier = .strong) -> AcceptedLyricsReference {
        AcceptedLyricsReference(
            candidate: SyntheticLyrics.candidate(id: 1, track: "星空の歌", lines: lines),
            lines: lines, languageCode: "ja", tier: tier, coverage: 0.9, matchedCueCount: 6,
            versionMismatch: false, mediaDurationSeconds: nil, algorithmVersion: 101
        )
    }

    private func assertSameTiming(_ lhs: [SubtitleCue], _ rhs: [SubtitleCue], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(lhs.count, rhs.count, file: file, line: line)
        for (left, right) in zip(lhs, rhs) {
            XCTAssertEqual(left.index, right.index, file: file, line: line)
            XCTAssertEqual(left.start, right.start, file: file, line: line)
            XCTAssertEqual(left.end, right.end, file: file, line: line)
        }
    }

    func testMatchingCuesTakeTheLyricTextAndKeepTheirTimes() {
        let cues = SyntheticLyrics.cues([
            "ほしぞらの下で君を待ってる",
            "風が拭いて心が揺れる",
            "今日はありがとうございました",
            "光の未知を二人で歩く",
            "1,2,3,5",
        ])
        let result = LyricsCueAligner(normalizer: normalizer).align(cues: cues, reference: reference())
        assertSameTiming(result.cues, cues)
        XCTAssertEqual(result.cues[0].text, "星空の下で君を待ってる")
        XCTAssertEqual(result.cues[1].text, "風が吹いて心が揺れる")
        XCTAssertEqual(result.cues[2].text, "今日はありがとうございました")
        XCTAssertEqual(result.cues[3].text, "光の道を二人で歩く")
        XCTAssertEqual(result.cues[4].text, "1,2,3,5")
        XCTAssertEqual(result.corrections[0]?.recognized, "ほしぞらの下で君を待ってる")
        XCTAssertEqual(Set(result.corrections.keys), [0, 1, 3])
        for correction in result.corrections.values { XCTAssertGreaterThanOrEqual(correction.confidence, 0.85) }
        XCTAssertGreaterThan(result.unmatchedLyricLineCount, 0)
    }

    func testAlreadyCorrectCuesAreNotTouched() {
        let cues = SyntheticLyrics.cues(["星空の下で君を待ってる！", "風が吹いて心が揺れる"])
        let result = LyricsCueAligner(normalizer: normalizer).align(cues: cues, reference: reference())
        XCTAssertTrue(result.corrections.isEmpty)
        XCTAssertEqual(result.cues.map(\.text), cues.map(\.text))
    }

    func testRepeatedChorusFollowsTheJumpBack() {
        let cues = SyntheticLyrics.cues([
            "ほしぞらの下で君を待ってる",
            "風が拭いて心が揺れる",
            "明日のそらにねがいを掛けて",
            "ほしぞらの下で君をまってる",
        ])
        let result = LyricsCueAligner(normalizer: normalizer).align(cues: cues, reference: reference())
        XCTAssertEqual(result.cues[3].text, "星空の下で君を待ってる")
        XCTAssertEqual(result.matchedCueCount, 4)
    }

    func testLengthGuardNeverAddsWordsRecognitionDidNotHear() {
        var loose = LyricsReferenceThresholds()
        loose.correctionScore = 0.6
        loose.correctionMargin = 0
        loose.hitScore = 0.6
        loose.hitMargin = 0
        let cues = SyntheticLyrics.cues(["星空の下で待ってる"])
        let result = LyricsCueAligner(normalizer: normalizer, thresholds: loose).align(cues: cues, reference: reference())
        XCTAssertEqual(result.cues[0].text, "星空の下で待ってる")
        XCTAssertTrue(result.corrections.isEmpty)
    }

    func testAnchoredCorrectionNeedsBothNeighbours() throws {
        // 土地/一人 for 道/二人: several sounds off, too far for a cue on its own.
        let middle = "光の土地を一人で歩く"
        let anchored = SyntheticLyrics.cues(["明日のそらにねがいを掛けて", middle, "涙のあとに虹がかかる"])
        let lone = SyntheticLyrics.cues(["今日はありがとうございました", middle, "またね"])
        let aligner = LyricsCueAligner(normalizer: normalizer)
        let withAnchors = aligner.align(cues: anchored, reference: reference())
        let withoutAnchors = aligner.align(cues: lone, reference: reference())
        let path = LyricsAligner.path(
            cueReadings: anchored.map { normalizer.reading(of: $0.text, languageCode: "ja").units },
            lyrics: LyricsSequence(lines: SyntheticLyrics.skyLines, languageCode: "ja", normalizer: normalizer),
            thresholds: .standard
        )
        let middleMatch = try XCTUnwrap(path.matches.first { $0.cueIndex == 1 })
        // The middle cue alone is below the default bar but above the anchored one.
        XCTAssertLessThan(middleMatch.score, LyricsReferenceThresholds.standard.correctionScore)
        XCTAssertGreaterThanOrEqual(middleMatch.score, LyricsReferenceThresholds.standard.anchoredCorrectionScore)
        XCTAssertEqual(withAnchors.cues[1].text, "光の道を二人で歩く")
        XCTAssertEqual(withoutAnchors.cues[1].text, middle)
    }

    func testCorrectionNeverOverwritesAPhraseTheLyricsHaveAsHeard() {
        // A cover sings 待ってる here; the record has 勝ってる at this place but
        // 待ってる in another line. Recognition heard a real phrase of the song, so
        // the record must not overwrite it. Without that other line, the same cue
        // reads as a mishearing and is corrected.
        let recordLine = "勝ってる 勝ってる泣きながら"
        let elsewhere = "待ってる 待ってる歌いながら"
        let withPhrase = [SyntheticLyrics.skyLines[0], recordLine, SyntheticLyrics.skyLines[1], elsewhere]
        let withoutPhrase = [SyntheticLyrics.skyLines[0], recordLine, SyntheticLyrics.skyLines[1], SyntheticLyrics.skyLines[2]]
        let cues = SyntheticLyrics.cues(["ほしぞらの下で君を待ってる", "待ってる待ってる泣きながら", "風が拭いて心が揺れる"])
        let aligner = LyricsCueAligner(normalizer: normalizer)

        let protected = aligner.align(cues: cues, reference: reference(withPhrase))
        XCTAssertEqual(protected.cues[1].text, "待ってる待ってる泣きながら")
        XCTAssertNil(protected.corrections[1])
        // Its neighbours are still corrected, and the cue is still on the path.
        XCTAssertEqual(protected.cues[0].text, "星空の下で君を待ってる")
        XCTAssertEqual(protected.cues[2].text, "風が吹いて心が揺れる")
        XCTAssertEqual(protected.matchedCueCount, 3)
        assertSameTiming(protected.cues, cues)

        let misheard = aligner.align(cues: cues, reference: reference(withoutPhrase))
        XCTAssertEqual(misheard.cues[1].text, recordLine)
    }

    func testChangedUnitsAreSubstitutionsAndDeletionsOnly() {
        func units(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }
        XCTAssertEqual(LyricsCueAligner.changedUnitPositions(from: units("abcd"), to: units("abcd")), [])
        XCTAssertEqual(LyricsCueAligner.changedUnitPositions(from: units("abcd"), to: units("abxd")), [2])
        XCTAssertEqual(LyricsCueAligner.changedUnitPositions(from: units("abcd"), to: units("abd")), [2])
        XCTAssertEqual(LyricsCueAligner.changedUnitPositions(from: units("abcd"), to: units("abcde")), [])
        XCTAssertEqual(LyricsCueAligner.changedUnitPositions(from: units("ab"), to: []), [0, 1])
    }

    func testWeakTierChangesNothing() {
        let cues = SyntheticLyrics.cues(["ほしぞらの下で君を待ってる", "風が拭いて心が揺れる"])
        let result = LyricsCueAligner(normalizer: normalizer).align(cues: cues, reference: reference(tier: .weak))
        XCTAssertTrue(result.corrections.isEmpty)
        XCTAssertEqual(result.cues.map(\.text), cues.map(\.text))
    }
}

final class CLILyricsCheckTests: XCTestCase {
    func testOfflineCheckPrintsTheChangesAndWritesNothing() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-lyrics-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let srt = directory.appendingPathComponent("Song [x].local-asr.ja.srt")
        try serializeSRT(SyntheticLyrics.cues([
            "ほしぞらの下で君を待ってる", "風が拭いて心が揺れる", "明日のそらにねがいを掛けて",
            "光の未知を二人で歩く", "涙のあとに虹がかかる", "遠い町から歌が聞こえる",
        ])).write(to: srt, atomically: true, encoding: .utf8)
        let lyrics = directory.appendingPathComponent("search.json")
        let records = [SyntheticLyrics.candidate(id: 7, track: "星空の歌", lines: SyntheticLyrics.skyLines, duration: 30)]
        try JSONEncoder().encode(records).write(to: lyrics)
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()

        let options = try CLILyricsCheck.parse([
            "--srt", srt.path, "--title", "「星空の歌」MV", "--duration", "30", "--lyrics-json", lyrics.path, "--json",
        ])
        XCTAssertTrue(options.json)
        let report = try await CLILyricsCheck.run(options)
        XCTAssertEqual(report.chosenID, 7)
        XCTAssertEqual(report.chosenTier, .strong)
        XCTAssertTrue(report.changes.contains { $0.corrected == "風が吹いて心が揺れる" }, "\(report.changes)")
        XCTAssertTrue(CLILyricsCheck.text(report).contains("風が吹いて心が揺れる"))
        XCTAssertTrue(CLILyricsCheck.json(report).contains("\"chosenID\" : 7"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), before)
    }

    func testOnlineCheckStopsWhereATaskStops() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-lyrics-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let srt = directory.appendingPathComponent("Song.local-asr.ja.srt")
        try serializeSRT(SyntheticLyrics.cues(LyricsReferenceStageTests.recognizedSky))
            .write(to: srt, atomically: true, encoding: .utf8)
        let options = CLILyricsCheck.Options(subtitle: srt, title: "Sky Band「星空の歌」Official MV", uploader: "Sky Band")

        // LRCLIB asks to wait after the first request: a task asks nothing more.
        let limited = SearchLog()
        let stopped = try await CLILyricsCheck.run(options) { request, _ in
            limited.record(request)
            return limited.requests.count == 1
                ? .failed(.rateLimited)
                : .records([SyntheticLyrics.candidate(id: 9, track: "星空の歌", lines: SyntheticLyrics.skyLines)], fromCache: false)
        }
        XCTAssertEqual(limited.requests.count, 1)
        XCTAssertEqual(stopped.outcome, "unavailable:rateLimited")
        XCTAssertNil(stopped.chosenID)

        // The first strong record ends the lookup; later requests are not asked.
        let found = SearchLog()
        let accepted = try await CLILyricsCheck.run(options) { request, _ in
            found.record(request)
            return .records([SyntheticLyrics.candidate(id: found.requests.count, track: "星空の歌", lines: SyntheticLyrics.skyLines)], fromCache: false)
        }
        XCTAssertEqual(found.requests.count, 1)
        XCTAssertEqual(accepted.outcome, "accepted")
        XCTAssertEqual(accepted.chosenID, 1)
        XCTAssertEqual(accepted.candidateCount, 1)
    }

    func testCheckSkipsWhatATaskSkips() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-lyrics-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let talk = directory.appendingPathComponent("Talk.local-asr.ja.srt")
        try serializeSRT(SyntheticLyrics.cues(["今日はいい天気ですね", "では始めましょう", "また明日"]))
            .write(to: talk, atomically: true, encoding: .utf8)
        let search = SearchLog()
        let report = try await CLILyricsCheck.run(CLILyricsCheck.Options(subtitle: talk, title: "「星空の歌」MV")) { request, _ in
            search.record(request)
            return .records([], fromCache: false)
        }
        XCTAssertEqual(report.outcome, "skipped:notSong")
        XCTAssertTrue(search.requests.isEmpty)
    }

    func testParseNeedsSubtitleAndTitle() {
        XCTAssertThrowsError(try CLILyricsCheck.parse(["--title", "x"]))
        XCTAssertThrowsError(try CLILyricsCheck.parse(["--srt", "/tmp/a.srt"]))
        XCTAssertThrowsError(try CLILyricsCheck.parse(["--srt", "/tmp/a.srt", "--title", "x", "--duration", "abc"]))
        XCTAssertThrowsError(try CLILyricsCheck.parse(["--srt", "/tmp/a.srt", "--title", "x", "--bogus"]))
    }
}
#endif
