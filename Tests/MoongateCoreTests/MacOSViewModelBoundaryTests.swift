import XCTest

final class MacOSViewModelBoundaryTests: XCTestCase {
    func testViewModelOwnsUpdaterAndDefersBackgroundChecksToSparkle() throws {
        let source = try viewModelSource()

        XCTAssertTrue(source.contains("let updater: UpdateService"))
        XCTAssertTrue(source.contains("updater: UpdateService? = nil"))
        XCTAssertTrue(source.contains("self.updater = updater ?? UpdateService()"))
        XCTAssertTrue(source.contains("self.updater.prepareForUpdateUI"))
        XCTAssertTrue(source.contains("dismissSheetsForUpdateUI()"))
        let onAppearBody = try XCTUnwrap(functionBody(prefix: "func onAppear", in: source))
        XCTAssertTrue(onAppearBody.contains("checkForUpdatesIfNeeded()"))

        // UPDATE-MAC-001：不再调用实为 no-op 的 updater.check(silent: true)，后台检查交给 Sparkle 调度。
        let checkBody = try XCTUnwrap(functionBody(prefix: "func checkForUpdatesIfNeeded", in: source))
        XCTAssertFalse(checkBody.contains("updater.check(silent: true)"))

        let dismissBody = try XCTUnwrap(functionBody(prefix: "func dismissSheetsForUpdateUI", in: source))
        XCTAssertTrue(dismissBody.contains("showSettings = false"))
    }

    func testBatchChecksTranslationReadinessAfterAutoSelectingSubtitleSourceWithoutBlockingTheDownload() throws {
        let source = try viewModelSource()
        let processBatchBody = try XCTUnwrap(functionBody(prefix: "private func processBatch", in: source))
        let batchBody = try XCTUnwrap(functionBody(prefix: "private func resolveAndStart", in: source))
        let compactBatchBody = compactWhitespace(batchBody)

        XCTAssertTrue(compactWhitespace(processBatchBody).contains(
            "let mode = queuedConfiguration?.subtitleMode ?? chineseMode guard dependenciesReady(for: mode) else { return }"
        ), "从资料库重新开始等没有 Sheet 的入口仍在缺依赖时给出修复入口")

        let subtitleSelection = try XCTUnwrap(batchBody.range(of: "autoSubtitleLangs = [sub.languageCode]"))
        let readinessGate = try XCTUnwrap(batchBody.range(of: "shouldRequireTranslationReadiness"))
        let translationContext = try XCTUnwrap(batchBody.range(of: "TranslationContext("))
        let readinessReason = try XCTUnwrap(batchBody.range(of: "translationNotReadyReason("))
        let requestConstruction = try XCTUnwrap(batchBody.range(of: "let request = DownloadRequest"))

        XCTAssertLessThan(subtitleSelection.upperBound, readinessGate.lowerBound)
        XCTAssertLessThan(readinessGate.upperBound, translationContext.lowerBound)
        XCTAssertLessThan(translationContext.upperBound, readinessReason.lowerBound)
        XCTAssertLessThan(readinessReason.upperBound, requestConstruction.lowerBound)
        XCTAssertTrue(compactBatchBody.contains("shouldRequireTranslationReadiness( for: mode, info: info,"))
        XCTAssertTrue(batchBody.contains("currentSettings.makeTranslationContext("))
        XCTAssertTrue(batchBody.contains("sourceLanguage: subtitleTracks.first?.languageCode"))
        XCTAssertTrue(batchBody.contains("settings: currentSettings"))
        XCTAssertFalse(batchBody.contains("blockIfTranslationNotReady("),
                       "翻译未就绪时视频照常开始，原因随结果返回")

        let reason = try XCTUnwrap(functionBody(prefix: "private func translationNotReadyReason", in: source))
        XCTAssertTrue(reason.contains("translationRuntimeReadiness("))
        XCTAssertTrue(reason.contains("evaluator: runtimeReadinessEvaluator"))
        XCTAssertFalse(reason.contains("openSettings("), "只回答原因，不替用户打开设置")
        XCTAssertTrue(source.contains(
            "private func blockIfTranslationNotReady("
        ))
        XCTAssertTrue(source.contains("settings: AppSettings"))
        XCTAssertTrue(source.contains("context: context"))
    }

    func testBatchSubtitleSourceUsesSubtitleSourceDecision() throws {
        let source = try viewModelSource()
        let processBatchBody = try XCTUnwrap(functionBody(prefix: "private func resolveAndStart", in: source))

        XCTAssertTrue(processBatchBody.contains("self.subtitleSourceDecision("))
        XCTAssertTrue(source.contains("availableSubtitleChoices(for: info)"))
        XCTAssertTrue(source.contains("sourceDecision.selectedTrack"))
        XCTAssertFalse(processBatchBody.contains("info.subtitles.first(where: { !$0.isAuto }) ?? info.subtitles.first"))
    }

