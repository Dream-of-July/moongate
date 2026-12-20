import Foundation
import MoongateMobileCore
import XCTest
@testable import Moongate

final class MacImportReceiptTests: XCTestCase {
    func testMixedReceiptKeepsBothCountsAndEveryFailureInOrder() {
        let first = MacImportReceipt.Failure(
            position: 1, file: URL(fileURLWithPath: "/private/fixture/a.mp4"),
            error: CocoaError(.fileReadNoSuchFile)
        )
        let second = MacImportReceipt.Failure(
            position: 3, file: URL(fileURLWithPath: "/private/fixture/b.mp4"),
            error: CocoaError(.fileWriteNoPermission)
        )
        let receipt = MacImportReceipt(importedCount: 1, failures: [first, second], usedFallbackLocation: true)

        XCTAssertEqual(receipt.summary(language: .zhHans), "已导入 1 个，2 个未导入")
        XCTAssertEqual(receipt.summary(language: .zhHant), "已匯入 1 個，2 個未匯入")
        XCTAssertEqual(receipt.summary(language: .en), "1 imported · 2 not imported")
        XCTAssertEqual(receipt.failures.map(\.name), ["a.mp4", "b.mp4"])
        XCTAssertEqual(receipt.failures.map(\.position), [1, 3])
        XCTAssertEqual(receipt.failures.map(\.reason), [.fileMissing, .permission])
        XCTAssertTrue(receipt.usedFallbackLocation)
    }

    func testOneAndAllFailedAreNotReportedAsSuccess() {
        for count in [1, 2] {
            let failures = (1...count).map { position in
                MacImportReceipt.Failure(
                    position: position, file: URL(fileURLWithPath: "/private/fixture/a.mp4"),
                    error: CocoaError(.fileWriteOutOfSpace)
                )
            }
            let receipt = MacImportReceipt(importedCount: 0, failures: failures, usedFallbackLocation: false)
            XCTAssertEqual(receipt.summary(language: .en), "No videos imported · \(count) failed")
            XCTAssertEqual(receipt.summary(language: .zhHans), "未能导入 \(count) 个视频")
            XCTAssertEqual(receipt.failures.count, count)
            XCTAssertFalse(receipt.usedFallbackLocation)
        }
    }

    func testClassifiesPathlessReasonsAndOnlyReadsOneUnderlyingError() {
        let classified: [(Error, MacImportReceipt.Reason)] = [
            (CocoaError(.fileNoSuchFile), .fileMissing),
            (CocoaError(.fileReadNoPermission), .permission),
            (CocoaError(.fileWriteOutOfSpace), .diskFull),
            (CocoaError(.fileWriteVolumeReadOnly), .readOnly),
            (POSIXError(.EPERM), .permission),
            (POSIXError(.ENOSPC), .diskFull),
            (NSError(domain: "Fixture", code: 1, userInfo: [NSUnderlyingErrorKey: POSIXError(.EROFS)]), .readOnly),
            (NSError(domain: "Fixture", code: 1, userInfo: [NSFilePathErrorKey: "/private/do-not-show"]), .other),
        ]
        for (input, expected) in classified {
            let reason = MacImportReceipt.Reason(input)
            XCTAssertEqual(reason, expected)
            for language in ResolvedLanguage.allCases {
                let message = LocalizedStrings.string(reason.messageKey, language: language)
                XCTAssertNotEqual(message, reason.messageKey)
                XCTAssertFalse(message.contains("/private"))
            }
        }
    }

    func testNameKeepsLongUnicodeAndStripsPathAndDisplayControls() {
        let original = String(repeating: "長檔名", count: 28) + "-👩‍💻\u{2067}\n段\u{202E}\u{2069}.mp4"
        let expected = String(repeating: "長檔名", count: 28) + "-👩‍💻  段  .mp4"
        let file = URL(fileURLWithPath: "/private/receipt-fixture").appendingPathComponent(original)
        let failure = MacImportReceipt.Failure(position: 4, file: file, error: CocoaError(.fileNoSuchFile))

        XCTAssertEqual(failure.name, expected)
        XCTAssertFalse(failure.name.contains("/private"))
        XCTAssertTrue(failure.name.hasSuffix(".mp4"))
    }

