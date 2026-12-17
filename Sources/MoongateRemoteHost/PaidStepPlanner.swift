import Foundation
import MoongateCore
import MoongateRemoteCore

/// Which steps of a run would cost money with the Mac's settings now. Pure, so
/// every rule is unit-tested; the phone is told the result and must get an
/// explicit yes before any of it runs.
///
/// The rules follow the app and the CLI plan (`CLIRunPlan`):
/// - translation is paid when the run translates and the service is an AI
///   service (`PipelineRunner.translationCostsMoney`); Apple Translation is free;
/// - on-screen text asks the same model, so it is paid exactly when that
///   service is, and only when the task's own switch is on;
/// - term glosses need DeepSeek's own service, which is paid;
/// - cloud recognition may step in for weak local recognition when the
///   policy is automatic and cloud recognition is set up and agreed to, and
///   always runs with an explicit cloud policy.
public enum PaidStepPlanner {
    public typealias Step = AddPreview.PaidStep

    public struct Input: Sendable, Equatable {
        /// The settings the run freezes (task choices applied).
        public var settings: AppSettings
        /// The run translates its subtitles with the translation service.
        public var translates: Bool
        /// The run picks a subtitle source, so recognition may run.
        public var picksSubtitleSource: Bool
        public var policy: SubtitleSourcePolicy
        /// Cloud recognition is set up and agreed to on this Mac.
        public var cloudRecognitionAvailable: Bool

        public init(settings: AppSettings, translates: Bool, picksSubtitleSource: Bool, policy: SubtitleSourcePolicy, cloudRecognitionAvailable: Bool) {
            self.settings = settings
            self.translates = translates
            self.picksSubtitleSource = picksSubtitleSource
            self.policy = policy
            self.cloudRecognitionAvailable = cloudRecognitionAvailable
        }
    }

    public struct Plan: Sendable, Equatable {
        /// In the order the run reaches them.
        public var steps: [Step]
        /// Who is paid, e.g. "DeepSeek"; nil when nothing is paid.
        public var service: String?

        public init(steps: [Step] = [], service: String? = nil) {
            self.steps = steps
            self.service = service
        }

        public var isPaid: Bool { !steps.isEmpty }
        public static let free = Plan()
    }

    public static func plan(_ input: Input) -> Plan {
        let settings = input.settings
        let serviceCostsMoney = PipelineRunner.translationCostsMoney(settings)
        var steps: [Step] = []
        if input.picksSubtitleSource, recognitionMayUseCloud(input) {
            steps.append(.cloudRecognition)
        }
        if input.translates, serviceCostsMoney {
            steps.append(.translation)
        }
        if settings.screenTextEnabled, serviceCostsMoney {
            steps.append(.screenText)
        }
        if settings.glossesEnabled, GlossAvailability.of(settings).isAvailable {
            steps.append(.glosses)
        }
        guard !steps.isEmpty else { return .free }
        return Plan(steps: steps, service: service(for: steps, settings: settings))
    }

    // MARK: A new pass (重新处理)

    /// What a new pass over a finished item would pay for. It reads the
    /// plan's steps and the options the way `enqueueLibraryReprocess` builds
    /// the run: translation only when the pass translates, cloud recognition
    /// only when it recognizes speech with an explicit cloud choice, and the
    /// translation-only extras (on-screen text, glosses) whenever the result
    /// is a translation and the settings turn them on.
    ///
    /// `settings` are the Mac's settings now; the pass changes only the
    /// language, style and model in them, none of which changes what is paid
    /// or who is paid.
    public static func reprocess(
        steps: [ReprocessStep], configuration: LibraryProcessingConfiguration,
        previous: LibraryProcessingConfiguration, settings: AppSettings
    ) -> Plan {
        var settings = settings
        if !reprocessMode(steps: steps, configuration: configuration).requiresTranslation {
            settings.screenTextEnabled = false
            settings.glossesEnabled = false
        }
        let cloud = reprocessRecognizesInCloud(steps: steps, configuration: configuration, previous: previous)
        return plan(Input(
            settings: settings,
            translates: steps.contains(.translate),
            picksSubtitleSource: cloud,
            policy: cloud ? .cloudASR : .forceLocalASR,
            cloudRecognitionAvailable: false
        ))
    }

    /// The subtitle mode the pass runs in (`enqueueLibraryReprocess`): the
    /// options' own, else what the steps imply.
    static func reprocessMode(steps: [ReprocessStep], configuration: LibraryProcessingConfiguration) -> ChineseSubtitleMode {
        if let mode = ChineseSubtitleMode(rawValue: configuration.subtitleMode ?? "") { return mode }
        let burns = steps.contains(.burn), translates = steps.contains(.translate)
        if burns { return translates ? .burnIn : .burnOriginal }
        return translates ? .srtOnly : .off
    }

