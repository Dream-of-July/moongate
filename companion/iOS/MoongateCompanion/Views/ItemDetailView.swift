import MoongateRemoteCore
import MoongateRemoteKit
import SwiftUI
import UIKit

/// One video's page: the cover, what it is, and one main control where
/// Play sits: Play, how far the Mac has got, or the one step it needs.
/// Rarer actions live in the "…" menu; related videos and the facts follow.
struct ItemDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    /// Used only when no tab set a namespace, so the shelf still has one.
    @Namespace private var fallbackNamespace
    let itemID: String

    @State private var player = PlaybackLauncher()
    @State private var subtitles: RemoteSubtitles?
    @State private var showingTranscript = false
    /// The line tapped in the transcript; playback starts once the sheet is gone.
    @State private var transcriptStart: Double?
    /// Pause, continue or cancel picked in the "…" menu, answered by
    /// `taskActionConfirmations`.
    @State private var taskRequest: RemoteTask.Action?
    /// The page title has scrolled under the bar, so the bar shows it.
    @State private var titleShown = false
    /// This page has shown the video, so its disappearing later means the
    /// Mac removed it, not that the link was never valid.
    @State private var wasShown = false
    /// This page is the one on screen; a page under a pushed page waits
    /// until it is back on top before going away.
    @State private var isOnTop = false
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
    }

    private func content(_ item: RemoteItem) -> some View {
        let facts = ItemFacts(item)
        let task = model.task(forItem: item.id)
        let more = MoreVideos(for: item, in: model.items)
        return ScrollView {
            VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
                VStack(alignment: .leading, spacing: 20) {
                    ArtworkHeader(item: item)
                    VStack(alignment: .leading, spacing: 20) {
                        heading(item, facts: facts)
                        primary(item, task: task)
                    }
                    .padding(.horizontal, Theme.margin)
                }
                if let more {
                    Shelf(
                        title: more.title,
                        items: more.items,
                        namespace: zoomNamespace ?? fallbackNamespace,
                        kind: more.kind,
                        sourceKey: "detail.\(item.id).more"
                    )
                }
                if !facts.rows.isEmpty {
                    InfoSection(rows: facts.rows)
                        .padding(.horizontal, Theme.margin)
                }
            }
            .padding(.bottom, 40)
        }
        // The cover starts at the top of the screen, as on the home page.
        .ignoresSafeArea(edges: .top)
        .onScrollGeometryChange(for: Bool.self) { geo in
            // Past the cover and the first line of the title.
            let scrolled = geo.contentOffset.y + geo.contentInsets.top
            return scrolled > geo.containerSize.width / Theme.cardAspect + 60
        } action: { _, shown in
            withAnimation(.easeInOut(duration: 0.2)) { titleShown = shown }
        }
        .scrollEdgeEffectStyle(titleShown ? .hard : nil, for: .top)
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
        .sheet(isPresented: $showingTranscript, onDismiss: {
            // Starting the player while the sheet is still leaving would
            // present over a dismissing sheet, and nothing would open.
            guard let start = transcriptStart else { return }
            transcriptStart = nil
            player.play(item, model: model, from: start, subtitles: subtitles)
        }) {
            if let subtitles {
                TranscriptSheet(subtitles: subtitles, mode: transcriptMode(for: subtitles)) { start in
                    transcriptStart = start
                    showingTranscript = false
                }
            }
        }
    }

    // MARK: Title

    private func heading(_ item: RemoteItem, facts: ItemFacts) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title)
                .font(.title2.bold())
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .accessibilityAddTraits(.isHeader)
            if !facts.infoLine.isEmpty {
                Text(facts.infoLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if !facts.badges.isEmpty {
                HStack(spacing: 6) {
                    ForEach(facts.badges, id: \.self) { Badge(text: $0) }
                }
                .padding(.top, 2)
            }
        }
    }

    // MARK: Main control

    /// Where Play sits: Play when there is something to play, else how far
    /// the Mac has got, else the one step it needs from the person. Exactly
    /// one primary button on the page.
    @ViewBuilder
    private func primary(_ item: RemoteItem, task: RemoteTask?) -> some View {
        let choice = PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders)
        let reason: PlaybackChoice.Unplayable? = if case let .unplayable(reason) = choice { reason } else { nil }
        let work = Work(item: item, task: task)
        Group {
            if reason == nil || item.state == .ready {
                playArea(item, task: task, reason: reason, work: work)
            } else if work.isStuck {
                HStack(alignment: .top, spacing: 12) {
                    stuck(task, prominent: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    moreMenu(item, canRestart: false, task: task)
                }
            } else {
                HStack(spacing: 12) {
                    workSlot(work)
                    moreMenu(item, canRestart: false, task: task)
                }
            }
        }
        .frame(maxWidth: Theme.maxButtonWidth, alignment: .leading)
    }

    @ViewBuilder
    private func playArea(_ item: RemoteItem, task: RemoteTask?, reason: PlaybackChoice.Unplayable?, work: Work) -> some View {
        let resume = model.resumePoint(for: item)
        let disabled = reason != nil || !model.isOnline || player.isStarting
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                playButton(item, resume: resume)
                    .disabled(disabled)
                moreMenu(item, canRestart: resume != nil && !disabled, task: task)
            }
            if let message = player.message ?? reason.map(PlaybackLauncher.explain) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if !model.isOnline {
                offlineLine
            }
            if work.isStuck {
                // Play is already the page's primary button.
                stuck(task, prominent: false)
                    .padding(.top, 4)
            } else if work.isActive {
                Text([work.status, work.left].compactMap { $0 }.joined(separator: " · "))
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if let reason = work.waitingReason {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
        }
    }

    private func playButton(_ item: RemoteItem, resume: Double?) -> some View {
        VStack(spacing: 10) {
            Button {
                player.play(item, model: model, subtitles: subtitles)
            } label: {
                HStack(spacing: 8) {
                    if player.isStarting {
                        ProgressView()
                    } else {
                        Image(systemName: "play.fill")
                    }
                    ViewThatFits(in: .horizontal) {
                        Text(model.playTitle(for: item))
                        Text("继续播放")
                    }
                }
                .font(.headline)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 36)
            }
            .primaryButton()
            .accessibilityLabel(resume == nil ? "播放" : "继续播放")
            .accessibilityValue(model.remainingWords(for: item) ?? "")
            // How far in, at a glance; the time left is on the button.
            if resume != nil, let fraction = model.positions.fraction(for: item.id) {
                ProgressView(value: min(max(fraction, 0), 1))
                    .tint(.primary)
                    .accessibilityHidden(true)
            }
        }
    }

    /// How far the Mac has got, in Play's place, while there is nothing to
    /// play yet.
    private func workSlot(_ work: Work) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(work.status)
                Spacer(minLength: 8)
                if let left = work.left {
                    Text(left).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .monospacedDigit()
            if work.isMoving {
                if let share = work.share {
                    ProgressView(value: min(max(share, 0), 1))
                } else {
                    ProgressView()
                }
            } else if let share = work.share {
                // Paused or queued partway: where it stopped, not moving.
                ProgressView(value: min(max(share, 0), 1))
                    .tint(.secondary)
            }
            if let reason = work.waitingReason {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
        .accessibilityElement(children: .combine)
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
        // Never empty: marking watched is always possible.
        Menu {
            if canRestart {
                Section {
                    Button("从头播放", systemImage: "arrow.counterclockwise") {
                        player.play(item, model: model, from: 0, subtitles: subtitles)
                    }
                }
            }
            Section {
                if model.positions.isWatched(item.id) {
                    Button("标为未看", systemImage: "circle") { model.positions.clear(item.id) }
                } else {
                    Button("标为已看", systemImage: "checkmark.circle") { model.positions.markWatched(item.id) }
                }
            }
            // Only once the text is here, so the row never opens an empty sheet.
            if let subtitles, !subtitles.cues.isEmpty {
                Section {
                    Button("字幕全文", systemImage: "text.alignleft") { showingTranscript = true }
                }
            }
            // Pause, continue and cancel; paying is never in here.
            if let task {
                Section {
                    TaskTransportButtons(task: task, request: $taskRequest)
                }
            }
        } label: {
            Label("更多", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
                .font(.headline)
                .frame(width: 36, height: 36)
        }
        .glassCircle()
    }

    /// Why Play is grey, and the one thing to do about it.
    private var offlineLine: some View {
        HStack(spacing: 6) {
            if model.link == .connecting {
                Text("正在连接 Mac…")
                    .foregroundStyle(.secondary)
            } else {
                Text("Mac 未连接")
                    .foregroundStyle(.secondary)
                Button("重试") { model.connect() }
            }
        }
        .font(.footnote)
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

// MARK: - More videos

/// The row after the main control, by the home shelves' rule: a tag this
/// video shares with three or more others names the row; else shared tags,
/// then the same site, then newest. Fewer than three: no row.
private struct MoreVideos {
    let title: String
    let items: [RemoteItem]
    let kind: ShelfKind?

    init?(for item: RemoteItem, in all: [RemoteItem]) {
        let others = all.filter { $0.id != item.id && $0.state == .ready }
        var best: (tag: String, items: [RemoteItem])?
        for tag in item.tags {
            let tagged = others.filter { $0.tags.contains(tag) }
            if tagged.count >= 3, tagged.count > (best?.items.count ?? 0) { best = (tag, tagged) }
        }
        if let best {
            title = best.tag
            kind = .tag(best.tag)
            items = Array(best.items.sorted { $0.addedAt > $1.addedAt }.prefix(10))
            return
        }
        let tags = Set(item.tags)
        let sharesTag: (RemoteItem) -> Bool = { !tags.isDisjoint(with: $0.tags) }
        let sameSite: (RemoteItem) -> Bool = { item.site != nil && $0.site == item.site }
        let sorted = others.sorted { a, b in
            if sharesTag(a) != sharesTag(b) { return sharesTag(a) }
            if sameSite(a) != sameSite(b) { return sameSite(a) }
            return a.addedAt > b.addedAt
        }
        guard sorted.count >= 3 else { return nil }
        title = "更多视频"
        kind = nil
        items = Array(sorted.prefix(10))
    }
}

// MARK: - Facts

/// What the page says about a video, in everyday words. Unknown facts are
/// left out rather than shown as blanks.
private struct ItemFacts {
    struct Row: Hashable {
        let label: String
        let value: String
    }

    let infoLine: String
    let badges: [String]
    let rows: [Row]

    init(_ item: RemoteItem) {
        let duration = RemoteWording.duration(item.duration)
        let track = item.subtitleTracks.first
        let original = track?.originalLanguage.flatMap(RemoteWording.languageName)
        let translation = track?.targetLanguage.flatMap(RemoteWording.languageName)
        // The sharpest copy the Mac keeps.
        let best = item.files.compactMap(\.video).max { min($0.width, $0.height) < min($1.width, $1.height) }
        let quality = Format.resolution(best)

        infoLine = [item.site, duration, Self.shortDate(item.addedAt)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")

        var badges: [String] = []
        if let original, let translation, original != translation,
           let a = translation.first, let b = original.first {
            // "中日双语": one character per language, as people say it.
            badges.append("\(a)\(b)双语")
        } else if let words = RemoteWording.subtitleLanguage(item.subtitleTracks) {
            badges.append(words)
        }
        // Only worth a badge when it is better than the usual.
        if let quality, quality == "4K" || quality == "2K" { badges.append(quality) }
        if item.hasScreenText { badges.append("画面翻译") }
        self.badges = Array(badges.prefix(3))

        var rows: [Row] = []
        if let site = item.site, !site.isEmpty { rows.append(Row(label: "来源", value: site)) }
        if let duration { rows.append(Row(label: "时长", value: duration)) }
        rows.append(Row(label: "添加时间", value: Format.date(item.addedAt)))
        // Language names, as the player's subtitle menu says them; no row
        // when they are unknown.
        let languages = [original, translation].compactMap { $0 }.reduce(into: [String]()) { list, name in
            if !list.contains(name) { list.append(name) }
        }
        if !languages.isEmpty { rows.append(Row(label: "字幕", value: languages.joined(separator: " · "))) }
        if !item.tags.isEmpty { rows.append(Row(label: "标签", value: item.tags.joined(separator: "、"))) }
        self.rows = rows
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

// MARK: - Header

/// The cover, whole and uncropped. The system extends it, mirrored and
/// blurred, into the space under the bars above it.
private struct ArtworkHeader: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let item: RemoteItem

    var body: some View {
        // Sized by the width offered, never by the image: a cover that
        // sizes itself keeps its landscape width after a rotation.
        Color.clear
            .aspectRatio(Theme.cardAspect, contentMode: .fit)
            .overlay { CoverImage(item: item, points: 430) }
            .clipped()
            .backgroundExtensionEffect(isEnabled: !reduceTransparency)
            .accessibilityHidden(true)
    }
}

/// A small outlined capsule: one fact worth seeing before pressing Play.
private struct Badge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .overlay { Capsule().strokeBorder(.tertiary, lineWidth: 1) }
    }
}

// MARK: - Sections

private struct SectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.title3.bold())
            .accessibilityAddTraits(.isHeader)
    }
}

