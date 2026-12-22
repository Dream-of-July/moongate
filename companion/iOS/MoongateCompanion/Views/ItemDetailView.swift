import MoongateRemoteCore
import MoongateRemoteKit
import SwiftUI
import UIKit

/// One video's details: the cover, what it is, and one main control where
/// Play sits: Play, how far the Mac has got, or the one step it needs.
/// Rarer actions live in the "…" menu. Nothing here leads to another video:
/// the page is shown in `ItemInfoSheet`, so it stays one level deep.
struct ItemDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// Set when the page sits in `ItemInfoSheet`: the sheet follows its height.
    @Environment(\.infoSheetSizing) private var sheetSizing
    @Environment(\.dynamicTypeSize) private var typeSize
    let itemID: String

    @State private var player = PlaybackLauncher()
    /// The tab's opener, whose info sheet this page may be in.
    @Environment(ItemOpener.self) private var opener: ItemOpener?
    @State private var subtitles: RemoteSubtitles?

    /// A minimised stream may have acquired a track since it was added.
    /// Keep live fragments out of the full-video generation path.
    private var docked: PlayerController? {
        guard let current = PlayerPresenter.shared.docked, current.item.id == itemID else { return nil }
        return current
    }

    private var transcriptTrack: RemoteSubtitles? { subtitles ?? docked?.subtitles }
    private var summaryTrack: RemoteSubtitles? {
        if let subtitles, !subtitles.cues.isEmpty { return subtitles }
        guard let docked, docked.hasFullTranscript else { return nil }
        return docked.subtitles
    }
    /// Only the active, ready docked player's exact selected packet can
    /// enable citations here. Cached Detail text is still available to
    /// generation/export but cannot stand in for a mounted playback route.
    private var summaryCitationSource: (PlayerController, RemoteSubtitles, PlayerSummaryCaptionRoute)? {
        guard let route = summaryCitationRoute, let docked, let track = route.selectedTrack(on: docked) else { return nil }
        return (docked, track, route)
    }
    private struct SummaryPresentation: Identifiable {
        let id = UUID()
        let archiveSelection: SummaryArchiveSelection
    }
    @State private var summaryPresentation: SummaryPresentation?
    @State private var summaryCitationRoute: PlayerSummaryCaptionRoute?
    private enum PendingSummaryJump {
        case unlinked(itemID: String, seconds: Double)
        case cited(itemID: String, anchor: RemoteSummary.ReadingJump, route: PlayerSummaryCaptionRoute)
    }
    @State private var summarySeek: PendingSummaryJump?
    @State private var showingTranscript = false
    /// Pause, continue or cancel picked in the "…" menu, answered by
    /// `taskActionConfirmations`.
    @State private var taskRequest: RemoteTask.Action?
    /// 存到手机 or 重新处理, picked in the "…" menu: its sheet opens over
    /// this one.
    @State private var itemAction: ItemAction?
    /// The page title has scrolled under the bar, so the bar shows it.
    @State private var titleShown = false
    /// This page has shown the video, so its disappearing later means the
    /// Mac removed it, not that the link was never valid.
    @State private var wasShown = false
    /// This page is the one on screen; a page under a pushed page waits
    /// until it is back on top before going away.
    @State private var isOnTop = false
    /// The details' height and the room under them, for the sheet's height.
    @State private var contentHeight: CGFloat = 0
    @State private var bottomInset: CGFloat = 0
    /// Shared with the player, so the transcript reads the way the video does.
    @AppStorage("subtitleMode") private var storedMode = SubtitleMode.bilingual.rawValue

    var body: some View {
        // A container that keeps its identity, so swapping the content for
        // the "not here" view never counts as this page appearing.
        ZStack {
            if let item = model.item(itemID) {
                content(item)
            } else {
                // Only reached by opening a video that was never here.
                ContentUnavailableView("这个视频已不在 Mac 上", systemImage: "film")
            }
        }
        .onChange(of: [model.item(itemID) != nil, model.isOnline], initial: true) { _, now in
            if now[0] {
                wasShown = true
            } else if wasShown && now[1] && isOnTop {
                // The Mac's own list no longer has it: go back, as the Mac does.
                dismiss()
            }
        }
        .onAppear {
            isOnTop = true
            // Removed while another page was on top of this one.
            if wasShown && model.item(itemID) == nil && model.isOnline { dismiss() }
        }
        .onDisappear { isOnTop = false }
        .itemActionSheet($itemAction)
    }

    private func content(_ item: RemoteItem) -> some View {
        let facts = ItemFacts(item)
        let task = model.task(forItem: item.id)
        let scroll = ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ArtworkHeader(item: item)
                VStack(alignment: .leading, spacing: 18) {
                    heading(item, facts: facts)
                    primary(item, task: task)
                    if !item.tags.isEmpty {
                        TagsLine(tags: item.tags)
                    }
                }
                .padding(.horizontal, Theme.margin)
                .padding(.top, 14)
                // In the sheet the home indicator's strip is room enough
                // under the last line; a phone without one gets 20 pt.
                .padding(.bottom, sheetSizing == nil ? 24 : (bottomInset > 0 ? 0 : 20))
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                contentHeight = height
                reportHeight()
            }
        }
        // A page that fits does not wobble; in the sheet the drag goes to
        // the sheet instead.
        return scroll
        .scrollBounceBehavior(.basedOnSize)
        // The cover starts at the top edge, under the bar's buttons.
        .ignoresSafeArea(edges: .top)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { inset in
            bottomInset = inset
            reportHeight()
        }
        .onScrollGeometryChange(for: Bool.self) { geo in
            // Past the cover and the first line of the title.
            let scrolled = geo.contentOffset.y + geo.contentInsets.top
            return scrolled > geo.containerSize.width / Theme.cardAspect + 40
        } action: { _, shown in
            withAnimation(.easeInOut(duration: 0.2)) { titleShown = shown }
        }
        // The cover stays sharp under the buttons: no frost over it. Once
        // the title has gone under the bar, the bar gets its solid edge.
        .scrollEdgeEffectHidden(!titleShown, for: .top)
        .scrollEdgeEffectStyle(.hard, for: .top)
        .background { InfoBackdrop(item: item) }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                    .opacity(titleShown ? 1 : 0)
                    .accessibilityHidden(!titleShown)
            }
        }
        .background {
            if let task {
                Color.clear.taskActionConfirmations(task: task, request: $taskRequest)
            }
        }
        .task(id: "\(item.id)-\(model.isOnline)") {
            if subtitles == nil { subtitles = await model.subtitles(for: item) }
        }
        .onChange(of: model.downloads.download(item.id)?.subtitles) { _, current in
            if let current, !current.cues.isEmpty { subtitles = current }
        }
        // On a page of its own the transcript is pushed. In the info sheet
        // it comes up as a full-height sheet over it: the info sheet keeps
        // the height it opened at, and pushed there it stayed that low.
        .navigationDestination(isPresented: pushesTranscript) { transcriptPage(item) }
        // Present the frozen capture in the item binding. A separate Boolean
        // opened an empty modal if the first builder still saw the nil capture.
        .sheet(item: $summaryPresentation, onDismiss: {
            summaryCitationRoute = nil
            if let pending = summarySeek {
                summarySeek = nil
                finishSummaryJump(pending, item: item)
            }
        }) { presentation in
            summarySheet(item, archiveSelection: presentation.archiveSelection)
        }
        .sheet(isPresented: sheetsTranscript) {
            NavigationStack {
                transcriptPage(item)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(role: .close) { showingTranscript = false }
                        }
                    }
            }
            .presentationDetents([.large])
            .presentationBackground(Color.black)
        }
    }

    private func summarySheet(_ item: RemoteItem, archiveSelection: SummaryArchiveSelection) -> some View {
        let jump: (@MainActor (RemoteSummary.ReadingJump) -> Void)?
        if model.canPlay(item) {
            jump = { anchor in stageSummaryJump(anchor, itemID: item.id) }
        } else {
            jump = nil
        }
        return PhoneSummaryPage(item: item, archiveSelection: archiveSelection, subtitles: summaryTrack, media: model.downloads.videoURL(item.id) ?? docked?.summaryMedia,
                                currentExportTrack: { summaryTrack }, play: nil, deferredJump: jump,
                                currentReadingTrack: { summaryCitationSource?.1 },
                                canSeekReadingCitation: { cue in
            guard let (current, _, route) = summaryCitationSource else { return false }
            return route.destination(cue, on: current) != nil
        })
        .presentationDetents([.large])
    }

    private func openSummary(_ item: RemoteItem) {
        guard summaryPresentation == nil else { return }
        // A same-ID replacement after the sheet opens may not supply its archive.
        let player = docked
        let archiveSelection = SummaryArchiveSelection(model: model, item: player?.item ?? item, playing: player?.file)
        summaryCitationRoute = player.flatMap { current in
            PlayerSummaryCaptionRoute(current, track: current.subtitles, owner: .docked)
        }
        summaryPresentation = SummaryPresentation(archiveSelection: archiveSelection)
    }

    private func stageSummaryJump(_ anchor: RemoteSummary.ReadingJump, itemID: String) {
        guard itemID == self.itemID else { return }
        if let seconds = anchor.unlinkedDestination {
            summarySeek = .unlinked(itemID: itemID, seconds: seconds)
        } else {
            guard let (current, track, route) = summaryCitationSource,
                  let cue = anchor.verifiedCitation(in: track), route.destination(cue, on: current) != nil else { return }
            summarySeek = .cited(itemID: itemID, anchor: anchor, route: route)
        }
        summaryPresentation = nil
    }

    private func finishSummaryJump(_ pending: PendingSummaryJump, item: RemoteItem) {
        switch pending {
        case let .unlinked(id, seconds):
            guard id == itemID, id == item.id else { return }
            play(item, from: seconds)
        case let .cited(id, anchor, route):
            guard id == itemID, id == item.id,
                  citedDestination(anchor, route: route, itemID: id) != nil else { return }
            if sheetSizing != nil, let opener, opener.info != nil {
                showingTranscript = false
                opener.info = nil
                Task { @MainActor in
                    do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                    guard !Task.isCancelled, opener.info == nil else { return }
                    playSummaryCitation(anchor, route: route, itemID: id)
                }
            } else {
                playSummaryCitation(anchor, route: route, itemID: id)
            }
        }
    }

    private func citedDestination(
        _ anchor: RemoteSummary.ReadingJump, route: PlayerSummaryCaptionRoute, itemID: String
    ) -> (PlayerController, Double)? {
        guard itemID == self.itemID, model.item(itemID) != nil, let current = docked,
              let track = route.selectedTrack(on: current), let cue = anchor.verifiedCitation(in: track),
              let seconds = route.destination(cue, on: current) else { return nil }
        return (current, seconds)
    }

    private func playSummaryCitation(
        _ anchor: RemoteSummary.ReadingJump, route: PlayerSummaryCaptionRoute, itemID: String
    ) {
        // Both selected-packet and native owner checks are after the last await
        // and synchronous with the existing seek. No cold launcher fallback.
        guard let (current, seconds) = citedDestination(anchor, route: route, itemID: itemID) else { return }
        PlayerReading.jump(to: seconds, on: current)
        PlayerPresenter.shared.expand()
    }

    /// In the info sheet, the sheet goes first and the video starts once it
    /// has: the player comes up from the app's root, which cannot cover
    /// the page while a sheet is up. Started under it, the video played on
    /// with only its sound and the bar would not open it.
    private func play(_ item: RemoteItem, from start: Double? = nil) {
        guard sheetSizing != nil, let opener, opener.info != nil else {
            if let start, let docked {
                PlayerReading.jump(to: start, on: docked)
                PlayerPresenter.shared.expand()
            } else {
                player.play(item, model: model, from: start, subtitles: subtitles)
            }
            return
        }
        // The tab's launcher, so a reason it could not start shows on the
        // tab once the sheet has gone.
        showingTranscript = false
        opener.info = nil
        Task { @MainActor [model] in
            try? await Task.sleep(for: .milliseconds(450))
            if let start, let current = PlayerPresenter.shared.docked, current.item.id == item.id {
                PlayerReading.jump(to: start, on: current)
                PlayerPresenter.shared.expand()
            } else {
                opener.play(item, model: model, from: start)
            }
        }
    }

    private var pushesTranscript: Binding<Bool> {
        Binding(get: { sheetSizing == nil && showingTranscript }, set: { showingTranscript = $0 })
    }

    private var sheetsTranscript: Binding<Bool> {
        Binding(get: { sheetSizing != nil && showingTranscript }, set: { showingTranscript = $0 })
    }

    @ViewBuilder private func transcriptPage(_ item: RemoteItem) -> some View {
        if let subtitles = transcriptTrack {
            // Without the Mac the lines are only for reading, as Play is grey.
            TranscriptPage(item: item, subtitles: subtitles, mode: transcriptMode(for: subtitles), play: model.canPlay(item) ? { start in
                play(item, from: start)
            } : nil)
        }
    }

    /// The sheet opens to exactly the details: picture, words and Play. A
    /// custom detent leaves out the home indicator's strip; the system adds
    /// it under the last line.
    private func reportHeight() {
        guard contentHeight > 0 else { return }
        sheetSizing?.measured(contentHeight)
    }

    // MARK: Title

    private func heading(_ item: RemoteItem, facts: ItemFacts) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title)
                .font(.title2.bold())
                .lineLimit(4)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if !facts.infoLine.isEmpty {
                Text(facts.infoLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    // At the largest sizes the date would be cut off.
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
            if !facts.badges.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { chips(facts.badges) }
                    VStack(alignment: .leading, spacing: 6) { chips(facts.badges) }
                }
                .padding(.top, 4)
            }
        }
    }

    private func chips(_ texts: [String]) -> some View {
        ForEach(texts, id: \.self) { FactChip(text: $0) }
    }

    // MARK: Main control

    /// Where Play sits: Play when there is something to play, else how far
    /// the Mac has got, else the one step it needs from the person. Exactly
    /// one primary button on the page.
    @ViewBuilder
    private func primary(_ item: RemoteItem, task: RemoteTask?) -> some View {
        let choice = PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders)
        let reason: PlaybackChoice.Unplayable? = if !item.isStream, case let .unplayable(reason) = choice { reason } else { nil }
        let work = Work(item: item, task: task)
        if reason == nil || item.state == .ready {
            playArea(item, task: task, reason: reason, work: work)
        } else if work.isStuck {
            HStack(alignment: .top, spacing: 12) {
                stuck(task, prominent: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                moreMenu(item, canRestart: false, task: task)
            }
        } else {
            HStack(alignment: .center, spacing: 16) {
                WorkProgress(work: work)
                moreMenu(item, canRestart: false, task: task)
            }
        }
    }

    @ViewBuilder
    private func playArea(_ item: RemoteItem, task: RemoteTask?, reason: PlaybackChoice.Unplayable?, work: Work) -> some View {
        // Kept on this phone, it plays whatever the Mac's files are now.
        let kept = model.downloads.has(item.id)
        let disabled = (reason != nil && !kept) || !model.canPlay(item) || player.isStarting
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                PlayCapsule(item: item, model: model, isStarting: player.isStarting) {
                    play(item)
                }
                .disabled(disabled)
                moreMenu(item, canRestart: model.resumePoint(for: item) != nil && !disabled, task: task)
            }
            if let message = player.message ?? (kept ? nil : reason.map(PlaybackLauncher.explain)) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if !model.canPlay(item) {
                OfflineLine()
            }
            if work.isStuck {
                // Play is already the page's primary button.
                stuck(task, prominent: false)
            } else if work.isActive {
                // Already playable, still being worked on (a new translation, say).
                WorkProgress(work: work)
            }
        }
    }

    /// The reason and the one fix, from the task's own controls; a plain
    /// line when the Mac offers nothing to do from here.
    @ViewBuilder
    private func stuck(_ task: RemoteTask?, prominent: Bool) -> some View {
        if let task, offersSomething(task) {
            TaskControls(task: task, showsTransport: false, prominent: prominent)
        } else {
            Label {
                Text("需要在 Mac 上处理").font(.subheadline.weight(.semibold))
            } icon: {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            }
        }
    }

    /// Whether `TaskControls(showsTransport: false)` draws anything for a
    /// stuck task; mirrors its own rule.
    private func offersSomething(_ task: RemoteTask) -> Bool {
        if task.attention != nil { return true }
        if task.state == .waiting && task.message != nil { return true }
        guard task.state == .failed else { return false }
        let canAct = model.can(.control) && (task.actions.contains(.retry) || task.actions.contains(.remove))
        return task.message != nil || canAct
    }

    private func moreMenu(_ item: RemoteItem, canRestart: Bool, task: RemoteTask?) -> some View {
        // Never empty: marking watched is always possible. The groups come
        // in the order of every video's menu (`ItemMenu`): how to start it,
        // what to read about it, keeping it, watched, its link. Here the
        // page is already its 信息, so that slot holds the reading actions instead.
        Menu {
            if canRestart {
                Section {
                    Button("从头播放", systemImage: "arrow.counterclockwise") {
                        play(item, from: 0)
                    }
                }
            }
            Section {
                // The transcript needs its text. A paired Mac can have a saved
                // summary even if no subtitle track has arrived on this phone.
                if transcriptTrack?.cues.isEmpty == false {
                    Button(RemoteWording.transcriptTitle, systemImage: "text.alignleft") { showingTranscript = true }
                }
                Button("AI 总结", systemImage: "text.document") { openSummary(item) }
            }
            ItemActionButtons(item: item) { itemAction = $0 }
            Section {
                if model.history(for: item).isWatched(item.id) {
                    Button("标为未看", systemImage: "circle") { model.history(for: item).clear(item.id) }
                } else {
                    Button("标为已看", systemImage: "checkmark.circle") { model.history(for: item).markWatched(item.id) }
                }
            }
            LinkButtons(item: item)
            // Pause, continue and cancel; paying is never in here.
            if let task {
                Section {
                    TaskTransportButtons(task: task, request: $taskRequest)
                }
            }
            RemoveFromMacButton(item: item) { itemAction = $0 }
        } label: {
            Label("更多", systemImage: "ellipsis")
        }
        .buttonStyle(GlassCircleStyle())
        .tint(.primary)
    }

    // MARK: Data

    private func transcriptMode(for subtitles: RemoteSubtitles) -> SubtitleMode {
        let mode = (SubtitleMode(rawValue: storedMode) ?? .bilingual).resolved(for: subtitles)
        // "Off" hides subtitles on the video; a transcript still needs text.
        return mode == .off ? SubtitleMode.bilingual.resolved(for: subtitles) : mode
    }
}

