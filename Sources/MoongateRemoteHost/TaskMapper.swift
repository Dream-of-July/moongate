import Foundation
import MoongateCore
import MoongateRemoteCore

/// What the phone needs to know about one queue task, copied on the main actor
/// from the app's `PipelineItem` (which is not Sendable). The paid plans of the
/// controls that would start a fresh run are worked out here too, from the
/// settings a retry would use.
public struct TaskFacts: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        case queued, cancelling, downloading, translating, burning, done, cancelled
        case failed(String)
    }

    public var id: UUID
    public var libraryItemID: UUID
    public var title: String
    public var link: String?
    public var stage: Stage
    /// Waiting for the person to start it on the Mac.
    public var isDeferredDraft: Bool
    public var isPaused: Bool
    public var phase: QueueProgressPhase?
    /// Converting the download after it finished.
    public var isConverting: Bool
    public var isPreparingComponents: Bool
    public var progress: Double?
    public var remainingSeconds: Double?
    public var awaitingPaidConfirmation: Bool
    public var awaitingSubtitleSourceChoice: Bool
    public var needsLogin: Bool
    /// The failure is a download component the app repairs by itself; a
    /// retry repairs it first.
    public var hasComponentRepair: Bool
    /// What a retry would pay for, with the settings it would use.
    public var retryPlan: PaidStepPlanner.Plan
    /// What translating with AI instead of the video's own subtitles would pay for.
    public var generatedSubtitlesPlan: PaidStepPlanner.Plan
    /// What using the video's own subtitles would still pay for.
    public var platformSubtitlesPlan: PaidStepPlanner.Plan
    /// What saying yes to a waiting paid step pays for: that step and the
    /// paid steps after it. Free when nothing waits.
    public var confirmPlan: PaidStepPlanner.Plan

    public init(
        id: UUID, libraryItemID: UUID, title: String, link: String? = nil, stage: Stage,
        isDeferredDraft: Bool = false, isPaused: Bool = false, phase: QueueProgressPhase? = nil,
        isConverting: Bool = false, isPreparingComponents: Bool = false,
        progress: Double? = nil, remainingSeconds: Double? = nil,
        awaitingPaidConfirmation: Bool = false, awaitingSubtitleSourceChoice: Bool = false,
        needsLogin: Bool = false, hasComponentRepair: Bool = false,
        retryPlan: PaidStepPlanner.Plan = .free,
        generatedSubtitlesPlan: PaidStepPlanner.Plan = .free,
        platformSubtitlesPlan: PaidStepPlanner.Plan = .free,
        confirmPlan: PaidStepPlanner.Plan = .free
    ) {
        self.id = id
        self.libraryItemID = libraryItemID
        self.title = title
        self.link = link
        self.stage = stage
        self.isDeferredDraft = isDeferredDraft
        self.isPaused = isPaused
        self.phase = phase
        self.isConverting = isConverting
        self.isPreparingComponents = isPreparingComponents
        self.progress = progress
        self.remainingSeconds = remainingSeconds
        self.awaitingPaidConfirmation = awaitingPaidConfirmation
        self.awaitingSubtitleSourceChoice = awaitingSubtitleSourceChoice
        self.needsLogin = needsLogin
        self.hasComponentRepair = hasComponentRepair
        self.retryPlan = retryPlan
        self.generatedSubtitlesPlan = generatedSubtitlesPlan
        self.platformSubtitlesPlan = platformSubtitlesPlan
        self.confirmPlan = confirmPlan
    }

    /// Copies one queue task. `retrySettings` are the settings a retry would
    /// run with (the app refreshes the service setup before every retry).
    public init(
        item: PipelineRunner.PipelineItem,
        retrySettings: AppSettings,
        cloudRecognitionAvailable: Bool,
        hasComponentRepair: Bool
    ) {
        let stage: Stage
        switch item.stage {
        case .queued: stage = .queued
        case .cancelling: stage = .cancelling
        case .downloading: stage = .downloading
        case .translating: stage = .translating
        case .burning: stage = .burning
        case .done: stage = .done
        case .cancelled: stage = .cancelled
        case .failed(let reason): stage = .failed(reason)
        }
        let translates = item.chineseMode.requiresTranslation
        let picksSource = item.chineseMode != .off
            || item.request.primarySubtitleTrackID != nil
            || item.request.subtitleSourcePolicy == .cloudASR
        let cloud = cloudRecognitionAvailable
            || (retrySettings.cloudASREnabled && retrySettings.cloudASRConsentAccepted)
        func plan(translates: Bool, picksSource: Bool) -> PaidStepPlanner.Plan {
            PaidStepPlanner.plan(PaidStepPlanner.Input(
                settings: retrySettings, translates: translates, picksSubtitleSource: picksSource,
                policy: item.request.subtitleSourcePolicy, cloudRecognitionAvailable: cloud
            ))
        }
        self.init(
            id: item.id,
            libraryItemID: item.libraryItemID,
            title: item.title,
            link: item.request.url,
            stage: stage,
            isDeferredDraft: item.isDeferredDraft,
            isPaused: item.isPaused,
            phase: item.progressPhase,
            isConverting: item.isPostDownloadProcessing && item.postDownloadProcessingKind == .transcoding,
            isPreparingComponents: item.componentActivity != nil,
            progress: item.overallProgress,
            remainingSeconds: item.remainingSeconds,
            awaitingPaidConfirmation: item.awaitingPaidConfirmation != nil,
            awaitingSubtitleSourceChoice: item.awaitingSubtitleSourceChoice,
            needsLogin: item.needsLogin != nil,
            hasComponentRepair: hasComponentRepair,
            retryPlan: plan(translates: translates, picksSource: picksSource),
            // The run carries on from the files it has; translating with AI
            // pays like a retry does.
            generatedSubtitlesPlan: plan(translates: true, picksSource: picksSource),
            // The video's own subtitle is the translation; on-screen text and
            // glosses still ask the service.
            platformSubtitlesPlan: plan(translates: false, picksSource: false),
            confirmPlan: Self.confirmPlan(
                waitingFor: item.awaitingPaidConfirmation,
                retryPlan: plan(translates: translates, picksSource: picksSource),
                settings: retrySettings
            )
        )
    }
}

