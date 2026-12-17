import Foundation
import MoongateCore
@testable import MoongateRemoteHost
@testable import Moongate
import XCTest

/// The phone's 重新处理 choices become the same options the Mac's sheet
/// would make from them, and a choice the sheet does not offer makes none.
final class PhoneReprocessDraftTests: XCTestCase {
    /// A finished video with translated subtitles burned in, recognized on this Mac.
    private let burned = LibraryProcessingConfiguration(
        outputFormat: "original", subtitleMode: "burnIn", subtitleSource: "localASR",
        targetLanguage: "zh-Hans", subtitleStyle: "bilingual", quality: "1080p"
    )

    private func draft(_ choice: HostReprocessChoice, from original: LibraryProcessingConfiguration? = nil) -> LibraryProcessingConfiguration? {
        AppRemoteBridge.reprocessDraft(
            for: choice, original: original ?? burned, defaultLanguage: "zh-Hans", defaultStyle: "bilingual"
        )
    }

    func testTheSameChoicesChangeNothing() {
        let same = HostReprocessChoice(
            output: .burnIn, targetLanguage: "zh-Hans", resolution: .upTo1080p, format: .original,
            subtitleStyle: .bilingual, recognition: .local
        )
        XCTAssertEqual(draft(same), burned)
        // Choices left open keep what the video has.
        XCTAssertEqual(draft(HostReprocessChoice(output: .burnIn, targetLanguage: "zh-Hans")), burned)
    }

    func testAnotherLanguageAndStyle() throws {
        let changed = try XCTUnwrap(draft(HostReprocessChoice(output: .burnIn, targetLanguage: "en", subtitleStyle: .chineseOnly)))
        XCTAssertEqual(changed.targetLanguage, "en")
        XCTAssertEqual(changed.subtitleStyle, "chineseOnly")
        XCTAssertEqual(changed.subtitleMode, "burnIn")
    }

    func testTheStyleOnlyCountsForBurnedTranslations() throws {
        let file = try XCTUnwrap(draft(HostReprocessChoice(output: .subtitleFile, targetLanguage: "zh-Hans", subtitleStyle: .chineseOnly)))
        XCTAssertEqual(file.subtitleMode, "srtOnly")
        XCTAssertEqual(file.subtitleStyle, "bilingual", "The sheet shows no style for a subtitle file")
    }

    func testVideoOnlyTurnsSubtitlesOffAndKeepsTheLanguage() throws {
        let video = try XCTUnwrap(draft(HostReprocessChoice(output: .videoOnly, targetLanguage: nil, recognition: .cloud)))
        XCTAssertEqual(video.subtitleMode, "off")
        XCTAssertEqual(video.targetLanguage, "zh-Hans")
        XCTAssertEqual(video.subtitleSource, "localASR", "No recognition choice without subtitles")
    }

    func testBurningTheSpeechsOwnSubtitles() throws {
        let original = try XCTUnwrap(draft(HostReprocessChoice(output: .burnIn, targetLanguage: nil)))
        XCTAssertEqual(original.subtitleMode, "burnOriginal")
    }

    func testRecognitionChoices() throws {
        let cloud = try XCTUnwrap(draft(HostReprocessChoice(output: .burnIn, targetLanguage: "zh-Hans", recognition: .cloud)))
        XCTAssertEqual(cloud.subtitleSource, "cloudASR")
        // Away from an explicit choice the pass picks again.
        let automatic = try XCTUnwrap(draft(HostReprocessChoice(output: .burnIn, targetLanguage: "zh-Hans", recognition: .automatic)))
        XCTAssertNil(automatic.subtitleSource)
    }

    func testQualityAndFormatFollowTheSheet() throws {
        let smaller = try XCTUnwrap(draft(HostReprocessChoice(output: .burnIn, targetLanguage: "zh-Hans", resolution: .upTo720p)))
        XCTAssertEqual(smaller.quality, "720p")
        let converted = try XCTUnwrap(draft(HostReprocessChoice(output: .burnIn, targetLanguage: "zh-Hans", format: .mkv)))
        XCTAssertEqual(converted.outputFormat, "mkv")
        XCTAssertEqual(converted.quality, "1080p", "A finished video converts the file it has")
    }

    func testChoicesTheSheetDoesNotOfferMakeNothing() {
        XCTAssertNil(draft(HostReprocessChoice(output: .subtitleFile, targetLanguage: "tlh")), "A language the menu does not list")
        XCTAssertNil(draft(HostReprocessChoice(output: .subtitleFile, targetLanguage: nil)),
                     "A subtitle file without translation only for a video that already is one")
        let untranslatedFile = LibraryProcessingConfiguration(subtitleMode: "off", subtitleSource: "platformAuto", targetLanguage: nil)
        XCTAssertNotNil(draft(HostReprocessChoice(output: .subtitleFile, targetLanguage: nil), from: untranslatedFile))
    }
}