// MARK: - Work

/// What the Mac is doing with this video, from its task when there is one.
private struct Work {
    let stage: RemoteStage?
    let share: Double?
    /// Stopped for a reason, as opposed to moving or waiting its turn.
    let isStuck: Bool
    /// Being worked on, so worth a line on the page.
    let isActive: Bool
    let left: String?
    /// Why a waiting task waits, e.g. "等你在 Mac 上开始".
    let waitingReason: String?

    init(item: RemoteItem, task: RemoteTask?) {
        waitingReason = task?.state == .waiting ? task?.message : nil
        stage = task?.stage ?? item.stage
        share = task?.progress ?? item.progress
        left = RemoteWording.remaining(task?.remainingSeconds)
        if let task {
            isStuck = task.attention != nil || task.state == .failed
        } else {
            isStuck = item.state == .needsAttention || item.state == .failed
        }
        isActive = !isStuck && (task != nil || item.state != .ready)
    }

    var status: String { stage.map { RemoteWording.status($0, progress: share) } ?? "正在处理" }
    var isMoving: Bool { stage.map(RemoteWording.isMoving) ?? true }
}

/// How far the Mac has got: the stage and share, the time left, and a bar.
/// White on a faint track, like the watched line on a card.
private struct WorkProgress: View {
    let work: Work

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Side by side while both fit on one line; stacked at the
            // largest text sizes.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    statusLine
                    Spacer(minLength: 8)
                    timeLeft
                }
                VStack(alignment: .leading, spacing: 2) {
                    statusLine
                    timeLeft
                }
            }
            .monospacedDigit()
            if let share = work.share {
                // Paused or queued partway: where it stopped, dimmed.
                WorkBar(share: share, moving: work.isMoving)
            }
            if let reason = work.waitingReason {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, minHeight: ControlMetrics.height, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var statusLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if work.isMoving, work.share == nil {
                ProgressView()
                    .controlSize(.small)
            }
            Text(work.status)
                .font(.subheadline.weight(.semibold))
        }
    }

    @ViewBuilder private var timeLeft: some View {
        if work.isMoving, let left = work.left {
            Text(left)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

private struct WorkBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let share: Double
    let moving: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(0.18))
                Capsule()
                    .fill(.primary.opacity(moving ? 1 : 0.5))
                    .frame(width: max(4, geo.size.width * min(max(share, 0), 1)))
            }
        }
        .frame(height: 4)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: share)
        .accessibilityHidden(true)
    }
}

