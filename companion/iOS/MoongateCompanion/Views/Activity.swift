import MoongateRemoteCore
import SwiftUI

/// What the Mac is working on, each video with the controls it offers now.
/// Opened from the task bar above the tab bar.
struct ActivityView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingAdd = false

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("正在处理")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .close) { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // A list to read and act on: a plain ground, not what lies behind.
        .presentationBackground(Color(.systemGroupedBackground))
        .sheet(isPresented: $showingAdd) { AddLinkSheet() }
    }

    @ViewBuilder private var content: some View {
        let tasks = ordered
        if !tasks.isEmpty {
            List {
                Section {
                    ForEach(tasks) { TaskRow(task: $0) }
                }
            }
            .animation(reduceMotion ? nil : .default, value: tasks.map(\.id))
        } else {
            switch model.link {
            case .connecting:
                ProgressView("正在连接 Mac")
            case .offline, .unpaired:
                ContentUnavailableView {
                    Label(model.offlineTitle, systemImage: "laptopcomputer.slash")
                } actions: {
                    if model.canRetry {
                        Button("重试") { model.connect() }
                            .buttonStyle(.glass)
                    }
                }
            case .online:
                ContentUnavailableView {
                    Label("都处理完了", systemImage: "checkmark.circle")
                } actions: {
                    if model.can(.add) {
                        Button("添加视频") { showingAdd = true }
                            .primaryButton()
                    }
                }
            }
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

/// One video per row: what it is and how far along on the left, the one
/// control used often on the right. Cancel is in the swipe and the long
/// press, because it is rare and loses what was downloaded.
private struct TaskRow: View {
    @Environment(AppModel.self) private var model
    let task: RemoteTask
    @State private var request: RemoteTask.Action?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    TaskThumbnail(task: task, width: 96, radius: 8)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        Text(TaskWording.statusLine(task))
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(TaskWording.needsPerson(task) ? Color.orange : Color.secondary)
                            .lineLimit(2)
                        if TaskWording.isMoving(task), let progress = task.progress {
                            ProgressView(value: min(max(progress, 0), 1))
                                .padding(.top, 4)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                rowButton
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

    @ViewBuilder private var rowButton: some View {
        if let rowAction {
            Button(rowAction.title, systemImage: rowAction.symbol) { request = rowAction.action }
                .labelStyle(.iconOnly)
                .font(.body.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.regular)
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
                notice("需要确认付费才能继续", systemImage: "exclamationmark.circle.fill",
                       detail: RemoteWording.paidSummary(steps: plan.steps, service: plan.service))
            } else {
                notice("需要确认付费才能继续", systemImage: "exclamationmark.circle.fill")
                messageLine
            }
            if canControl {
                HStack(spacing: 10) {
                    // Resume and retry are never offered here: the Mac would
                    // take them as a yes to pay. Without a plan to show there
                    // is no yes either: it has to name what it pays for.
                    if has(.confirmPaid), shown != nil { textButton(.confirmPaid, "确认付费", main: true, paying: shown) }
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
            notice(task.message ?? "这个视频自带字幕，要用哪一种？", systemImage: "captions.bubble")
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
        if has(.useGeneratedSubtitles) { textButton(.useGeneratedSubtitles, "让 Mac 识别生成") }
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
            notice("Mac 需要修复一下才能继续", systemImage: "wrench.and.screwdriver")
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

    /// `main` marks the block's one way forward; it becomes the primary
    /// button when the host asks for `prominent`. `paying` is the plan shown
    /// beside a 确认付费 button; it is what the button sends.
    @ViewBuilder
    private func textButton(_ action: RemoteTask.Action, _ title: String, main: Bool = false,
                            role: ButtonRole? = nil, paying: RemoteTask.PaidPlan? = nil) -> some View {
        let button = Button(role: role) {
            if action == .confirmPaid { confirmPaid(paying) } else { tap(action) }
        } label: {
            ZStack {
                Text(title).opacity(sending == action ? 0 : 1)
                if sending == action { ProgressView() }
            }
            .font(.subheadline.weight(.semibold))
        }
        .disabled(sending != nil)
        if main && prominent {
            button.primaryButton()
        } else {
            button.buttonStyle(.bordered).controlSize(.large)
        }
    }

    private func iconButton(_ action: RemoteTask.Action, _ symbol: String, _ title: String) -> some View {
        Button { tap(action) } label: {
            ZStack {
                Image(systemName: symbol).opacity(sending == action ? 0 : 1)
                if sending == action { ProgressView() }
            }
            .font(.body.weight(.semibold))
            .frame(width: 24, height: 24)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .controlSize(.large)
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
                Button("确认付费") { send(question.action, confirming: question.plan) }
                Button("不付费", role: .cancel) {}
            } message: { question in
                Text(question.plan.map { RemoteWording.paidSummary(steps: $0.steps, service: $0.service) }
                     ?? "确认后 Mac 才会继续处理这个视频。")
            }
            .confirmationDialog("取消这个视频？", isPresented: $askingCancel, titleVisibility: .visible) {
                Button("取消这个视频", role: .destructive) { send(.cancel) }
                Button("继续处理", role: .cancel) {}
            } message: {
                Text("已经下载的部分会丢失")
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
        guard let action = paidQuestion?.action else { return "这一步会用到付费服务" }
        return "“\(Self.name(action))”会用到付费服务"
    }

    private static func name(_ action: RemoteTask.Action) -> String {
        switch action {
        case .pause: return "暂停"
        case .resume: return "继续"
        case .cancel: return "取消"
        case .retry: return "重试"
        case .confirmPaid: return "确认付费"
        case .usePlatformSubtitles: return "用视频自带的字幕"
        case .useGeneratedSubtitles: return "让 Mac 识别生成"
        case .remove: return "移除"
        }
    }
}

// MARK: - Task bar

extension View {
    /// The live task bar above the tab bar: the task that matters most; tap
    /// for the full list. iOS 26.0 cannot hide an idle accessory, so the bar
    /// shows from 26.1.
    func activityAccessory() -> some View {
        modifier(ActivityAccessory())
    }
}

private struct ActivityAccessory: ViewModifier {
    @Environment(AppModel.self) private var model
    @State private var showingActivity = false

    func body(content: Content) -> some View {
        Group {
            if #available(iOS 26.1, *) {
                content.tabViewBottomAccessory(isEnabled: model.leadTask != nil) {
                    ActivityBar { showingActivity = true }
                }
            } else {
                content
            }
        }
        .sheet(isPresented: $showingActivity) { ActivityView() }
    }
}

private struct ActivityBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let open: () -> Void

    var body: some View {
        if let task = model.leadTask {
            Button(action: open) {
                if placement == .inline {
                    inline(task)
                } else {
                    expanded(task)
                }
            }
            .buttonStyle(.plain)
            // The bar's height is the system's and does not grow: past this
            // size the two lines were cut off top and bottom. The full text
            // is one tap away, in the sheet, at any size.
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .accessibilityLabel(task.title)
            .accessibilityValue(status(task))
            .accessibilityHint("查看正在处理的视频")
        }
    }

    private func expanded(_ task: RemoteTask) -> some View {
        HStack(spacing: 10) {
            // 16:9 at 28 pt high.
            TaskThumbnail(task: task, width: 50, radius: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text(task.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(status(task))
                    .font(.caption)
                    .foregroundStyle(TaskWording.needsPerson(task) ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            ProgressRing(task: task)
        }
        .padding(.leading, 10)
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
    }

    private func inline(_ task: RemoteTask) -> some View {
        HStack(spacing: 8) {
            ProgressRing(task: task, size: 18)
            Text(TaskWording.status(task))
                .font(.footnote.weight(.medium))
                .foregroundStyle(TaskWording.needsPerson(task) ? Color.orange : Color.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
    }

    /// "3 个视频 · 下载中 45%" when several are open.
    private func status(_ task: RemoteTask) -> String {
        let count = model.openTasks.count
        let words = TaskWording.status(task)
        return count > 1 ? "\(count) 个视频 · \(words)" : words
    }
}

/// A small determinate ring; a glyph inside when the task is paused or
/// needs the person.
private struct ProgressRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let task: RemoteTask
    var size: CGFloat = 22

    var body: some View {
        let tint = TaskWording.needsPerson(task) ? Color.orange : Color.accentColor
        ZStack {
            if task.progress == nil, TaskWording.isMoving(task) {
                ProgressView().controlSize(.small)
            } else {
                Circle().stroke(.quaternary, lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if let glyph {
                    Image(systemName: glyph)
                        .font(.system(size: size * 0.42, weight: .bold))
                        .foregroundStyle(tint)
                }
            }
        }
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: fraction)
        .accessibilityHidden(true)
    }

    private var fraction: Double { min(max(task.progress ?? 0, 0), 1) }

    private var glyph: String? {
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
            .accessibilityHidden(true)
    }
}

/// Task words built from `RemoteWording`, with the task's state taking
/// precedence over its stage.
private enum TaskWording {
    static func needsPerson(_ task: RemoteTask) -> Bool {
        task.attention != nil || task.state == .failed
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