    func testTranslationRuntimeReadinessRefreshesOnAppearAndSettingsChange() throws {
        let source = try viewModelSource()
        let onAppearBody = try XCTUnwrap(functionBody(prefix: "func onAppear", in: source))
        let settingsBody = try XCTUnwrap(publishedSettingsBody(in: source))

        XCTAssertTrue(onAppearBody.contains("refreshTranslationRuntimeReadiness()"))
        XCTAssertTrue(settingsBody.contains("refreshTranslationRuntimeReadiness()"))
    }

    func testDefaultQueueReceivesLocalASRGeneratorThroughSettingsFactory() throws {
        let source = try viewModelSource()
        let initializerBody = try XCTUnwrap(functionBody(prefix: "init(", in: source))

        XCTAssertTrue(initializerBody.contains("let initialSettings = AppSettings.load(readCredentials: false)"))
        XCTAssertTrue(initializerBody.contains("LocalASRGeneratorFactory.make(settings: initialSettings)"))
        XCTAssertTrue(initializerBody.contains("localASRGenerator:"))
        XCTAssertFalse(initializerBody.contains("WhisperCppLocalASRSubtitleGenerator("))
    }

    func testDownloadOptionPersistenceDoesNotRebuildLocalASRGenerator() throws {
        let source = try viewModelSource()
        let settingsBody = try XCTUnwrap(publishedSettingsBody(in: source))

        XCTAssertTrue(source.contains("private static func localASRGeneratorSettingsChanged"))
        XCTAssertTrue(settingsBody.contains("if Self.localASRGeneratorSettingsChanged(oldValue, settings)"))
        XCTAssertTrue(settingsBody.contains("queue.syncLocalASRGenerator(from: settings)"))
        XCTAssertFalse(settingsBody.contains("queue.syncLocalASRGenerator(from: settings)\n            refreshTranslationRuntimeReadiness()"))
    }

    func testDefaultQueueReceivesCompletionNotifierThroughAppLayer() throws {
        let source = try viewModelSource()
        let initializerBody = try XCTUnwrap(functionBody(prefix: "init(", in: source))

        XCTAssertTrue(initializerBody.contains("SystemQueueCompletionNotifier("))
        XCTAssertTrue(initializerBody.contains("settingsProvider: { AppSettings.load(readCredentials: false) }"))
        XCTAssertTrue(initializerBody.contains("completionNotifier:"))
    }

    func testStartupDefersKeychainCredentialReadUntilFirstUse() throws {
        let source = try viewModelSource()
        let initializerBody = try XCTUnwrap(functionBody(prefix: "init(", in: source))
        // 启动不读凭证（避免首次启动弹 Keychain 授权）
        XCTAssertTrue(initializerBody.contains("AppSettings.load(readCredentials: false)"))
        // 幂等 hydrate：真正需要时才从安全存储补齐
        XCTAssertTrue(source.contains("func hydrateCredentials()"))
        let hydrateBody = try XCTUnwrap(functionBody(prefix: "func hydrateCredentials", in: source))
        XCTAssertTrue(hydrateBody.contains("guard !credentialsHydrated"))
        XCTAssertTrue(hydrateBody.contains("AppSettings.load(readCredentials: true)"))
        // 首次开始下载时补齐凭证（新建下载与重新开始都走这里）
        let startBody = try XCTUnwrap(functionBody(prefix: "func startNewDownloads", in: source))
        XCTAssertTrue(startBody.contains("hydrateCredentials()"))
        let restartBody = try XCTUnwrap(functionBody(prefix: "func restartInterruptedLibraryItem", in: source))
        XCTAssertTrue(restartBody.contains("hydrateCredentials()"))
    }

    // The welcome page and its default-writing helpers are retired; what replaced them
    // (marking it completed on first launch without touching credentials) is covered by
    // behaviour tests in ComponentWiringTests.

