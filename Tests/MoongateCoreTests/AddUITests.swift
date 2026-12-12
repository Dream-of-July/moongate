import AppKit
import MoongateCore
import MoongateMobileCore
import SwiftUI
import XCTest
@testable import Moongate

/// ⌘Z for "Remove from Library".
@MainActor
final class RemovalUndoTests: XCTestCase {
    private final class Library {}

    private var manager: UndoManager!
    private var library: Library!

    override func setUp() {
        super.setUp()
        // Groups by event, as the window's undo manager does.
        manager = UndoManager()
        library = Library()
    }

    override func tearDown() {
        manager = nil
        library = nil
        super.tearDown()
    }

    /// The event is over: the run loop comes round and the undo manager closes its group.
    private func endEvent() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }

    /// One event in which the library reported a removal.
    private func removal(named name: String = "Remove", undo: @escaping @MainActor () -> Void = {}) {
        RemovalUndo.update(isAvailable: true, target: library, in: manager, actionName: name, undo: undo)
        endEvent()
    }

    /// The library reported that its last removal can no longer be taken back.
    private func settle() {
        RemovalUndo.update(isAvailable: false, target: library, in: manager, actionName: "Remove") {
            XCTFail("A settled removal is not undone")
        }
        endEvent()
    }

    func testARemovalIsOneUndoStepThatTakesItBack() {
        var undone = 0
        removal(named: "Remove from Library") { undone += 1 }

        XCTAssertTrue(manager.canUndo)
        XCTAssertEqual(manager.undoActionName, "Remove from Library")
        manager.undo()
        XCTAssertEqual(undone, 1)
        XCTAssertFalse(manager.canUndo, "One removal, one step")
        XCTAssertFalse(manager.canRedo)
    }

    func testAnotherRemovalReplacesTheStepInsteadOfAddingOne() {
        var undone: [String] = []
        removal { undone.append("first") }
        removal { undone.append("second") }

        manager.undo()
        XCTAssertEqual(undone, ["second"], "The library only remembers its last removal")
        XCTAssertFalse(manager.canUndo)
    }

    func testAStepThatCanNoLongerBeTakenBackLeavesTheMenu() {
        // Undone from the notice, the notice closed, or the files moved to the Trash.
        removal { XCTFail("A settled removal is not undone") }
        settle()

        XCTAssertFalse(manager.canUndo, "Edit > Undo is not left enabled with nothing behind it")
        XCTAssertEqual(manager.undoActionName, "")
    }

    func testOtherUndoStepsOfTheWindowStay() {
        let other = Library()
        var otherUndone = 0
        manager.registerUndo(withTarget: other) { _ in otherUndone += 1 }
        manager.setActionName("Typing")
        endEvent()
        removal()
        settle()

        XCTAssertTrue(manager.canUndo)
        XCTAssertEqual(manager.undoActionName, "Typing")
        manager.undo()
        XCTAssertEqual(otherUndone, 1)
    }

    func testWithoutAnUndoManagerNothingHappens() {
        RemovalUndo.update(isAvailable: true, target: library, in: nil, actionName: "Remove") {
            XCTFail("Nothing to undo with")
        }
    }
}

/// An outdated download component is updated; a missing one is checked.
@MainActor
final class ComponentFixTitleTests: XCTestCase {
    private func issue(_ kind: LinkFailureKind?) -> NewDownloadIssue {
        NewDownloadIssue(url: "https://example.com/a", host: "example.com", reason: "", kind: kind, recovery: .components, keepsLink: true)
    }

    func testAnOutdatedComponentSaysUpdateAndAMissingOneKeepsItsLabel() {
        for (language, update, check) in [
            (AppLanguage.zhHans, "更新下载组件", "检查下载组件…"),
            (.zhHant, "更新下載元件", "檢查下載元件…"),
            (.en, "Update Download Components", "Check Download Components…"),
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
            XCTAssertEqual(PendingAddFix.title(for: issue(.componentMissing), localizer: localizer), check)
            XCTAssertEqual(PendingAddFix.title(for: issue(nil), localizer: localizer), check)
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
