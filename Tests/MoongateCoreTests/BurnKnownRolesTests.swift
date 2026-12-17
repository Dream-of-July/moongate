@testable import MoongateCore
import XCTest

/// A burned bilingual cue is laid out by the roles its subtitle document stores,
/// not by the script of each line: a Japanese original written only in kanji
/// stays the original, under the translation, smaller and at 80 % opacity.
final class BurnKnownRolesTests: XCTestCase {
    private let originalBlock = "{\\fs10\\alpha&H33&}"

    private func document(_ cues: [(start: Double, original: String, translation: String?)],
                          target: String? = "zh-Hans") -> SubtitleDocument {
        SubtitleDocument(
            targetLanguage: target,
            style: .bilingual,
            cues: cues.map { SubtitleDocument.Cue(start: $0.start, end: $0.start + 1.5, original: $0.original, translation: $0.translation) }
        )
    }

    private func fileCue(start: String = "00:00:01,000", _ text: String) -> SubtitleCue {
        SubtitleCue(index: 1, start: start, end: "00:00:02,500", text: text)
    }

    private func dialogue(_ cue: SubtitleCue, document: SubtitleDocument?) -> String {
        let ass = FFmpegBurner.makeASS(cues: [cue], document: document)
        return ass.split(separator: "\n").first { $0.hasPrefix("Dialogue:") }.map(String.init) ?? ""
    }

    /// The translation before the smaller, faded original block; nil when there is no such block.
    private func split(_ dialogue: String) -> (translation: String, original: String)? {
        guard let text = dialogue.components(separatedBy: ",,").last,
              let block = text.range(of: originalBlock) else { return nil }
        return (String(text[..<block.lowerBound]), String(text[block.upperBound...]))
    }

    func testAllKanjiJapaneseOriginalStaysUnderTheTranslation() {
        let doc = document([(1, "最初転調", "一开始就转调")])
        let cue = fileCue("一开始就转调\n最初転調")

        let parts = split(dialogue(cue, document: doc))
        XCTAssertEqual(parts?.translation, "一开始就转调\\N")
        XCTAssertEqual(parts?.original, "最初転調")
        // Told apart by script, the kanji line read as a second translation line.
        XCTAssertNil(split(dialogue(cue, document: nil)))
    }

    func testOriginalWhoseWrappedFragmentIsAllKanjiStaysTogether() {
        let original = "これはYOASOBIの\n史上最長記録"
        let doc = document([(1, original, "这是YOASOBI史上最长的纪录")])
        let cue = fileCue("这是YOASOBI史上最长的纪录\n" + original)

        let parts = split(dialogue(cue, document: doc))
        XCTAssertEqual(parts?.translation.replacingOccurrences(of: "\\N", with: ""), "这是YOASOBI史上最长的纪录")
        XCTAssertEqual(parts?.original.replacingOccurrences(of: "\\N", with: ""), "これはYOASOBIの史上最長記録")
        let guessed = split(dialogue(cue, document: nil))
        XCTAssertTrue(guessed?.translation.contains("史上最長記録") == true, "script rule put the fragment on top: \(String(describing: guessed))")
    }

    func testKoreanOriginalUnderTheTranslation() {
        let doc = document([(1, "항상 네 곁에 있을게", "我会一直在你身边")])
        let parts = split(dialogue(fileCue("我会一直在你身边\n항상 네 곁에 있을게"), document: doc))
        XCTAssertEqual(parts?.translation, "我会一直在你身边\\N")
        XCTAssertEqual(parts?.original, "항상 네 곁에 있을게")
    }

    func testEnglishOriginalUnderTheTranslation() {
        let doc = document([(1, "Always by your side", "我会一直在你身边")])
        let parts = split(dialogue(fileCue("我会一直在你身边\nAlways by your side"), document: doc))
        XCTAssertEqual(parts?.translation, "我会一直在你身边\\N")
        XCTAssertEqual(parts?.original, "Always by your side")
    }

    func testEnglishTranslationOverAKanjiOriginal() {
        let doc = document([(1, "転調", "Key change")], target: "en")
        let parts = split(dialogue(fileCue("Key change\n転調"), document: doc))
        XCTAssertEqual(parts?.translation, "Key change\\N")
        XCTAssertEqual(parts?.original, "転調")
    }

    func testCueTheTranslatorKeptIsDrawnAsAnOriginal() {
        // No translation for this cue: the file shows the original alone, at the original's size.
        let doc = document([(1, "転", nil), (3, "ずっと", "一直")])
        let text = dialogue(fileCue("転"), document: doc).components(separatedBy: ",,").last
        XCTAssertEqual(text, "{\\fs10}転")
    }