    func testStartupAndOnboardingCompletionDoNotAutomaticallyOpenDependencySetup() throws {
        let source = try viewModelSource()
        let onAppear = try XCTUnwrap(functionBody(prefix: "func onAppear", in: source))
        let dependencyFailure = try XCTUnwrap(functionBody(prefix: "private func dependenciesReady", in: source))
        let pendingAction = try XCTUnwrap(functionBody(prefix: "private func consumePendingDependencySetup", in: source))

        XCTAssertFalse(onAppear.contains("showDependencySetup"))
        XCTAssertFalse(source.contains("func completeOnboarding("),
                       "已废弃的 onboarding 路径不能继续保留在产品代码里")
        XCTAssertTrue(dependencyFailure.contains("showDependencySetup = true"),
                      "真实下载失败仍应给出可行动的依赖修复入口")
        XCTAssertTrue(pendingAction.contains("showDependencySetup = true"),
                      "用户从设置显式请求后仍应打开依赖设置")
    }

    func testAdoptingLocalRuntimeHydratesCredentialsBeforePersistingSettings() throws {
        // 准备中心可从重跑 onboarding 直接调用该动作。启动期的 settings 尚未读取 Keychain，
        // 因此写入 runtime 路径前必须先补齐 Token，避免 save() 把空凭证解释为删除。
        let source = try viewModelSource()
        let body = try XCTUnwrap(functionBody(prefix: "func adoptExistingLocalASRRuntime", in: source))

        XCTAssertTrue(body.contains("hydrateCredentials()"))
        let hydrateIndex = try XCTUnwrap(body.range(of: "hydrateCredentials()")?.lowerBound)
        let draftIndex = try XCTUnwrap(body.range(of: "var draft = settings")?.lowerBound)
        let saveIndex = try XCTUnwrap(body.range(of: "try draft.save()")?.lowerBound)
        XCTAssertTrue(hydrateIndex < draftIndex)
        XCTAssertTrue(hydrateIndex < saveIndex)
    }

    func testSubtitleChoicesAlwaysIncludeLocalASRTracks() throws {
        let source = try viewModelSource()
        let availableBody = try XCTUnwrap(functionBody(prefix: "func availableSubtitleChoices", in: source))
        let translationSourceBody = try XCTUnwrap(functionBody(prefix: "func translationSourceSubtitle", in: source))
        let settingsBody = try XCTUnwrap(publishedSettingsBody(in: source))

        XCTAssertFalse(availableBody.contains("guard queue.hasLocalASRGenerator else { return choices }"))
        XCTAssertTrue(availableBody.contains("appendLocalASRChoice"))
        XCTAssertTrue(source.contains("SubtitleChoice("))
        XCTAssertTrue(source.contains("sourceKind: .localASR"))
        XCTAssertTrue(source.contains("provider: \"whisper.cpp\""))
        XCTAssertTrue(source.contains("variant: \"local\""))
        XCTAssertTrue(source.contains("var localASRReadyForDownload: Bool"))
        XCTAssertTrue(source.contains("func openLocalASRSettings()"))
        XCTAssertTrue(source.contains("pendingSettingsPaneID"))
        XCTAssertTrue(settingsBody.contains("queue.syncLocalASRGenerator(from: settings)"))
        XCTAssertTrue(settingsBody.contains("applySubtitleRecognitionMode(settings.subtitleRecognitionMode)"))
        let modeBody = try XCTUnwrap(functionBody(prefix: "private func applySubtitleRecognitionMode", in: source))
        XCTAssertTrue(modeBody.contains("case .automatic:"))
        XCTAssertTrue(modeBody.contains("subtitleSourcePolicy = .autoBest"))
        XCTAssertTrue(modeBody.contains("case .alwaysLocal:"))
        XCTAssertTrue(modeBody.contains("subtitleSourcePolicy = .forceLocalASR"))
        XCTAssertTrue(modeBody.contains("case .platformOnly:"))
        XCTAssertTrue(modeBody.contains("subtitleSourcePolicy = .forcePlatform"))
        XCTAssertTrue(source.contains("@Published var primarySubtitleTrackID: String?"))
        XCTAssertTrue(source.contains("selectedSubtitleIDs = primarySubtitleTrackID.map { [$0] } ?? []"))
        XCTAssertTrue(translationSourceBody.contains("primarySubtitleTrack(in: info)"))
        let primaryTrackBody = try XCTUnwrap(functionBody(prefix: "func primarySubtitleTrack", in: source))
        XCTAssertTrue(primaryTrackBody.contains("availableSubtitleChoices(for: info)"))
    }

