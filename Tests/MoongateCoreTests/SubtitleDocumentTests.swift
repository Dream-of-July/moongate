import XCTest
@testable import MoongateCore
@testable import Moongate

final class SubtitleDocumentTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-subtitle-document-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: Codable

    func testRoundTripKeepsCuesStyleAndTarget() throws {
        let document = SubtitleDocument(
            targetLanguage: "zh-Hans",
            style: .bilingual,
            cues: [
                .init(start: 4, end: 6.2, original: "Second", translation: "第二"),
                .init(start: 1, end: 3.5, original: "First", translation: "第一"),
                .init(start: 7, end: 8, original: "Kept original"),
            ]
        )
        let decoded = try XCTUnwrap(SubtitleDocument.decode(try document.encodedData()))
        XCTAssertEqual(decoded, document)
        XCTAssertEqual(decoded.cues.map(\.original), ["First", "Second", "Kept original"], "cues are sorted by start")
        XCTAssertNil(decoded.cues[2].translation)
        XCTAssertEqual(decoded.schemaVersion, SubtitleDocument.currentSchemaVersion)
    }

    func testUnknownFieldsAreIgnoredAndUnknownStyleIsInferred() throws {
        let json = """
        {"schemaVersion":1,"style":"karaoke","targetLanguage":"zh-Hans","futureField":{"a":1},
         "cues":[{"start":1,"end":2,"original":"Hi","translation":"你好","words":[1,2]},
                 {"start":3,"end":4,"original":"Bye","translation":"  "}]}
        """
        let document = try XCTUnwrap(SubtitleDocument.decode(Data(json.utf8)))
        XCTAssertEqual(document.style, .bilingual)
        XCTAssertEqual(document.cues.count, 2)
        XCTAssertNil(document.cues[1].translation, "a blank translation reads as none")
    }

    func testNewerSchemaOrMissingVersionIsUnreadable() {
        let newer = #"{"schemaVersion":2,"style":"bilingual","cues":[{"start":1,"end":2,"original":"Hi"}]}"#
        XCTAssertNil(SubtitleDocument.decode(Data(newer.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(SubtitleDocument.self, from: Data(newer.utf8))) { error in
            XCTAssertEqual(error as? SubtitleDocument.DecodingFailure, .unsupportedSchemaVersion(2))
        }
        let missing = #"{"style":"bilingual","cues":[{"start":1,"end":2,"original":"Hi"}]}"#
        XCTAssertNil(SubtitleDocument.decode(Data(missing.utf8)))
        XCTAssertNil(SubtitleDocument.decode(Data("not json".utf8)))
        XCTAssertNil(SubtitleDocument.decode(Data(#"{"schemaVersion":1,"style":"bilingual","cues":[]}"#.utf8)))
    }

    // MARK: Lookup

    func testCueLookupUsesHalfOpenIntervalsAndGaps() {
        let document = SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: (0..<1000).map {
            .init(start: Double($0) * 2, end: Double($0) * 2 + 1.5, original: "c\($0)")
        })
        XCTAssertNil(document.cueIndex(at: -1))
        XCTAssertEqual(document.cueIndex(at: 0), 0)
        XCTAssertEqual(document.cueIndex(at: 1.49), 0)
        XCTAssertNil(document.cueIndex(at: 1.5), "end is exclusive")
        XCTAssertNil(document.cueIndex(at: 1.75), "gap between cues")
        XCTAssertEqual(document.cueIndex(at: 1234.2), 617)
        XCTAssertEqual(document.cue(at: 1998.4)?.original, "c999")
        XCTAssertNil(document.cueIndex(at: 2000))
        XCTAssertNil(document.cueIndex(at: .nan))
    }

    func testCueLookupFindsAnEarlierLongCueAcrossOverlap() {
        let document = SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: [
            .init(start: 0, end: 10, original: "long"),
            .init(start: 2, end: 3, original: "short"),
            .init(start: 4, end: 5, original: "short2"),
        ])
        XCTAssertEqual(document.cue(at: 2.5)?.original, "short", "the later start wins while both show")
        XCTAssertEqual(document.cue(at: 6)?.original, "long")
        XCTAssertNil(SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: []).cueIndex(at: 1))
    }

    func testSidecarNameSitsBesideTheTranslatedSubtitle() {
        let srt = URL(fileURLWithPath: "/lib/Talk [abc].en.zh-Hans.srt")
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt)
        XCTAssertEqual(sidecar.path, "/lib/Talk [abc].en.zh-Hans.subtitles.json")
        XCTAssertFalse(sidecar.lastPathComponent.lowercased().hasSuffix(".srt"))
        XCTAssertFalse(TranslationLanguage.isTranslatedSubtitleFileName(sidecar.lastPathComponent))
        XCTAssertTrue(SubtitleDocument.isSidecarFileName(sidecar.lastPathComponent))
        XCTAssertFalse(SubtitleDocument.isSidecarFileName("Talk.info.json"))
    }

    // MARK: Written by the translator

    func testTranslatorWritesSidecarFromAlignedArraysAndLeavesSRTBytesUnchanged() async throws {
        let (srt, sidecarURL) = try await translateGoldenSource(style: .bilingual)
        XCTAssertEqual(try Data(contentsOf: srt), try GoldenSubtitleOutputTests.golden("translate-bilingual.zh-Hans.srt"))
        XCTAssertEqual(sidecarURL.lastPathComponent, "Talk [abc123].en.zh-Hans.subtitles.json")

        let document = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf: sidecarURL)))
        XCTAssertEqual(document.style, .bilingual)
        XCTAssertEqual(document.targetLanguage, "zh-Hans")
        XCTAssertEqual(document.cues.count, 7)
        XCTAssertEqual(document.cues[0], .init(start: 1, end: 3.5, original: "Welcome back to the channel.", translation: "欢迎回到频道"))
        XCTAssertEqual(document.cues[3].original, "It runs on a single battery,\nand it can walk.")
        XCTAssertEqual(document.cues[3].end, 12.25, accuracy: 0.0001, "times come from the cleaned cues, as in the SRT")
        XCTAssertEqual(document.cues[4].translation, "NASA", "a repaired line keeps the model's text")
        XCTAssertEqual(document.cues[4].end, 13.15, accuracy: 0.0001, "the readability pass's times reach the sidecar, as in the SRT")
        XCTAssertNil(document.cues[6].translation, "a cue that fell back to its original has no translation")
        XCTAssertEqual(document.cues[6].original, "Ignition sequence start.")

        // Exporting the sidecar reproduces the translator's own SRT byte for byte.
        XCTAssertEqual(Data(SubtitleExport.srt(document, content: .bilingual).utf8), try Data(contentsOf: srt))
        XCTAssertEqual(
            Data(SubtitleExport.srt(document, content: .translation).utf8),
            try GoldenSubtitleOutputTests.golden("translate-chineseonly.zh-Hans.srt")
        )
    }

    func testChineseOnlyTranslationRecordsTranslationOnlyStyleWithOriginals() async throws {
        let (srt, sidecarURL) = try await translateGoldenSource(style: .chineseOnly)
        XCTAssertEqual(try Data(contentsOf: srt), try GoldenSubtitleOutputTests.golden("translate-chineseonly.zh-Hans.srt"))
        let document = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf: sidecarURL)))
        XCTAssertEqual(document.style, .translationOnly)
        XCTAssertEqual(document.cues[1].original, "Today we are building a tiny robot.")
        XCTAssertEqual(document.cues[1].translation, "今天我们来做一个小机器人")
    }

    func testSidecarThatCannotBeWrittenNeverFailsTheTranslation() async throws {
        let dir = tempDir.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A folder already sits where the sidecar would go.
        let blocker = dir.appendingPathComponent("Talk [abc123].en.zh-Hans.subtitles.json", isDirectory: true)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: blocker.appendingPathComponent("inside.txt"))

        let (srt, _) = try await translateGoldenSource(style: .bilingual, in: dir)

        XCTAssertEqual(try Data(contentsOf: srt), try GoldenSubtitleOutputTests.golden("translate-bilingual.zh-Hans.srt"))
        XCTAssertEqual(try String(contentsOf: blocker.appendingPathComponent("inside.txt"), encoding: .utf8), "keep")
        XCTAssertNil(SubtitleDocument.decode((try? Data(contentsOf: blocker)) ?? Data()))
    }

    func testStaleSidecarIsRemovedWhenANewOneCannotBeBuilt() throws {
        let srt = tempDir.appendingPathComponent("Clip.en.zh-Hans.srt")
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt)
        try Data("old".utf8).write(to: sidecar)
        // Unreadable times: nothing can be built, so the old file must go.
        ConfiguredTranslator.writeSubtitleDocumentSidecar(
            cues: [SubtitleCue(index: 1, start: "bad", end: "00:00:01,000", text: "x")],
            translatedLines: [(text: "叉", usedSourceFallback: false)],
            style: .bilingual,
            targetLanguage: "zh-Hans",
            besideTranslatedSubtitle: srt
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
    }

    // MARK: Fallback from older items

    func testTranslatedBilingualSRTSplitsPerCue() throws {
        let raw = String(decoding: try GoldenSubtitleOutputTests.golden("translate-bilingual.zh-Hans.srt"), as: UTF8.self)
        let crlfBOM = "\u{FEFF}" + raw.replacingOccurrences(of: "\n", with: "\r\n")
        for text in [raw, crlfBOM] {
            let document = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(text, fileName: "Talk.en.zh-Hans.srt"))
            XCTAssertEqual(document.style, .bilingual)
            XCTAssertEqual(document.targetLanguage, "zh-Hans")
            XCTAssertEqual(document.cues.count, 7)
            XCTAssertEqual(document.cues[0].translation, "欢迎回到频道")
            XCTAssertEqual(document.cues[0].original, "Welcome back to the channel.")
            XCTAssertEqual(document.cues[3].translation, "它只用一节电池，还能走路", "leading Chinese line of a three-line cue")
            XCTAssertEqual(document.cues[3].original, "It runs on a single battery,\nand it can walk.")
            XCTAssertEqual(document.cues[4].translation, "NASA")
            XCTAssertEqual(document.cues[4].original, "NASA")
            XCTAssertNil(document.cues[6].translation, "one non-Chinese line is an original the translator kept")
            XCTAssertEqual(document.cues[6].original, "Ignition sequence start.")
            XCTAssertEqual(document.cues[6].start, 15.2, accuracy: 0.0001)
        }
    }

    func testTranslatedChineseOnlySRTKeepsFallbackCuesAsOriginal() throws {
        let raw = String(decoding: try GoldenSubtitleOutputTests.golden("translate-chineseonly.zh-Hans.srt"), as: UTF8.self)
        let document = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(raw, fileName: "Talk.en.zh-Hans.srt"))
        XCTAssertEqual(document.style, .translationOnly)
        XCTAssertEqual(document.cues[0].translation, "欢迎回到频道")
        XCTAssertEqual(document.cues[0].original, "")
        XCTAssertNil(document.cues[4].translation, "NASA is not Chinese, so it reads as an original")
        XCTAssertEqual(document.cues[6].original, "Ignition sequence start.")
        XCTAssertEqual(SubtitleExport.lines(of: document.cues[0], content: .original), [])
        XCTAssertEqual(SubtitleExport.lines(of: document.cues[0], content: .translation), ["欢迎回到频道"])
    }

    func testJapaneseOriginalIsNotMistakenForAChineseTranslation() throws {
        let raw = "1\n00:00:01,000 --> 00:00:02,000\nずっとそばにいるよ\n\n2\n00:00:02,000 --> 00:00:03,000\n我会一直在你身边\nずっとそばにいるよ\n"
        let document = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(raw, fileName: "Song.ja.zh-Hans.srt"))
        XCTAssertNil(document.cues[0].translation)
        XCTAssertEqual(document.cues[0].original, "ずっとそばにいるよ")
        XCTAssertEqual(document.cues[1].translation, "我会一直在你身边")
    }

    func testNonChineseTargetUsesStoredStyleForSingleLines() throws {
        let raw = "1\n00:00:01,000 --> 00:00:02,000\nHello there\n"
        let unknown = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(raw, fileName: "Clip.ja.en.srt"))
        XCTAssertNil(unknown.cues[0].translation, "without a style the line stays an original")
        XCTAssertEqual(unknown.style, .originalOnly)
        let hinted = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(raw, fileName: "Clip.ja.en.srt", styleHint: .translationOnly))
        XCTAssertEqual(hinted.cues[0].translation, "Hello there")
        XCTAssertEqual(hinted.targetLanguage, "en")
    }

    func testKeptTwoLineOriginalIsNotSplitIntoTranslationAndOriginal() throws {
        let kept = "Ignition sequence\nstart."
        let bilingual = "1\n00:00:01,000 --> 00:00:02,000\n欢迎回到频道\nWelcome back.\n\n2\n00:00:02,000 --> 00:00:03,000\n\(kept)\n"
        let fromBilingual = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(bilingual, fileName: "Talk.en.zh-Hans.srt"))
        XCTAssertEqual(fromBilingual.cues[0].translation, "欢迎回到频道")
        XCTAssertNil(fromBilingual.cues[1].translation, "a Chinese target never has a Latin translation line over a Latin original")
        XCTAssertEqual(fromBilingual.cues[1].original, kept)
        XCTAssertEqual(fromBilingual.style, .bilingual)

        let chineseOnly = "1\n00:00:01,000 --> 00:00:02,000\n欢迎回到频道\n\n2\n00:00:02,000 --> 00:00:03,000\n\(kept)\n"
        for hint in [nil, SubtitleDocument.Style.translationOnly] {
            let document = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(chineseOnly, fileName: "Talk.en.zh-Hans.srt", styleHint: hint))
            XCTAssertNil(document.cues[1].translation)
            XCTAssertEqual(document.cues[1].original, kept)
            XCTAssertEqual(document.style, .translationOnly, "a kept original does not make a Chinese-only file bilingual")
            XCTAssertEqual(SubtitleExport.lines(of: document.cues[1], content: .translation), ["Ignition sequence", "start."])
        }
    }

    func testNonChineseTargetUsesSourceCuesAndStyleForKeptMultiLineOriginals() throws {
        let kept = "Zündsequenz\nstartet."
        let raw = "1\n00:00:01,000 --> 00:00:02,000\nHello there\nHallo zusammen\n\n2\n00:00:02,000 --> 00:00:03,000\n\(kept)\n"
        let unknown = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(raw, fileName: "Clip.de.en.srt"))
        XCTAssertEqual(unknown.cues[1].translation, "Zündsequenz", "without evidence the first line reads as the translation")

        let source = [
            SubtitleDocument.Cue(start: 1, end: 2, original: "Hallo zusammen"),
            SubtitleDocument.Cue(start: 2, end: 3, original: kept),
        ]
        let matched = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(raw, fileName: "Clip.de.en.srt", sourceCues: source))
        XCTAssertEqual(matched.cues[0].translation, "Hello there")
        XCTAssertEqual(matched.cues[0].original, "Hallo zusammen")
        XCTAssertNil(matched.cues[1].translation, "the cue is the source cue at the same start")
        XCTAssertEqual(matched.cues[1].original, kept)

        let translationOnly = "1\n00:00:01,000 --> 00:00:02,000\nHello there\n\n2\n00:00:02,000 --> 00:00:03,000\n\(kept)\n"
        let hinted = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(translationOnly, fileName: "Clip.de.en.srt", styleHint: .translationOnly))
        XCTAssertEqual(hinted.cues[0].translation, "Hello there")
        XCTAssertNil(hinted.cues[1].translation, "a translation-only file holds one-line translations")
        XCTAssertEqual(hinted.cues[1].original, kept)
        XCTAssertEqual(hinted.style, .translationOnly)
    }

    func testSRTFallbackMatchesTheSidecarWhenATwoLineCueKeptItsOriginal() async throws {
        let dir = tempDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("Talk [abc123].en.srt")
        // "Ignition sequence start." sanitises to nothing, so the translator keeps both lines.
        let sourceSRT = GoldenTranslationFixture.sourceSRT.replacingOccurrences(
            of: "Ignition sequence start.", with: "Ignition sequence\r\nstart."
        )
        try sourceSRT.write(to: source, atomically: true, encoding: .utf8)
        let translator = ConfiguredTranslator(
            settings: GoldenTranslationFixture.settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: GoldenTranslationFixture.sender
        )
        for style in [SubtitleStyle.bilingual, .chineseOnly] {
            let srt = try await translator.translate(
                srtFile: source,
                style: style,
                context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
                control: nil,
                progress: { _ in }
            )
            let sidecar = try XCTUnwrap(SubtitleDocument.decode(Data(contentsOf: SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt))))
            let keptInSidecar = try XCTUnwrap(sidecar.cues.last)
            XCTAssertNil(keptInSidecar.translation)
            XCTAssertEqual(keptInSidecar.original, "Ignition sequence\nstart.")

            let raw = try String(contentsOf: srt, encoding: .utf8)
            let fromSRT = try XCTUnwrap(SubtitleDocument.fromTranslatedSubtitle(raw, fileName: srt.lastPathComponent))
            XCTAssertEqual(fromSRT.cues.last, keptInSidecar, "\(style)")
            if style == .bilingual {
                XCTAssertEqual(fromSRT, sidecar, "a bilingual SRT carries everything the sidecar does")
            } else {
                XCTAssertEqual(fromSRT.style, .translationOnly)
            }
        }
    }

    func testLoadForVersionReadsTheConfiguredTargetAfterARetranslation() throws {
        // v2 was re-translated to Traditional Chinese; the reprocess copied v1's
        // Simplified pair first.
        let hansSRT = try LibraryArtifact(role: .translatedSubtitle, relativePath: "v2/Talk.en.zh-Hans.srt")
        let hansDoc = try LibraryArtifact(role: .subtitleDocument, relativePath: "v2/Talk.en.zh-Hans.subtitles.json")
        let hantSRT = try LibraryArtifact(role: .translatedSubtitle, relativePath: "v2/Talk.en.zh-Hant.srt")
        let hantDoc = try LibraryArtifact(role: .subtitleDocument, relativePath: "v2/Talk.en.zh-Hant.subtitles.json")
        func version(target: String?) -> LibraryVersion {
            LibraryVersion(
                number: 2,
                processing: ProcessingSummary(
                    state: .completed, stage: .complete, progress: 1,
                    configuration: .init(targetLanguage: target, subtitleStyle: "bilingual")
                ),
                artifacts: [hansSRT, hansDoc, hantSRT, hantDoc]
            )
        }
        let hans = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [.init(start: 1, end: 2, original: "Hi", translation: "你好")])
        let hant = SubtitleDocument(targetLanguage: "zh-Hant", style: .bilingual, cues: [.init(start: 1, end: 2, original: "Hi", translation: "妳好")])
        var files: [String: String] = [
            "/lib/v2/Talk.en.zh-Hans.srt": "1\n00:00:01,000 --> 00:00:02,000\n你好\nHi\n",
            "/lib/v2/Talk.en.zh-Hant.srt": "1\n00:00:01,000 --> 00:00:02,000\n妳好\nHi\n",
            "/lib/v2/Talk.en.zh-Hans.subtitles.json": String(decoding: try hans.encodedData(), as: UTF8.self),
            "/lib/v2/Talk.en.zh-Hant.subtitles.json": String(decoding: try hant.encodedData(), as: UTF8.self),
        ]
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        func load(_ version: LibraryVersion) -> LoadedSubtitleDocument? {
            SubtitleDocument.load(
                for: version,
                resolve: { URL(fileURLWithPath: "/lib/" + $0.relativePath) },
                read: { files[$0.path] },
                modificationDate: { $0.lastPathComponent.contains("zh-Hant") ? new : old }
            )
        }

        let fromSidecar = try XCTUnwrap(load(version(target: "zh-TW")))
        XCTAssertEqual(fromSidecar.origin, .sidecar)
        XCTAssertEqual(fromSidecar.document.targetLanguage, "zh-Hant")

        files["/lib/v2/Talk.en.zh-Hans.subtitles.json"] = nil
        files["/lib/v2/Talk.en.zh-Hant.subtitles.json"] = nil
        let fromSRT = try XCTUnwrap(load(version(target: "zh-Hant")))
        XCTAssertEqual(fromSRT.origin, .translatedSubtitle)
        XCTAssertEqual(fromSRT.document.cues.first?.translation, "妳好")

        // A record without a stored target reads the newest translation.
        XCTAssertEqual(load(version(target: nil))?.document.cues.first?.translation, "妳好")
        // The configured target wins over a newer file of another target.
        let preferHans = SubtitleDocument.orderedByTarget(
            [hantSRT, hansSRT].map { URL(fileURLWithPath: "/lib/" + $0.relativePath) },
            preferredTarget: "zh-Hans",
            fileName: { $0 },
            modificationDate: { $0.lastPathComponent.contains("zh-Hant") ? new : old }
        )
        XCTAssertEqual(preferHans.map(\.lastPathComponent), ["Talk.en.zh-Hans.srt", "Talk.en.zh-Hant.srt"])
    }

    func testSourceSubtitleReadsAsOriginalOnlyIncludingVTT() throws {
        let vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nHello &amp; welcome\n\n00:03.000 --> 00:04.000\nSecond\n"
        let document = try XCTUnwrap(SubtitleDocument.fromSourceSubtitle(vtt, fileName: "Clip.en.vtt"))
        XCTAssertEqual(document.style, .originalOnly)
        XCTAssertEqual(document.cues.count, 2)
        XCTAssertTrue(document.cues.allSatisfy { $0.translation == nil })
        XCTAssertEqual(document.cues[1].start, 3, accuracy: 0.0001)
        XCTAssertNil(SubtitleDocument.fromSourceSubtitle("", fileName: "Empty.srt"))
    }

    func testLoadPrefersSidecarThenTranslatedThenSource() throws {
        let srt = tempDir.appendingPathComponent("Talk.en.zh-Hans.srt")
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt)
        let source = tempDir.appendingPathComponent("Talk.en.srt")
        try GoldenSubtitleOutputTests.golden("translate-bilingual.zh-Hans.srt").write(to: srt)
        try "1\n00:00:01,000 --> 00:00:02,000\nSource line\n".write(to: source, atomically: true, encoding: .utf8)
        let exact = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 1, end: 2, original: "Exact", translation: "精确"),
        ])
        try exact.encodedData().write(to: sidecar)

        let fromSidecar = try XCTUnwrap(SubtitleDocument.load(sidecars: [sidecar], translatedSubtitles: [srt], sourceSubtitles: [source]))
        XCTAssertEqual(fromSidecar.origin, .sidecar)
        XCTAssertEqual(fromSidecar.document, exact)

        try Data(#"{"schemaVersion":99,"cues":[]}"#.utf8).write(to: sidecar)
        let fromSRT = try XCTUnwrap(SubtitleDocument.load(sidecars: [sidecar], translatedSubtitles: [srt], sourceSubtitles: [source]))
        XCTAssertEqual(fromSRT.origin, .translatedSubtitle, "a newer sidecar falls back to the SRT")

        let fromSource = try XCTUnwrap(SubtitleDocument.load(sidecars: [], translatedSubtitles: [tempDir.appendingPathComponent("missing.en.zh-Hans.srt")], sourceSubtitles: [source]))
        XCTAssertEqual(fromSource.origin, .sourceSubtitle)
        XCTAssertEqual(fromSource.document.cues.first?.original, "Source line")

        XCTAssertNil(SubtitleDocument.load(sidecars: [], translatedSubtitles: [], sourceSubtitles: []))
    }

    func testUnpairedOrStaleSidecarIsIgnored() throws {
        let srt = URL(fileURLWithPath: "/lib/Talk.en.zh-Hans.srt")
        let paired = SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt)
        let orphan = URL(fileURLWithPath: "/lib/Other.en.zh-Hans.subtitles.json")
        let now = Date()
        XCTAssertEqual(
            SubtitleDocument.usableSidecars([orphan, paired], translatedSubtitles: [srt], modificationDate: { _ in now }),
            [paired]
        )
        // The SRT was rewritten later (for example by a build that writes no sidecar).
        let stale = SubtitleDocument.usableSidecars([paired], translatedSubtitles: [srt]) { url in
            url == srt ? now : now.addingTimeInterval(-60)
        }
        XCTAssertEqual(stale, [])
        XCTAssertEqual(SubtitleDocument.usableSidecars([orphan], translatedSubtitles: [], modificationDate: { _ in nil }), [orphan])
    }

    func testLoadForVersionResolvesArtifactsByRole() throws {
        let srtArtifact = try LibraryArtifact(role: .translatedSubtitle, relativePath: "Clip.en.zh-Hans.srt")
        let sourceArtifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "Clip.en.srt")
        let video = try LibraryArtifact(role: .video, relativePath: "Clip.mp4")
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1, configuration: .init(subtitleStyle: "chineseOnly")),
            artifacts: [video, sourceArtifact, srtArtifact]
        )
        let files: [String: String] = [
            "/lib/Clip.en.zh-Hans.srt": "1\n00:00:01,000 --> 00:00:02,000\n你好\n",
            "/lib/Clip.en.srt": "1\n00:00:01,000 --> 00:00:02,000\nHello\n",
        ]
        let loaded = try XCTUnwrap(SubtitleDocument.load(
            for: version,
            resolve: { URL(fileURLWithPath: "/lib/" + $0.relativePath) },
            read: { files[$0.path] },
            modificationDate: { _ in nil }
        ))
        XCTAssertEqual(loaded.origin, .translatedSubtitle)
        XCTAssertEqual(loaded.document.cues.first?.translation, "你好")
        XCTAssertEqual(loaded.document.style, .translationOnly)
    }

    // MARK: Library role

    func testSidecarIsRecordedAsSubtitleDocument() {
        let role = { LibraryArtifactRole.recorded(forFinishedFile: URL(fileURLWithPath: $0), renderedVideo: nil) }
        XCTAssertEqual(role("/d/Talk.en.zh-Hans.subtitles.json"), .subtitleDocument)
        XCTAssertEqual(role("/d/Talk.en.zh-Hans.SUBTITLES.JSON"), .subtitleDocument)
        XCTAssertEqual(role("/d/Talk.info.json"), .other)
        XCTAssertEqual(role("/d/Talk.en.zh-Hans.srt"), .translatedSubtitle)
        XCTAssertEqual(role("/d/Talk.en.srt"), .sourceSubtitle)
        XCTAssertEqual(role("/d/Talk.mp4"), .video)
        XCTAssertEqual(
            LibraryArtifactRole.recorded(forFinishedFile: URL(fileURLWithPath: "/d/Talk.zh.mp4"), renderedVideo: URL(fileURLWithPath: "/d/Talk.zh.mp4")),
            .renderedVideo
        )
    }

    func testQueueFindsTheSidecarOnlyWhenItExists() throws {
        let srt = tempDir.appendingPathComponent("Clip.en.zh-Hans.srt")
        XCTAssertNil(QueueManager.subtitleDocumentSidecar(forTranslatedSubtitle: srt))
        try Data("{}".utf8).write(to: SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt))
        XCTAssertEqual(
            QueueManager.subtitleDocumentSidecar(forTranslatedSubtitle: srt)?.lastPathComponent,
            "Clip.en.zh-Hans.subtitles.json"
        )
    }

    func testSourceRefreshKeepsTheCopiedSidecarWithItsSubtitles() {
        let keep = { QueueManager.isRetainedAcrossSourceRefresh(URL(fileURLWithPath: $0)) }
        XCTAssertTrue(keep("/v2/Talk [abc].en.srt"))
        XCTAssertTrue(keep("/v2/Talk [abc].en.zh-Hans.srt"))
        XCTAssertTrue(keep("/v2/Talk [abc].en.vtt"))
        XCTAssertTrue(keep("/v2/Talk [abc].zh-Hans.ass"))
        XCTAssertTrue(keep("/v2/Talk [abc].en.zh-Hans.subtitles.json"))
        XCTAssertFalse(keep("/v2/Talk [abc].info.json"))
        XCTAssertFalse(keep("/v2/Talk [abc].mp4"))
        XCTAssertFalse(keep("/v2/Talk [abc].jpg"))
    }

    func testDownloadFolderScanIgnoresALeftoverSidecar() throws {
        let names = [
            "Talk [abc123].en.zh-Hans.subtitles.json",
            "Talk [abc123].mp4",
            "Talk [abc123].en.srt",
            "Talk [abc123].mp4.part",
            "Other [zzz].mp4",
        ]
        for name in names { try Data().write(to: tempDir.appendingPathComponent(name)) }
        let files = YtDlpEngine.collectOutputFiles(in: tempDir, videoID: "abc123")
        XCTAssertEqual(files.map(\.lastPathComponent), ["Talk [abc123].mp4", "Talk [abc123].en.srt"],
                       "the video must come first; a sidecar is never a download output")
    }

    func testRoleRoundTripsAndUnknownRolesKeepTheirRawValue() throws {
        let artifact = try LibraryArtifact(role: .subtitleDocument, relativePath: "v1/Clip.en.zh-Hans.subtitles.json")
        let data = try JSONEncoder().encode(artifact)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["role"] as? String, "subtitleDocument")
        XCTAssertEqual(try JSONDecoder().decode(LibraryArtifact.self, from: data).role, .subtitleDocument)

        // Builds since library schema 4 (M0-M2) decode an unknown role with the
        // same tolerant decoder: `.other`, keeping the raw value on write back.
        // This build proves the mechanism with a role newer than itself.
        var future = object
        future["role"] = "subtitleDocumentV2"
        let futureData = try JSONSerialization.data(withJSONObject: future)
        let decoded = try JSONDecoder().decode(LibraryArtifact.self, from: futureData)
        XCTAssertEqual(decoded.role, .other)
        let reencoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        XCTAssertEqual(reencoded["role"] as? String, "subtitleDocumentV2")
    }

    // MARK: Helpers

    private func translateGoldenSource(style: SubtitleStyle, in directory: URL? = nil) async throws -> (srt: URL, sidecar: URL) {
        let dir = directory ?? tempDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("Talk [abc123].en.srt")
        try GoldenTranslationFixture.sourceSRT.write(to: source, atomically: true, encoding: .utf8)
        let translator = ConfiguredTranslator(
            settings: GoldenTranslationFixture.settings(),
            appleTranslationExecutor: DefaultAppleTranslationExecutor(),
            modelSender: GoldenTranslationFixture.sender
        )
        let srt = try await translator.translate(
            srtFile: source,
            style: style,
            context: TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans"),
            control: nil,
            progress: { _ in }
        )
        return (srt, SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt))
    }
}
