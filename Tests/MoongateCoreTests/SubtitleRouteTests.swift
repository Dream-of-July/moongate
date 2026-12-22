import XCTest
@testable import MoongateCore
@testable import Moongate

final class SubtitleRouteTests: XCTestCase {
    private let context = TranslationContext(sourceLanguage: "en", targetLanguage: "zh-Hans")

    private func configured(separate: Bool = false) -> AppSettings {
        AppSettings(translationEngine: .openAICompatible, translationModel: "separate",
                    translationAuthToken: UUID().uuidString, aiEngine: .anthropicCompatible,
                    aiModel: "main", aiAuthToken: UUID().uuidString, translationFollowsDefault: !separate,
                    smartTranslationPromptsEnabled: true)
    }

    func testOldValuesKeepTheirEffectiveRouteAndNewValuesHaveALocalLegacyProjection() throws {
        for raw in ["appleFoundationOnDevice", "appleFoundationCloudPro", "appleFoundationPCC",
                    "appleTranslationHighFidelity", "appleTranslationLowLatency", "openAICompatible", "anthropicCompatible"] {
            let data = try JSONSerialization.data(withJSONObject: ["translationEngine": raw])
            let old = try JSONDecoder().decode(AppSettings.self, from: data)
            let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(old))
            XCTAssertEqual(decoded.effectiveTranslationConfig.engine, TranslationEngine(storedValue: raw))
            XCTAssertEqual(decoded.subtitleTranslationPreference, raw.hasPrefix("apple") ? .system : .configuredAPI)
        }
        for separate in [true, false] {
            var settings = configured(separate: separate)
            let original = settings.effectiveTranslationConfig
            for choice in [SubtitleTranslationPreference.automatic, .appleIntelligence, .system] {
                XCTAssertTrue(settings.selectSubtitleTranslation(choice))
                let data = try JSONEncoder().encode(settings)
                var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(legacy["translationEngine"] as? String, "appleTranslationLowLatency")
                XCTAssertEqual(legacy["translationFollowsDefault"] as? Bool, false)
                legacy.removeValue(forKey: "localSubtitleSelection")
                let old = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
                XCTAssertEqual(old.subtitleTranslationPreference, .system)
                if choice != .system { XCTAssertFalse(PipelineRunner.translationCostsMoney(old)) }
                settings = try JSONDecoder().decode(AppSettings.self, from: data)
                XCTAssertEqual(settings.subtitleTranslationPreference, choice)
                XCTAssertTrue(settings.smartTranslationPromptsEnabled)
                XCTAssertTrue(settings.selectSubtitleTranslation(.configuredAPI))
                XCTAssertEqual(settings.translationFollowsDefault, !separate)
                XCTAssertEqual(settings.effectiveTranslationConfig.engine, original.engine)
                XCTAssertEqual(settings.effectiveTranslationConfig.model, original.model)
                XCTAssertTrue(settings.effectiveTranslationConfig.authToken == original.authToken)
            }
        }
    }

    func testNoImplicitAPIWhenOriginalSeparateConfigurationIsMissing() {
        var settings = configured(separate: true)
        settings.selectSubtitleTranslation(.automatic)
        settings.translationModel = ""
        XCTAssertFalse(settings.selectSubtitleTranslation(.configuredAPI))
        XCTAssertEqual(settings.subtitleTranslationPreference, .automatic)
        XCTAssertFalse(PipelineRunner.translationCostsMoney(settings))
    }

    func testLocalRoutesNeverPlanWithCloudOrModifyOriginalIDsAndTiming() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("example.local-asr.en.srt")
        try """
        7
        00:00:00,100 --> 00:00:00,210
        Wait.

        42
        00:00:00,240 --> 00:00:02,345
        Look at the door.

        """.write(to: source, atomically: true, encoding: .utf8)
        for preference in [SubtitleTranslationPreference.automatic, .appleIntelligence] {
            var settings = configured()
            settings.selectSubtitleTranslation(preference)
            XCTAssertFalse(PipelineRunner.translationCostsMoney(settings))
            let runtime = SubtitleTranslationRuntime(readiness: { pair in
                .init(for: pair, system: .languagePackOnly, appleIntelligence: .ready)
            }, engines: .init(system: { _, _ in XCTFail("Unexpected substitution"); return [] },
                              appleIntelligence: { cues, _ in
                XCTAssertEqual(cues.map(\.id), ["7", "42"])
                return [.init(id: "42", text: "看门口。"), .init(id: "7", text: "等等。")]
            }))
            let translator = ConfiguredTranslator(settings: settings,
                                                   appleTranslationExecutor: DefaultAppleTranslationExecutor(runtime: runtime),
                                                   modelSender: { _, _, _, _, _ in
                XCTFail("Local subtitle translation called an API")
                throw MoongateError.translateFailed("Unexpected API call")
            })
            let output = try await translator.translate(srtFile: source, style: .chineseOnly, context: context, control: nil) { _ in }
            XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), """
            7
            00:00:00,100 --> 00:00:00,210
            等等。

            42
            00:00:00,240 --> 00:00:02,345
            看门口。

            """)
        }
    }

    func testReadinessAndLocalizedRowsUseOnlyCurrentPair() async throws {
        let runtime = SubtitleTranslationRuntime(readiness: { pair in
            .init(for: pair, system: .languagePackOnly, appleIntelligence: .modelDisabled)
        }, engines: .init(system: { _, _ in XCTFail(); return [] }, appleIntelligence: { _, _ in XCTFail(); return [] }))
        var settings = configured()
        settings.selectSubtitleTranslation(.appleIntelligence)
        let evaluator = AppleRuntimeReadinessEvaluator(runtime: runtime)
        let checked = await settings.translationRuntimeReadiness(context: context, evaluator: evaluator)
        XCTAssertFalse(checked.isReady)
        XCTAssertTrue(checked.issues.first?.message.contains("Apple Intelligence") == true)
        let names: [ResolvedLanguage: String] = [.en: "Automatic", .zhHans: "自动", .zhHant: "自動"]
        for language in ResolvedLanguage.allCases {
            let rows = await settings.subtitleTranslationRows(context: context, language: language, runtime: runtime)
            XCTAssertEqual(rows.map(\.id), SubtitleTranslationPreference.allCases)
            XCTAssertEqual(rows.first?.name, names[language])
            XCTAssertEqual(rows.map(\.isSelectable), [false, false, false, true])
            XCTAssertTrue(rows.allSatisfy { !$0.reason.isEmpty && !$0.status.isEmpty })
        }
        let unknown = await settings.subtitleTranslationRows(context: .init(), language: .zhHans, runtime: runtime)
        XCTAssertEqual(unknown[1].status, "未知")
        XCTAssertTrue(unknown[3].reason.contains("可能产生费用"))
    }

    func testDraftRebaseKeepsLocalPreferenceAndOtherChanges() {
        let baseline = configured()
        var changed = baseline
        changed.selectSubtitleTranslation(.automatic)
        var current = baseline
        current.translationTargetLanguage = "zh-Hant"
        let result = SettingsDraftSnapshot(baseline: baseline, edited: changed).rebased(onto: current)
        XCTAssertEqual(result.subtitleTranslationPreference, .automatic)
        XCTAssertEqual(result.translationTargetLanguage, "zh-Hant")
        XCTAssertTrue(JobRecord.keptSettingsKeys.contains("localSubtitleSelection"))
    }
}