    /// The pass sends the speech to cloud recognition: the options ask for
    /// it, and the pass needs new subtitles rather than burning the finished
    /// ones again (`enqueueLibraryReprocess` picks its subtitle source so).
    public static func reprocessRecognizesInCloud(
        steps: [ReprocessStep], configuration: LibraryProcessingConfiguration, previous: LibraryProcessingConfiguration
    ) -> Bool {
        let source = configuration.subtitleSource?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard source == SubtitleSourceKind.cloudASR.rawValue else { return false }
        let burns = steps.contains(.burn), translates = steps.contains(.translate), recognizes = steps.contains(.transcribe)
        let sourceChanged = previous.subtitleSource != configuration.subtitleSource
        if recognizes { return true }
        if burns, !translates, !sourceChanged { return false }
        let mode = reprocessMode(steps: steps, configuration: configuration)
        return mode != .off && (burns || translates || sourceChanged)
    }

    /// Why the Mac cannot run this add as asked, in one sentence; nil when it
    /// can. Asked before anything is added, so the phone never starts a run
    /// that stops at once for a setting only the Mac can change:
    /// - translation that is not set up (`AddPopoverModel.translationSetupProblem`);
    /// - on-screen text that would send screenshots the person has not agreed
    ///   to send: the Mac asks that itself, and the phone cannot answer for it.
    ///
    /// Glosses without DeepSeek's service are not a problem: the run skips
    /// them, as the Mac's own add does, and they are then not a paid step.
    public static func problem(with plan: HostAddPlan, choice: HostAddChoice) -> String? {
        if let setup = plan.setupProblem, !setup.isEmpty { return setup }
        let settings = plan.settings
        if choice.screenText, plan.translates,
           settings.screenTextJudgement == .textWithScreenshots, !settings.screenTextScreenshotConsentAccepted {
            return screenshotConsentNeeded
        }
        return nil
    }

    static let screenshotConsentNeeded = "画面翻译要发送截图，请先在 Mac 上同意一次"
    /// Why the phone cannot add with translation, in the phone's language
    /// (Chinese); the details, in the Mac's language, are on the Mac.
    public static let translationNotSetUp = "Mac 上的翻译还没设置好，请先在 Mac 上设置"

    /// Cloud recognition runs for an explicit cloud policy, and may step in
    /// for weak local recognition under the automatic one.
    static func recognitionMayUseCloud(_ input: Input) -> Bool {
        switch input.policy {
        case .cloudASR: return true
        case .autoBest: return input.cloudRecognitionAvailable
        case .preferPlatform, .forcePlatform, .preferLocalASR, .forceLocalASR, .compareLocalASR, .importedFile: return false
        }
    }

    /// Who the person pays, in run order: the cloud recognition service for
    /// recognition, the translation service for the language steps. Both are
    /// named when both are paid ("OpenAI、DeepSeek"), so a yes to one does not
    /// cover a change of the other.
    static func service(for steps: [Step], settings: AppSettings) -> String? {
        var names: [String] = []
        if steps.contains(.cloudRecognition) {
            names.append(serviceName(baseURL: settings.cloudASRBaseURL) ?? genericRecognitionService)
        }
        if steps.contains(where: { $0 != .cloudRecognition }) {
            let translation = settings.effectiveTranslationConfig
            let config = translation.engine.requiresCloudConfiguration ? translation : settings.effectiveSummaryConfig
            let name = serviceName(baseURL: config.baseURL) ?? genericLanguageService
            if !names.contains(name) { names.append(name) }
        }
        return names.isEmpty ? nil : names.joined(separator: "、")
    }

    static let genericLanguageService = "AI 翻译服务"
    static let genericRecognitionService = "云端识别服务"

    /// A name people know for a service address, e.g. "DeepSeek"; the
    /// site's own name for one this list does not know; nil without one.
    public static func serviceName(baseURL: String) -> String? {
        guard let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased(),
              !host.isEmpty else { return nil }
        for (suffix, name) in knownServices where host == suffix || host.hasSuffix("." + suffix) {
            return name
        }
        if host == "localhost" || host.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }) {
            return "自建服务"
        }
        let labels = host.split(separator: ".")
        guard labels.count >= 2 else { return host }
        return labels.suffix(2).joined(separator: ".")
    }

    static let knownServices: [(String, String)] = [
        ("deepseek.com", "DeepSeek"),
        ("anthropic.com", "Claude"),
        ("openai.com", "OpenAI"),
        ("moonshot.cn", "Kimi"),
        ("moonshot.ai", "Kimi"),
        ("bigmodel.cn", "智谱"),
        ("dashscope.aliyuncs.com", "通义千问"),
        ("siliconflow.cn", "硅基流动"),
        ("siliconflow.com", "硅基流动"),
        ("openrouter.ai", "OpenRouter"),
        ("generativelanguage.googleapis.com", "Gemini"),
        ("volces.com", "豆包"),
        ("x.ai", "Grok"),
        ("groq.com", "Groq"),
        ("mistral.ai", "Mistral"),
    ]
}