    func testFileThatSaysSomethingElseKeepsTheScriptRule() {
        let doc = document([(1, "最初転調", "一开始就转调")])
        let edited = fileCue("一开始就转调了\n最初転調")
        XCTAssertEqual(dialogue(edited, document: doc), dialogue(edited, document: nil))
        XCTAssertEqual(SubtitleCueRoles.match([edited], document: doc), [nil])
    }

    func testSourceDocumentWithoutTranslationsKeepsTheScriptRule() {
        let doc = document([(1, "我们开始吧", nil)], target: nil)
        let cue = fileCue("我们开始吧")
        XCTAssertEqual(SubtitleCueRoles.match([cue], document: doc), [nil])
        XCTAssertEqual(dialogue(cue, document: doc), dialogue(cue, document: nil))
    }

    func testCuesMatchByStartInOrder() {
        let doc = document([(1, "転", "转"), (1, "調", "调"), (2, "ずっと", "一直")])
        let cues = [
            fileCue(start: "00:00:01,000", "转\n転"),
            fileCue(start: "00:00:01,000", "调\n調"),
            fileCue(start: "00:00:02,000", "一直"),
            fileCue(start: "00:00:05,000", "别的"),
        ]
        XCTAssertEqual(SubtitleCueRoles.match(cues, document: doc), [
            .init(translation: ["转"], original: ["転"]),
            .init(translation: ["调"], original: ["調"]),
            .init(translation: ["一直"], original: []),
            nil,
        ])
    }

    func testCorrectionIsWhatTheFileIsMatchedAgainst() {
        var cue = SubtitleDocument.Cue(start: 1, end: 2.5, original: "最初転調", translation: "一开始转调")
        cue.revision = SubtitleDocument.Revision(translation: "一上来就转调", editedAt: Date(timeIntervalSince1970: 0))
        let doc = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [cue])
        XCTAssertEqual(SubtitleCueRoles.match([fileCue("一上来就转调\n最初転調")], document: doc),
                       [.init(translation: ["一上来就转调"], original: ["最初転調"])])
    }

    func testGlossedTranslationKeepsItsRole() {
        let before = [fileCue("用了DTM\n最初転調"), fileCue("别的\n転")]
        let after = [fileCue("用了DTM（电脑作曲）\n最初転調"), fileCue("别的（注）\n変")]
        let roles: [SubtitleCueRoles.Lines?] = [
            .init(translation: ["用了DTM"], original: ["最初転調"]),
            .init(translation: ["别的"], original: ["転"]),
        ]
        XCTAssertEqual(SubtitleCueRoles.afterGlosses(roles, before: before, after: after), [
            .init(translation: ["用了DTM（电脑作曲）"], original: ["最初転調"]),
            nil,
        ])
    }

    func testBurnReadsTheDocumentBesideTheSubtitle() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("burn-roles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let srt = folder.appendingPathComponent("Talk.ja.zh-Hans.srt")
        let srtText = "1\n00:00:01,000 --> 00:00:02,500\n一开始就转调\n最初転調\n"
        try Data(srtText.utf8).write(to: srt)
        XCTAssertNil(FFmpegBurner.subtitleDocument(beside: srt))
        try document([(1, "最初転調", "一开始就转调")]).encodedData()
            .write(to: SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt))

        let render = FFmpegBurner.subtitleRender(
            srtText: srtText, aspect: 16.0 / 9.0, fontScale: 1, alignment: 2,
            primaryColorBGRHex: "FFFFFF", overlay: nil,
            document: FFmpegBurner.subtitleDocument(beside: srt)
        )
        XCTAssertTrue(render.ass?.contains("一开始就转调\\N\(originalBlock)最初転調") == true, render.ass ?? "")
    }

    func testOverlayLabelsSeeTheKnownRoles() {
        let cues = [fileCue("一开始就转调\n最初転調")]
        let roles = SubtitleCueRoles.match(cues, document: document([(1, "最初転調", "一开始就转调")]))
        XCTAssertEqual(BurnOverlay.subtitles(of: cues, roles: roles).map(\.text),
                       [.roles(translation: "一开始就转调", original: "最初転調")])
        XCTAssertEqual(BurnOverlay.subtitles(of: cues).map(\.text), [.burned("一开始就转调\n最初転調")])
    }
}
