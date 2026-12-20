import XCTest
@testable import Moongate
@testable import MoongateCore
import MoongateMobileCore

/// U4: the five Settings pages after the re-layout (spec 2.24 to 2.27). Behaviour where it
/// can be run, source scans where the behaviour is a view modifier.
@MainActor
final class SettingsLayoutTests: XCTestCase {
    // MARK: Connection check results

    func testAFailedConnectionCheckSaysWhatToFixNotTheServersWords() {
        XCTAssertEqual(ServiceConnectionFailure.classify("HTTP 401：invalid x-api-key"), .badKey)
        XCTAssertEqual(ServiceConnectionFailure.classify("HTTP 403: forbidden"), .badKey)
        XCTAssertEqual(ServiceConnectionFailure.classify("HTTP 404：model not found"), .badAddressOrModel)
        XCTAssertEqual(ServiceConnectionFailure.classify("  HTTP 400: bad request"), .badAddressOrModel)
        XCTAssertEqual(ServiceConnectionFailure.classify("HTTP 500：overloaded"), .unreachable)
        XCTAssertEqual(ServiceConnectionFailure.classify("The request timed out."), .unreachable)
        XCTAssertEqual(ServiceConnectionFailure.classify(""), .unreachable)
        XCTAssertNil(ServiceConnectionFailure.httpStatus(in: "HTTP 4040 nope"))
        XCTAssertEqual(ServiceConnectionFailure.httpStatus(in: "HTTP 422 unprocessable"), 422)

        for failure in [ServiceConnectionFailure.badKey, .badAddressOrModel, .unreachable] {
            for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
                XCTAssertFalse(LocalizedStrings.string(failure.messageKey, language: language).isEmpty)
            }
        }
        // The raw text is only in the hover help, never in the row.
        let source = settingsSource("SettingsComponents.swift")
        XCTAssertTrue(source.contains("case failure(ServiceConnectionFailure, detail: String)"))
        XCTAssertTrue(source.contains("ServiceConnectionFailure.classify("))
    }

    // MARK: Model download failures

    func testAFailedModelDownloadIsToldAsNetworkSpaceOrOther() {
        typealias Kind = LocalRecognitionModelDownload.FailureKind
        XCTAssertEqual(Kind.classify(URLError(.notConnectedToInternet)), .network)
        XCTAssertEqual(Kind.classify(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)), .network)
        XCTAssertEqual(Kind.classify(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))), .space)
        XCTAssertEqual(Kind.classify(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)), .space)
        XCTAssertEqual(Kind.classify(NSError(domain: "x", code: 1)), .other)

        let sheet = settingsSource("LocalRecognitionCapabilitySheet.swift")
        for key in ["L.Settings.localRecognitionFailedNetwork", "L.Settings.localRecognitionFailedSpace",
                    "L.Settings.localRecognitionFailedOther"] {
            XCTAssertTrue(sheet.contains(key), key)
        }
        // Other ways (automatic subtitles, cloud, download only) are only for a waiting task.
        XCTAssertTrue(sheet.contains("isForTask"))
    }

    /// The capability sheet also opens on the main window, where Settings is not open.
    func testTheDownloadingLineDoesNotTalkAboutSettings() {
        let words: [ResolvedLanguage: String] = [.en: "Settings", .zhHans: "设置", .zhHant: "設定"]
        for (language, word) in words {
            let line = LocalizedStrings.string(L.Settings.localRecognitionDownloadingDetail, language: language)
            XCTAssertFalse(line.contains(word), "\(language.rawValue): \(line)")
        }
    }

    /// Switching the interface language words the system translation line again, in the
    /// new language: the core wrote it, so the core's language changes first.
    func testSwitchingTheLanguageRewordsTheTranslationStatusLine() throws {
        let view = settingsSource("SettingsView.swift")
        let handler = try XCTUnwrap(view.components(separatedBy: ".onChange(of: draft.appLanguage) {").dropFirst().first)
        let end = try XCTUnwrap(handler.range(of: ".onChange("))
        let body = handler[..<end.lowerBound]
        let core = try XCTUnwrap(body.range(of: "CoreL10n.setAppLanguage(language)"))
        let refresh = try XCTUnwrap(body.range(of: "refreshDraftRuntimeReadiness()"))
        XCTAssertLessThan(core.lowerBound, refresh.lowerBound)
    }

    // MARK: Components summary

    func testTheComponentsRowIsOneLineWithTheOldestCheck() {
        let early = Date(timeIntervalSince1970: 1_000)
        let late = Date(timeIntervalSince1970: 2_000)
        func row(_ id: ManagedComponentID, _ source: DownloadComponentRowState.Source, _ checked: Date?) -> DownloadComponentRowState {
            DownloadComponentRowState(id: id.rawValue, managedID: id, source: source, version: "1",
                                      versionUnknown: false, lastCheckedAt: checked, previousVersion: nil)
        }
        let t: (String) -> String = { $0 }
        let both = DownloadComponentRowState.summary(rows: [row(.ytDlp, .managed, late), row(.deno, .managed, early)],
                                                     t: t, formatDate: { $0 == early ? "EARLY" : "LATE" })
        XCTAssertEqual(both, L.Components.sourceManaged + " · " + String(format: L.Components.lastCheckedShort, "EARLY"))

        let never = DownloadComponentRowState.summary(rows: [row(.ytDlp, .managed, late), row(.deno, .managed, nil)],
                                                      t: t, formatDate: { _ in "x" })
        XCTAssertEqual(never, L.Components.sourceManaged + " · " + L.Components.neverChecked)

        let missing = DownloadComponentRowState.summary(rows: [row(.ytDlp, .missing, nil)], t: t, formatDate: { _ in "x" })
        XCTAssertEqual(missing, L.Components.notInstalledYet)

        XCTAssertEqual(LocalizedStrings.string(L.Components.lastCheckedShort, language: .zhHans), "上次检查：%@")
        XCTAssertEqual(LocalizedStrings.string(L.Components.checkNow, language: .zhHans), "立即检查")
    }

    /// The Details sheet writes the last check in the interface language, as Storage does.
    func testTheLastCheckDateFollowsTheInterfaceLanguage() {
        let date = Date(timeIntervalSince1970: 1_000_000_000)
        let english = DownloadComponentRowState.checkDateText(date, language: .en)
        let chinese = DownloadComponentRowState.checkDateText(date, language: .zhHans)
        XCTAssertTrue(english.contains("2001"), english)
        XCTAssertFalse(english.contains("年"), english)
        XCTAssertTrue(chinese.contains("年"), chinese)
        XCTAssertFalse(settingsSource("Components/DownloadComponentRows.swift").contains(".formatted(date:"),
                       "the system language is not the interface language")
    }

    /// A row button that only opens a confirmation is not red; the confirmation's button is.
    func testRowButtonsThatOnlyAskFirstAreNotDestructive() {
        let accounts = settingsSource("SettingsAccountsPane.swift")
        XCTAssertEqual(accounts.components(separatedBy: "Button(localizer.t(L.Settings.signOut), role: .destructive)").count - 1, 1,
                       "only the confirmation's Sign Out is destructive")
        let remote = settingsSource("SettingsRemoteSection.swift")
        XCTAssertEqual(remote.components(separatedBy: "Button(localizer.t(L.Remote.remove), role: .destructive)").count - 1, 1,
                       "only the confirmation's Remove is destructive")
        XCTAssertTrue(remote.contains("Button(localizer.t(L.Remote.remove)) {"))
    }

    /// English buttons are in title case, one spelling per action, with typographic
    /// apostrophes in Settings.
    func testEnglishButtonsUseTitleCaseAndSettingsUseCurlyApostrophes() {
        func en(_ key: String) -> String { LocalizedStrings.string(key, language: .en) }
        XCTAssertEqual(en(L.Settings.appleActionRefresh), en(L.Settings.localRecognitionRecheck))
        XCTAssertEqual(en(L.Settings.localRecognitionCancelDownload), en(L.Models.cancelDownload))
        XCTAssertEqual(en(L.Settings.appleActionOpenLanguageSettings), "Open Language Settings")
        XCTAssertEqual(en(L.Settings.localRecognitionDownloadEnable), "Download and Enable")
        for (key, value) in LocalizedStrings.table(for: .en) where key.hasPrefix("L.Settings.") {
            XCTAssertFalse(value.contains("'"), "\(key): \(value)")
        }
    }

    // MARK: Window

    func testTheWindowIsFixedWidthRemembersItsPageAndTitlesItself() {
        let view = settingsSource("SettingsView.swift")
        XCTAssertTrue(view.contains("@SceneStorage(\"settings.selectedPane\")"))
        XCTAssertTrue(view.contains(".frame(width: Layout.settingsWidth)"))
        XCTAssertTrue(view.contains(".navigationTitle(paneSelection.wrappedValue.title(localizer))"))
        XCTAssertTrue(view.contains(".windowMinimizeBehavior(.disabled)"))
        XCTAssertTrue(view.contains(".windowFullScreenBehavior(.disabled)"))
        // The last page first, then a deep link ("设置翻译…") wins over it.
        let restore = try? XCTUnwrap(view.range(of: "selectedPane = SettingsPane(rawValue: lastPaneID) ?? .general"))
        let deepLink = view.range(of: "applyPendingSettingsPane()\n")
        XCTAssertNotNil(restore)
        if let restore, let deepLink { XCTAssertLessThan(restore.lowerBound, deepLink.lowerBound) }
        // The pages are listed in a sidebar with their symbols, as in System Settings: the
        // window is the old 680 page plus about 200 for the sidebar.
        XCTAssertTrue(view.contains(".tabViewStyle(.sidebarAdaptable)"))
        XCTAssertEqual(Layout.settingsWidth, 880)
        XCTAssertTrue(settingsSource("App.swift").contains(".defaultSize(width: Layout.settingsWidth, height: Layout.settingsIdealHeight)"))
    }

    // MARK: Notice bar

    func testTheNoticeBarOnlySaysASaveFailedAndCanBeClosed() {
        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        model.reportSettingsSaveFailure(NSError(domain: "test", code: 1))
        XCTAssertEqual(model.settingsNotice, CoreL10n.t(L.Settings.saveFailed))
        XCTAssertFalse(LocalizedStrings.string(L.Settings.saveFailed, language: .zhHans).contains("%@"),
                       "the system's error text is in the diagnostics, not the bar")

        // Routing to cloud setup no longer leaves a sentence in the bar: the section says it.
        model.settingsNotice = nil
        model.openCloudASRSettings(forQueuedTaskID: nil)
        XCTAssertNil(model.settingsNotice)

        let view = settingsSource("SettingsView.swift")
        let bar = view.components(separatedBy: "private var settingsNoticeBar").last ?? ""
        XCTAssertTrue(bar.contains(".accessibilityLabel(localizer.t(L.Common.close))"))
        let sources = ["SettingsGeneralPane.swift", "SettingsDownloadPane.swift", "SettingsSubtitlesPane.swift",
                       "SettingsTranslationPane.swift", "SettingsRecognitionPane.swift", "SettingsAccountsPane.swift",
                       "SettingsStoragePane.swift"].map(settingsSource).joined()
        XCTAssertFalse(sources.contains("model.settingsNotice = localizer"), "problems are said in their own section")
    }

    /// A consent the main window could not save is said on the main window (a toast), not in
    /// a Settings window that is not open.
    func testASaveFailureFromTheMainWindowIsSaidThere() {
        let add = settingsSource("Presentation/BrowseModel+Add.swift")
        XCTAssertTrue(add.contains("showMainWindowWarning?(CoreL10n.t(L.Settings.saveFailed))"))
        let workspace = settingsSource("LibraryWorkspaceModel.swift")
        XCTAssertTrue(workspace.contains("model.showMainWindowWarning = { [weak self] message in"))
    }

    func testFailedSettingsDraftReopensAndRetriesWithoutLoadingRealSettings() throws {
        let original = AppSettings()
        var recovery = SettingsDraftRecovery()
        var candidate = original
        candidate.lyricsReferenceEnabled.toggle()
        var stored = original
        var attempts = 0
        func write(_ value: AppSettings) throws {
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileWriteUnknown) }
            stored = value
        }

        // First Settings window closes as the write fails. A fresh window reads
        // only the held in-memory editor value; opening does not call the writer.
        XCTAssertThrowsError(try recovery.save(candidate, current: original, write: write).get())
        XCTAssertEqual(stored, original)
        XCTAssertTrue(recovery.hasFailure)
        let reopened = recovery.editorValue(current: original)
        XCTAssertEqual(reopened, candidate)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(try recovery.save(reopened, current: original, write: write).get(), candidate)
        XCTAssertEqual(stored, candidate)
        XCTAssertFalse(recovery.hasFailure)
        XCTAssertNil(try recovery.save(candidate, current: candidate, write: write).get())
        XCTAssertEqual(attempts, 2, "Unchanged correct state need not touch storage")
    }

    func testFailedDraftKeepsOnlyDirtyFieldsWhenExternalSettingsChange() throws {
        let original = AppSettings()
        var candidate = original
        candidate.lyricsReferenceEnabled.toggle()
        candidate.cloudASRAuthToken = "synthetic-test-value"
        var recovery = SettingsDraftRecovery()
        XCTAssertThrowsError(try recovery.save(candidate, current: original) { _ in
            throw CocoaError(.fileWriteUnknown)
        }.get())
        var external = original
        external.completionSoundEnabled.toggle()
        external.lastSubtitleMode = "synthetic-new-default"
        external.translationAuthToken = "synthetic-external-value"
        var expected = candidate
        expected.completionSoundEnabled = external.completionSoundEnabled
        expected.lastSubtitleMode = external.lastSubtitleMode
        expected.translationAuthToken = external.translationAuthToken
        XCTAssertEqual(recovery.editorValue(current: external), expected)

        XCTAssertThrowsError(try recovery.save(expected, current: external) { _ in
            throw CocoaError(.fileWriteUnknown)
        }.get())
        XCTAssertTrue(recovery.hasFailure)
        // Even if the running model now equals a previously failed draft,
        // explicitly retry its write once instead of returning a false success.
        var writes = 0
        XCTAssertEqual(try recovery.save(expected, current: expected) { _ in writes += 1 }.get(), expected)
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(recovery.hasFailure)
    }

    func testDiscardClearsOnlyHeldDraft() throws {
        let original = AppSettings()
        var edited = original
        edited.lyricsReferenceEnabled.toggle()
        var recovery = SettingsDraftRecovery()
        XCTAssertThrowsError(try recovery.save(edited, current: original) { _ in
            throw CocoaError(.fileWriteUnknown)
        }.get())
        recovery.discard()
        XCTAssertFalse(recovery.hasFailure)
        XCTAssertEqual(recovery.editorValue(current: original), original)
        XCTAssertNil(try recovery.save(original, current: original) { _ in
            XCTFail("Discard and unchanged reopen do not write")
        }.get())
    }

    /// Future settings must not silently revert after a failed draft's retry.
    func testDraftRebaseCoversEveryStoredSettingsField() {
        let rebase = settingsSource("SettingsDraftCoordinator.swift")
        for name in Mirror(reflecting: AppSettings()).children.compactMap(\.label) {
            XCTAssertTrue(rebase.contains("retainDraftEdit(\\.\(name))"), name)
        }
    }

    /// Tabs may clear unrelated notices but never an unresolved draft. A credential
    /// commit requested by the transition can still fail and show Retry.
    func testSwitchingPagesKeepsAnUnresolvedDraftActionable() throws {
        let view = settingsSource("SettingsView.swift")
        let handler = try XCTUnwrap(view.components(separatedBy: ".onChange(of: selectedPane) {").dropFirst().first)
        let clear = try XCTUnwrap(handler.range(of: "if !draftSaveFailed { model.settingsNotice = nil }"))
        let commit = try XCTUnwrap(handler.range(of: "commitDraftOnNavigation()"))
        XCTAssertLessThan(clear.lowerBound, commit.lowerBound)
        let bar = view.components(separatedBy: "private var settingsNoticeBar").last ?? ""
        XCTAssertTrue(bar.contains("draftSaveFailed ? localizer.t(L.Settings.saveFailed)"))
        XCTAssertTrue(bar.contains("Button(localizer.t(L.Common.retry)) { _ = commitDraftImmediately() }"))
        XCTAssertTrue(bar.contains("Button(localizer.t(L.Settings.discardDraft), role: .destructive)"))
        XCTAssertTrue(view.contains("model.settingsDraftRecovery.editorValue(current: draftBaseline)"))
        XCTAssertTrue(view.contains("if draftSaveFailed, candidateDraft(draft, onto: live) == held { return }"))
        XCTAssertTrue(view.contains("commitOnNavigation(hasFailedDraft: draftSaveFailed)"))
        let services = settingsSource("SettingsComponents.swift")
        let serviceFocus = try XCTUnwrap(services.components(separatedBy: ".onChange(of: authTokenFocused) {").dropFirst().first)
        XCTAssertTrue(serviceFocus.prefix(200).contains("commitDraftOnFocusLoss()"))
        XCTAssertTrue(settingsSource("SettingsTranslationPane.swift").contains("commitDraftOnFocusLoss: commitDraftOnNavigation"))
        let recognition = settingsSource("SettingsRecognitionPane.swift")
        let cloudFocus = try XCTUnwrap(recognition.components(separatedBy: ".onChange(of: cloudASRAuthTokenFocused) {").dropFirst().first)
        XCTAssertTrue(cloudFocus.prefix(200).contains("commitDraftOnNavigation()"))
        XCTAssertTrue(recognition.contains(".onSubmit { _ = commitDraftImmediately() }"))
    }

    /// The task's recognition sheet is on the main window; Settings may be closed, so a
    /// failed save there is said on the main window. A second task gets a fresh sheet.
    func testTheTaskRecognitionSheetSaysAFailedSaveOnTheMainWindow() {
        let sheet = settingsSource("LocalRecognitionTaskSetup.swift")
        XCTAssertTrue(sheet.contains("model.showMainWindowWarning?(CoreL10n.t(L.Settings.saveFailed))"))
        let root = settingsSource("ContentView.swift")
        XCTAssertTrue(root.contains("LocalRecognitionTaskSetupSheet(model: model, queueID: queueID)\n                    .id(queueID)"))
    }

    // MARK: Notifications

    func testTurnedOffNotificationsAreSaidWithAWayToTurnThemOn() {
        let general = settingsSource("SettingsGeneralPane.swift")
        XCTAssertTrue(general.contains("notificationsDeniedBySystem"))
        XCTAssertTrue(general.contains("L.Settings.notificationsOff"))
        XCTAssertTrue(general.contains("L.Settings.openNotificationSettings"))
        XCTAssertTrue(general.contains("x-apple.systempreferences:com.apple.Notifications-Settings.extension"))
        // Checked again when Settings comes back to the front.
        // It follows this window's own state, not a guess at the system's window identifier.
        let view = settingsSource("SettingsView.swift")
        XCTAssertTrue(view.contains("@Environment(\\.appearsActive) private var windowAppearsActive"))
        XCTAssertTrue(view.contains(".onChange(of: windowAppearsActive)"))
        XCTAssertFalse(view.contains("identifier?.rawValue.contains(\"settings\")"))
    }

    // MARK: Helpers

    private func settingsSource(_ name: String) -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate/\(name)")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }
}
