import XCTest
@testable import MoongateCore
@testable import MoongateMobileCore

final class LocalRecognitionCapabilityBoundaryTests: XCTestCase {
    func testCapabilitySheetPresentsOnlyHonestUserFacingRecoveryStates() throws {
        let source = try settingsSource()

        XCTAssertTrue(source.contains("LocalRecognitionCapabilitySheet("))
        XCTAssertTrue(source.contains("showLocalRecognitionCapability = true"))
        XCTAssertTrue(source.contains("localRecognitionCapabilityPresentation"))
        XCTAssertTrue(source.contains("recheckExistingLocalRecognition"))
        XCTAssertTrue(source.contains("installRecommendedLocalRecognitionModel"))
        XCTAssertTrue(source.contains("cancelLocalRecognitionInstall"))
        XCTAssertTrue(source.contains("retryLocalRecognitionInstall"))
        XCTAssertTrue(source.contains("LocalRecognitionCapabilityPresentation.runtimeMissing"))
        XCTAssertTrue(source.contains("LocalRecognitionCapabilityPresentation.modelRequired"))
        XCTAssertTrue(source.contains("LocalRecognitionCapabilityPresentation.enabled"))
        XCTAssertFalse(source.contains("showPreparationCenter"))
    }

    func testCapabilitySheetDoesNotPromiseAnUnavailableRuntimeDownload() throws {
        let sheetURL = packageRoot()
            .appendingPathComponent("Sources/Moongate/LocalRecognitionCapabilitySheet.swift")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sheetURL.path),
                      "按需能力 Sheet 必须是独立可审查的用户层，不应回退到准备中心")
        guard FileManager.default.fileExists(atPath: sheetURL.path) else { return }

        let source = try String(contentsOf: sheetURL)
        for key in [
            "L.Settings.localRecognitionRuntimeMissingTitle",
            "L.Settings.localRecognitionRecheck",
            "L.Settings.localRecognitionUseAutomatic",
            "L.Settings.localRecognitionUseCloud",
            "L.Settings.localRecognitionContinueVideoOnly",
            "L.Settings.localRecognitionDownloadEnable",
            "L.Settings.localRecognitionCancelDownload",
            "L.Common.retry"
        ] {
            XCTAssertTrue(source.contains(key), "能力 Sheet 必须通过本地化 key 呈现 \(key)")
        }
        for language in ResolvedLanguage.allCases {
            XCTAssertNotEqual(
                LocalizedStrings.string(L.Settings.localRecognitionRuntimeMissingTitle, language: language),
                L.Settings.localRecognitionRuntimeMissingTitle
            )
            XCTAssertNotEqual(
                LocalizedStrings.string(L.Settings.localRecognitionDownloadEnable, language: language),
                L.Settings.localRecognitionDownloadEnable
            )
        }
        XCTAssertFalse(source.contains("一键准备"))
        XCTAssertFalse(source.contains("下载运行时"))
        XCTAssertFalse(source.contains("Whisper"))
        XCTAssertFalse(source.contains("VAD"))
        XCTAssertFalse(source.contains("SHA"))
    }

    func testLaunchDoesNotOpenTechnicalDependencySetupOrAWelcomePage() throws {
        let source = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/ViewModel.swift"))

        let onAppear = try XCTUnwrap(functionBody(named: "onAppear", in: source))

        XCTAssertFalse(onAppear.contains("showDependencySetup"))
        XCTAssertFalse(source.contains("showOnboarding"), "the welcome page is retired")
        XCTAssertTrue(source.contains("func requestDependencySetup()"),
                      "显式请求和真实下载失败后的依赖修复必须保留")
    }

    func testHomebrewRuntimeCandidatesWorkWithoutFinderPathInheritance() throws {
        // A Finder-launched app has no Homebrew in PATH (here: no PATH at all); the lookup
        // "Recheck" runs must still try both Homebrew locations.
        let locator = ComponentLocator(environment: [:], managedBinDirectory: nil, isExecutable: { _ in false })
        let places = locator.localRecognitionRuntimeSearchURLs(
            runtimeDirectory: URL(fileURLWithPath: "/Support/asr/runtime", isDirectory: true),
            configuredPath: "",
            bundledRuntimeDirectory: nil
        ).map(\.path)

        XCTAssertTrue(places.contains("/opt/homebrew/bin/whisper-cli"))
        XCTAssertTrue(places.contains("/usr/local/bin/whisper-cli"))

        // And "Recheck" really goes through that lookup.
        let source = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/ViewModel.swift"))
        let adopt = try XCTUnwrap(functionBody(named: "adoptExistingLocalASRRuntime", in: source))
        XCTAssertTrue(adopt.contains("locateLocalRecognitionRuntime("))
    }

    func testAttentionRoutesLocalAndCloudRecognitionToDifferentHonestDestinations() throws {
        let source = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/ViewModel.swift"))
        let local = try XCTUnwrap(functionBody(named: "openLocalASRSettings", in: source))

        XCTAssertTrue(source.contains("enum LocalRecognitionCapabilitySetupRequest"))
        XCTAssertTrue(source.contains("case queuedTask(UUID)"))
        XCTAssertTrue(source.contains("@Published var localRecognitionCapabilitySetupRequest"))
        XCTAssertTrue(local.contains("localRecognitionCapabilitySetupRequest = .defaults"))
        XCTAssertTrue(local.contains("openSettings(paneID: \"subtitlesLanguage\")"))
        XCTAssertFalse(local.contains("settingsNotice = CoreL10n"))
        XCTAssertTrue(source.contains("func openLocalASRSettings(forQueuedTaskID queueID: UUID)"))
        // From a task the capability sheet opens on the main window, where the task is.
        let queuedStart = try XCTUnwrap(source.range(of: "func openLocalASRSettings(forQueuedTaskID queueID: UUID)"))
        let queued = String(source[queuedStart.lowerBound...].prefix(while: { $0 != "}" }))
        XCTAssertTrue(queued.contains("localRecognitionTaskSetupID = queueID"))
        XCTAssertFalse(queued.contains("openSettings("), "not sent to Settings")
        let root = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/ContentView.swift"))
        XCTAssertTrue(root.contains("LocalRecognitionTaskSetupSheet(model: model, queueID: queueID)"))
        let taskSheet = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/LocalRecognitionTaskSetup.swift"))
        XCTAssertTrue(taskSheet.contains("isForTask: true"), "Other ways are offered for the waiting task")
        XCTAssertTrue(taskSheet.contains("refreshQueuedLocalRecognitionCapability(id: queueID)"))
        XCTAssertTrue(taskSheet.contains("model.hydrateCredentials()"), "saving the whole settings never drops saved keys")
        XCTAssertTrue(source.contains("func applyQueuedRecognitionFallback("))
        XCTAssertTrue(source.contains("func refreshQueuedLocalRecognitionCapability(id: UUID)"))
        XCTAssertTrue(source.contains("func refreshQueuedCloudRecognitionCapability(id: UUID)"))
        XCTAssertTrue(source.contains("func openCloudASRSettings()"),
                      "下载页的既有云端恢复入口应继续保留")
        XCTAssertTrue(source.contains("func openCloudASRSettings(forQueuedTaskID queueID: UUID?)"),
                      "待开始任务需要一个携带任务 ID 的恢复入口")
        XCTAssertTrue(source.contains("openSettings(paneID: \"servicesAccounts\")"))
        XCTAssertTrue(source.contains("cloudRecognitionConfigurationRequestQueueID = queueID"))
        XCTAssertFalse(source.contains("openSettings(paneID: \"localSpeech\")"))
    }

    func testQueuedCapabilityRecoveryUpdatesTheOriginatingTaskAndOffersRealCloudSetup() throws {
        let settings = try settingsSource()
        let workspace = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/LibraryWorkspaceModel.swift"))

        XCTAssertTrue(workspace.contains("openLocalASRSettings(forQueuedTaskID: queueID)"))
        XCTAssertTrue(settings.contains("activeQueuedCapabilityTaskID"))
        XCTAssertTrue(settings.contains("applyQueuedRecognitionFallback(id: queueID, fallback: .platformSubtitles)"))
        XCTAssertTrue(settings.contains("applyQueuedRecognitionFallback(id: queueID, fallback: .videoOnly)"))
        XCTAssertTrue(settings.contains("refreshQueuedLocalRecognitionCapability(id: queueID)"))
        XCTAssertTrue(settings.contains("cloudRecognitionServiceSection"))
        // One switch, turned on through its confirmation (both values: SettingsMergeTests).
        XCTAssertTrue(settings.contains("isOn: cloudRecognitionBinding"))
        XCTAssertTrue(settings.contains("draft.setCloudRecognitionEnabled(true)"))
        XCTAssertTrue(settings.contains("$draft.cloudASRBaseURL"))
        XCTAssertTrue(settings.contains("$draft.cloudASRModel"))
        XCTAssertTrue(settings.contains("$draft.cloudASRAuthToken"))
        XCTAssertTrue(settings.contains("saveCloudRecognitionForPendingTask()"))
    }

    func testOrdinarySurfacesHideSetupInternalsAndAbsolutePaths() throws {
        let settings = try settingsSource()
        let capabilitySheet = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/LocalRecognitionCapabilitySheet.swift"))
        // The add popover and its menus are the whole New Download path now.
        let addDirectory = packageRoot().appendingPathComponent("Sources/Moongate/Add")
        let addFlow = try FileManager.default.contentsOfDirectory(atPath: addDirectory.path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
            .map { try String(contentsOf: addDirectory.appendingPathComponent($0)) }
            .joined(separator: "\n")
        XCTAssertFalse(addFlow.isEmpty)

        let ordinarySettings = [
            try XCTUnwrap(functionBody(named: "settingsPaneForm", in: settings)),
            try XCTUnwrap(functionBody(named: "recognitionSection", in: settings)),
            try XCTUnwrap(functionBody(named: "translationServiceSection", in: settings)),
            try XCTUnwrap(functionBody(named: "componentsSection", in: settings)),
            try XCTUnwrap(functionBody(named: "storageSection", in: settings)),
        ].joined(separator: "\n")
        let settingsBody = try XCTUnwrap(section(
            in: settings,
            from: "var body: some View {",
            to: "func recordDraftChange"
        ))

        for term in ["PreparationCenter", "Whisper", "VAD", "系统语言包"] {
            XCTAssertFalse(ordinarySettings.localizedCaseInsensitiveContains(term), "常规设置不应暴露 \(term)")
            XCTAssertFalse(capabilitySheet.localizedCaseInsensitiveContains(term), "能力 Sheet 不应暴露 \(term)")
            XCTAssertFalse(addFlow.localizedCaseInsensitiveContains(term), "添加浮层不应暴露 \(term)")
        }

        XCTAssertFalse(ordinarySettings.localizedCaseInsensitiveContains("runtime"))
        XCTAssertFalse(ordinarySettings.localizedCaseInsensitiveContains("sha256"))
        XCTAssertFalse(addFlow.localizedCaseInsensitiveContains("runtime"))
        XCTAssertFalse(capabilitySheet.contains("运行时"))
        XCTAssertFalse(capabilitySheet.contains("下载运行时"))

        let libraryDisplay = try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources/Moongate/LibraryComponents.swift"))
        let queuedReadiness = try XCTUnwrap(functionBody(named: "queuedReadinessDetail", in: libraryDisplay))
        XCTAssertTrue(queuedReadiness.contains("L.Library.localRecognitionUnavailable"))
        XCTAssertTrue(queuedReadiness.contains("L.Library.cloudRecognitionUnavailable"))
        XCTAssertFalse(queuedReadiness.contains("return detail"), "底层队列诊断不可原样显示在工作台")

        XCTAssertFalse(ordinarySettings.contains("path:"), "存储和设置路径不得展示绝对路径")
        XCTAssertFalse(ordinarySettings.contains(".path"), "存储和设置路径不得展示绝对路径")
        XCTAssertFalse(settingsBody.contains("refreshDependencies()"), "打开普通设置不应触发底层组件体检")
        XCTAssertFalse(capabilitySheet.contains("下载运行时"), "当前没有可验证运行时下载资产时，不得承诺可下载")
        XCTAssertFalse(addFlow.contains("TranscriptionModelPicker"), "识别模型不属于添加")
    }

    /// 设置拆成了多个 `Settings*.swift`；主文件排在最前，`var body` 等定位仍落在它上面。
    private func settingsSource() throws -> String {
        let directory = packageRoot().appendingPathComponent("Sources/Moongate")
        let others = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("Settings") && $0.hasSuffix(".swift") && $0 != "SettingsView.swift" }
            .sorted()
        return try (["SettingsView.swift"] + others)
            .map { try String(contentsOf: directory.appendingPathComponent($0)) }
            .joined(separator: "\n")
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func functionBody(named name: String, in source: String) -> String? {
        let declarations = [
            "func \(name)(",
            "private func \(name)(",
            "static func \(name)(",
            "private var \(name):",
            "private var \(name) ",
            "var \(name):"
        ]
        guard let declaration = declarations.compactMap({ source.range(of: $0) }).first,
              let openingBrace = source[declaration.lowerBound...].firstIndex(of: "{") else {
            return nil
        }

        var depth = 0
        var cursor = openingBrace
        while cursor < source.endIndex {
            switch source[cursor] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    return String(source[openingBrace...cursor])
                }
            default: break
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    private func section(in source: String, from: String, to: String) -> String? {
        guard let start = source.range(of: from) else { return nil }
        let tail = source[start.lowerBound...]
        guard let end = tail.range(of: to) else { return String(tail) }
        return String(source[start.lowerBound..<end.lowerBound])
    }
}
