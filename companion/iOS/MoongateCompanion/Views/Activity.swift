import MoongateRemoteCore
import SwiftUI

private let taskFeedInterrupted = "任务同步中断"

/// Phone and Mac tasks share the activity button in the home toolbar.
struct ActivityView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let onAdd: () -> Void
    @State private var showedLocal = false
    @State private var waitingOnLocalFinish = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var compact: Bool {
        !typeSize.isAccessibilitySize && !presentation.mac.showsNotice && !presentation.hasMacRows &&
            !model.videoImport.stopped &&
            ([model.saver.isCopying, model.showsSpeechRow, model.videoImport.visible].filter { $0 }.count == 1 ||
             showedLocal && !model.saver.isCopying && !model.videoImport.visible)
    }
    @State private var copyShown: ItemAction?

    private var macQueue: PhoneTaskPanelPresentation.MacQueue {
        guard model.pairing != nil else { return .noPair }
        switch model.link {
        case .unpaired: return .unavailable
        case .connecting: return .connecting
        case .offline: return .offline
        case .online:
            switch model.taskFeed {
            case .unavailable: return .unavailable
            case .syncing: return .syncing
            case .needsReconnect: return .needsReconnect
            case .current: return .current
            }
        }
    }

    private var presentation: PhoneTaskPanelPresentation {
        PhoneTaskPanelPresentation(mac: macQueue,
                                   hasLocalWork: SpeechJobs.shared.visible || model.saver.isCopying || model.videoImport.visible,
                                   hasMacRows: !model.openTasks.isEmpty)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("任务")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .close) { dismiss() }
                    }
                }
        }
        .presentationDetents(compact ? [.height(224), .large] : [.medium, .large])
        .presentationDragIndicator(.visible)
        // The system's Liquid Glass sheet: no painted ground over it.
        .itemActionSheet($copyShown)
        .onChange(of: presentation, initial: true) { _, state in
            if state.hasLocalWork {
                showedLocal = true
                waitingOnLocalFinish = true
            } else if waitingOnLocalFinish {
                switch state.afterLocalWork {
                case .waitForConfirmation: break
                case .stayOpen:
                    // The Mac confirmed work worth showing; later Mac-only
                    // completion is not the local task's auto-dismiss.
                    waitingOnLocalFinish = false
                case .dismiss:
                    waitingOnLocalFinish = false
                    dismiss()
                }
            }
        }
        .onDisappear {
            if !SpeechJobs.shared.failed { SpeechJobs.shared.dismissResult() }
            if !model.videoImport.occupied, !model.videoImport.stopped { model.clearImport() }
        }
    }

    @ViewBuilder private var content: some View {
        let tasks = ordered
        let copying = model.saver.isCopying
        let speech = model.showsSpeechRow
        let importing = model.videoImport.visible
        let mac = presentation.mac
        if !tasks.isEmpty || copying || speech || importing || mac == .syncing || mac == .needsReconnect {
            List {
                if mac.showsNotice {
                    Section { macStatus(mac) }
                }
                if speech || copying || importing {
                    Section {
                        if importing { ImportRow() }
                        if speech { SpeechJobRow() }
                        if copying {
                            CopyRow { if let id = model.saver.itemID { copyShown = .save(itemID: id) } }
                        }
                    }
                }
                if !tasks.isEmpty {
                    Section {
                        ForEach(tasks) { TaskRow(task: $0) }
                    }
                }
            }
            .animation(reduceMotion ? nil : .default, value: tasks.map(\.id))
            // The sheet's glass shows round the rows.
            .scrollContentBackground(.hidden)
        } else if mac.showsNotice {
            if mac == .offline {
                ContentUnavailableView {
                    Label(model.offlineTitle, systemImage: "laptopcomputer.slash")
                } actions: {
                    if model.canRetry {
                        Button("重试") { model.connect() }
                            .buttonStyle(ActionCapsuleStyle(kind: .plain))
                            // Clear of the title, which it sat right under.
                            .padding(.top, 8)
                    }
                }
            } else if mac == .unavailable {
                ContentUnavailableView("暂时无法获取 Mac 任务", systemImage: "laptopcomputer.slash")
            } else {
                macStatus(mac)
            }
        } else if showedLocal || mac == .noPair {
            ContentUnavailableView("暂无任务", systemImage: "checkmark.circle")
        } else {
            ContentUnavailableView {
                Label("都处理完了", systemImage: "checkmark.circle")
            } actions: {
                if model.can(.add) {
                    Button("添加视频", systemImage: "plus") {
                        onAdd()
                        dismiss()
                    }
                        .buttonStyle(ActionCapsuleStyle(kind: .plain))
                        .padding(.top, 8)
                }
            }
        }
    }

    @ViewBuilder private func macStatus(_ mac: PhoneTaskPanelPresentation.MacQueue) -> some View {
        switch mac {
        case .noPair, .current: EmptyView()
        case .connecting: ProgressView("正在连接 Mac")
        case .syncing: ProgressView("正在同步任务")
        case .needsReconnect:
            Label(taskFeedInterrupted, systemImage: "laptopcomputer.slash")
            Button("重新连接 Mac") { model.reconnectTaskFeed() }
        case .offline:
            Label(model.offlineTitle, systemImage: "laptopcomputer.slash")
            if model.canRetry { Button("重试") { model.connect() } }
        case .unavailable:
            Label("暂时无法获取 Mac 任务", systemImage: "laptopcomputer.slash")
        }
    }

    /// Videos that need the person first, then running ones, otherwise in
    /// the Mac's order.
    private var ordered: [RemoteTask] {
        func rank(_ task: RemoteTask) -> Int {
            if TaskWording.needsPerson(task) { return 0 }
            return task.state == .running ? 1 : 2
        }
        return model.openTasks.enumerated()
            .sorted { a, b in
                let ra = rank(a.element), rb = rank(b.element)
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
    }
}

