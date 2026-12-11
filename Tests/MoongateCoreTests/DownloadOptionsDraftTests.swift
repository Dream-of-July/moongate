import XCTest
@testable import Moongate
@testable import MoongateCore

final class DownloadOptionsDraftTests: XCTestCase {
    func testOriginalSubtitleOutcomeHidesTranslationAndRecognitionChoices() {
        var draft = DownloadOptionsDraft.defaults(from: AppSettings())
        draft.subtitleOutcome = .original

        XCTAssertFalse(draft.showsTranslationOptions)
        XCTAssertFalse(draft.showsRecognitionOptions)
        XCTAssertEqual(draft.queuedConfiguration().subtitleMode, .burnOriginal)
    }

    func testEmbeddedTranslationShowsOnlyResultRelevantChoicesByDefault() {
        var draft = DownloadOptionsDraft.defaults(from: AppSettings())
        draft.subtitleOutcome = .embeddedTranslation

        XCTAssertTrue(draft.showsTranslationOptions)
        XCTAssertFalse(draft.showsRecognitionOptions,
                       "自动选择字幕时不该先要求用户理解识别模型")
        XCTAssertEqual(draft.queuedConfiguration().subtitleMode, .burnIn)
    }

    func testCustomLocalRecognitionMapsToExistingDeferredConfiguration() {
        var draft = DownloadOptionsDraft.defaults(from: AppSettings())
        draft.subtitleOutcome = .translatedFile
        draft.recognitionChoice = .local
        draft.localModelID = "whisper.cpp:large-v3-turbo-q5_0"

        let configuration = draft.queuedConfiguration()
        XCTAssertTrue(draft.showsRecognitionOptions)
        XCTAssertEqual(configuration.subtitleSourcePolicy, .forceLocalASR)
        XCTAssertEqual(configuration.transcriptionModel, "whisper.cpp:large-v3-turbo-q5_0")
        XCTAssertEqual(configuration.subtitleMode, .srtOnly)
    }

    func testExistingConfigurationUsesHumanOutcomeWithoutChangingItsDefault() {
        var configuration = QueuedProcessingConfiguration.defaults(from: AppSettings())
        configuration.subtitleMode = .burnOriginal
        configuration.subtitleSourcePolicy = .preferPlatform

        let draft = DownloadOptionsDraft(configuration: configuration)

        XCTAssertEqual(draft.subtitleOutcome, .original)
        XCTAssertEqual(draft.recognitionChoice, .automatic)
        XCTAssertEqual(draft.queuedConfiguration().subtitleSourcePolicy, .preferPlatform)
    }

    func testExistingSubtitleSourcePoliciesRoundTripUntilThePersonChangesThem() {
        for policy in SubtitleSourcePolicy.allCases {
            var configuration = QueuedProcessingConfiguration.defaults(from: AppSettings())
            configuration.subtitleMode = .srtOnly
            configuration.subtitleSourcePolicy = policy

            let draft = DownloadOptionsDraft(configuration: configuration)

            XCTAssertEqual(
                draft.queuedConfiguration().subtitleSourcePolicy,
                policy,
                "未修改时不能把 \(policy.rawValue) 静默改成另一种字幕来源策略"
            )
        }
    }

    // MARK: One subtitle-mode mapping

    func testEveryOutcomeHasOneModeAndEveryModeComesBack() {
        let expected: [DownloadSubtitleOutcome: ChineseSubtitleMode] = [
            .none: .off, .original: .burnOriginal, .translatedFile: .srtOnly, .embeddedTranslation: .burnIn,
        ]
        for outcome in DownloadSubtitleOutcome.allCases {
            XCTAssertEqual(outcome.subtitleMode, expected[outcome])
            XCTAssertEqual(DownloadSubtitleOutcome(subtitleMode: outcome.subtitleMode), outcome)
        }
        for mode in ChineseSubtitleMode.allCases {
            XCTAssertEqual(DownloadSubtitleOutcome(subtitleMode: mode).subtitleMode, mode,
                           "\(mode.rawValue) must survive reopening a queued task unchanged")
        }
    }

    @MainActor
    func testTheDraftAndTheAddChoicesUseTheOneMapping() {
        for outcome in DownloadSubtitleOutcome.allCases {
            var draft = DownloadOptionsDraft.defaults(from: AppSettings())
            draft.subtitleOutcome = outcome
            XCTAssertEqual(draft.queuedConfiguration().subtitleMode, outcome.subtitleMode)

            var configuration = QueuedProcessingConfiguration.defaults(from: AppSettings())
            configuration.subtitleMode = outcome.subtitleMode
            XCTAssertEqual(DownloadOptionsDraft(configuration: configuration).subtitleOutcome, outcome)
        }
        for choice in AddChoice.allCases {
            for language in [nil, "zh-Hans"] as [String?] {
                guard let outcome = choice.subtitleOutcome(translatingTo: language) else { continue }
                let options = AddOptions(targetLanguage: language, resolution: .best)
                XCTAssertEqual(options.configuration(for: choice, settings: AppSettings())?.subtitleMode,
                               outcome.subtitleMode)
            }
        }
    }

    /// Settings keeps its own copy until it moves onto the shared mapping;
    /// until then the two must not drift apart.
    @MainActor
    func testTheSettingsDefaultAgreesWithTheOneMapping() {
        for outcome in DownloadSubtitleOutcome.allCases {
            XCTAssertEqual(SettingsView.storedSubtitleMode(for: outcome), outcome.subtitleMode)
            XCTAssertEqual(SettingsView.subtitleOutcome(forStoredMode: outcome.subtitleMode.rawValue), outcome)
        }
    }
}