// MARK: - Facts

/// What the page says about a video, in everyday words. Unknown facts are
/// left out rather than shown as blanks.
private struct ItemFacts {
    let infoLine: String
    let badges: [String]

    init(_ item: RemoteItem) {
        let duration = RemoteWording.duration(item.duration)
        // The sharpest copy the Mac keeps.
        let best = item.files.compactMap(\.video).max { min($0.width, $0.height) < min($1.width, $1.height) }
        let quality = Format.resolution(best)

        infoLine = [item.site, duration, Self.shortDate(item.addedAt)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")

        var badges: [String] = []
        // The same words the cards and the Mac use for a video's subtitles.
        if let words = RemoteWording.subtitleLanguage(item.subtitleTracks) { badges.append(words) }
        // Only worth a badge when it is better than the usual.
        if let quality, quality == "4K" || quality == "1440p" { badges.append(quality) }
        if item.hasScreenText { badges.append("画面翻译") }
        self.badges = Array(badges.prefix(3))
    }

    /// "12月14日" this year, with the year otherwise: the info line is for
    /// scanning.
    private static func shortDate(_ date: Date) -> String {
        if Calendar.current.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month().day())
        }
        return Format.date(date)
    }
}

/// A small filled label: one fact worth seeing before pressing Play. A
/// rounded box, not a capsule, so it never reads as a button.
private struct FactChip: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary.opacity(contrast == .increased ? 1 : 0.85))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.primary.opacity(contrast == .increased ? 0.3 : 0.16), in: .rect(cornerRadius: 5))
    }
}