extension TaskFacts {
    /// The steps a yes to `stage` pays for, in run order: the waiting step
    /// and the paid steps the run reaches after it. The service is the one
    /// the settings name now; the phone shows it before the yes.
    static func confirmPlan(waitingFor stage: JobRecord.PaidStage?, retryPlan: PaidStepPlanner.Plan, settings: AppSettings) -> PaidStepPlanner.Plan {
        guard let stage else { return .free }
        let waiting: AddPreview.PaidStep = stage == .cloudRecognition ? .cloudRecognition : .translation
        var steps = retryPlan.steps
        if stage == .translation { steps.removeAll { $0 == .cloudRecognition } }
        if !steps.contains(waiting) { steps.insert(waiting, at: 0) }
        let service = PaidStepPlanner.service(for: steps, settings: settings)
        return PaidStepPlanner.Plan(steps: steps, service: service)
    }
}

/// Turns the app's tasks into what the phone shows. Pure: the rules about
/// which controls a task offers, and which of them would pay, are tested here.
public enum TaskMapper {
    public static func task(_ facts: TaskFacts) -> RemoteTask {
        let attention = attention(facts)
        let state = state(facts, attention: attention)
        let actions = actions(facts, attention: attention)
        var paid: Set<RemoteTask.Action> = []
        if actions.contains(.retry), facts.retryPlan.isPaid { paid.insert(.retry) }
        if actions.contains(.useGeneratedSubtitles), facts.generatedSubtitlesPlan.isPaid { paid.insert(.useGeneratedSubtitles) }
        if actions.contains(.usePlatformSubtitles), facts.platformSubtitlesPlan.isPaid { paid.insert(.usePlatformSubtitles) }
        var plans: [RemoteTask.PaidPlan] = []
        for (action, plan) in [(RemoteTask.Action.retry, facts.retryPlan), (.useGeneratedSubtitles, facts.generatedSubtitlesPlan), (.usePlatformSubtitles, facts.platformSubtitlesPlan)]
        where paid.contains(action) {
            plans.append(RemoteTask.PaidPlan(action: action, steps: plan.steps, service: plan.service))
        }
        if actions.contains(.confirmPaid), facts.confirmPlan.isPaid {
            plans.append(RemoteTask.PaidPlan(action: .confirmPaid, steps: facts.confirmPlan.steps, service: facts.confirmPlan.service))
        }
        let moving = state == .running
        return RemoteTask(
            id: HostTaskRef.queue(facts.id).id,
            itemID: facts.libraryItemID.uuidString,
            title: facts.title,
            site: facts.link.flatMap(SiteName.of),
            state: state,
            stage: stage(facts, attention: attention),
            progress: progress(facts, state: state),
            remainingSeconds: moving ? positive(facts.remainingSeconds) : nil,
            attention: attention,
            message: message(facts, attention: attention),
            actions: actions,
            paidActions: paid,
            paidPlans: plans
        )
    }