/// One video per row: what it is and how far along on the left; on the
/// right a ring that shows how far it has got and is the one control used
/// often (pause, continue), as the App Store's download button. Cancel is in
/// the swipe and the long press, because it is rare and loses what was
/// downloaded.
private struct TaskRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize
    let task: RemoteTask
    @State private var request: RemoteTask.Action?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    // At the largest sizes the words need the width more
                    // than the picture does.
                    if !typeSize.isAccessibilitySize {
                        TaskThumbnail(task: task, width: 96, radius: 8)
                    } else {
                        Image(systemName:"laptopcomputer").accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(task.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                        Text(TaskWording.statusLine(task))
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(TaskWording.tone(task))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue("Mac")
                ringButton
            }
            TaskControls(task: task, showsTransport: false)
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // No destructive role: that would take the row away before the
            // person has answered "取消这个视频？".
            if let stop {
                Button(stop.title, systemImage: stop.symbol) { request = stop.action }
                    .tint(.red)
            }
        }
        .contextMenu {
            TaskTransportButtons(task: task, request: $request)
            if let stop, stop.action == .remove {
                Button(stop.title, systemImage: stop.symbol, role: .destructive) { request = .remove }
            }
        }
        .taskActionConfirmations(task: task, request: $request)
    }

    private func has(_ action: RemoteTask.Action) -> Bool { task.actions.contains(action) }

    /// Only for a task that is just moving or waiting: anything that needs
    /// the person has its own buttons under the row.
    private var quiet: Bool { task.attention == nil && task.state != .failed }

    /// Pause while it runs, continue while it is paused; retry for a task
    /// that waits and offers nothing else.
    private var rowAction: (action: RemoteTask.Action, symbol: String, title: String)? {
        guard model.can(.control), quiet else { return nil }
        if has(.pause) { return (.pause, "pause.fill", "暂停") }
        if has(.resume) { return (.resume, "play.fill", "继续处理") }
        if has(.retry) { return (.retry, "arrow.clockwise", "重试") }
        return nil
    }

    /// The ring, holding the row's one action when there is one; 44 pt to
    /// tap either way, so rows line up.
    @ViewBuilder private var ringButton: some View {
        if let rowAction {
            Button { request = rowAction.action } label: {
                ProgressRing(task: task, size: 30, action: rowAction.symbol)
                    .frame(width: ControlMetrics.height, height: ControlMetrics.height)
                    .contentShape(.rect)
            }
            .buttonStyle(RingButtonStyle())
            .accessibilityLabel(rowAction.title)
        } else {
            ProgressRing(task: task, size: 30)
                .frame(width: ControlMetrics.height, height: ControlMetrics.height)
        }
    }

    /// Cancel, or remove for a quiet task that cannot be cancelled (a
    /// failed or stuck one shows remove under the row already).
    private var stop: (action: RemoteTask.Action, symbol: String, title: String)? {
        guard model.can(.control) else { return nil }
        if has(.cancel) { return (.cancel, "xmark", "取消处理") }
        if quiet, has(.remove) { return (.remove, "trash", "移除") }
        return nil
    }
}

/// The ring button sinks a little under the finger, like a card.
private struct RingButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: - Controls