    func testSubtitleChoicesIncludeAutoLocalASRWhenNoPlatformSubtitles() throws {
        let source = try viewModelSource()
        let availableBody = try XCTUnwrap(functionBody(prefix: "func availableSubtitleChoices", in: source))
        let effectiveBody = try XCTUnwrap(functionBody(prefix: "func effectiveSourceLanguagePreference", in: source))

        XCTAssertTrue(availableBody.contains("info.subtitles.isEmpty"))
        XCTAssertTrue(effectiveBody.contains("?? \"auto\""))
        XCTAssertTrue(availableBody.contains("CoreL10n.t(L.Ready.localASRAutoDetectLabel)"))
        XCTAssertTrue(source.contains("sourceKind: .localASR"))
        XCTAssertTrue(source.contains("provider: \"whisper.cpp\""))
        XCTAssertTrue(source.contains("variant: \"local\""))
    }

    func testSubtitleChoicesAddPreferredSourceLanguageLocalASRWhenPlatformLacksIt() throws {
        let source = try viewModelSource()
        let availableBody = try XCTUnwrap(functionBody(prefix: "func availableSubtitleChoices", in: source))

        XCTAssertTrue(source.contains("@Published var readySourceLanguagePreference"))
        XCTAssertTrue(source.contains("var readySourceLanguageIntent: SourceLanguageIntent"))
        XCTAssertTrue(source.contains("static func sourceLanguageIntent(from preference: String) -> SourceLanguageIntent"))
        XCTAssertTrue(source.contains("func effectiveSourceLanguagePreference(for info: VideoInfo) -> String"))
        XCTAssertTrue(availableBody.contains("effectiveSourceLanguagePreference(for: info)"))
        XCTAssertTrue(availableBody.contains("appendLocalASRChoice"))
        XCTAssertTrue(source.contains("TranslationLanguage.sourceDisplayName(for: languageCode)"))
        XCTAssertTrue(source.contains("self.readySourceLanguagePreference = initialSettings.preferredSourceLanguage"))
    }

    func testBatchSourceComesFromSubtitleSourceDecisionAndThreadsSourceLanguageIntent() throws {
        let source = try viewModelSource()
        let batchBody = try XCTUnwrap(functionBody(prefix: "private func resolveAndStart", in: source))

        XCTAssertTrue(source.contains("func subtitleSourceDecision("))
        XCTAssertTrue(source.contains("SubtitleSourceDecision.decide("))
        XCTAssertTrue(batchBody.contains("preferredSubtitleLanguageCode: primarySubtitleTrackID.map(normalizedLang)"))
        XCTAssertTrue(batchBody.contains("sourceLanguageIntent: readySourceLanguageIntent"))
    }

    func testCloudRecognitionRecoveryAndGeneratorChangeDetectionStayWired() throws {
        let source = try viewModelSource()

        XCTAssertTrue(source.contains("func openCloudASRSettings()"))
        XCTAssertTrue(source.contains("queue.syncCloudASRGenerator(from: settings)"))
        XCTAssertTrue(source.contains("old.localASRPreciseModeEnabled != new.localASRPreciseModeEnabled"))
    }

    func testDownloadsUseAppOwnedDirectoryForStorageSafety() throws {
        let source = try viewModelSource()
        let destinationBody = try XCTUnwrap(functionBody(prefix: "static func destinationDirectory", in: source))

        XCTAssertTrue(source.contains("static var appDownloadsDirectory"))
        XCTAssertTrue(source.contains("appendingPathComponent(\"Moongate\", isDirectory: true)"))
        XCTAssertTrue(destinationBody.contains("let downloads = appDownloadsDirectory"))
        XCTAssertTrue(destinationBody.contains("guard multiFile else { return downloads }"))
        XCTAssertTrue(destinationBody.contains("downloads.appendingPathComponent(sanitizedFolderName(title), isDirectory: true)"))
    }

    private func viewModelSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Moongate")
            .appendingPathComponent("ViewModel.swift"))
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func functionBody(prefix: String, in source: String) -> String? {
        guard let declaration = source.range(of: prefix) else { return nil }
        guard let openingBrace = source[declaration.lowerBound...].firstIndex(of: "{") else { return nil }

        var depth = 0
        var cursor = openingBrace
        while cursor < source.endIndex {
            switch source[cursor] {
            case "{":
                depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    return String(source[openingBrace...cursor])
                }
            default:
                break
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    private func publishedSettingsBody(in source: String) -> String? {
        guard let declaration = source.range(of: "@Published var settings") else { return nil }
        guard let didSet = source.range(of: "didSet", range: declaration.lowerBound..<source.endIndex) else { return nil }
        guard let openingBrace = source[didSet.lowerBound...].firstIndex(of: "{") else { return nil }

        var depth = 0
        var cursor = openingBrace
        while cursor < source.endIndex {
            switch source[cursor] {
            case "{":
                depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    return String(source[openingBrace...cursor])
                }
            default:
                break
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    private func compactWhitespace(_ source: String) -> String {
        source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