    /// A link the add queue holds. It becomes a queue task once it is read.
    /// A retry reads it again and starts the run it was added with, so a paid
    /// run needs the same explicit yes.
    public static func task(_ add: HostPendingAdd, retryPlan: PaidStepPlanner.Plan = .free) -> RemoteTask {
        let state: RemoteTask.State
        let stage: RemoteStage
        var message: String?
        var actions: Set<RemoteTask.Action> = [.remove]
        switch add.state {
        case .waiting:
            state = .queued
            stage = .queued
        case .preparing, .reading, .updatingComponents:
            state = .running
            stage = .preparing
        case .failed(let reason):
            state = .failed
            stage = .failed
            message = reason.isEmpty ? nil : reason
            actions.insert(.retry)
        }
        return RemoteTask(
            id: HostTaskRef.pendingAdd(add.id).id,
            title: add.title.flatMap { $0.isEmpty ? nil : $0 } ?? add.link,
            site: SiteName.of(add.link),
            state: state,
            stage: stage,
            message: message,
            actions: actions,
            paidActions: actions.contains(.retry) && retryPlan.isPaid ? [.retry] : [],
            paidPlans: actions.contains(.retry) && retryPlan.isPaid
                ? [RemoteTask.PaidPlan(action: .retry, steps: retryPlan.steps, service: retryPlan.service)] : []
        )
    }

    // MARK: Rules

    static func attention(_ facts: TaskFacts) -> RemoteTask.Attention? {
        guard case .failed = facts.stage else { return nil }
        if facts.awaitingPaidConfirmation { return .paidConfirmation }
        if facts.awaitingSubtitleSourceChoice { return .subtitleSource }
        if facts.needsLogin { return .login }
        if facts.hasComponentRepair { return .components }
        return nil
    }

    static func state(_ facts: TaskFacts, attention: RemoteTask.Attention?) -> RemoteTask.State {
        switch facts.stage {
        case .queued:
            if facts.isDeferredDraft { return .waiting }
            return facts.isPaused ? .paused : .queued
        case .downloading, .translating, .burning:
            return facts.isPaused ? .paused : .running
        // It is on its way out; the phone stops showing it.
        case .cancelling, .cancelled: return .cancelled
        case .done: return .done
        case .failed: return attention == nil ? .failed : .waiting
        }
    }

    static func stage(_ facts: TaskFacts, attention: RemoteTask.Attention?) -> RemoteStage {
        switch facts.stage {
        case .queued: return facts.isPaused ? .paused : .queued
        case .cancelling, .cancelled: return .cancelled
        case .done: return .done
        case .failed: return attention == nil ? .failed : .needsAttention
        case .downloading, .translating, .burning:
            if facts.isPaused { return .paused }
            if let phase = facts.phase { return stage(of: phase) }
            if facts.isPreparingComponents { return .preparing }
            if facts.isConverting { return .converting }
            switch facts.stage {
            case .translating: return .translating
            case .burning: return .burning
            default: return .downloading
            }
        }
    }

    static func stage(of phase: QueueProgressPhase) -> RemoteStage {
        switch phase {
        case .modelDownload: return .preparing
        case .download: return .downloading
        case .audioExtract, .speechRecognition, .subtitleSegment: return .recognizing
        case .transcode: return .converting
        case .translate, .glosses: return .translating
        case .screenText: return .screenText
        case .burn: return .burning
        }
    }