/// The tags, as one quiet line: they name the video, they lead nowhere.
private struct TagsLine: View {
    let tags: [String]

    var body: some View {
        Label {
            Text(tags.joined(separator: "、"))
        } icon: {
            Image(systemName: "tag")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityLabel("标签：\(tags.joined(separator: "、"))")
    }
}

// MARK: - Picture

/// The cover, whole and uncropped and sharp to the top edge; its lower edge
/// melts into the blurred copy behind the page.
private struct ArtworkHeader: View {
    let item: RemoteItem

    var body: some View {
        // Sized by the width offered, never by the image: a cover that
        // sizes itself keeps its landscape width after a rotation.
        Color.clear
            .aspectRatio(Theme.cardAspect, contentMode: .fit)
            .overlay { CoverImage(item: item, points: 430) }
            .clipped()
            .mask {
                LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.72),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom)
            }
            .accessibilityHidden(true)
    }
}

/// The page's ground: a blurred, darkened copy of the cover, as behind the
/// upright player, so the page takes the video's colours. Plain near-black
/// with Reduce Transparency, and darker with Increase Contrast.
private struct InfoBackdrop: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let item: RemoteItem

    var body: some View {
        Color(white: 0.07)
            .overlay {
                // An overlay, so the filled image never sizes the page.
                if !reduceTransparency, let image = model.covers.cached(item, width: 640) ?? model.covers.cached(item, width: 1280) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: 60, opaque: true)
                        .saturation(1.3)
                        .opacity(contrast == .increased ? 0.3 : 0.55)
                    LinearGradient(colors: [.black.opacity(0.25), .black.opacity(contrast == .increased ? 0.85 : 0.7)], startPoint: .top, endPoint: .bottom)
                }
            }
            .clipped()
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

