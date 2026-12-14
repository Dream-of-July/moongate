import MoongateRemoteCore
import MoongateRemoteKit
import SwiftUI
import UIKit

/// One video's page: artwork, what it is, one Play button, then quieter
/// sections below. Nothing technical, and the subtitle text stays behind
/// the menu.
struct ItemDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.itemZoomNamespace) private var zoomNamespace
    /// Used only when no tab set a namespace, so the shelf still has one.
    @Namespace private var fallbackNamespace
    let itemID: String

    @State private var player = PlaybackLauncher()
    @State private var subtitles: RemoteSubtitles?
    @State private var showingTranscript = false
    /// The line tapped in the transcript; playback starts once the sheet is gone.
    @State private var transcriptStart: Double?
    /// Shared with the player, so the transcript reads the way the video does.
    @AppStorage("subtitleMode") private var storedMode = SubtitleMode.bilingual.rawValue

    var body: some View {
        if let item = model.item(itemID) {
            content(item)
        } else {
            ContentUnavailableView("这个视频已不在 Mac 上", systemImage: "film")
        }
    }

    private func content(_ item: RemoteItem) -> some View {
        let facts = ItemFacts(item)
        let task = model.task(forItem: item.id)
        let more = moreVideos(than: item)
        return ScrollView {
            VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
                VStack(alignment: .leading, spacing: 20) {
                    ArtworkHeader(item: item)
                    VStack(alignment: .leading, spacing: 20) {
                        heading(item, facts: facts)
                        actions(item)
                    }
                    .padding(.horizontal, Theme.margin)
                }
                if item.state != .ready || task != nil {
                    WorkSection(item: item, task: task)
                        .padding(.horizontal, Theme.margin)
                }
                if !facts.rows.isEmpty {
                    InfoSection(rows: facts.rows)
                        .padding(.horizontal, Theme.margin)
                }
                if !more.isEmpty {
                    Shelf(title: "更多视频", items: more, namespace: zoomNamespace ?? fallbackNamespace)
                }
            }
            .padding(.bottom, 40)
        }
        .navigationBarTitleDisplayMode(.inline)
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

    // MARK: Play

    @ViewBuilder
    private func actions(_ item: RemoteItem) -> some View {
        let choice = PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders)
        let reason: PlaybackChoice.Unplayable? = if case let .unplayable(reason) = choice { reason } else { nil }
        // A video still being made has nothing to play yet: the section
        // below says what the Mac is doing, so no dead button here.
        if reason == nil || item.state == .ready {
            let resume = ResumePolicy.startTime(stored: model.positions.position(for: item.id), duration: item.duration ?? 0)
            let disabled = reason != nil || !model.isOnline || player.isStarting
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    playButton(item, resume: resume)
                        .disabled(disabled)
                    moreMenu(item, canRestart: resume != nil && !disabled)
                }
                .frame(maxWidth: Theme.maxButtonWidth)
                if let message = player.message ?? reason.map(PlaybackLauncher.explain) {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if !model.isOnline {
                    offlineLine
                }
            }
        }
    }

    private func playButton(_ item: RemoteItem, resume: Double?) -> some View {
        let left = resume.flatMap { RemoteWording.remaining((item.duration ?? 0) - $0) }
        return VStack(spacing: 8) {
            Button {
                player.play(item, model: model, subtitles: subtitles)
            } label: {
                VStack(spacing: 1) {
                    HStack(spacing: 8) {
                        if player.isStarting {
                            ProgressView()
                        } else {
                            Image(systemName: "play.fill")
                        }
                        Text(resume == nil ? "播放" : "继续播放")
                    }
                    .font(.headline)
                    if let left {
                        Text(left)
                            .font(.caption)
                            .opacity(0.8)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .accessibilityLabel(resume == nil ? "播放" : "继续播放")
            .accessibilityValue(left ?? "")
            // How far in, at a glance; the words are already on the button.
            if resume != nil, let fraction = model.positions.fraction(for: item.id) {
                ProgressView(value: min(max(fraction, 0), 1))
                    .tint(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private func moreMenu(_ item: RemoteItem, canRestart: Bool) -> some View {
        // Never empty: marking watched is always possible.
        Menu {
            if canRestart {
                Button("从头播放", systemImage: "arrow.counterclockwise") {
                    player.play(item, model: model, from: 0, subtitles: subtitles)
                }
            }
            if model.positions.isWatched(item.id) {
                Button("标为未看", systemImage: "circle") { model.positions.clear(item.id) }
            } else {
                Button("标为已看", systemImage: "checkmark.circle") { model.positions.markWatched(item.id) }
            }
            // Only once the text is here, so the row never opens an empty sheet.
            if let subtitles, !subtitles.cues.isEmpty {
                Button("查看字幕全文", systemImage: "text.alignleft") { showingTranscript = true }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.headline)
                .frame(width: 36, height: 36)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .accessibilityLabel("更多")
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

    /// Still called by the home hero; the words are the shared ones.
    static func metaLine(_ item: RemoteItem) -> String { RemoteWording.infoLine(item) }

    private func transcriptMode(for subtitles: RemoteSubtitles) -> SubtitleMode {
        let mode = (SubtitleMode(rawValue: storedMode) ?? .bilingual).resolved(for: subtitles)
        // "Off" hides subtitles on the video; a transcript still needs text.
        return mode == .off ? SubtitleMode.bilingual.resolved(for: subtitles) : mode
    }

    /// Other finished videos: same site first, then newest.
    private func moreVideos(than item: RemoteItem) -> [RemoteItem] {
        let others = model.items.filter { $0.id != item.id && $0.state == .ready }
        let sameSite: (RemoteItem) -> Bool = { item.site != nil && $0.site == item.site }
        let sorted = others.sorted { a, b in
            if sameSite(a) != sameSite(b) { return sameSite(a) }
            return a.addedAt > b.addedAt
        }
        return Array(sorted.prefix(10))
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
        let added = Format.date(item.addedAt)
        let track = item.subtitleTracks.first
        let original = track?.originalLanguage.flatMap(RemoteWording.languageName)
        let translation = track?.targetLanguage.flatMap(RemoteWording.languageName)
        // The sharpest copy the Mac keeps.
        let best = item.files.compactMap(\.video).max { min($0.width, $0.height) < min($1.width, $1.height) }
        let quality = Format.resolution(best)

        infoLine = [item.site, duration, added]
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
        if item.hasScreenText { badges.append("画面文字") }
        self.badges = Array(badges.prefix(3))

        var rows: [Row] = []
        if let site = item.site, !site.isEmpty { rows.append(Row(label: "来源", value: site)) }
        if let duration { rows.append(Row(label: "时长", value: duration)) }
        rows.append(Row(label: "添加时间", value: added))
        if track != nil {
            let languages: [String]
            if let original, let translation, original != translation {
                languages = [original, translation]
            } else {
                languages = [translation ?? original].compactMap { $0 }
            }
            rows.append(Row(label: "字幕", value: languages.isEmpty ? "有" : languages.joined(separator: "、")))
        }
        if let quality { rows.append(Row(label: "画质", value: quality)) }
        if !item.tags.isEmpty { rows.append(Row(label: "标签", value: item.tags.joined(separator: "、"))) }
        self.rows = rows
    }
}

// MARK: - Header

/// The cover, whole, on a blurred and darkened copy of itself that runs up
/// under the navigation bar and fades into the page below.
private struct ArtworkHeader: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let item: RemoteItem

    /// How far the backdrop reaches past the cover, where it fades out.
    private let fade: CGFloat = 28

    var body: some View {
        // Sized by the width offered, never by the image: a cover that
        // sizes itself keeps its landscape width after a rotation.
        Color.clear
            .aspectRatio(Theme.cardAspect, contentMode: .fit)
            .overlay { CoverImage(item: item, points: 430) }
            .clipped()
            .padding(.bottom, fade)
            .background { backdrop }
            .accessibilityHidden(true)
    }

    private var backdrop: some View {
        Color.black
            .overlay {
                if !reduceTransparency {
                    // A small copy is enough for a blur, and it is cached.
                    CoverImage(item: item, points: 120)
                        .blur(radius: 40)
                        .opacity(0.55)
                }
            }
            .clipped()
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: fade)
                }
            }
            // Reach above the page: under the navigation bar, and further
            // when the page is pulled down.
            .padding(.top, -600)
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

/// What the Mac is doing with this video, and what can be done from here.
private struct WorkSection: View {
    let item: RemoteItem
    let task: RemoteTask?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(text: title)
            VStack(alignment: .leading, spacing: 12) {
                if isWorking {
                    progress
                } else if let plain {
                    Text(plain)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let task {
                    TaskControls(task: task)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: Theme.cardRadius))
        }
    }

    private var stage: RemoteStage? { task?.stage ?? item.stage }
    private var share: Double? { task?.progress ?? item.progress }

    /// Stopped for a reason, as opposed to moving or waiting its turn.
    private var isStuck: Bool {
        if let task { return task.attention != nil || task.state == .failed }
        return item.state == .needsAttention || item.state == .failed
    }

    private var isWorking: Bool { !isStuck }

    private var title: String {
        guard isStuck else { return "正在处理" }
        let failed = task.map { $0.state == .failed } ?? (item.state == .failed)
        return RemoteWording.status(failed ? .failed : .needsAttention)
    }

    /// One plain line, only when the task controls have nothing to say.
    private var plain: String? {
        if let task, task.attention != nil || task.message != nil { return nil }
        let failed = task.map { $0.state == .failed } ?? (item.state == .failed)
        return failed ? "没有完成，可以在 Mac 上重试" : "需要在 Mac 上看一下"
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(stage.map { RemoteWording.status($0, progress: share) } ?? "正在处理")
                Spacer()
                if let left = RemoteWording.remaining(task?.remainingSeconds) {
                    Text(left).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .monospacedDigit()
            if let stage, RemoteWording.isMoving(stage) {
                if let share {
                    ProgressView(value: min(max(share, 0), 1))
                } else {
                    ProgressView()
                }
            }
        }
        .accessibilityElement(children: .combine)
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
                    .font(.footnote)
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
            .navigationTitle("字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
