import Foundation
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

/// Which steps of a run cost money, with the Mac's settings as they are.
final class PaidStepPlannerTests: XCTestCase {
    private func plan(
        _ settings: AppSettings,
        translates: Bool = true,
        picksSource: Bool = true,
        policy: SubtitleSourcePolicy = .forcePlatform,
        cloud: Bool = false
    ) -> PaidStepPlanner.Plan {
        PaidStepPlanner.plan(.init(
            settings: settings, translates: translates, picksSubtitleSource: picksSource,
            policy: policy, cloudRecognitionAvailable: cloud
        ))
    }

    func testTranslatingWithDeepSeekIsPaidAndNamesTheService() {
        let paid = plan(Fixture.deepSeek())
        XCTAssertEqual(paid.steps, [.translation])
        XCTAssertEqual(paid.service, "DeepSeek")
        XCTAssertTrue(paid.isPaid)
    }

    func testAppleTranslationIsFree() {
        var settings = Fixture.apple()
        settings.screenTextEnabled = true
        XCTAssertEqual(plan(settings), .free)
    }

    func testARunThatDoesNotTranslatePaysNothingForTranslation() {
        XCTAssertEqual(plan(Fixture.deepSeek(), translates: false), .free)
    }

    func testOnScreenTextFollowsTheTranslationService() {
        var paid = Fixture.deepSeek()
        paid.screenTextEnabled = true
        XCTAssertEqual(plan(paid).steps, [.translation, .screenText])

        // The video's own subtitle is the translation; the picture still asks the service.
        XCTAssertEqual(plan(paid, translates: false).steps, [.screenText])

        var off = Fixture.deepSeek()
        off.screenTextEnabled = false
        XCTAssertEqual(plan(off).steps, [.translation])
    }

    func testGlossesArePaidOnlyWhereTheyCanRun() {
        var deepSeek = Fixture.deepSeek()
        deepSeek.glossesEnabled = true
        XCTAssertEqual(plan(deepSeek).steps, [.translation, .glosses])

        // Another service cannot make them: the run skips them, so they cost nothing.
        var other = Fixture.deepSeek()
        other.translationBaseURL = "https://llm.example.com"
        other.glossesEnabled = true
        XCTAssertEqual(plan(other).steps, [.translation])
        XCTAssertEqual(plan(other).service, "example.com")
    }

    func testCloudRecognitionStepsInOnlyWhereThePolicyLetsIt() {
        let apple = Fixture.apple()
        XCTAssertEqual(plan(apple, policy: .autoBest, cloud: true).steps, [.cloudRecognition])
        XCTAssertEqual(plan(apple, policy: .autoBest, cloud: false), .free)
        XCTAssertEqual(plan(apple, policy: .cloudASR, cloud: false).steps, [.cloudRecognition])
        for policy: SubtitleSourcePolicy in [.forcePlatform, .preferPlatform, .forceLocalASR, .preferLocalASR] {
            XCTAssertEqual(plan(apple, policy: policy, cloud: true), .free, "\(policy)")
        }
        // A run that keeps no subtitle never recognizes anything.
        XCTAssertEqual(plan(apple, picksSource: false, policy: .cloudASR, cloud: true), .free)
        // Recognition comes first, and both services that are paid are named.
        var both = Fixture.deepSeek()
        both.cloudASRBaseURL = "https://api.groq.com/openai/v1"
        XCTAssertEqual(plan(both, policy: .autoBest, cloud: true).steps, [.cloudRecognition, .translation])
        XCTAssertEqual(plan(both, policy: .autoBest, cloud: true).service, "Groq、DeepSeek")
        // Changing only the recognition provider changes who the yes is for.
        both.cloudASRBaseURL = "https://api.openai.com"
        XCTAssertEqual(plan(both, policy: .autoBest, cloud: true).service, "OpenAI、DeepSeek")
        // One provider for both is named once.
        both.translationBaseURL = "https://api.openai.com/v1"
        XCTAssertEqual(plan(both, policy: .autoBest, cloud: true).service, "OpenAI")
        XCTAssertEqual(plan(apple, policy: .cloudASR, cloud: false).service, "OpenAI")
    }