extension SubtitleRouteTests {
    func testUnconfiguredAPIAndSeparatePlanningAreRepresentedHonestly() async {
        var empty = AppSettings()
        XCTAssertFalse(empty.selectSubtitleTranslation(.configuredAPI))
        let runtime = SubtitleTranslationRuntime(readiness: { pair in
            .init(for: pair, system: .selectedStrategy(.ready), appleIntelligence: .ready)
        }, engines: .init(system: { _, _ in XCTFail(); return [] }, appleIntelligence: { _, _ in XCTFail(); return [] }))
        let rows = await configured().subtitleTranslationRows(context: context, language: .zhHans, runtime: runtime)
        XCTAssertTrue(rows[1].reason.contains("可能产生费用"))
        XCTAssertFalse(rows[0].reason.contains("可能产生费用"))
        XCTAssertFalse(rows[2].reason.contains("可能产生费用"))
    }

    func testUnconfirmedAutomaticFailsWithoutSendingOrOverwritingTheLastEdition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("example.en.srt")
        let output = directory.appendingPathComponent("example.en.zh-Hans.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nHello\n".write(to: source, atomically: true, encoding: .utf8)
        try "previous".write(to: output, atomically: true, encoding: .utf8)
        var settings = configured()
        settings.selectSubtitleTranslation(.automatic)
        let runtime = SubtitleTranslationRuntime(readiness: { pair in
            .init(for: pair, system: .languagePackOnly, appleIntelligence: .modelNotReady)
        }, engines: .init(system: { _, _ in XCTFail(); return [] }, appleIntelligence: { _, _ in XCTFail(); return [] }))
        let translator = ConfiguredTranslator(settings: settings,
                                               appleTranslationExecutor: DefaultAppleTranslationExecutor(runtime: runtime),
                                               modelSender: { _, _, _, _, _ in
            XCTFail("Unexpected cloud fallback")
            throw MoongateError.cancelled
        })
        do {
            _ = try await translator.translate(srtFile: source, style: .bilingual, context: context, control: nil) { _ in }
            XCTFail("Unconfirmed routes must fail")
        } catch MoongateError.translateFailed(let reason) {
            XCTAssertTrue(reason.contains("Apple Intelligence"))
        }
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "previous")
    }
}