// MARK: - Transcript

/// The subtitles as a list, opened from the More menu. Tapping a line plays
/// from there. Without `play` (no Mac to play from) the lines are only text.
struct TranscriptPage: View {
    /// Wide enough for "1:08:23", and grows with the text size.
    @ScaledMetric(relativeTo: .caption) private var timeWidth: CGFloat = 52
    let item: RemoteItem
    let subtitles: RemoteSubtitles
    let mode: SubtitleMode
    let play: ((Double) -> Void)?

    var body: some View {
        List(Array(subtitles.cues.enumerated()), id: \.offset) { _, cue in
            Group {
                if let play {
                    Button { play(cue.start) } label: { line(cue) }
                        .buttonStyle(.plain)
                        .accessibilityHint("从这里播放")
                } else {
                    line(cue)
                }
            }
            .listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background { InfoBackdrop(item: item) }
        .navigationTitle(RemoteWording.transcriptTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                TranscriptSRTButton(title: item.title, subtitles: subtitles, mode: mode)
            }
        }
    }

    private func line(_ cue: RemoteCue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(Format.clock(max(cue.start, 0)))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: timeWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                let lines = mode.lines(for: cue)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.text)
                        .font(line.role == .main ? .body : .subheadline)
                        .foregroundStyle(line.role == .main ? .primary : .secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(.rect)
    }
}