/// The controls one task offers now, laid out compactly; used by the task
/// list and the detail page. Only actions in `task.actions` appear. Payment
/// is never approved by continue or retry: only a button that says 确认付费
/// sends that yes.
///
/// `showsTransport: false` leaves out pause, continue and cancel (a host
/// puts them in a menu with `TaskTransportButtons`) and keeps only the part
/// that needs the person. `prominent: true` makes that part's main action
/// the screen's primary button.
struct TaskControls: View {
    @Environment(AppModel.self) private var model
    let task: RemoteTask
    var showsTransport: Bool = true
    var prominent: Bool = false

    @State private var request: RemoteTask.Action?
    @State private var sending: RemoteTask.Action?
    @State private var failure: String?

    var body: some View {
        if hasContent {
            VStack(alignment: .leading, spacing: 10) {
                switch task.attention {
                case .paidConfirmation?: paidBlock
                case .subtitleSource?: subtitleBlock
                case .login?: loginBlock
                case .components?: componentsBlock
                case nil:
                    if task.state == .failed {
                        failedBlock
                    } else if showsTransport {
                        transportButtons
                    } else if task.state == .waiting {
                        // Why it waits, even where the transport lives in a menu.
                        messageLine
                    }
                }
                if let failure {
                    Text(failure)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(TaskActionHandling(task: task, request: $request, sending: $sending, failure: $failure, alertsFailure: false))
            .onChange(of: task.state) { failure = nil }
            .onChange(of: task.attention) { failure = nil }
        }
    }

    private var canControl: Bool { model.can(.control) }
    private func has(_ action: RemoteTask.Action) -> Bool { task.actions.contains(action) }

    private var hasContent: Bool {
        if task.attention != nil || failure != nil { return true }
        if task.state == .failed {
            return task.message != nil || (canControl && (has(.retry) || has(.remove)))
        }
        if task.state == .waiting && task.message != nil { return true }
        return showsTransport && canControl && !task.actions.isEmpty
    }

    // MARK: Blocks

    private var paidBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Read once: the line and the button carry the same plan, so the
            // yes covers exactly what was on screen.
            let shown = TaskActionHandling.plan(for: .confirmPaid, of: task, in: model)
            if let plan = shown {
                // Under the heading's words, not under its icon.
                notice("下一步可能产生费用，确认后继续", systemImage: "exclamationmark.circle.fill",
                       detail: RemoteWording.paidSummary(steps: plan.steps, service: plan.service))
            } else {
                notice("下一步可能产生费用，确认后继续", systemImage: "exclamationmark.circle.fill")
                messageLine
            }
            if canControl {
                HStack(spacing: 10) {
                    // Resume and retry are never offered here: the Mac would
                    // take them as a yes to pay. Without a plan to show there
                    // is no yes either: it has to name what it pays for.
                    if has(.confirmPaid), shown != nil { textButton(.confirmPaid, "确认继续", main: true, paying: shown) }
                    stopButton
                }
                if has(.confirmPaid), shown == nil { onMacLine }
            } else {
                onMacLine
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: .rect(cornerRadius: Theme.cardRadius))
    }

    private var subtitleBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            notice(task.message ?? "视频自带了字幕，用它还是用 AI 翻译？", systemImage: "captions.bubble")
            if canControl {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { subtitleChoices }
                    VStack(alignment: .leading, spacing: 10) { subtitleChoices }
                }
            } else {
                onMacLine
            }
        }
    }

    @ViewBuilder private var subtitleChoices: some View {
        if has(.usePlatformSubtitles) { textButton(.usePlatformSubtitles, "用视频自带的字幕") }
        if has(.useGeneratedSubtitles) { textButton(.useGeneratedSubtitles, "用 AI 翻译") }
        stopButton
    }

    private var loginBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            notice("需要在 Mac 上登录这个网站后再试", systemImage: "person.crop.circle.badge.exclamationmark")
            if canControl {
                HStack(spacing: 10) {
                    if has(.retry) { textButton(.retry, "重试", main: true) }
                    stopButton
                }
            }
        }
    }

    private var componentsBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            notice("Mac 上的组件需要修复", systemImage: "wrench.and.screwdriver")
            if canControl {
                HStack(spacing: 10) {
                    if has(.retry) { textButton(.retry, "修复并重试", main: true) }
                    stopButton
                }
            } else {
                onMacLine
            }
        }
    }

    private var failedBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            messageLine
            if canControl {
                HStack(spacing: 10) {
                    if has(.retry) { textButton(.retry, "重试", main: true) }
                    if has(.remove) { textButton(.remove, "移除", role: .destructive) }
                }
            }
        }
    }

    @ViewBuilder private var transportButtons: some View {
        if task.state == .waiting { messageLine }
        if canControl {
            HStack(spacing: 12) {
                if has(.pause) { iconButton(.pause, "pause.fill", "暂停") }
                if has(.resume) { iconButton(.resume, "play.fill", "继续") }
                if has(.retry) { textButton(.retry, "重试") }
                if has(.cancel) {
                    iconButton(.cancel, "xmark", "取消")
                } else if has(.remove) {
                    textButton(.remove, "移除", role: .destructive)
                }
            }
        }
    }

    /// Cancel when the task can be cancelled, else remove. Without the
    /// transport, cancel lives in the host's menu.
    @ViewBuilder private var stopButton: some View {
        if has(.cancel) {
            if showsTransport { textButton(.cancel, "取消") }
        } else if has(.remove) {
            textButton(.remove, "移除", role: .destructive)
        }
    }

    @ViewBuilder private var messageLine: some View {
        if let message = task.message {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
    }

    private var onMacLine: some View {
        Text("请在 Mac 上处理")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private func notice(_ text: String, systemImage: String, detail: String? = nil) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(text).font(.subheadline.weight(.semibold))
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: systemImage).foregroundStyle(.orange)
        }
    }

    // MARK: Buttons

    /// `main` marks the block's one way forward; it becomes the white button
    /// when the host asks for `prominent`. `paying` is the plan shown beside
    /// a 确认付费 button; it is what the button sends.
    private func textButton(_ action: RemoteTask.Action, _ title: String, main: Bool = false,
                            role: ButtonRole? = nil, paying: RemoteTask.PaidPlan? = nil) -> some View {
        Button(role: role) {
            if action == .confirmPaid { confirmPaid(paying) } else { tap(action) }
        } label: {
            ZStack {
                Text(title).opacity(sending == action ? 0 : 1)
                if sending == action { ProgressView() }
            }
        }
        // Full size where the block is the page's main control (the
        // details), smaller inside a list row.
        .buttonStyle(ActionCapsuleStyle(kind: main && prominent ? .prominent : (role == .destructive ? .destructive : .plain), compact: !prominent))
        .disabled(sending != nil)
    }

    private func iconButton(_ action: RemoteTask.Action, _ symbol: String, _ title: String) -> some View {
        Button { tap(action) } label: {
            ZStack {
                Image(systemName: symbol).opacity(sending == action ? 0 : 1)
                if sending == action { ProgressView() }
            }
        }
        .buttonStyle(GlassCircleStyle())
        .tint(.primary)
        .disabled(sending != nil)
        .accessibilityLabel(title)
    }

    private func tap(_ action: RemoteTask.Action) {
        request = action
    }

    /// The button itself says 确认付费 right under what it pays for: that is
    /// the explicit yes, so it sends that plan without a second ask.
    private func confirmPaid(_ plan: RemoteTask.PaidPlan?) {
        guard sending == nil else { return }
        sending = .confirmPaid
        failure = nil
        let task = self.task
        Task {
            defer { sending = nil }
            if case let .failed(message) = await TaskActionHandling.perform(.confirmPaid, task: task, plan: plan, model: model) {
                failure = message
            }
        }
    }
}

