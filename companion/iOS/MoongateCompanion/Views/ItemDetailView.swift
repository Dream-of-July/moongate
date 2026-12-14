import MoongateRemoteCore
import MoongateRemoteKit
import SwiftUI
import UIKit

/// Picks the file, fetches the subtitles and opens the player. One per
/// screen that can start playback.
@MainActor
@Observable
final class PlaybackLauncher {
    private(set) var isStarting = false
    private(set) var message: String?

    func play(_ item: RemoteItem, model: AppModel, from start: Double? = nil, subtitles cached: RemoteSubtitles? = nil) {
        guard !isStarting else { return }
        message = nil
        switch PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders) {
        case let .unplayable(reason):
            message = Self.explain(reason)
        case let .play(file, soft):
            isStarting = true
            Task {
                defer { isStarting = false }
                var subs: RemoteSubtitles? = nil
                if soft {
                    if let cached { subs = cached } else { subs = await model.subtitles(for: item) }
                }
                let stored = SubtitleMode(rawValue: UserDefaults.standard.string(forKey: "subtitleMode") ?? "") ?? .bilingual
                let mode = stored.resolved(for: subs)
                let at = start ?? ResumePolicy.startTime(stored: model.positions.position(for: item.id), duration: item.duration ?? 0)
                let session = PlayerSession(
                    item: item, file: file, url: model.bridge.url(for: file),
                    subtitles: subs, mode: mode, positions: model.positions
                )
                session.onFailure = { [weak self] text in self?.message = text }
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                session.present(startAt: at)
            }
        }
    }

    /// Plain words: why it cannot play is the Mac's business, not the viewer's.
    static func explain(_ reason: PlaybackChoice.Unplayable) -> String {
        switch reason {
        case .noVideo: return "这个视频在 Mac 上找不到了"
        case .codec, .container: return "这个视频暂时不能在手机上播放"
        }
    }
}

struct ItemDetailView: View {
    @Environment(AppModel.self) private var model
    let itemID: String

    @State private var player = PlaybackLauncher()
    @State private var subtitles: RemoteSubtitles?
    @State private var showingTranscript = false
    @AppStorage("subtitleMode") private var storedMode = SubtitleMode.bilingual.rawValue

    var body: some View {
        if let item = model.item(itemID) {
            content(item)
        } else {
            ContentUnavailableView("这个视频已不在 Mac 上", systemImage: "film")
        }
    }

