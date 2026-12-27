import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

@MainActor
final class AddTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "AddTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func configuredSettings() -> AppSettings {
        AppSettings(
            translationEngine: .anthropicCompatible,
            translationBaseURL: "https://example.com",
            translationModel: "model",
            translationAuthToken: "token",
            translationFollowsDefault: false
        )
    }

    private func unconfiguredSettings() -> AppSettings {
        AppSettings(
            translationEngine: .anthropicCompatible,
            translationBaseURL: "https://example.com",
            translationModel: "model",
            translationAuthToken: "",
            translationFollowsDefault: false
        )
    }

    // MARK: Choice to mode

    func testEachChoiceMapsToOneExistingSubtitleMode() {
        let options = { (language: String?) in AddOptions(targetLanguage: language, resolution: .best) }
        let settings = configuredSettings()
        func mode(_ choice: AddChoice, _ language: String?) -> ChineseSubtitleMode? {
            options(language).configuration(for: choice, settings: settings)?.subtitleMode
        }

        XCTAssertEqual(mode(.videoOnly, "zh-Hans"), .off)
        XCTAssertEqual(mode(.videoOnly, nil), .off)
        XCTAssertEqual(mode(.subtitleFile, "en"), .srtOnly)
        // M3b: "subtitle file, no translation" runs without subtitle
        // processing and keeps the source subtitle.
        XCTAssertEqual(mode(.subtitleFile, nil), .off)
        XCTAssertEqual(options(nil).configuration(for: .subtitleFile, settings: settings)?.keepsSourceSubtitle, true)
        XCTAssertEqual(options("en").configuration(for: .subtitleFile, settings: settings)?.keepsSourceSubtitle, false)
        XCTAssertEqual(options(nil).configuration(for: .videoOnly, settings: settings)?.keepsSourceSubtitle, false)
        XCTAssertEqual(options(nil).configuration(for: .burnIn, settings: settings)?.keepsSourceSubtitle, false)
        XCTAssertEqual(mode(.burnIn, "zh-Hant"), .burnIn)
        XCTAssertEqual(mode(.burnIn, nil), .burnOriginal)
    }

    func testTheConfigurationCarriesLanguageAndQuality() throws {
        let options = AddOptions(targetLanguage: "en", resolution: .upTo1080p)
        let configuration = try XCTUnwrap(options.configuration(for: .subtitleFile, settings: configuredSettings()))
        XCTAssertEqual(configuration.targetLanguage, "en")
        XCTAssertEqual(DownloadResolution(identifier: configuration.quality), .upTo1080p)
    }

    // MARK: No preselection

    func testAFreshPopoverHasNoChoiceEvenAfterAnEarlierPick() {
        var settings = configuredSettings()
        settings.lastSubtitleMode = ChineseSubtitleMode.burnIn.rawValue

        let first = AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults)
        XCTAssertNil(first.choice)
        guard case .start = first.pick(.burnIn, settings: settings) else { return XCTFail("Expected a start") }
        XCTAssertEqual(first.choice, .burnIn)

        let second = AddPopoverModel(links: ["https://example.com/b"], settings: settings, defaults: defaults)
        XCTAssertNil(second.choice)
        guard case .start(_, let configuration) = second.pick(.videoOnly, settings: settings) else {
            return XCTFail("Expected a start")
        }
        XCTAssertEqual(configuration.subtitleMode, .off, "The last subtitle mode in Settings must not leak in")
    }

    func testLinksThatComeWithThePopoverAreShownNotEdited() {
        let settings = configuredSettings()
        XCTAssertFalse(AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults).isEditingLinks)
        XCTAssertTrue(AddPopoverModel(links: [], settings: settings, defaults: defaults).isEditingLinks)
    }

    // MARK: Native file-picker handoff

    func testNativePickerCancellationRestoresExactDraftWithoutSubmitting() throws {
        let settings = configuredSettings()
        let draft = AddPopoverModel(links: [], settings: settings, defaults: defaults)
        draft.linkText = "  https://example.invalid/kept  \n未输入完的文字"
        draft.saveVideo = false
        draft.options.burnsIn = true
        draft.options.resolution = .upTo720p
        let options = draft.options
        var presentation = AddPresentation(popover: draft)

        let originalOwner = presentation.owner
        let picker = try XCTUnwrap(presentation.beginFilePicker())
        XCTAssertFalse(presentation.isPopoverPresented)
        XCTAssertNil(presentation.beginFilePicker(), "Do not open a second native sheet.")
        XCTAssertFalse(presentation.dismissPopover(ownedBy: originalOwner)) // Hiding it.
        let report = presentation.finishFilePicker(nil, ownedBy: picker) { _ in
            XCTFail("Cancel or Esc must not create an import.")
            return draft
        }
        XCTAssertTrue(report.rejected.isEmpty)
        XCTAssertNil(report.unreadable)
        XCTAssertTrue(presentation.isPopoverPresented)
        XCTAssertTrue(presentation.popover === draft)
        XCTAssertEqual(presentation.popover?.linkText, "  https://example.invalid/kept  \n未输入完的文字")
        XCTAssertEqual(presentation.popover?.options, options)
        XCTAssertEqual(presentation.popover?.saveVideo, false)
        XCTAssertEqual(presentation.popover?.isEditingLinks, true)
        XCTAssertNil(presentation.popover?.choice, "Restoring an unsent draft must never submit it.")
    }

    func testNativePickerRejectsEmptyOrUnavailableSelectionsAndLeavesDraft() throws {
        let settings = configuredSettings()
        let draft = AddPopoverModel(links: ["https://example.invalid/kept"], settings: settings, defaults: defaults)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        let notVideo = missing.deletingPathExtension().appendingPathExtension("txt")
        var presentation = AddPresentation(popover: draft)

        for files in [[], [notVideo], [missing]] {
            let picker = try XCTUnwrap(presentation.beginFilePicker())
            let report = presentation.finishFilePicker(files, ownedBy: picker) { _ in
                XCTFail("An empty or unusable selection cannot replace a draft.")
                return draft
            }
            XCTAssertEqual(report.rejected, files.contains(notVideo) ? [notVideo] : [])
            XCTAssertEqual(report.unreadable, files.contains(missing) ? missing : nil)
            XCTAssertTrue(presentation.isPopoverPresented)
            XCTAssertTrue(presentation.popover === draft)
            XCTAssertNil(draft.choice)
        }

        // No previous popover: File > Import Videos → Cancel stays closed.
        XCTAssertTrue(presentation.dismissPopover(ownedBy: presentation.owner))
        let picker = try XCTUnwrap(presentation.beginFilePicker())
        _ = presentation.finishFilePicker(nil, ownedBy: picker) { _ in
            XCTFail("A cancelled menu command must not open an add popover.")
            return draft
        }
        XCTAssertFalse(presentation.isPopoverPresented)
    }

    func testNativePickerWithReadableFilesOnlyPreparesExplicitLocalImport() throws {
        let settings = configuredSettings()
        let draft = AddPopoverModel(links: ["https://example.invalid/old-draft"], settings: settings, defaults: defaults)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = directory.appendingPathComponent("fixture.mp4")
        try Data("readable file fixture, not decoded here".utf8).write(to: fixture)
        let missing = directory.appendingPathComponent("missing.mov")
        var presentation = AddPresentation(popover: draft)
        let picker = try XCTUnwrap(presentation.beginFilePicker())
        let report = presentation.finishFilePicker([fixture, missing, fixture], ownedBy: picker) { files in
            AddPopoverModel(files: files, recognition: nil, settings: settings, defaults: defaults)
        }
        XCTAssertEqual(report.unreadable, missing)
        XCTAssertTrue(report.rejected.isEmpty)
        let next = try XCTUnwrap(presentation.popover)
        XCTAssertTrue(presentation.isPopoverPresented)
        XCTAssertEqual(next.files, [fixture])
        XCTAssertTrue(next.links.isEmpty)
        XCTAssertNil(next.choice, "The native panel only chooses files; it doesn't start an import.")
        XCTAssertNil(draft.choice, "The old link was never submitted.")
        next.options.subtitles = false
        XCTAssertEqual(next.start(settings: settings), .importFiles([fixture], configuration: nil))
    }

    func testFinderDropFinishingDuringThePickerWaitsForRestoredLinkDraft() throws {
        let settings = configuredSettings()
        let draft = AddPopoverModel(links: [], settings: settings, defaults: defaults)
        draft.linkText = "  https://example.invalid/keep-the-draft  "
        draft.saveVideo = false
        draft.options.burnsIn = true
        let file = URL(fileURLWithPath: "/synthetic/Drop.mp4")
        let drop = AddPopoverModel(files: [file], recognition: nil, settings: settings, defaults: defaults)
        var presentation = AddPresentation(popover: draft)
        let draftOwner = presentation.owner
        let picker = try XCTUnwrap(presentation.beginFilePicker())
        let hiddenOwner = presentation.owner

        XCTAssertFalse(presentation.offerPopover(drop, isFinderDrop: true))
        _ = presentation.finishFilePicker(nil, ownedBy: picker) { _ in
            XCTFail("The native picker was cancelled, not an import.")
            return drop
        }
        presentation.offerDeferredPopoverIfIdle()
        XCTAssertTrue(presentation.popover === draft)
        XCTAssertEqual(presentation.popover?.linkText, "  https://example.invalid/keep-the-draft  ")
        XCTAssertEqual(presentation.popover?.saveVideo, false)
        XCTAssertEqual(presentation.popover?.options.burnsIn, true)
        XCTAssertFalse(presentation.dismissPopover(ownedBy: draftOwner))
        XCTAssertFalse(presentation.dismissPopover(ownedBy: hiddenOwner))
        XCTAssertNil(draft.choice, "Neither Cancel nor a late callback submits the link.")

        XCTAssertTrue(presentation.dismissPopover(ownedBy: presentation.owner))
        presentation.offerDeferredPopoverIfIdle()
        XCTAssertTrue(presentation.popover === drop)
        XCTAssertNil(drop.choice, "A deferred drop opens confirmation; it is not imported automatically.")
    }

    func testLateFinderDropAndStalePickerCannotReplaceTheCurrentDraft() throws {
        let settings = configuredSettings()
        let draft = AddPopoverModel(links: ["https://example.invalid/kept"], settings: settings, defaults: defaults)
        let file = URL(fileURLWithPath: "/synthetic/Drop.mp4")
        let drop = AddPopoverModel(files: [file], recognition: nil, settings: settings, defaults: defaults)
        var presentation = AddPresentation(popover: draft)
        let first = try XCTUnwrap(presentation.beginFilePicker())
        _ = presentation.finishFilePicker(nil, ownedBy: first) { _ in drop }
        XCTAssertFalse(presentation.offerPopover(drop, isFinderDrop: true), "A pending provider completing after Cancel should also wait.")
        let second = try XCTUnwrap(presentation.beginFilePicker())
        _ = presentation.finishFilePicker([file], ownedBy: first, isReadable: { _ in true }) { _ in
            XCTFail("A stale native completion cannot make an import during another pick.")
            return drop
        }
        XCTAssertTrue(presentation.ownsFilePicker(second))
        _ = presentation.finishFilePicker(nil, ownedBy: second) { _ in drop }
        XCTAssertTrue(presentation.popover === draft)
    }

    func testOrdinaryFinderDropsKeepTheFirstConfirmationAndPreserveArrivalOrder() {
        let settings = configuredSettings()
        func batch(_ name: String) -> AddPopoverModel {
            AddPopoverModel(files: [URL(fileURLWithPath: "/synthetic/\(name).mov")], recognition: nil, settings: settings, defaults: defaults)
        }
        let (first, second, third) = (batch("first"), batch("second"), batch("third"))
        var presentation = AddPresentation()
        XCTAssertTrue(presentation.offerPopover(first, isFinderDrop: true))
        XCTAssertTrue(presentation.isPopoverPresented)
        let owner = presentation.owner
        XCTAssertFalse(presentation.offerPopover(second, isFinderDrop: true))
        XCTAssertTrue(presentation.popover === first, "A second Finder batch must not replace the first, even with the same presentation owner.")
        XCTAssertTrue(presentation.dismissPopover(ownedBy: owner))
        // The shell promotes on the next main-loop turn. A drop in that gap
        // cannot jump ahead simply because no popover is currently visible.
        XCTAssertFalse(presentation.offerPopover(third, isFinderDrop: true))
        presentation.offerDeferredPopoverIfIdle()
        XCTAssertTrue(presentation.popover === second)
        XCTAssertTrue(presentation.dismissPopover(ownedBy: presentation.owner))
        presentation.offerDeferredPopoverIfIdle()
        XCTAssertTrue(presentation.popover === third)
        XCTAssertNil(first.choice)
        XCTAssertNil(second.choice)
        XCTAssertNil(third.choice)
    }

    func testFinderDropWhileEditingKeepsTheExactUnsubmittedLinkAndOptions() {
        let settings = configuredSettings()
        let link = AddPopoverModel(links: [], settings: settings, defaults: defaults)
        link.linkText = "  https://example.invalid/keep-the-draft  "
        link.saveVideo = false
        link.options.resolution = .upTo720p
        let file = URL(fileURLWithPath: "/synthetic/Drop.mp4")
        let drop = AddPopoverModel(files: [file], recognition: nil, settings: settings, defaults: defaults)
        var presentation = AddPresentation(popover: link)
        let owner = presentation.owner

        XCTAssertFalse(presentation.offerPopover(drop, isFinderDrop: true))
        XCTAssertEqual(presentation.owner, owner)
        XCTAssertTrue(presentation.popover === link)
        XCTAssertEqual(link.linkText, "  https://example.invalid/keep-the-draft  ")
        XCTAssertFalse(link.saveVideo)
        XCTAssertEqual(link.options.resolution, .upTo720p)
        XCTAssertNil(link.choice)
        XCTAssertTrue(presentation.dismissPopover(ownedBy: owner))
        presentation.offerDeferredPopoverIfIdle()
        XCTAssertTrue(presentation.popover === drop)
        XCTAssertNil(drop.choice)
    }

    func testB5F1LinksOfferedDuringImportWaitAndMerge() {
        let settings = configuredSettings()
        for confirm in [false, true] {
            let importer = AddPopoverModel(files: [URL(fileURLWithPath: "/synthetic/clip.mp4")],
                                           recognition: nil, settings: settings, defaults: defaults)
            var presentation = AddPresentation(popover: importer)
            let owner = presentation.owner
            let first = AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults)
            let later = AddPopoverModel(links: ["https://example.com/a", "https://example.com/b"],
                                        settings: settings, defaults: defaults)
            XCTAssertFalse(presentation.offerPopover(first))
            XCTAssertFalse(presentation.offerPopover(later))
            XCTAssertTrue(presentation.popover === importer)
            XCTAssertTrue(importer.linkText.isEmpty)
            if confirm { _ = importer.pick(.videoOnly, settings: settings) }
            XCTAssertTrue(presentation.dismissPopover(ownedBy: owner))
            presentation.offerDeferredPopoverIfIdle()
            XCTAssertEqual(presentation.popover?.links, ["https://example.com/a", "https://example.com/b"])
            XCTAssertNil(presentation.popover?.choice)
        }
    }

    func testB5F1DeferredLinksStayNextAfterImportAndMergeDuringDismissal() throws {
        let settings = configuredSettings()
        let importer = AddPopoverModel(files: [URL(fileURLWithPath: "/synthetic/selected.mp4")],
                                       recognition: nil, settings: settings, defaults: defaults)
        let dropped = AddPopoverModel(files: [URL(fileURLWithPath: "/synthetic/dropped.mp4")],
                                      recognition: nil, settings: settings, defaults: defaults)
        func links(_ values: [String]) -> AddPopoverModel {
            AddPopoverModel(links: values, settings: settings, defaults: defaults)
        }
        var presentation = AddPresentation()
        let picker = try XCTUnwrap(presentation.beginFilePicker())
        XCTAssertFalse(presentation.offerPopover(dropped, isFinderDrop: true))
        XCTAssertFalse(presentation.offerPopover(links(["https://example.com/a"])))
        _ = presentation.finishFilePicker(importer.files, ownedBy: picker, isReadable: { _ in true }) { _ in importer }
        XCTAssertTrue(presentation.popover === importer)
        XCTAssertFalse(presentation.offerPopover(links(["https://example.com/b"])))
        XCTAssertTrue(presentation.dismissPopover(ownedBy: presentation.owner))
        XCTAssertFalse(presentation.offerPopover(links(["https://example.com/a", "https://example.com/c"])))
        presentation.offerDeferredPopoverIfIdle()
        XCTAssertEqual(presentation.popover?.links, ["https://example.com/a", "https://example.com/b", "https://example.com/c"])
        XCTAssertTrue(presentation.dismissPopover(ownedBy: presentation.owner))
        presentation.offerDeferredPopoverIfIdle()
        XCTAssertTrue(presentation.popover === dropped)
    }

    func testB5F1VisibleSelectionUsesCardFilterAndKeepsStillVisibleIDs() async {
        var unblock: CheckedContinuation<Void, Never>?
        let adds = AddQueue(submit: { link, _ in
            if link.hasSuffix("/b") { await withCheckedContinuation { unblock = $0 } }
            return NewDownloadResult(issues: [NewDownloadIssue(url: link, host: "example.com", reason: "No",
                                                               recovery: .retry, keepsLink: true)])
        }, isBusy: { false }, cancelCurrent: {})
        adds.add(["https://example.com/a", "https://example.com/b"], configuration: QueuedProcessingConfiguration())
        while unblock == nil { await Task.yield() }
        let ids = Set(adds.entries.map(\.id))
        let failed = Set(adds.entries.filter { $0.failure != nil }.map(\.id))
        let active = ids.subtracting(failed)
        adds.selected = ids
        let localizer = Localizer(language: .en)
        func visible(_ destination: LibraryWorkspaceModel.SidebarDestination, _ search: String = "") -> Set<UUID> {
            adds.visibleSelection(in: adds.cards(in: destination, searching: search, localizer: localizer))
        }
        XCTAssertEqual(visible(.all), ids)
        XCTAssertEqual(visible(.active), active)
        XCTAssertEqual(visible(.needsAttention), failed)
        adds.selected.formIntersection(visible(.needsAttention))
        XCTAssertEqual(adds.selected, failed)
        XCTAssertTrue(visible(.active).isEmpty)
        XCTAssertEqual(adds.inFlight.count, 1)
        XCTAssertEqual(adds.failedCount, 1)
        XCTAssertTrue(visible(.completed).isEmpty)
        XCTAssertTrue(visible(.pinned).isEmpty)
        XCTAssertTrue(visible(.tag("Tech")).isEmpty)
        XCTAssertTrue(visible(.all, "hidden").isEmpty)
        adds.selected.formIntersection(visible(.all, "hidden"))
        XCTAssertTrue(adds.selected.isEmpty)
        XCTAssertTrue(visible(.all).isEmpty)
        unblock?.resume()
        await adds.waitUntilIdle()
    }

    // MARK: Remembered options

    func testThePanelStartsWithSeparateTranslatedSubtitlesAndRemembersWhatItShows() {
        var settings = configuredSettings()
        settings.lastSubtitleMode = ChineseSubtitleMode.burnIn.rawValue

        let first = AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults)
        XCTAssertTrue(first.options.subtitles)
        XCTAssertFalse(first.options.burnsIn, "Settings' last subtitle mode does not leak in")
        XCTAssertEqual(first.options.choice, .subtitleFile)

        first.options.burnsIn = true
        XCTAssertEqual(AddPopoverModel(links: [], settings: settings, defaults: defaults).options.choice, .burnIn)

        first.options.subtitles = false
        let third = AddPopoverModel(links: [], settings: settings, defaults: defaults)
        XCTAssertEqual(third.options.choice, .videoOnly)
        XCTAssertEqual(third.options.targetLanguage, first.options.targetLanguage,
                       "The language waits for subtitles to come back")
    }

    func testAddStartsWhatThePanelShows() {
        let settings = configuredSettings()
        let popover = AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults)
        popover.options.subtitles = false
        guard case .start(_, let configuration) = popover.start(settings: settings) else {
            return XCTFail("Expected a start")
        }
        XCTAssertEqual(configuration.subtitleMode, .off)
        XCTAssertEqual(popover.choice, .videoOnly)
    }

    func testLanguageAndQualityAreRememberedAndFollowSettingsUntilThen() {
        var settings = configuredSettings()
        settings.translationTargetLanguage = "zh-Hant"
        settings.defaultDownloadResolution = .upTo720p

        let fresh = AddPopoverModel(links: [], settings: settings, defaults: defaults)
        XCTAssertEqual(fresh.options, AddOptions(targetLanguage: "zh-Hant", resolution: .upTo720p))

        fresh.options.targetLanguage = nil
        fresh.options.resolution = .upTo2160p
        let next = AddPopoverModel(links: [], settings: settings, defaults: defaults)
        XCTAssertEqual(next.options, AddOptions(targetLanguage: nil, resolution: .upTo2160p))

        next.options.targetLanguage = "en"
        XCTAssertEqual(AddPopoverModel(links: [], settings: settings, defaults: defaults).options.targetLanguage, "en")
    }

    // MARK: Translation gate

    func testAChoiceThatTranslatesWaitsForTranslationSetup() {
        let settings = unconfiguredSettings()
        let popover = AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults)
        popover.options.targetLanguage = "zh-Hans"

        XCTAssertEqual(popover.pick(.subtitleFile, settings: settings), .needsTranslationSetup)
        XCTAssertNotNil(popover.translationProblem)
        XCTAssertNil(popover.choice, "Nothing starts")
        XCTAssertEqual(popover.pick(.burnIn, settings: settings), .needsTranslationSetup)

        guard case .start = popover.pick(.videoOnly, settings: settings) else { return XCTFail("Video only needs no translation") }
        XCTAssertNil(popover.translationProblem)
    }

    func testBurningTheOriginalNeedsNoTranslationService() {
        let settings = unconfiguredSettings()
        let popover = AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults)
        popover.options.targetLanguage = nil
        guard case .start(_, let configuration) = popover.pick(.burnIn, settings: settings) else {
            return XCTFail("Expected a start")
        }
        XCTAssertEqual(configuration.subtitleMode, .burnOriginal)
    }

    func testAConfiguredServiceStartsAtOnce() {
        let settings = configuredSettings()
        let popover = AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults)
        popover.options.targetLanguage = "zh-Hans"
        guard case .start = popover.pick(.subtitleFile, settings: settings) else { return XCTFail("Expected a start") }
        XCTAssertNil(AddPopoverModel.translationSetupProblem(in: settings))
    }

    func testOnDeviceTranslationIsLeftToTheRunBecauseItDependsOnTheVideo() {
        let settings = AppSettings(translationEngine: .appleTranslationLowLatency, translationFollowsDefault: false)
        XCTAssertNil(AddPopoverModel.translationSetupProblem(in: settings))
    }

    /// M3b replaced the disabled choice: a subtitle file without translation
    /// starts and keeps the original-language subtitle.
    func testASubtitleFileWithoutTranslationStartsAndKeepsTheOriginalSubtitle() throws {
        let settings = AppSettings()  // no translation set up: none is needed
        let popover = AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults)
        popover.options.targetLanguage = nil
        // Every choice has an outcome without a language, so none is ever disabled for it.
        for choice in AddChoice.allCases {
            XCTAssertNotNil(choice.subtitleOutcome(translatingTo: nil), "\(choice)")
        }
        guard case .start(let links, let configuration) = popover.pick(.subtitleFile, settings: settings) else {
            return XCTFail("Expected a start")
        }
        XCTAssertEqual(links, ["https://example.com/a"])
        XCTAssertEqual(configuration.subtitleMode, .off)
        XCTAssertTrue(configuration.keepsSourceSubtitle)
        XCTAssertTrue(configuration.picksSubtitleSource)
        XCTAssertFalse(configuration.subtitleMode.requiresTranslation)
    }

    func testNothingStartsWithoutALink() {
        let settings = configuredSettings()
        let popover = AddPopoverModel(links: [], settings: settings, defaults: defaults)
        popover.linkText = "not a link"
        XCTAssertEqual(popover.pick(.videoOnly, settings: settings), .noLinks)
    }

    // MARK: Several links

    func testSeveralLinksShareOnePopoverAndOneChoice() {
        let settings = configuredSettings()
        let popover = AddPopoverModel(
            links: ["https://example.com/a", "https://example.com/b"], settings: settings, defaults: defaults
        )
        popover.append("https://example.com/b https://example.com/c")
        guard case .start(let links, let configuration) = popover.pick(.videoOnly, settings: settings) else {
            return XCTFail("Expected a start")
        }
        XCTAssertEqual(links, ["https://example.com/a", "https://example.com/b", "https://example.com/c"])
        XCTAssertEqual(configuration.subtitleMode, .off)
    }

    func testAPopoverOpenedMeanwhileTakesTheLinksOfALaterOne() {
        let settings = configuredSettings()
        let open = AddPopoverModel(links: ["https://example.com/a"], settings: settings, defaults: defaults)
        let later = AddPopoverModel(
            links: ["https://example.com/b", "https://example.com/a"], settings: settings, defaults: defaults
        )
        open.append(later.linkText)
        XCTAssertEqual(open.links, ["https://example.com/a", "https://example.com/b"])
        XCTAssertNil(open.choice)
    }

    func testLinksAreReadOneAtATimeAndOnlyFailuresStay() async {
        var submitted: [String] = []
        let adds = AddQueue(
            submit: { link, _ in
                submitted.append(link)
                if link.hasSuffix("/b") {
                    return NewDownloadResult(issues: [
                        NewDownloadIssue(
                            url: link, host: "example.com", reason: "Sign in first",
                            kind: .loginRequired, recovery: .login(site: "example.com", url: nil), keepsLink: true
                        ),
                    ])
                }
                return NewDownloadResult(startedCount: 1)
            },
            isBusy: { false },
            cancelCurrent: {}
        )
        let links = ["https://example.com/a", "https://example.com/b", "https://example.com/c"]
        adds.add(links, configuration: QueuedProcessingConfiguration())
        XCTAssertEqual(adds.entries.count, 3)
        await adds.waitUntilIdle()

        XCTAssertEqual(submitted, links, "Read in the order they were added")
        XCTAssertEqual(adds.entries.map(\.link), ["https://example.com/b"])
        XCTAssertEqual(adds.failedCount, 1, "The sidebar's Needs Attention counts the link, as Home does")

        let localizer = Localizer(language: .en)
        let attention = adds.cards(in: .needsAttention, searching: "", localizer: localizer)
        XCTAssertEqual(attention.count, 1)
        XCTAssertEqual(attention.first?.failure?.kind, .signInRequired)
        XCTAssertEqual(attention.first?.failure?.message, "Sign in first")
        XCTAssertTrue(adds.cards(in: .active, searching: "", localizer: localizer).isEmpty)
        XCTAssertTrue(adds.cards(in: .completed, searching: "", localizer: localizer).isEmpty)
        XCTAssertTrue(adds.cards(in: .all, searching: "cat", localizer: localizer).isEmpty)
    }

    /// The task ring and its popover count links still being read, so a link
    /// pasted while Completed, a tag or a search is shown is not lost from sight.
    func testLinksBeingReadAreInFlightAndShowOnTheHomePage() async {
        var release: CheckedContinuation<Void, Never>?
        let adds = AddQueue(
            submit: { link, _ in
                if link.hasSuffix("/slow") { await withCheckedContinuation { release = $0 } }
                return NewDownloadResult(issues: [
                    NewDownloadIssue(
                        url: link, host: "example.com", reason: "Not supported",
                        kind: .network, recovery: .retry, keepsLink: true
                    ),
                ])
            },
            isBusy: { false },
            cancelCurrent: {}
        )
        adds.add(["https://example.com/slow", "https://example.com/next"], configuration: QueuedProcessingConfiguration())
        while release == nil { await Task.yield() }
        XCTAssertEqual(adds.inFlight.count, 2, "One being read, one waiting")
        XCTAssertEqual(adds.inFlight.map(\.state), [.waiting, .resolving], "Newest first, as on the cards")
        let before = adds.entries
        let duplicates = adds.add(["https://example.com/slow", "https://example.com/next"], configuration: QueuedProcessingConfiguration())
        XCTAssertEqual(duplicates.map(\.admission), [.alreadyQueued, .alreadyQueued])
        XCTAssertEqual(adds.entries, before, "Admission does not recreate the pending or resolving entry")
        let localizer = Localizer(language: .en)
        XCTAssertEqual(adds.cards(in: .home, searching: "", localizer: localizer).count, 2)
        XCTAssertTrue(adds.cards(in: .completed, searching: "", localizer: localizer).isEmpty,
                      "Not in Completed: the task popover shows them there")
        release?.resume()
        await adds.waitUntilIdle()
        XCTAssertTrue(adds.inFlight.isEmpty, "Failed links are not in flight; the popover lists them apart")
        XCTAssertEqual(adds.entries.count, 2)
    }

    func testAddStaysAnchoredInTheBrowserAndLeavesThePlayerWindowAlone() throws {
        let shell = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate/Shell/BrowseShell.swift"))
        XCTAssertFalse(shell.contains("asyncAfter(deadline: .now() + 0.35)"), "No more leaving the video to add")
        XCTAssertFalse(shell.contains("addIsSheet"))
        XCTAssertFalse(shell.contains("addSheetIsPresented"))
        XCTAssertTrue(shell.contains(".popover(isPresented: addIsPresented, arrowEdge: .bottom) { addContent() }"))
        XCTAssertTrue(shell.contains("player.importVideos ="))
        XCTAssertFalse(shell.contains("browseHolder.page == .player"))
        XCTAssertTrue(shell.contains("private var adds: AddQueue { workspace.adds }"), "One queue, kept by the workspace")
        let popover = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate/Add/AddPopover.swift"))
        XCTAssertTrue(popover.contains(".onExitCommand(perform: close)"))
        XCTAssertFalse(popover.contains("isSheet"))
        // One button starts it, Return included; the choices are options, not buttons.
        XCTAssertEqual(popover.components(separatedBy: ".keyboardShortcut(.defaultAction)").count - 1, 1)
        XCTAssertTrue(popover.contains("popover.start(settings: model.settings)"))
    }

    func testAFailedLinkCanBeRetriedOrRemoved() async throws {
        var attempts = 0
        let adds = AddQueue(
            submit: { link, _ in
                attempts += 1
                return NewDownloadResult(issues: [
                    NewDownloadIssue(url: link, host: "", reason: "Offline", kind: .network, recovery: .retry, keepsLink: true),
                ])
            },
            isBusy: { false },
            cancelCurrent: {}
        )
        adds.add(["https://example.com/a"], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        let id = try XCTUnwrap(adds.entries.first?.id)
        XCTAssertEqual(attempts, 1)

        adds.retry(id)
        await adds.waitUntilIdle()
        XCTAssertEqual(attempts, 2)

        adds.remove(id)
        XCTAssertTrue(adds.entries.isEmpty)
    }

    func testAddingTheSameLinkTwiceReadsItOnce() async {
        var attempts = 0
        let adds = AddQueue(
            submit: { _, _ in
                attempts += 1
                return NewDownloadResult(startedCount: 1)
            },
            isBusy: { false },
            cancelCurrent: {}
        )
        let first = adds.add(["https://example.com/a", "https://example.com/a"], configuration: QueuedProcessingConfiguration())
        let repeated = adds.add(["https://example.com/a"], configuration: QueuedProcessingConfiguration())
        XCTAssertEqual(first.map(\.admission), [.added, .alreadyQueued])
        XCTAssertEqual(repeated.map(\.admission), [.alreadyQueued])
        await adds.waitUntilIdle()
        XCTAssertEqual(attempts, 1)
    }

    func testASecondAddRetriesOnlyTheFailedLinkAndReportsNewLinksSeparately() async throws {
        let link = "https://example.com/failed"
        var reads: [String] = []
        let queue = AddQueue(submit: { url, _ in
            reads.append(url)
            if url == link && reads.count == 1 {
                return NewDownloadResult(issues: [
                    NewDownloadIssue(url: url, host: "", reason: "Offline", kind: .network, recovery: .retry, keepsLink: true)
                ])
            }
            return NewDownloadResult(startedCount: 1)
        }, isBusy: { false }, cancelCurrent: {})
        queue.add([link], configuration: QueuedProcessingConfiguration())
        await queue.waitUntilIdle()
        let failedID = try XCTUnwrap(queue.entries.first?.id)
        let fresh = "https://example.com/Fresh"
        let result = queue.add([link, fresh, link, fresh.lowercased()], configuration: QueuedProcessingConfiguration())
        XCTAssertEqual(result.map(\.admission), [.retried, .added, .alreadyQueued, .added], "Case-distinct paths stay distinct")
        XCTAssertFalse(queue.contains(failedID))
        await queue.waitUntilIdle()
        XCTAssertEqual(reads, [link, link, fresh, fresh.lowercased()])
    }

    func testExactLiveIntakeDoesNotAddAgainAndUnknownPipelineStaysPending() async {
        let original = "https://example.com/Original"
        let unresolved = "https://example.com/original"
        var read: [String] = []
        let queue = AddQueue(
            submit: { link, _ in read.append(link); return NewDownloadResult(startedCount: 1) },
            isBusy: { false }, cancelCurrent: {}
        )
        let active = AddQueue.ActiveIntake(links: [original], includesUntrackedJobs: true)
        let result = queue.add([original, unresolved], configuration: QueuedProcessingConfiguration(), active: active)
        XCTAssertEqual(result.map(\.admission), [.alreadyQueued, .pendingResolution])
        XCTAssertEqual(queue.entries.map(\.link), [unresolved])
        await queue.waitUntilIdle()
        XCTAssertEqual(read, [unresolved])
    }

    func testABusyReaderIsWaitedForInsteadOfFailing() async {
        var busyChecks = 0
        var attempts = 0
        let adds = AddQueue(
            submit: { _, _ in
                attempts += 1
                return NewDownloadResult(startedCount: 1)
            },
            isBusy: {
                busyChecks += 1
                return busyChecks < 3
            },
            cancelCurrent: {}
        )
        adds.add(["https://example.com/a"], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(adds.entries.isEmpty)
    }

    func testAReadThatKeepsBeingTakenOverEndsAsAFailureNotALoop() async {
        var attempts = 0
        let adds = AddQueue(
            submit: { _, _ in
                attempts += 1
                return NewDownloadResult(wasCancelled: true)
            },
            isBusy: { false },
            cancelCurrent: {}
        )
        adds.add(["https://example.com/a"], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        XCTAssertEqual(attempts, 2)
        guard case .failed(let issue) = adds.entries.first?.state else { return XCTFail("Expected a failure") }
        XCTAssertEqual(issue.recovery, .retry)
    }

    func testADuplicateLeavesAndIsReported() async {
        var reported: [Int] = []
        let adds = AddQueue(
            submit: { _, _ in NewDownloadResult(duplicateCount: 1) },
            isBusy: { false },
            cancelCurrent: {}
        )
        adds.reportDuplicate = { reported.append($0) }
        adds.add(["https://example.com/a"], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        XCTAssertTrue(adds.entries.isEmpty)
        XCTAssertEqual(reported, [1])
    }

    // MARK: After a read

    func testARunWarningTheCardCannotShowIsSaidOnceAndTheSummaryIsDropped() {
        let warning = NewDownloadIssue(
            url: "", host: "", reason: "Translation is not ready for this video",
            recovery: .translationSettings, keepsLink: false
        )
        let result = NewDownloadResult(startedCount: 1, issues: [warning])
        let summary = ViewModel.batchSummary(for: result)!
        let notice = AddQueue.notice(after: result, held: [summary, "Reprocessing started"])
        XCTAssertEqual(notice?.text, "Reprocessing started · Translation is not ready for this video")
        XCTAssertEqual(notice?.isWarning, true)

        XCTAssertNil(AddQueue.notice(after: NewDownloadResult(startedCount: 1), held: [ViewModel.batchSummary(for: NewDownloadResult(startedCount: 1))!]))
        XCTAssertEqual(AddQueue.notice(after: NewDownloadResult(startedCount: 1), held: ["Other"])?.isWarning, false)
    }

    func testEveryReadThatSettlesIsReportedAndPendingSelectionFollowsTheCards() async {
        var settled: [Int] = []
        let adds = AddQueue(
            submit: { link, _ in
                link.hasSuffix("/b")
                    ? NewDownloadResult(issues: [NewDownloadIssue(url: link, host: "example.com", reason: "No", recovery: .retry, keepsLink: true)])
                    : NewDownloadResult(startedCount: 1)
            },
            isBusy: { false },
            cancelCurrent: {}
        )
        adds.didSettle = { settled.append($0.startedCount) }
        adds.add(["https://example.com/a", "https://example.com/b"], configuration: QueuedProcessingConfiguration())
        adds.selected = Set(adds.entries.map(\.id))
        await adds.waitUntilIdle()

        XCTAssertEqual(settled.sorted(), [0, 1])
        XCTAssertEqual(adds.selected, Set(adds.entries.map(\.id)), "Only the failed card is still there and selected")
        adds.remove(adds.entries[0].id)
        XCTAssertTrue(adds.selected.isEmpty)
    }

    // MARK: Fixes

    private func loginIssue(_ link: String, site: String = "example.com") -> NewDownloadIssue {
        NewDownloadIssue(
            url: link, host: site, reason: "Sign in first",
            kind: .loginRequired, recovery: .login(site: site, url: nil), keepsLink: true
        )
    }

    /// A component card as the read gives it: classified by the engine.
    private func componentIssue(_ link: String, outdated: Bool) -> NewDownloadIssue {
        NewDownloadIssue(
            url: link, host: "example.com", reason: "Components",
            kind: outdated ? .componentOutdated : .componentMissing, recovery: .components, keepsLink: true,
            failure: MoongateCore.Failure(kind: outdated ? .componentOutdated : .componentMissing, stage: .analyze)
        )
    }

    private func failedEntry(_ issue: NewDownloadIssue) -> AddQueue.Entry {
        AddQueue.Entry(
            id: UUID(), link: issue.url, configuration: QueuedProcessingConfiguration(),
            addedAt: Date(), state: .failed(issue)
        )
    }

    func testEachFailureKindMapsToOneFix() {
        let localID = UUID()
        let cloudID = UUID()
        let url = URL(string: "https://example.com/login")
        let login = failedEntry(NewDownloadIssue(
            url: "https://example.com/a", host: "example.com", reason: "", kind: .loginRequired,
            recovery: .login(site: "example.com", url: url), keepsLink: true
        ))
        let otherSite = failedEntry(loginIssue("https://other.com/b", site: "other.com"))
        let sameSite = failedEntry(loginIssue("https://example.com/c", site: "EXAMPLE.com"))
        let missing = failedEntry(componentIssue("https://example.com/d", outdated: false))
        let outdated = failedEntry(componentIssue("https://example.com/e", outdated: true))
        let offline = failedEntry(NewDownloadIssue(url: "https://example.com/f", host: "", reason: "", recovery: .retry, keepsLink: true))
        let waiting = AddQueue.Entry(
            id: UUID(), link: "https://example.com/g", configuration: QueuedProcessingConfiguration(),
            addedAt: Date(), state: .waiting
        )
        let entries = [login, otherSite, sameSite, missing, outdated, offline, waiting]
        func call(_ entry: AddQueue.Entry) -> PendingAddFix.Call {
            PendingAddFix.call(for: entry.failure!, entryID: entry.id, entries: entries, ffmpegMissing: { false })
        }

        XCTAssertEqual(call(login), .login(site: "example.com", url: url, retrying: [login.id, sameSite.id]),
                       "Every card waiting for the same site is retried after one sign-in")
        XCTAssertEqual(call(otherSite), .login(site: "other.com", url: nil, retrying: [otherSite.id]))
        XCTAssertEqual(call(missing), .repairComponents(.update(.outdatedDownloader), retrying: [missing.id, outdated.id]),
                       "An outdated component among the waiting cards makes the app's repair an update")
        XCTAssertEqual(
            PendingAddFix.call(for: missing.failure!, entryID: missing.id, entries: [missing, login], ffmpegMissing: { false }),
            .repairComponents(.install, retrying: [missing.id])
        )
        XCTAssertEqual(
            PendingAddFix.call(for: missing.failure!, entryID: missing.id, entries: entries, ffmpegMissing: { true }),
            .componentSheet(retrying: [missing.id]),
            "ffmpeg missing: the Homebrew sheet, for the cards it can help only"
        )
        XCTAssertEqual(call(offline), .retry(offline.id))

        let translation = NewDownloadIssue(url: "", host: "", reason: "", recovery: .translationSettings, keepsLink: true)
        XCTAssertEqual(PendingAddFix.call(for: translation, entryID: UUID(), entries: [], ffmpegMissing: { false }), .translationSettings)
        let local = NewDownloadIssue(url: "", host: "", reason: "", recovery: .localRecognition(queueID: localID), keepsLink: true)
        XCTAssertEqual(PendingAddFix.call(for: local, entryID: UUID(), entries: [], ffmpegMissing: { false }), .localRecognition(queueID: localID))
        let cloud = NewDownloadIssue(url: "", host: "", reason: "", recovery: .cloudRecognition(queueID: cloudID), keepsLink: true)
        XCTAssertEqual(PendingAddFix.call(for: cloud, entryID: UUID(), entries: [], ffmpegMissing: { false }), .cloudRecognition(queueID: cloudID))
        // An unsupported link would fail the same way again: double-clicking it only beeps,
        // and its menu has no Retry.
        let none = NewDownloadIssue(url: "", host: "", reason: "", recovery: .none, keepsLink: true)
        XCTAssertEqual(PendingAddFix.call(for: none, entryID: UUID(), entries: [], ffmpegMissing: { false }), .unavailable)
        XCTAssertFalse(PendingAddFix.canRetry(none))
        XCTAssertTrue(PendingAddFix.canRetry(offline.failure!))
    }

    /// A queue whose links fail with `issue` until `fixed` is set.
    private func failingQueue(
        failure: @escaping (String) -> NewDownloadIssue,
        fixed: @escaping () -> Bool,
        attempts: @escaping (String) -> Void
    ) -> AddQueue {
        AddQueue(
            submit: { link, _ in
                attempts(link)
                return fixed() ? NewDownloadResult(startedCount: 1) : NewDownloadResult(issues: [failure(link)])
            },
            isBusy: { false },
            cancelCurrent: {}
        )
    }

    private func fixableModel(stamp: @escaping () -> Date?, componentsPresent: Bool = true) -> ViewModel {
        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        model.addRecoveryHandoffDelayNanoseconds = 0
        model.addRecoveryProbes = ViewModel.AddRecoveryProbes(
            loginJarStamp: { _, _ in stamp() },
            requiredComponentsPresent: { componentsPresent }
        )
        return model
    }

    /// Lets the hand-off after a sheet closes run, then the reads it started.
    private func settle(_ adds: AddQueue) async {
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        await adds.waitUntilIdle()
    }

    func testASignInThatWorkedRetriesTheWaitingCardsOnce() async throws {
        var stamp: Date? = nil
        var signedIn = false
        var attempts: [String] = []
        let model = fixableModel(stamp: { stamp })
        let adds = failingQueue(failure: { self.loginIssue($0) }, fixed: { signedIn }, attempts: { attempts.append($0) })
        adds.add(["https://example.com/a", "https://example.com/b"], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        XCTAssertEqual(adds.entries.count, 2)
        let clicked = try XCTUnwrap(adds.entries.first)

        PendingAddFix.perform(try XCTUnwrap(clicked.failure), entryID: clicked.id, adds: adds, model: model)
        XCTAssertNotNil(model.loginSite, "The existing sign-in sheet opens")

        // The sign-in sheet saved the site's cookies, then closed.
        stamp = Date()
        signedIn = true
        model.loginSite = nil
        await settle(adds)

        XCTAssertEqual(attempts.count, 4, "Both cards are read again, once")
        XCTAssertTrue(adds.entries.isEmpty)

        // A later close of the sheet retries nothing more.
        model.loginSite = "example.com"
        model.loginSite = nil
        await settle(adds)
        XCTAssertEqual(attempts.count, 4)
    }

    func testACancelledSignInLeavesTheCardAsItIs() async throws {
        var attempts = 0
        let model = fixableModel(stamp: { nil })
        let adds = failingQueue(failure: { self.loginIssue($0) }, fixed: { false }, attempts: { _ in attempts += 1 })
        adds.add(["https://example.com/a"], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        let entry = try XCTUnwrap(adds.entries.first)

        PendingAddFix.perform(try XCTUnwrap(entry.failure), entryID: entry.id, adds: adds, model: model)
        model.loginSite = nil
        await settle(adds)

        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(adds.entries.first?.failure, entry.failure)
    }

    func testMissingFfmpegRetriesOnceItIsInstalled() async throws {
        var attempts = 0
        let model = fixableModel(stamp: { nil }, componentsPresent: true)
        let adds = failingQueue(
            failure: { self.componentIssue($0, outdated: false) }, fixed: { attempts > 1 }, attempts: { _ in attempts += 1 }
        )
        adds.add(["https://example.com/a"], configuration: QueuedProcessingConfiguration())
        await adds.waitUntilIdle()
        let entry = try XCTUnwrap(adds.entries.first)

        // Without component management (as here) every component fix is the sheet.
        PendingAddFix.perform(try XCTUnwrap(entry.failure), entryID: entry.id, adds: adds, model: model)
        XCTAssertTrue(model.showDependencySetup)
        model.showDependencySetup = false
        await settle(adds)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(adds.entries.isEmpty)
    }
}