/// Pause, continue and cancel as plain buttons, for a Menu, a contextMenu
/// or swipe actions. Only what `task.actions` offers appears. Tapping one
/// sets `request`; the host's `taskActionConfirmations(task:request:)`
/// asks and sends.
struct TaskTransportButtons: View {
    @Environment(AppModel.self) private var model
    let task: RemoteTask
    @Binding var request: RemoteTask.Action?

    var body: some View {
        if model.can(.control) {
            if task.actions.contains(.pause) {
                Button("暂停", systemImage: "pause") { request = .pause }
            }
            if task.actions.contains(.resume) {
                Button("继续处理", systemImage: "play") { request = .resume }
            }
            if task.actions.contains(.cancel) {
                Button("取消处理", systemImage: "xmark", role: .destructive) { request = .cancel }
            }
        }
    }
}

extension View {
    /// Answers a task action set in `request`: cancel asks "取消这个视频？",
    /// anything that costs money asks 确认付费 / 不付费, the rest is sent
    /// straight away. A failure shows in an alert.
    func taskActionConfirmations(task: RemoteTask, request: Binding<RemoteTask.Action?>) -> some View {
        modifier(TaskActionConfirmations(task: task, request: request))
    }
}

/// Holds the sending state for a host that has no row of buttons to show
/// it in.
private struct TaskActionConfirmations: ViewModifier {
    let task: RemoteTask
    @Binding var request: RemoteTask.Action?
    @State private var sending: RemoteTask.Action?
    @State private var failure: String?