    private func content(_ item: RemoteItem) -> some View {
        let canPlay: Bool = { if case .play = PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders) { return true } else { return false } }()
        let resume = model.positions.position(for: item.id).flatMap { ResumePolicy.startTime(stored: $0, duration: item.duration ?? 0) }
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PosterHeader(item: item)
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.title)
                            .font(.title2.bold())
                            .lineLimit(3)
                        Text(Self.metaLine(item))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if item.state == .ready {
                        actions(item, canPlay: canPlay, resume: resume)
                    } else {
                        ProcessingLine(item: item)
                    }
                    if let message = player.message ?? (item.state == .ready && !canPlay ? "这个视频暂时不能在手机上播放" : nil) {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, -28)
            }
            .padding(.bottom, 40)
        }
        .ignoresSafeArea(edges: .top)
        .scrollIndicators(.hidden)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(item.id)-\(model.isOnline)") {
            if subtitles == nil { subtitles = await model.subtitles(for: item) }
        }
        .sheet(isPresented: $showingTranscript) {
            if let subs = subtitles {
                TranscriptSheet(title: item.title, subtitles: subs, mode: mode(for: subs)) { start in
                    showingTranscript = false
                    player.play(item, model: model, from: start, subtitles: subs)
                }
            }
        }
    }

    @ViewBuilder
    private func actions(_ item: RemoteItem, canPlay: Bool, resume: Double?) -> some View {
        let disabled = !canPlay || !model.isOnline || player.isStarting
        HStack(spacing: 12) {
            Button {
                player.play(item, model: model, subtitles: subtitles)
            } label: {
                VStack(spacing: 2) {
                    HStack(spacing: 8) {
                        if player.isStarting { ProgressView().tint(.white) } else { Image(systemName: "play.fill") }
                        Text(resume == nil ? "播放" : "继续播放")
                    }
                    .font(.headline)
                    if let resume, let left = Self.remaining(item.duration, from: resume) {
                        Text(left).font(.caption2).opacity(0.85)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(disabled)

            Menu {
                if resume != nil {
                    Button("从头播放", systemImage: "arrow.counterclockwise") {
                        player.play(item, model: model, from: 0, subtitles: subtitles)
                    }
                    .disabled(disabled)
                }
                let modes = SubtitleMode.available(for: subtitles)
                if modes.count > 1 {
                    Picker(selection: $storedMode) {
                        ForEach(modes, id: \.self) { Text(Self.label($0)).tag($0.rawValue) }
                    } label: {
                        Label("字幕", systemImage: "captions.bubble")
                    }
                    .pickerStyle(.menu)
                }
                if let subs = subtitles, !subs.cues.isEmpty {
                    Button("查看字幕全文", systemImage: "text.alignleft") { showingTranscript = true }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.headline)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityLabel("更多")
        }
    }

    private func mode(for subs: RemoteSubtitles) -> SubtitleMode {
        (SubtitleMode(rawValue: storedMode) ?? .bilingual).resolved(for: subs)
    }

    static func label(_ mode: SubtitleMode) -> String {
        switch mode {
        case .bilingual: return "双语"
        case .original: return "仅原文"
        case .translation: return "仅中文"
        case .off: return "关闭"
        }
    }

    /// "YouTube · 1 小时 8 分钟 · 中文字幕": where, how long, whether it has subtitles.
    static func metaLine(_ item: RemoteItem) -> String {
        var parts: [String] = []
        if let site = item.site { parts.append(site) }
        if let d = Format.longDuration(item.duration) { parts.append(d) }
        if let track = item.subtitleTracks.first {
            parts.append(track.targetLanguage == nil ? "原文字幕" : "\(Format.language(track.targetLanguage) ?? "")字幕")
        }
        return parts.joined(separator: " · ")
    }

    static func remaining(_ duration: Double?, from position: Double) -> String? {
        guard let duration, duration > position else { return nil }
        let m = Int(((duration - position) / 60).rounded(.up))
        return m >= 60 ? "剩余 \(m / 60) 小时 \(m % 60) 分钟" : "剩余 \(m) 分钟"
    }
}

/// The cover, large, fading into the page.
struct PosterHeader: View {
    let item: RemoteItem

    var body: some View {
        CoverImage(item: item, points: 430)
            .aspectRatio(4 / 3, contentMode: .fill)
            .containerRelativeFrame(.horizontal)
            .clipped()
            .overlay {
                LinearGradient(
                    stops: [.init(color: .clear, location: 0.55), .init(color: Color(.systemBackground), location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .accessibilityHidden(true)
    }
}

/// What the Mac is doing with an item that is not ready yet.
struct ProcessingLine: View {
    let item: RemoteItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if item.state == .processing {
                if let p = item.progress { ProgressView(value: p) } else { ProgressView().frame(maxWidth: .infinity, alignment: .leading) }
            }
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var text: String {
        switch item.state {
        case .processing: return item.activity ?? "Mac 正在处理"
        case .needsAttention: return "需要在 Mac 上看一下"
        case .failed: return "没有处理完成，可以在 Mac 上重试"
        case .ready: return ""
        }
    }
}

/// The subtitles as a list, opened from the More menu; tapping a line plays from it.
struct TranscriptSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let subtitles: RemoteSubtitles
    let mode: SubtitleMode
    let play: (Double) -> Void

    var body: some View {
        NavigationStack {
            List(Array(subtitles.cues.enumerated()), id: \.offset) { _, cue in
                Button { play(cue.start) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        Text(Format.duration(max(cue.start, 0.5)) ?? "0:00")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .frame(width: 44, alignment: .leading)
                        VStack(alignment: .leading, spacing: 3) {
                            let lines = (mode == .off ? SubtitleMode.bilingual : mode).lines(for: cue)
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                Text(line.text)
                                    .font(line.role == .main ? .body : .subheadline)
                                    .foregroundStyle(line.role == .main ? .primary : .secondary)
                            }
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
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
    }
}

/// The paired Mac, in plain words: is it there, and a way out.
struct MacSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(model.pairing?.hostName ?? "Mac")
                        .font(.title2.bold())
                    HStack(spacing: 6) {
                        Circle().fill(dotColor).frame(width: 8, height: 8)
                        Text(stateText)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    if model.route?.kind == .relay, model.isOnline {
                        Text("Mac 和手机连在同一个 Wi-Fi 时会更快。")
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.top, 8)

                VStack(spacing: 10) {
                    if !model.isOnline {
                        Button { model.connect() } label: {
                            Text("重新连接").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .disabled(model.link == .connecting)
                    }
                    Button(role: .destructive) { confirmForget = true } label: {
                        Text("解除配对").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("解除和这台 Mac 的配对？", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("解除配对", role: .destructive) {
                    model.forgetMac()
                    dismiss()
                }
            } message: {
                Text("之后要再扫一次 Mac 上的二维码。")
            }
        }
        .presentationDetents([.height(360), .large])
    }

    private var dotColor: Color {
        switch model.link {
        case .online: return .green
        case .connecting: return .orange
        default: return .gray
        }
    }

    private var stateText: String {
        switch model.link {
        case .online: return model.route?.kind == .relay ? "已连接 · 较慢" : "已连接"
        case .connecting: return "正在连接…"
        case .offline: return "未连接"
        case .unpaired: return "未配对"
        }
    }
}
