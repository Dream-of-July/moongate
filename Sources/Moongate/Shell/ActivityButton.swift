import MoongateCore
import SwiftUI

/// The toolbar's view of everything that is running. It draws its own ring,
/// because SwiftUI has no progress for a toolbar button.
struct ActivityButton: View {
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    /// The window owns it, so the View menu can open it too.
    @Binding var isPresented: Bool
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        let running = browse.runningCards
        Button {
            isPresented.toggle()
        } label: {
            Label {
                Text(localizer.t(L.Library.activity))
            } icon: {
                icon(isRunning: !running.isEmpty)
            }
        }
        .help(running.isEmpty
            ? localizer.t(L.Library.activity)
            : localizer.t(L.Library.activityRunning, running.count))
        // The ring is drawn, so its count and progress are spoken here.
        .accessibilityLabel(localizer.t(L.Library.activity))
        .accessibilityValue(BrowseAccessibility.activityValue(
            running: running.count, progress: browse.overallProgress, localizer: localizer
        ))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ActivityList(browse: browse, workspace: workspace) { isPresented = false }
                .environmentObject(localizer)
        }
    }

    @ViewBuilder
    private func icon(isRunning: Bool) -> some View {
        if isRunning {
            ZStack {
                Circle().stroke(.tertiary, lineWidth: 2)
                Circle()
                    .trim(from: 0, to: max(0.03, browse.overallProgress ?? 0.03))
                    .stroke(.primary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "arrow.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .frame(width: 17, height: 17)
            .accessibilityHidden(true)
        } else {
            Image(systemName: "arrow.down.circle")
        }
    }
}

/// Running tasks first, then what needs the person: one sentence and the one
/// button that helps.
private struct ActivityList: View {
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    let dismiss: () -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        Group {
            if browse.activity.isEmpty {
                ContentUnavailableView(
                    localizer.t(L.Library.activityIdle),
                    systemImage: "checkmark.circle",
                    description: Text(localizer.t(L.Library.activityIdleDetail))
                )
                .frame(width: 320, height: 180)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(browse.activity) { card in
                            ActivityRow(card: card, browse: browse, workspace: workspace, dismiss: dismiss)
                            if card.id != browse.activity.last?.id {
                                Divider().padding(.horizontal, Spacing.xl)
                            }
                        }
                    }
                    .padding(.vertical, Spacing.md)
                }
                .frame(width: 380)
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct ActivityRow: View {
    let card: ItemCard
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    let dismiss: () -> Void
    @EnvironmentObject private var localizer: Localizer

    private var action: LibraryWorkspaceModel.ItemAction? {
        card.failure?.action ?? workspace.primaryAction(for: card.id)
    }

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.lg) {
            Button {
                dismiss()
                browse.open(card.id)
            } label: {
                Color.clear
                    .overlay { VideoThumbnail(url: card.coverURL, cornerRadius: 0, placeholderFont: .caption) }
                    .frame(width: 72, height: 41)
                    .clipShape(.rect(cornerRadius: Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(card.title)
            .accessibilityValue(BrowseAccessibility.coverValue(card, localizer: localizer))

            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(card.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let activity = card.activity {
                    ProgressView(value: activity.shownProgress)
                        .progressViewStyle(.linear)
                        .tint(activity.isPaused ? Color.secondary : Color.accentColor)
                    Text(activity.detail.isEmpty ? card.status.text : activity.detail)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    LibraryStatusLabel(status: card.status, text: card.failure?.message)
                        .font(.caption)
                        .help(card.failure?.message ?? "")
                }
                if card.failure != nil, let action {
                    HStack(spacing: Spacing.md) {
                        Button(
                            LibraryDisplay.actionTitle(
                                action, componentsOutdated: card.failure?.kind == .componentOutdated, localizer: localizer
                            )
                        ) { run(action) }
                        // After a fix such as updating components, the task
                        // still has to run again.
                        if action != .retry, workspace.offersSecondaryRetry(for: card.id) {
                            Button(localizer.t(L.Common.retry)) { run(.retry) }
                        }
                    }
                    .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
            if card.failure == nil { runningControls }
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.md)
    }

    private var runningControls: some View {
        HStack(spacing: Spacing.xs) {
            if let action {
                iconButton(
                    LibraryDisplay.actionTitle(action, localizer: localizer),
                    symbol: LibraryDisplay.actionSymbol(action)
                ) { run(action) }
            }
            if workspace.canCancelTask(for: card.id) {
                iconButton(localizer.t(L.Library.cancelDownload), symbol: "xmark") {
                    workspace.cancelTask(for: card.id)
                }
            }
        }
    }

    private func iconButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(title)
    }

    private func run(_ action: LibraryWorkspaceModel.ItemAction) {
        switch action {
        case .start, .pause, .resume, .retry, .restart: break
        default: dismiss() // It opens something else.
        }
        browse.perform(action, on: card.id)
    }
}