    func body(content: Content) -> some View {
        content.modifier(TaskActionHandling(task: task, request: $request, sending: $sending, failure: $failure, alertsFailure: true))
    }
}

/// The one place that decides how a task action is asked for and sent.
/// Continue and retry are never taken as a yes to pay: an action that
/// costs money goes out only from the 确认付费 button, with the plan the
/// person saw.
private struct TaskActionHandling: ViewModifier {
    @Environment(AppModel.self) private var model
    let task: RemoteTask
    @Binding var request: RemoteTask.Action?
    @Binding var sending: RemoteTask.Action?
    @Binding var failure: String?
    let alertsFailure: Bool

    /// A paid action waiting for its yes in the dialog, with the plan the
    /// dialog shows. The yes sends exactly that plan; if the Mac now wants
    /// more, it refuses and the dialog asks again with the new one.
    @State private var paidQuestion: PaidQuestion?

    private struct PaidQuestion {
        let action: RemoteTask.Action
        let plan: RemoteTask.PaidPlan?
    }
    @State private var askingCancel = false

    func body(content: Content) -> some View {
        content
            .onChange(of: request) { _, action in
                guard let action else { return }
                request = nil
                handle(action)
            }
            .confirmationDialog(paidTitle, isPresented: askingPaid, titleVisibility: .visible, presenting: paidQuestion) { question in
                Button("确认继续") { send(question.action, confirming: question.plan) }
                Button("先不用", role: .cancel) {}
            } message: { question in
                Text(question.plan.map { RemoteWording.paidSummary(steps: $0.steps, service: $0.service) }
                     ?? "确认后 Mac 才会继续处理这个视频。")
            }
            .confirmationDialog("取消处理这个视频？", isPresented: $askingCancel, titleVisibility: .visible) {
                Button("取消处理", role: .destructive) { send(.cancel) }
                Button("继续处理", role: .cancel) {}
            } message: {
                Text("之后可以重新处理")
            }
            .alert(failure ?? "", isPresented: alertShown) {
                Button("好", role: .cancel) {}
            }
    }

    private func handle(_ action: RemoteTask.Action) {
        let current = Self.current(task, in: model)
        if action == .cancel {
            askingCancel = true
        } else if action == .confirmPaid || current.paidActions.contains(action) {
            ask(action)
        } else {
            send(action)
        }
    }

    private func send(_ action: RemoteTask.Action, confirming plan: RemoteTask.PaidPlan? = nil) {
        guard sending == nil else { return }
        sending = action
        failure = nil
        let task = self.task
        Task {
            defer { sending = nil }
            switch await Self.perform(action, task: task, plan: plan, model: model) {
            case .sent: break
            case .askPaid: ask(action)
            case let .failed(message): failure = message
            }
        }
    }

    /// Asks with what the action pays for now.
    private func ask(_ action: RemoteTask.Action) {
        paidQuestion = PaidQuestion(action: action, plan: Self.plan(for: action, of: task, in: model))
    }

    enum Outcome { case sent, askPaid, failed(String) }

    /// Sends one action. When the Mac refuses because it now costs money,
    /// or more than the person saw, the answer is to ask again with what it
    /// costs now, unless the task's own 确认付费 block is showing.
    static func perform(_ action: RemoteTask.Action, task: RemoteTask, plan: RemoteTask.PaidPlan?, model: AppModel) async -> Outcome {
        do {
            try await model.control(task, action, confirming: plan)
            return .sent
        } catch let refusal as RemoteFailure where refusal.code == .needsPaidConfirmation && action != .confirmPaid {
            if current(task, in: model).attention == .paidConfirmation { return .failed(refusal.message) }
            return .askPaid
        } catch {
            return .failed(AppModel.describe(error))
        }
    }

    /// The newest copy of the task.
    static func current(_ task: RemoteTask, in model: AppModel) -> RemoteTask {
        model.tasks.first { $0.id == task.id } ?? task
    }

    /// What the action pays for, from the newest copy of the task.
    static func plan(for action: RemoteTask.Action, of task: RemoteTask, in model: AppModel) -> RemoteTask.PaidPlan? {
        current(task, in: model).paidPlan(for: action)
    }

    private var askingPaid: Binding<Bool> {
        Binding(get: { paidQuestion != nil }, set: { if !$0 { paidQuestion = nil } })
    }

