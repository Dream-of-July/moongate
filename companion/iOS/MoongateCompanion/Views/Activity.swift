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
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $showingAdd) { AddLinkSheet() }
    }

    @ViewBuilder private var content: some View {
        let tasks = ordered
        if !tasks.isEmpty {
            List {
                ForEach(tasks) { task in
                    Section { TaskRow(task: task) }
                }
            }
            .listSectionSpacing(.compact)
            .animation(reduceMotion ? nil : .default, value: tasks.map(\.id))
        } else {
            switch model.link {
            case .connecting:
                ProgressView("正在连接 Mac")
            case .offline, .unpaired:
                ContentUnavailableView {
                    Label("Mac 未连接", systemImage: "laptopcomputer.slash")
                } actions: {
                    Button("重试") { model.connect() }
                        .buttonStyle(.glass)
                }
            case .online:
                ContentUnavailableView {
                    Label("Mac 现在没有在处理的视频", systemImage: "checkmark.circle")
                } actions: {
                    if model.can(.add) {
                        Button("添加视频") { showingAdd = true }
                            .buttonStyle(.glassProminent)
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

private struct TaskRow: View {
    let task: RemoteTask

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                TaskThumbnail(task: task, width: 112, radius: 8)
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    Text(TaskWording.statusLine(task))
                        .font(.footnote)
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
            TaskControls(task: task)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Controls

/// The controls one task offers now, laid out compactly; used by the task
/// list and the detail page. Only actions in `task.actions` appear. Payment
/// is never approved by continue or retry: only a button that says 确认付费
/// sends that yes.
struct TaskControls: View {
    @Environment(AppModel.self) private var model
    let task: RemoteTask

    @State private var sending: RemoteTask.Action?
    @State private var failure: String?
    /// A paid action waiting for its yes in the dialog.
    @State private var paidQuestion: RemoteTask.Action?
    @State private var askingCancel = false

    var body: some View {
        if hasContent {
            VStack(alignment: .leading, spacing: 10) {
                switch task.attention {
                case .paidConfirmation?: paidBlock
                case .subtitleSource?: subtitleBlock
                case .login?: loginBlock
                case .components?: componentsBlock
                case nil:
                    if task.state == .failed { failedBlock } else { transportButtons }
                }
                if let failure {
                    Text(failure)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .confirmationDialog(paidTitle, isPresented: askingPaid, titleVisibility: .visible, presenting: paidQuestion) { action in
                Button("确认付费") { send(action, confirming: plan(for: action)) }
                Button("不付费", role: .cancel) {}
            } message: { action in
                Text(plan(for: action).map { RemoteWording.paidSummary(steps: $0.steps, service: $0.service) }
                     ?? "确认后 Mac 才会继续处理这个视频。")
            }
            .confirmationDialog("取消这个视频？", isPresented: $askingCancel, titleVisibility: .visible) {
                Button("取消这个视频", role: .destructive) { send(.cancel) }
                Button("继续处理", role: .cancel) {}
            } message: {
                Text("已经下载的部分会丢失")
            }
            .onChange(of: task.state) { failure = nil }
            .onChange(of: task.attention) { failure = nil }
        }
    }

    private var canControl: Bool { model.can(.control) }
    private func has(_ action: RemoteTask.Action) -> Bool { task.actions.contains(action) }

    private var hasContent: Bool {
        task.attention != nil || failure != nil || (canControl && !task.actions.isEmpty)
            || (task.state == .failed && task.message != nil)
    }

    // MARK: Blocks

    private var paidBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            notice("需要确认付费才能继续", systemImage: "exclamationmark.circle.fill")
            if let plan = plan(for: .confirmPaid) {
                Text(RemoteWording.paidSummary(steps: plan.steps, service: plan.service))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                messageLine
            }
            if canControl {
                HStack(spacing: 10) {
                    // Resume and retry are never offered here: the Mac would
                    // take them as a yes to pay.
                    if has(.confirmPaid) { textButton(.confirmPaid, "确认付费", prominent: true) }
                    stopButton
                }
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
                    if has(.retry) { textButton(.retry, "重试") }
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
                    if has(.retry) { textButton(.retry, "修复并重试") }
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
                    if has(.retry) { textButton(.retry, "重试") }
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

    /// Cancel when the task can be cancelled, else remove.
    @ViewBuilder private var stopButton: some View {
        if has(.cancel) {
            textButton(.cancel, "取消")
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

    private func notice(_ text: String, systemImage: String) -> some View {
        Label {
            Text(text).font(.subheadline.weight(.semibold))
        } icon: {
            Image(systemName: systemImage).foregroundStyle(.orange)
        }
    }

    // MARK: Buttons

    @ViewBuilder
    private func textButton(_ action: RemoteTask.Action, _ title: String, prominent: Bool = false, role: ButtonRole? = nil) -> some View {
        let button = Button(role: role) { tap(action) } label: {
            ZStack {
                Text(title).opacity(sending == action ? 0 : 1)
                if sending == action { ProgressView() }
            }
            .font(.subheadline.weight(.semibold))
        }
        .controlSize(.large)
        .disabled(sending != nil)
        if prominent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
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

    // MARK: Sending

    private func tap(_ action: RemoteTask.Action) {
        switch action {
        case .cancel:
            askingCancel = true
        case .confirmPaid:
            // The button itself says 确认付费 next to what it pays for: that
            // is the explicit yes.
            send(.confirmPaid, confirming: plan(for: .confirmPaid))
        default:
            if task.paidActions.contains(action) {
                paidQuestion = action
            } else {
                send(action)
            }
        }
    }

    /// What the action pays for, from the newest copy of the task.
    private func plan(for action: RemoteTask.Action) -> RemoteTask.PaidPlan? {
        (model.tasks.first { $0.id == task.id } ?? task).paidPlan(for: action)
    }

    private func send(_ action: RemoteTask.Action, confirming plan: RemoteTask.PaidPlan? = nil) {
        guard sending == nil else { return }
        sending = action
        failure = nil
        let task = self.task
        Task {
            defer { sending = nil }
            do {
                try await model.control(task, action, confirming: plan)
            } catch let refusal as RemoteFailure where refusal.code == .needsPaidConfirmation && action != .confirmPaid {
                // The Mac's settings changed: this now costs money, or costs
                // more than the person saw. Ask again with what it costs now.
                // When the task is waiting for payment, its own block takes over.
                if model.tasks.first(where: { $0.id == task.id })?.attention == .paidConfirmation {
                    failure = refusal.message
                } else {
                    paidQuestion = action
                }
            } catch {
                failure = AppModel.describe(error)
            }
        }
    }

    private var askingPaid: Binding<Bool> {
        Binding(get: { paidQuestion != nil }, set: { if !$0 { paidQuestion = nil } })
    }

    private var paidTitle: String {
        guard let action = paidQuestion else { return "这一步会用到付费服务" }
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
                            Image(systemName: task.site == nil ? "link" : "play.rectangle")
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
