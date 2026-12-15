import AppKit
import MoongateCore
import MoongateMobileCore
import SwiftUI
import XCTest
@testable import Moongate

/// An outdated download component is updated; a missing one is checked on a video, and on
/// a link that could not be added it is prepared again by the app or installed from the sheet.
@MainActor
final class ComponentFixTitleTests: XCTestCase {
    private func issue(_ kind: LinkFailureKind?) -> NewDownloadIssue {
        NewDownloadIssue(url: "https://example.com/a", host: "example.com", reason: "", kind: kind, recovery: .components, keepsLink: true)
    }

    func testAnOutdatedComponentSaysUpdateAndAMissingOneKeepsItsLabel() {
        for (language, update, check, repair, install) in [
            (AppLanguage.zhHans, "更新下载组件", "检查下载组件…", "重新准备下载组件", "安装下载组件…"),
            (.zhHant, "更新下載元件", "檢查下載元件…", "重新準備下載元件", "安裝下載元件…"),
            (.en, "Update Download Components", "Check Download Components…",
             "Prepare Download Components Again", "Install Download Components…"),
        ] {
            let localizer = Localizer(language: language)
            XCTAssertEqual(
                LibraryDisplay.actionTitle(.updateComponents, componentsOutdated: true, localizer: localizer), update
            )
            XCTAssertEqual(
                LibraryDisplay.actionTitle(.updateComponents, componentsOutdated: false, localizer: localizer), check
            )
            XCTAssertEqual(LibraryDisplay.actionTitle(.updateComponents, localizer: localizer), check)

            XCTAssertEqual(PendingAddFix.title(for: issue(.componentOutdated), localizer: localizer), update)
            XCTAssertEqual(
                PendingAddFix.title(for: issue(.componentOutdated), repair: .update(.outdatedDownloader), localizer: localizer),
                update
            )
            // No repair the app can make (ffmpeg, or component management off): the sheet installs.
            XCTAssertEqual(PendingAddFix.title(for: issue(.componentMissing), localizer: localizer), install)
            XCTAssertEqual(
                PendingAddFix.title(for: issue(.componentMissing), repair: .homebrewSheet, localizer: localizer), install
            )
            XCTAssertEqual(PendingAddFix.title(for: issue(nil), localizer: localizer), install)
            // yt-dlp or deno: the app prepares them again itself, no sheet opens.
            XCTAssertEqual(PendingAddFix.title(for: issue(.componentMissing), repair: .install, localizer: localizer), repair)
            XCTAssertEqual(
                PendingAddFix.title(
                    for: issue(.componentMissing), repair: .update(.missingScriptRuntime), localizer: localizer
                ),
                repair
            )
        }
    }

    func testOnlyTheComponentFixChangesWithTheFailure() {
        let localizer = Localizer(language: .en)
        XCTAssertEqual(
            LibraryDisplay.actionTitle(.retry, componentsOutdated: true, localizer: localizer),
            LibraryDisplay.actionTitle(.retry, localizer: localizer)
        )
        let signIn = NewDownloadIssue(
            url: "", host: "", reason: "", kind: .componentOutdated,
            recovery: .login(site: "example.com", url: nil), keepsLink: true
        )
        XCTAssertEqual(PendingAddFix.title(for: signIn, localizer: localizer), localizer.t(L.Download.actionLogin))
    }

    func testMenusTitleTheFixByTheVideoItIsFor() {
        let localizer = Localizer(language: .zhHans)
        let outdated = UUID()
        let missing = UUID()
        func title(_ command: BrowseItemCommand, _ id: UUID) -> String {
            BrowseItemEntry(command: command, targets: [id]).title(localizer: localizer) { $0 == outdated }
        }
        XCTAssertEqual(title(.primary(.updateComponents), outdated), "更新下载组件")
        XCTAssertEqual(title(.primary(.updateComponents), missing), "检查下载组件…")
        XCTAssertEqual(title(.primary(.login), outdated), localizer.t(L.Download.actionLogin))
        XCTAssertEqual(title(.retry, outdated), BrowseItemCommand.retry.title(localizer: localizer))
    }

    func testTheNewLabelKeepsTheAgreedTerm() {
        XCTAssertTrue(LocalizedStrings.string(L.Download.actionUpdateComponents, language: .zhHans).contains("下载组件"))
        XCTAssertTrue(LocalizedStrings.string(L.Download.actionUpdateComponents, language: .zhHant).contains("下載元件"))
        XCTAssertTrue(LocalizedStrings.string(L.Download.actionUpdateComponents, language: .en).contains("Download Components"))
    }
}

/// One list of translation targets for the add popover, the options sheet and Settings.
@MainActor
final class TranslationTargetLanguagesTests: XCTestCase {
    func testTheStoredCodesAreTheSameAsBefore() {
        XCTAssertEqual(TranslationTargetLanguages.listed, ["zh-Hans", "zh-Hant", "en"])
    }