    private var alertShown: Binding<Bool> {
        Binding(get: { alertsFailure && failure != nil }, set: { if !$0 { failure = nil } })
    }

    private var paidTitle: String {
        guard let action = paidQuestion?.action else { return "这一步可能产生费用" }
        return "“\(Self.name(action))”可能产生费用"
    }

    private static func name(_ action: RemoteTask.Action) -> String {
        switch action {
        case .pause: return "暂停"
        case .resume: return "继续"
        case .cancel: return "取消"
        case .retry: return "重试"
        case .confirmPaid: return "确认继续"
        case .usePlatformSubtitles: return "用视频自带的字幕"
        case .useGeneratedSubtitles: return "用 AI 翻译"
        case .remove: return "移除"
        }
    }
}

// MARK: - Task bar

extension View {
    /// The bar above the tab bar: the video put away with 收起, playing on.
    /// Only while there is one. iOS 26.0 cannot hide an idle accessory, so
    /// the bar shows from 26.1 (before that 收起 stops the video).
    func nowPlayingAccessory() -> some View {
        modifier(NowPlayingAccessory())
    }
}

private struct NowPlayingAccessory: ViewModifier {
    @State private var presenter = PlayerPresenter.shared

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: presenter.inBar != nil) {
                if let video = presenter.inBar {
                    NowPlayingBar(controller: video)
                }
            }
        } else {
            content
        }
    }
}

/// The Mac's work in progress, in the toolbar: a ring for the task that
/// matters most (orange or red with "!" when it needs the person); tap for
/// the full list.
struct ActivityButton: View {
    @Environment(AppModel.self) private var model
    let task: RemoteTask?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            // A Mac task that needs the person comes first; otherwise a copy
            // to this phone shows, arrow and all.
            if model.taskFeed == .needsReconnect || model.videoImport.stopped {
                Image(systemName: "exclamationmark.circle")
            } else if let task, TaskWording.needsPerson(task) || !model.saver.isCopying {
                ProgressRing(task: task, size: 20)
            } else if model.saver.isCopying {
                CopyRing(fraction: model.saver.fraction ?? 0, size: 20)
            } else if model.videoImport.busy {
                CopyRing(fraction: model.videoImport.fraction ?? 0, size: 20, action: "arrow.up")
            } else if SpeechJobs.shared.busy {
                if let fraction = SpeechJobs.shared.fraction {
                    CopyRing(fraction: fraction, size: 20, action: SpeechJobs.shared.icon)
                } else {
                    Image(systemName: "waveform")
                }
            } else {
                Image(systemName: SpeechJobs.shared.failed ? "exclamationmark.circle" : "checkmark.circle")
            }
        }
        .accessibilityLabel("任务")
        .accessibilityValue(model.taskFeed == .needsReconnect ? taskFeedInterrupted : status)
    }

    /// "存到手机 45% · 3 个视频 · 下载中 45%".
    private var status: String {
        var parts: [String] = []
        if model.videoImport.visible { parts.append(model.videoImport.title + " · " + model.videoImport.statusLine) }
        if model.showsSpeechRow { parts.append(SpeechJobs.shared.title + " · " + SpeechJobs.shared.status) }
        if model.saver.isCopying { parts.append("存至本机 \(Int((model.saver.fraction ?? 0) * 100))%") }
        if let task {
            let count = model.openTasks.count
            let words = TaskWording.status(task)
            parts.append(count > 1 ? "\(count) 个视频 · \(words)" : words)
        }
        return parts.joined(separator: " · ")
    }
}

/// A copy to this phone: the ring of the Mac's work with an arrow down in
/// it, so the two are never mistaken.
struct CopyRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    let fraction: Double
    var size: CGFloat = 22
    /// The row's stop button puts its symbol in the middle.
    var action: String? = nil

    var body: some View {
        let line = max(2, size / 10)
        ZStack {
            Circle().stroke(Color.primary.opacity(contrast == .increased ? 0.3 : 0.12), lineWidth: line)
            Circle()
                .trim(from: 0, to: min(max(fraction, 0), 1))
                .stroke(Color.primary, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: action ?? "arrow.down")
                .font(.system(size: size * 0.36, weight: .bold))
                .foregroundStyle(Color.primary)
        }
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: fraction)
        .accessibilityHidden(true)
    }
}

private struct SpeechJobRow: View {
    @Environment(AppModel.self) private var model
    private var jobs: SpeechJobs { .shared }