    func testSameBasenameKeepsDistinctPositionsWithoutParentPaths() {
        let files = ["/private/authored/Clip.mp4", "/private/backup/Clip.mp4"]
        let failures = zip([1, 3], files).map { position, file in
            MacImportReceipt.Failure(
                position: position, file: URL(fileURLWithPath: file), error: CocoaError(.fileReadNoSuchFile)
            )
        }
        XCTAssertEqual(failures.map(\.name), ["Clip.mp4", "Clip.mp4"])
        XCTAssertEqual(failures.map(\.position), [1, 3])
        XCTAssertNotEqual(failures[0], failures[1])
        for language in ResolvedLanguage.allCases {
            let ordinal = LocalizedStrings.format(L.Import.receiptFilePosition, language: language, [3])
            XCTAssertTrue(ordinal.contains("3"))
            XCTAssertFalse(ordinal.contains("%"))
        }
    }

    func testFallbackDistinguishesAttemptedLocationFromActualSavesInEveryLanguage() {
        let failure = MacImportReceipt.Failure(
            position: 2, file: URL(fileURLWithPath: "/private/fixture/movie.mp4"),
            error: CocoaError(.fileWriteNoPermission)
        )
        let partial = MacImportReceipt(importedCount: 1, failures: [failure], usedFallbackLocation: true)
        let failed = MacImportReceipt(importedCount: 0, failures: [failure], usedFallbackLocation: true)
        let noFallback = MacImportReceipt(importedCount: 0, failures: [failure], usedFallbackLocation: false)

        XCTAssertEqual(partial.fallbackMessageKey, L.Import.fallbackLocation)
        XCTAssertEqual(failed.fallbackMessageKey, L.Import.fallbackAttempted)
        XCTAssertNil(noFallback.fallbackMessageKey)
        let expected: [(ResolvedLanguage, String, String, String)] = [
            (.en, "Tried Downloads/Moongate, but no videos from this batch were saved.",
             "Saved videos went to Downloads/Moongate.", "Imported 1 video to Downloads/Moongate."),
            (.zhHans, "已尝试用“下载/Moongate”，但这批没有视频保存成功。",
             "已导入的视频存到了“下载/Moongate”。", "已导入 1 个视频至“下载/Moongate”。"),
            (.zhHant, "已嘗試用「下載/Moongate」，但這批沒有影片儲存成功。",
             "已匯入的影片存在「下載/Moongate」。", "已將 1 部影片匯入「下載/Moongate」。"),
        ]
        for (language, noSaves, someSaves, singular) in expected {
            let tried = LocalizedStrings.string(L.Import.fallbackAttempted, language: language)
            let saved = LocalizedStrings.string(L.Import.fallbackLocation, language: language)
            let single = MacImportReceipt.savedUsingFallback(count: 1, language: language)
            let multiple = MacImportReceipt.savedUsingFallback(count: 2, language: language)
            XCTAssertTrue(tried.contains(noSaves))
            XCTAssertTrue(saved.contains(someSaves))
            XCTAssertTrue(single.contains(singular))
            XCTAssertTrue(multiple.contains("2"))
            XCTAssertFalse(single.contains("1 videos"))
            XCTAssertFalse([tried, saved, single, multiple].contains { $0.contains("/private/") || $0.contains("%") })
        }
    }

    func testOnlyBrowseOffersPendingImportActionsButBothKeepStockFeedback() {
        let receipt = MacImportReceipt(importedCount: 1, failures: [], usedFallbackLocation: false)
        let toast = LibraryWorkspaceModel.Toast(message: "Ordinary notice")
        let warning = LibraryWorkspaceModel.Toast(message: "Ordinary warning", style: .warning)
        func visible(_ browse: Bool, drop: DropHint? = nil, toast: LibraryWorkspaceModel.Toast? = nil,
                     receipt pending: MacImportReceipt? = nil) -> FeedbackContent? {
            FeedbackContent.visible(dropHint: drop, toast: toast, importReceipt: pending, offersImportReceipts: browse)
        }
        XCTAssertEqual(visible(true, receipt: receipt), .importReceipt(receipt))
        XCTAssertNil(visible(false, receipt: receipt), "A pending import must not mount dead player actions")
        for browse in [false, true] {
            XCTAssertEqual(visible(browse, toast: toast, receipt: receipt), .toast(toast))
            XCTAssertEqual(visible(browse, toast: warning, receipt: receipt), .toast(warning))
            XCTAssertEqual(visible(browse, drop: .download, toast: toast, receipt: receipt), .drop(.download))
            XCTAssertEqual(visible(browse, drop: .importVideos, receipt: receipt), .drop(.importVideos))
            XCTAssertNil(visible(browse))
        }
    }
}
