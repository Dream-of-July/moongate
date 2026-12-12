import XCTest
import MoongateMobileCore

/// The download-first entry points live in the app target, so these source
/// boundaries protect their product contract without inventing a second UI
/// test harness just for SwiftUI sheets.
final class DownloadFirstFlowBoundaryTests: XCTestCase {
    /// The old New Download sheet is gone. What its source tests protected now
    /// lives in the add popover and is covered by behaviour tests: one subtitle
    /// choice mapped to an existing task configuration and an immediate start
    /// (AddTests), and a matching fix for each failure (MainWindowTests). The
    /// copy it used that is still shared stays checked here.
    func testDownloadCopyIsTranslatedAndNeverMentionsTheWaitingQueue() {
        for key in [L.Download.moreOptions, L.Main.batchAdded] {
            for language in ResolvedLanguage.allCases {
                XCTAssertNotEqual(LocalizedStrings.string(key, language: language), key)
            }
        }
        for language in ResolvedLanguage.allCases {
            for key in [L.Main.batchAdded] {
                let copy = LocalizedStrings.string(key, language: language)
                XCTAssertFalse(copy.contains("待开始") || copy.contains("待開始") || copy.lowercased().contains("queue"),
                               "新建下载的文案不再提待开始队列：\(copy)")
            }
        }
    }
}