    func testSmartPromptsWithACloudSummaryMakeAppleTranslationPaid() {
        var settings = Fixture.apple()
        settings.smartTranslationPromptsEnabled = true
        settings.summaryFollowsDefault = false
        settings.summaryEngine = .openAICompatible
        settings.summaryBaseURL = "https://api.deepseek.com"
        XCTAssertEqual(plan(settings).steps, [.translation])
        XCTAssertEqual(plan(settings).service, "DeepSeek")
    }

    // MARK: Refusals

    func testTranslationThatIsNotSetUpIsRefusedBeforeAnythingIsAdded() {
        let addPlan = HostAddPlan(
            settings: Fixture.deepSeek(), translates: true, picksSubtitleSource: true,
            policy: .forcePlatform, setupProblem: "翻译服务还没设置好"
        )
        let choice = HostAddChoice(output: .subtitleFile, targetLanguage: "zh-Hans")
        XCTAssertEqual(PaidStepPlanner.problem(with: addPlan, choice: choice), "翻译服务还没设置好")
    }

    func testScreenshotsNeedTheConsentGivenOnTheMac() {
        var settings = Fixture.deepSeek()
        settings.screenTextJudgement = .textWithScreenshots
        settings.screenTextScreenshotConsentAccepted = false
        let addPlan = HostAddPlan(settings: settings, translates: true, picksSubtitleSource: true, policy: .forcePlatform)
        let withScreenText = HostAddChoice(output: .burnIn, targetLanguage: "zh-Hans", screenText: true)
        XCTAssertEqual(PaidStepPlanner.problem(with: addPlan, choice: withScreenText), PaidStepPlanner.screenshotConsentNeeded)

        XCTAssertNil(PaidStepPlanner.problem(with: addPlan, choice: HostAddChoice(output: .burnIn, targetLanguage: "zh-Hans")))
        settings.screenTextScreenshotConsentAccepted = true
        let agreed = HostAddPlan(settings: settings, translates: true, picksSubtitleSource: true, policy: .forcePlatform)
        XCTAssertNil(PaidStepPlanner.problem(with: agreed, choice: withScreenText))
        settings.screenTextScreenshotConsentAccepted = false
        settings.screenTextJudgement = .textOnly
        let textOnly = HostAddPlan(settings: settings, translates: true, picksSubtitleSource: true, policy: .forcePlatform)
        XCTAssertNil(PaidStepPlanner.problem(with: textOnly, choice: withScreenText))
    }

    func testGlossesWithoutDeepSeekAreSkippedNotRefused() {
        var settings = Fixture.deepSeek()
        settings.translationBaseURL = "https://llm.example.com"
        let addPlan = HostAddPlan(settings: settings, translates: true, picksSubtitleSource: true, policy: .forcePlatform)
        XCTAssertNil(PaidStepPlanner.problem(with: addPlan, choice: HostAddChoice(output: .burnIn, targetLanguage: "zh-Hans", glosses: true)))
    }

    func testServiceNamesPeopleKnow() {
        XCTAssertEqual(PaidStepPlanner.serviceName(baseURL: "https://api.deepseek.com/v1"), "DeepSeek")
        XCTAssertEqual(PaidStepPlanner.serviceName(baseURL: "https://api.openai.com"), "OpenAI")
        XCTAssertEqual(PaidStepPlanner.serviceName(baseURL: "http://localhost:11434"), "自建服务")
        XCTAssertEqual(PaidStepPlanner.serviceName(baseURL: "http://192.168.1.5:8000"), "自建服务")
        XCTAssertNil(PaidStepPlanner.serviceName(baseURL: ""))
    }
}