/// The facts again, as a list to look something up in.
private struct InfoSection: View {
    let rows: [ItemFacts.Row]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(text: "信息")
            VStack(spacing: 0) {
                ForEach(rows, id: \.self) { row in
                    if row != rows.first { Divider() }
                    LabeledContent(row.label) {
                        Text(row.value)
                            .multilineTextAlignment(.trailing)
                    }
                    .font(.subheadline)
                    .padding(.vertical, 10)
                }
            }
        }
    }
}

// MARK: - Transcript

/// The subtitles as a list, opened from the More menu. Tapping a line asks
/// the page to play from there; the page waits for this sheet to close.
struct TranscriptSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// Wide enough for "1:08:23", and grows with the text size.
    @ScaledMetric(relativeTo: .caption) private var timeWidth: CGFloat = 52
    let subtitles: RemoteSubtitles
    let mode: SubtitleMode
    let play: (Double) -> Void

    var body: some View {
        NavigationStack {
            List(Array(subtitles.cues.enumerated()), id: \.offset) { _, cue in
                Button { play(cue.start) } label: {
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
                .buttonStyle(.plain)
                .accessibilityHint("从这里播放")
            }
            .listStyle(.plain)
            .navigationTitle("字幕全文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Only for reading: the system close button, as every
                // look-only sheet uses.
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