    var body: some View {
        HStack(spacing: 12) {
            if jobs.itemID == nil {
                Image(systemName: "waveform").frame(width: 52, height: 44)
                    .background(.quaternary, in: .rect(cornerRadius: 8))
                    .overlay(alignment: .bottomTrailing) { TaskDeviceMark(device: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone", small: true) }
            }
            TransferLabel(title: jobs.title, status: jobs.status, itemID: jobs.itemID)
                .accessibilityValue("本机")
            if jobs.busy {
                StopTransfer(fraction: jobs.fraction, label: jobs.downloading == nil ? "停止转写" : "停止下载") {
                    jobs.cancel()
                }
            } else if jobs.canRetry {
                Button("重试", systemImage: "arrow.clockwise") { jobs.retry(in: model.downloads) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(width: ControlMetrics.height, height: ControlMetrics.height)
            } else {
                Image(systemName: jobs.failed ? "exclamationmark.circle" : "checkmark.circle")
                    .font(.title2).foregroundStyle(.secondary)
                    .frame(width: ControlMetrics.height)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .swipeActions {
            if !jobs.busy {
                Button("清除", systemImage: "xmark") { jobs.dismissResult() }
            }
        }
    }
}

struct TransferLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: String
    let status: String
    let itemID: String?

    var body: some View {
        HStack(spacing: 12) {
            if typeSize.isAccessibilitySize && itemID != nil {
                Image(systemName:UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone").accessibilityHidden(true)
            } else if let itemID, let item = model.item(itemID) {
                Color.clear
                    .aspectRatio(Theme.cardAspect, contentMode: .fit)
                    .frame(width: 96)
                    .overlay { CoverImage(item: item, points: 96) }
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay(alignment: .bottomTrailing) { TaskDeviceMark(device: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone") }
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                Text(status).font(.footnote).monospacedDigit().foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

struct StopTransfer: View {
    let fraction: Double?
    let label: String
    var size: CGFloat = 30
    let stop: () -> Void

    var body: some View {
        Button(action: stop) {
            CopyRing(fraction: fraction ?? 1, size: size, action: "stop.fill")
                .frame(width: ControlMetrics.height, height: ControlMetrics.height)
                .contentShape(.rect)
        }
        .buttonStyle(RingButtonStyle())
        .accessibilityLabel(label)
        .accessibilityValue(fraction.map { $0.formatted(.percent) } ?? "")
    }
}

/// The copy to this phone as a row of 正在进行: what, how far, how fast;
/// the ring stops it. Tapping the row opens its sheet.
private struct CopyRow: View {
    @Environment(AppModel.self) private var model
    let open: () -> Void

    var body: some View {
        let saver = model.saver
        HStack(alignment: .center, spacing: 12) {
            Button(action: open) {
                TransferLabel(title: saver.title, status: line, itemID: saver.itemID)
                    .accessibilityValue("本机")
            }.buttonStyle(.plain)
            StopTransfer(fraction: saver.fraction ?? 0, label: "停止拷贝") { saver.discard() }
        }
        .padding(.vertical, 4)
    }

    /// "36 MB / 1.28 GB · 2.3 MB/s · 约 10 分钟".
    private var line: String {
        guard case let .saving(received, size) = model.saver.state else { return "正在准备" }
        let pace = model.saver.pace(received: received, size: size)
        let done = "\(received.formatted(.byteCount(style: .file))) / \(size.formatted(.byteCount(style: .file)))"
        return pace.isEmpty ? done : "\(done) · \(pace)"
    }
}

/// A small determinate ring in white on a faint track; orange with "!" when
/// the task waits for the person, red with "!" when it failed, so the state
/// never rests on colour alone. `action` puts the row button's symbol in the
/// middle (pause, continue, retry).
struct ProgressRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    let task: RemoteTask
    var size: CGFloat = 22
    var action: String? = nil

    var body: some View {
        let tint = TaskWording.ringColor(task)
        let line = max(2, size / 10)
        ZStack {
            if task.progress == nil, TaskWording.isMoving(task), action == nil {
                ProgressView()
                    .controlSize(.small)
                    .tint(.primary)
            } else {
                // Faint, so the share done stands out from it: a brighter
                // track at this size read as a ring nearly full.
                Circle().stroke(Color.primary.opacity(contrast == .increased ? 0.3 : 0.12), lineWidth: line)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if let glyph = action ?? stateGlyph {
                    Image(systemName: glyph)
                        .font(.system(size: size * 0.36, weight: .bold))
                        .foregroundStyle(action == nil ? tint : Color.primary)
                }
            }
        }
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: fraction)
        .accessibilityHidden(true)
    }

    private var fraction: Double { min(max(task.progress ?? 0, 0), 1) }

    /// Inside the ring when there is no button symbol: it needs the person,
    /// or it is paused.
    private var stateGlyph: String? {
        if TaskWording.needsPerson(task) { return "exclamationmark" }
        if task.state == .paused { return "pause.fill" }
        return nil
    }
}

// MARK: - Shared pieces

/// The video's cover when the library has it, else a quiet glyph. 16:9 and
/// never cropped; the picture never sizes the frame.
private struct TaskThumbnail: View {
    @Environment(AppModel.self) private var model
    let task: RemoteTask
    let width: CGFloat
    let radius: CGFloat

    var body: some View {
        Color.clear
            .aspectRatio(Theme.cardAspect, contentMode: .fit)
            .frame(width: width)
            .overlay {
                if let id = task.itemID, let item = model.item(id) {
                    CoverImage(item: item, points: width)
                } else {
                    Rectangle()
                        .fill(.fill.tertiary)
                        .overlay {
                            Image(systemName: task.site == nil ? "link" : "film")
                                .font(.system(size: width * 0.22))
                                .foregroundStyle(.tertiary)
                        }
                }
            }
            .clipShape(.rect(cornerRadius: radius))
            .overlay(alignment: .bottomTrailing) { TaskDeviceMark(device: "laptopcomputer") }
            .accessibilityHidden(true)
    }
}

/// Task words built from `RemoteWording`, with the task's state taking
/// precedence over its stage.
private enum TaskWording {
    static func needsPerson(_ task: RemoteTask) -> Bool {
        task.attention != nil || task.state == .failed
    }

    /// Red only for a failure; orange while it waits for the person; white
    /// for the rest.
    static func ringColor(_ task: RemoteTask) -> Color {
        if task.state == .failed { return .red }
        if task.attention != nil { return .orange }
        return .primary
    }

    /// The status line's colour: grey unless the person is needed.
    static func tone(_ task: RemoteTask) -> AnyShapeStyle {
        needsPerson(task) ? AnyShapeStyle(ringColor(task)) : AnyShapeStyle(.secondary)
    }

    static func isMoving(_ task: RemoteTask) -> Bool {
        task.state == .running && RemoteWording.isMoving(task.stage)
    }

    /// "下载中 45%", "已暂停", "需要处理" …
    static func status(_ task: RemoteTask) -> String {
        if task.attention != nil { return RemoteWording.status(.needsAttention) }
        switch task.state {
        case .paused: return RemoteWording.status(.paused)
        case .failed: return RemoteWording.status(.failed)
        case .queued: return RemoteWording.status(.queued)
        default: return RemoteWording.status(task.stage, progress: task.progress)
        }
    }

    /// The status plus the time left while it is moving.
    static func statusLine(_ task: RemoteTask) -> String {
        [status(task), isMoving(task) ? RemoteWording.remaining(task.remainingSeconds) : nil]
            .compactMap { $0 }
            .joined(separator: " · ")
    }
}

// MARK: - Buttons

/// A capsule button for the actions in sheets and task rows, never the
/// system blue: `.prominent` is a block's one white button, `.plain` a
/// quiet filled one, `.destructive` the same with red words. Full size is
/// the shared 44 pt; `compact` draws 34 pt inside rows and keeps 44 pt to
/// tap. Neighbours share one size and differ only by style.
struct ActionCapsuleStyle: ButtonStyle {
    enum Kind { case prominent, plain, destructive }
    var kind: Kind = .plain
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        ActionCapsuleBody(configuration: configuration, kind: kind, compact: compact)
    }
}

private struct ActionCapsuleBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: ActionCapsuleStyle.Kind
    let compact: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        configuration.label
            .font(compact ? .subheadline.weight(.semibold) : .headline)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .foregroundStyle(foreground)
            .tint(foreground)
            .padding(.horizontal, compact ? 16 : ControlMetrics.capsulePadding)
            .frame(minHeight: compact ? 34 : ControlMetrics.height)
            .background(background, in: .capsule)
            // 44 pt to tap, also for the smaller capsule.
            .padding(.vertical, compact ? 5 : 0)
            .contentShape(.rect)
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
    }

    private var foreground: Color {
        switch kind {
        case .prominent: return .black
        case .plain: return .primary
        case .destructive: return .red
        }
    }

    private var background: Color {
        switch kind {
        case .prominent: return .white
        case .plain, .destructive: return .primary.opacity(contrast == .increased ? 0.26 : 0.14)
        }
    }
}
