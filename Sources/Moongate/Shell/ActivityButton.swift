import MoongateCore
import SwiftUI

/// The toolbar's view of everything that is running. It draws its own ring,
/// because SwiftUI has no progress for a toolbar button.
struct ActivityButton: View {
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    /// Links being added show here too, read or not: in the Completed, Pinned
    /// or tag views and while searching, their cards are not on screen.
    let adds: AddQueue
    let model: ViewModel
    /// The window owns it, so the View menu can open it too.
    @Binding var isPresented: Bool
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        // A link being read is running too; how far it got is not known.
        let running = browse.runningCards.count + adds.inFlight.count
        Button {
            isPresented.toggle()
        } label: {
            Label {
                Text(localizer.t(L.Library.activity))
            } icon: {
                icon(isRunning: running > 0)
            }
        }
        .help(running == 0
            ? localizer.t(L.Library.activity)
            : localizer.t(L.Library.activityRunning, running))
        // The ring is drawn, so its count and progress are spoken here.
        .accessibilityLabel(localizer.t(L.Library.activity))
        .accessibilityValue(BrowseAccessibility.activityValue(
            running: running, progress: browse.overallProgress, localizer: localizer
        ))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ActivityList(browse: browse, workspace: workspace, adds: adds, model: model) { isPresented = false }
                .environmentObject(localizer)
        }
    }

    @ViewBuilder
    private func icon(isRunning: Bool) -> some View {
        if isRunning {
            ZStack {
                Circle().stroke(.tertiary, lineWidth: 2)
                // Only a known amount is drawn; an unknown one is the plain ring,
                // not a sliver that looks stuck.
                if let progress = browse.overallProgress {
                    Circle()
                        .trim(from: 0, to: min(max(progress, 0), 1))
                        .stroke(.primary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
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

/// Links being read first, then running tasks, then what needs the person:
/// one sentence and the one button that helps. Links that could not be read
/// come last.
private struct ActivityList: View {
    let browse: BrowseModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    let adds: AddQueue
    let model: ViewModel
    let dismiss: () -> Void
    @EnvironmentObject private var localizer: Localizer

    private var failedLinks: [AddQueue.Entry] {
        adds.entries.filter { $0.failure != nil }
    }

    var body: some View {
        let links = failedLinks
        let reading = adds.inFlight
        Group {
            if browse.activity.isEmpty, links.isEmpty, reading.isEmpty {
                // The title says it all; a check mark would read as "finished".
                ContentUnavailableView {
                    Text(localizer.t(L.Library.activityIdle))
                }
                // As wide as the list, so the popover does not change width
                // when the first task arrives.
                .frame(width: Layout.activityPopoverWidth, height: 120)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(reading) { entry in
                            ReadingLinkRow(entry: entry, adds: adds)
                            if entry.id != reading.last?.id || !browse.activity.isEmpty || !links.isEmpty {
                                Divider().padding(.horizontal, Spacing.xl)
                            }
                        }
                        ForEach(browse.activity) { card in
                            ActivityRow(card: card, browse: browse, workspace: workspace, dismiss: dismiss)
                            if card.id != browse.activity.last?.id || !links.isEmpty {
                                Divider().padding(.horizontal, Spacing.xl)
                            }
                        }
                        ForEach(links) { entry in
                            FailedLinkRow(entry: entry, adds: adds, model: model, dismiss: dismiss)
                            if entry.id != links.last?.id {
                                Divider().padding(.horizontal, Spacing.xl)
                            }
                        }
                    }
                    .padding(.vertical, Spacing.md)
                }
                .frame(width: Layout.activityPopoverWidth)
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
                browse.activate(card.id)
            } label: {
                Color.clear
                    .overlay {
                        VideoThumbnail(
                            url: card.coverURL, cornerRadius: 0, placeholderFont: .caption,
                            videoFileURL: card.videoFileURL
                        )
                    }
                    .frame(width: Thumbnail.rowWidth, height: Thumbnail.rowHeight)
                    .clipShape(.rect(cornerRadius: Radius.thumbnailRow, style: .continuous))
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
                    LibraryStatusLabel(status: card.status, text: card.failure?.message, lineLimit: 3)
                        .font(.caption)
                        .help(card.failure?.message ?? "")
                }
                // The task asks which subtitle to use: answering is what moves it on.
                if workspace.platformSubtitleQuestion(for: card.id) != nil {
                    HStack(spacing: Spacing.md) {
                        Button(localizer.t(L.PlatformSubtitles.useOwnCommand)) {
                            workspace.choosePlatformSubtitle(.platform, itemID: card.id)
                        }
                        Button(localizer.t(L.PlatformSubtitles.useAI)) {
                            workspace.choosePlatformSubtitle(.ai, itemID: card.id)
                        }
                    }
                    .controlSize(.small)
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
        case .start, .pause, .resume, .continuePaid, .retry, .restart: break
        default: dismiss() // It opens something else.
        }
        browse.perform(action, on: card.id)
    }
}

/// A link waiting to be read, being read, or waiting for the download
/// components: the same words as its card, and the way to cancel it.
private struct ReadingLinkRow: View {
    let entry: AddQueue.Entry
    let adds: AddQueue
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        let card = AddQueue.card(for: entry, localizer: localizer, componentActivity: adds.components?.activity)
        HStack(alignment: .top, spacing: Spacing.lg) {
            Color.clear
                .overlay { VideoThumbnail(url: nil, cornerRadius: 0, placeholderFont: .caption) }
                .frame(width: Thumbnail.rowWidth, height: Thumbnail.rowHeight)
                .clipShape(.rect(cornerRadius: Radius.thumbnailRow, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(card.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(entry.link)
                // Waiting has no bar: nothing is moving yet.
                if let activity = card.activity {
                    ProgressView(value: activity.shownProgress)
                        .progressViewStyle(.linear)
                }
                Text(card.status.text)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(localizer.t(L.Add.cancelAdd), systemImage: "xmark") { adds.remove(entry.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(localizer.t(L.Add.cancelAdd))
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.md)
    }
}

/// A link that could not be read: why, the fix, and Retry when trying again can
/// help. An unsupported link only goes away.
private struct FailedLinkRow: View {
    let entry: AddQueue.Entry
    let adds: AddQueue
    let model: ViewModel
    let dismiss: () -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        let card = AddQueue.card(for: entry, localizer: localizer)
        HStack(alignment: .top, spacing: Spacing.lg) {
            Color.clear
                .overlay { VideoThumbnail(url: nil, cornerRadius: 0, placeholderFont: .caption) }
                .frame(width: Thumbnail.rowWidth, height: Thumbnail.rowHeight)
                .clipShape(.rect(cornerRadius: Radius.thumbnailRow, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(card.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(entry.link)
                if let issue = entry.failure {
                    LibraryStatusLabel(status: card.status, lineLimit: 3)
                        .font(.caption)
                        // The downloader's own words, for whoever wants them.
                        .help(issue.detail ?? "")
                    fixes(for: issue)
                }
            }
            Spacer(minLength: 0)
            Button(localizer.t(L.Add.remove), systemImage: "xmark") { adds.remove(entry.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(localizer.t(L.Add.remove))
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.md)
    }

    @ViewBuilder
    private func fixes(for issue: NewDownloadIssue) -> some View {
        let fix = PendingAddFix.title(for: issue, adds: adds, model: model, localizer: localizer)
        let retries = PendingAddFix.canRetry(issue)
        if fix != nil || retries {
            HStack(spacing: Spacing.md) {
                if let fix {
                    Button(fix) {
                        // Each fix opens something else, or works on the card.
                        dismiss()
                        PendingAddFix.perform(issue, entryID: entry.id, adds: adds, model: model)
                    }
                }
                if retries {
                    Button(localizer.t(L.Common.retry)) { adds.retry(entry.id) }
                }
            }
            .controlSize(.small)
        }
    }
}