    func testALanguageSetElsewhereIsStillOffered() {
        XCTAssertEqual(TranslationTargetLanguages.choices(including: "zh-Hant"), ["zh-Hans", "zh-Hant", "en"])
        XCTAssertEqual(TranslationTargetLanguages.choices(including: nil), ["zh-Hans", "zh-Hant", "en"])
        XCTAssertEqual(TranslationTargetLanguages.choices(including: "ja"), ["zh-Hans", "zh-Hant", "en", "ja"])
    }

    func testEveryListedLanguageHasANameInEveryLanguage() {
        for language in [AppLanguage.zhHans, .zhHant, .en] {
            let localizer = Localizer(language: language)
            for code in TranslationTargetLanguages.listed {
                let key = TranslationTargetLanguages.nameKey(for: code)
                XCTAssertNotNil(key, code)
                let name = TranslationTargetLanguages.name(for: code, localizer: localizer)
                XCTAssertFalse(name.isEmpty)
                XCTAssertNotEqual(name, code, "\(code) in \(language)")
                XCTAssertNotEqual(name, key, "\(code) in \(language) has no string")
            }
        }
        let english = Localizer(language: .en)
        XCTAssertEqual(TranslationTargetLanguages.name(for: "zh-Hans", localizer: english), "Simplified Chinese")
        XCTAssertEqual(
            TranslationTargetLanguages.name(for: "zh-Hans", localizer: Localizer(language: .zhHans)), "简体中文"
        )
        XCTAssertEqual(TranslationTargetLanguages.name(for: "ja", localizer: english), "ja", "An unlisted one shows its code")
    }

    func testTheAddPopoverStillStoresTheSameValues() {
        let suite = "TranslationTargetLanguagesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for code in TranslationTargetLanguages.listed {
            AddOptions(targetLanguage: code, resolution: .best).save(to: defaults)
            XCTAssertEqual(defaults.string(forKey: "add.targetLanguage"), code)
            XCTAssertEqual(AddOptions.load(from: defaults, settings: AppSettings()).targetLanguage, code)
        }
    }
}

/// Space opens Quick Look in the list as it does in the grid.
@MainActor
final class ListQuickLookTests: XCTestCase {
    private func card(_ id: UUID) -> ItemCard {
        ItemCard(
            id: id, title: id.uuidString, coverURL: nil,
            status: LibraryStatusLine(text: "", symbol: "checkmark", tone: .active),
            activity: nil, failure: nil, isPinned: false, site: "", addedAt: Date(timeIntervalSince1970: 0)
        )
    }

    func testThePreviewShowsTheSelectedFilesInListOrder() {
        let ids = (0..<4).map { _ in UUID() }
        let files = [ids[0]: URL(fileURLWithPath: "/tmp/a.mp4"), ids[2]: URL(fileURLWithPath: "/tmp/c.mp4")]
        let urls = CoverList.previewURLs(
            cards: ids.map(card), selection: [ids[2], ids[1], ids[0]], fileURL: { files[$0] }
        )
        XCTAssertEqual(urls.map(\.lastPathComponent), ["a.mp4", "c.mp4"], "A video without a file is left out")
        XCTAssertTrue(CoverList.previewURLs(cards: ids.map(card), selection: [], fileURL: { files[$0] }).isEmpty)
    }

    func testOnlyAPlainSpaceOpensThePreview() {
        XCTAssertTrue(CoverList.opensPreview(characters: " ", modifiers: []))
        XCTAssertFalse(CoverList.opensPreview(characters: " ", modifiers: .shift))
        XCTAssertFalse(CoverList.opensPreview(characters: " ", modifiers: .command))
        XCTAssertFalse(CoverList.opensPreview(characters: "a", modifiers: []))
        // While a title search is being typed the space belongs to the search, as in the grid.
        XCTAssertTrue(TypeSelection.isSearchable(" ", continuing: true))
        XCTAssertFalse(TypeSelection.isSearchable(" ", continuing: false))
    }

    func testThePreviewAnswersThePanelFromBehindTheWindow() {
        // Stands in for the window: the panel asks each responder after the first one.
        let window = NSResponder()
        let controller = NSResponder()
        window.nextResponder = controller
        let preview = QuickLookPreview()

        preview.install(in: window)
        XCTAssertTrue(window.nextResponder === preview)
        XCTAssertTrue(preview.nextResponder === controller, "What was behind the window stays reachable")
        XCTAssertTrue(preview.acceptsPreviewPanelControl(nil))

        preview.install(in: window)
        XCTAssertTrue(preview.nextResponder === controller, "Installing twice does not loop the chain")

        preview.uninstall(from: window)
        XCTAssertTrue(window.nextResponder === controller)
        XCTAssertNil(preview.nextResponder)
        preview.uninstall(from: window)
        XCTAssertTrue(window.nextResponder === controller)
    }

    func testAPreviewThatNeverOpenedHasNothingToShow() {
        let preview = QuickLookPreview()
        XCTAssertTrue(preview.previewed.isEmpty)
        XCTAssertEqual(preview.numberOfPreviewItems(in: nil), 0)
        XCTAssertNil(preview.previewPanel(nil, previewItemAt: 0))
    }
}