    /// What the phone may do. Only controls that work for the task's state
    /// are offered; a task that waits for a paid step never offers resume or
    /// retry, only its own confirmation.
    static func actions(_ facts: TaskFacts, attention: RemoteTask.Attention?) -> Set<RemoteTask.Action> {
        switch attention {
        case .paidConfirmation?: return [.confirmPaid, .remove]
        case .subtitleSource?: return [.usePlatformSubtitles, .useGeneratedSubtitles, .remove]
        // Signing in happens on the Mac, and the Mac retries the task by
        // itself once it has; from the phone it can only be removed.
        case .login?: return [.remove]
        // The retry repairs the components first.
        case .components?: return [.retry, .remove]
        case nil: break
        }
        switch facts.stage {
        case .queued:
            if facts.isDeferredDraft { return [.cancel] }
            return facts.isPaused ? [.resume, .cancel] : [.pause, .cancel]
        case .downloading, .translating, .burning:
            return facts.isPaused ? [.resume, .cancel] : [.pause, .cancel]
        case .failed, .cancelled: return [.retry, .remove]
        case .cancelling, .done: return []
        }
    }

    static func message(_ facts: TaskFacts, attention: RemoteTask.Attention?) -> String? {
        switch attention {
        case .paidConfirmation?: return "下一步可能产生费用，确认后才会继续"
        case .subtitleSource?: return "视频自带了字幕，用它还是用 AI 翻译？"
        case .login?: return "要先在 Mac 上登录这个网站"
        case .components?, nil: break
        }
        if case .failed(let reason) = facts.stage {
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if facts.stage == .queued, facts.isDeferredDraft { return "等你在 Mac 上开始" }
        return nil
    }

    static func progress(_ facts: TaskFacts, state: RemoteTask.State) -> Double? {
        switch state {
        case .done: return 1
        case .running, .paused, .queued:
            guard let value = facts.progress, value.isFinite else { return nil }
            return min(max(value, 0), 1)
        case .waiting, .failed, .cancelled: return nil
        }
    }

    private static func positive(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }
}

/// What the phone does with a control, decided again on the main actor right
/// before the app runs it. The request handler checks the same rules a hop
/// earlier; the task may have changed in between.
public enum ControlGate {
    public static func decide(_ request: ControlRequest, task: RemoteTask) -> Result<HostQueueAction, RemoteFailure> {
        if task.attention == .paidConfirmation, request.action == .resume || request.action == .retry {
            return .failure(RemoteFailure(.needsPaidConfirmation, "这一步可能产生费用，请用“确认继续”"))
        }
        if request.action == .confirmPaid, task.attention != .paidConfirmation {
            return .failure(RemoteFailure(.refused, "这个任务现在不需要确认费用"))
        }
        guard task.actions.contains(request.action) else {
            return .failure(RemoteFailure(.refused, "这个任务现在不能这样操作"))
        }
        if task.paidActions.contains(request.action), request.action != .confirmPaid {
            guard request.paidStepsConfirmed else {
                return .failure(RemoteFailure(.needsPaidConfirmation, "这一步可能产生费用，需要在手机上单独确认"))
            }
            // The phone said yes to what it was shown; a plan that grew or
            // changed hands since needs a new yes.
            if let plan = task.paidPlan(for: request.action), !request.covers(plan) {
                return .failure(RemoteFailure(.needsPaidConfirmation, "会产生费用的步骤变了，请在手机上重新确认"))
            }
        }
        // `confirmPaid` is the yes itself, but to the plan the phone showed.
        if request.action == .confirmPaid, let plan = task.paidPlan(for: .confirmPaid), !request.covers(plan) {
            return .failure(RemoteFailure(.needsPaidConfirmation, "会产生费用的步骤变了，请在手机上重新确认"))
        }
        switch request.action {
        case .pause: return .success(.pause)
        case .resume: return .success(.resume)
        case .cancel: return .success(.cancel)
        case .remove: return .success(.remove)
        case .retry: return .success(task.attention == .components ? .retryRepairingComponents : .retry)
        case .confirmPaid: return .success(.confirmPaid)
        case .usePlatformSubtitles: return .success(.usePlatformSubtitles)
        case .useGeneratedSubtitles: return .success(.useGeneratedSubtitles)
        }
    }
}

/// "YouTube", "Bilibili", or the site as people say it ("vimeo.com").
public enum SiteName {
    public static func of(_ link: String) -> String? {
        let host = LinkFailureClassifier.displayHost(for: link)
        guard !host.isEmpty, host.contains(".") else { return nil }
        if host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com") { return "YouTube" }
        if host == "b23.tv" || host == "bilibili.com" || host.hasSuffix(".bilibili.com") { return "Bilibili" }
        return host
    }
}
