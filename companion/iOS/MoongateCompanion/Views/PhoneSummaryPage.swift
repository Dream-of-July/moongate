import MoongateRemoteCore
import MoongateRemoteKit
import MoongateStream
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension AppModel {
    /// Mac may already have a summary even if its transcript hasn't arrived yet.
    func offersSummary(for item: RemoteItem) -> Bool {
        (can(.summary) || can(.minutes)) && summaryRoute(item) == .mac && !item.subtitleTracks.isEmpty
    }
}

/// A separate subtitle action, never a jump to a frame's reported clock.
struct SummaryPictureCaptionControl {
    let canJump: @MainActor (RemoteSummary.CueReference) -> Bool
    let jump: @MainActor (RemoteSummary.CueReference) -> Void
}

/// Opening the reader only looks up an existing edition. A model request
/// starts exclusively from the confirmation button and never from a view task.
struct PhoneSummaryPage: View {
    let item: RemoteItem
    /// Only a complete track can be sent. A web player's running fragments
    /// remain readable in the transcript, never as a full-video summary.
    let subtitles: RemoteSubtitles?
    let media: URL?
    /// The active complete track is separate from the packet frozen for generation.
    let currentExportTrack: @MainActor () -> RemoteSubtitles?
    let play: ((Double) -> Void)?
    var pictureCaptionControl: SummaryPictureCaptionControl? = nil
    var deferredJump: (@MainActor (RemoteSummary.ReadingJump) -> Void)? = nil
    /// Item Details can read old summaries without presenting their cached
    /// subtitle packet as the mounted player's current selection.
    var currentReadingTrack: (@MainActor () -> RemoteSubtitles?)? = nil
    var canSeekReadingCitation: (@MainActor (RemoteSummary.CueReference) -> Bool)? = nil

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var result: RemoteSummary?
    @State private var approval: PhoneKey.Approval?
    @State private var generation: Task<Void, Never>?
    @State private var problem: String?
    @State private var reading = true
    @State private var attempt = 0

    @State private var macState: SummaryState?
    @State private var busyOnMac = false
    @State private var sourceHost: String?
    @State private var waiting = false
    @State private var offlineEdition = false
    @State private var exportDocument: SummaryFileExport?
    @State private var showingExporter = false
    @State private var exportFailed = false
    @State private var exportIssue = ""

    private var route: SummaryRoute { model.summaryRoute(item) }

    var body: some View {
        NavigationStack {
            Group {
                if let result {
                    let selected = readingTrack()
                    let evidence = result.evidence(in: selected)
                    SummaryReader(item: item, summary: result, evidence: evidence, hasSelectedTrack: selected != nil,
                                  play: readerNavigation, canSeekCitation: canSeekCitation, offlineEdition: offlineEdition,
                                  pictureCaptionControl: currentPictureCaptionControl(for: result, evidence: evidence))
                } else if busyOnMac {
                    VStack(spacing: 12) {
                        ProgressView("Mac 正在生成总结…")
                        Text("关闭后仍会继续").font(.footnote).foregroundStyle(.secondary)
                    }
                } else if waiting && route != .mac {
                    ContentUnavailableView("等待 Mac 重连", systemImage: "laptopcomputer",
                                           description: Text("Mac 可能仍在生成，重连后会自动检查。"))
                } else if reading {
                    ProgressView("正在读取总结…")
                } else if generation != nil {
                    VStack(spacing: 20) {
                        ProgressView("正在生成总结…")
                        Button("停止生成", role: .cancel) { stop() }
                    }
                } else if case let .offer(id, service, name, count) = macState, route == .mac {
                    offer(service: service, name: name, count: count, mac: true) {
                        guard let sourceHost, sourceHost == model.pairing?.hostID else { attempt += 1; return }
                        model.markMacGeneration(item.id, host: sourceHost, started: true)
                        waiting = true
                        generation = Task {
                            await requestMac(.generate(offer: id), host: sourceHost)
                            if !Task.isCancelled {
                                generation = nil
                                if result == nil && route != .mac { attempt += 1 }
                            }
                        }
                    }
                } else if let subtitles, !subtitles.cues.isEmpty, route == .phone || route == .offlineCopy {
                    if let approval {
                        offer(service: approval.endpoint.origin, name: approval.endpoint.model,
                              count: subtitles.cues.count, mac: false) {
                            generate(subtitles, approval: approval)
                        }
                    } else {
                        ContentUnavailableView {
                            Label("选择 AI 服务", systemImage: "key")
                        } description: {
                            Text("在这台设备上添加 API 密钥。")
                        } actions: { editor }
                    }
                } else {
                    ContentUnavailableView {
                        Label("暂时无法生成总结", systemImage: "text.document")
                    } description: {
                        Text(problem ?? "需要完整字幕才能生成总结。")
                    } actions: {
                        if model.offersSummary(for: item) { Button("重试") { attempt += 1 } }
                    }
                }
            }
            .navigationTitle("AI 总结")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let result {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("存储总结", systemImage: "square.and.arrow.down") { prepareExport(result) }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { stop(); dismiss() }
                }
            }
        }
        .fileExporter(isPresented: $showingExporter, document: exportDocument, contentType: .zip,
                      defaultFilename: "AI 总结") { outcome in
            exportDocument = nil
            if case .failure = outcome {
                exportIssue = "未能写入文件，请重试。"
                exportFailed = true
            }
        }
        .alert("无法存储总结", isPresented: $exportFailed) {} message: {
            Text(exportIssue)
        }
        .task(id: attempt) { await readExisting() }
        .onChange(of: route) { if generation == nil && result == nil { attempt += 1 } }
        .onChange(of: model.pairing?.hostID) { if generation == nil && result == nil { attempt += 1 } }
        .onDisappear { stop() }
    }

    private func readingTrack() -> RemoteSubtitles? { currentReadingTrack?() }

    private func canSeekCitation(_ cue: RemoteSummary.CueReference) -> Bool {
        if let canSeekReadingCitation { return canSeekReadingCitation(cue) }
        // The existing full-screen caption control already proves the
        // mounted player, subtitle edition and exact seek bounds. This is
        // caption evidence only and doesn't attest image capture time.
        return pictureCaptionControl?.canJump(cue) ?? false
    }

    private var readerNavigation: (@MainActor (RemoteSummary.ReadingJump) -> Void)? {
        guard play != nil || deferredJump != nil else { return nil }
        return { anchor in
            if let seconds = anchor.unlinkedDestination {
                if let deferredJump { deferredJump(anchor) } else { play?(seconds) }
                return
            }
            guard let cue = anchor.verifiedCitation(in: readingTrack()), canSeekCitation(cue) else { return }
            if let deferredJump { deferredJump(anchor) } else { play?(cue.start) }
        }
    }

    private func currentPictureCaptionControl(
        for summary: RemoteSummary, evidence: RemoteSummary.EvidenceContext?
    ) -> SummaryPictureCaptionControl? {
        guard let control = pictureCaptionControl, let active = evidence else { return nil }
        return SummaryPictureCaptionControl(
            canJump: { ref in active.verified(ref) == ref && control.canJump(ref) },
            jump: { ref in
                guard summary.evidence(in: currentExportTrack())?.verified(ref) == ref else { return }
                control.jump(ref)
            }
        )
    }

    private func prepareExport(_ summary: RemoteSummary) {
        do {
            let snapshot = try SummaryMarkdown(title: item.title, summary: summary, selectedTrack: currentExportTrack())
            exportDocument = SummaryFileExport(snapshot: snapshot)
            showingExporter = true
        } catch {
            exportIssue = (error as? SummaryMarkdown.Failure) == .editionChanged
                ? "字幕已更改，请重新打开总结。" : "总结过大，无法存储。"
            exportFailed = true
        }
    }

    private var editor: some View {
        NavigationLink {
            SubtitleServiceEditor(service: approval?.endpoint.service, title: "AI 服务") { service in
                approval = PhoneKey.approval(service)
                problem = nil
            }
        } label: {
            Text(approval == nil ? "设置 API" : "更换服务")
                .frame(minHeight: 44)
        }
    }

    private func offer(service: String, name: String, count: Int, mac: Bool,
                       confirm: @escaping () -> Void) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(item.title).font(.title2.bold())
                Label(mac ? "Mac · \(name)" : "本机 · \(name)", systemImage: mac ? "laptopcomputer" : "iphone")
                    .font(.headline)
                Text("将标题和 \(count) 条字幕发送至 \(service)，可能产生费用。")
                    .foregroundStyle(.secondary)
                if !mac, route == .offlineCopy, model.summaryOwner(item) != nil {
                    Text("Mac 已离线，重连后自动同步总结。").font(.footnote).foregroundStyle(.secondary)
                }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
                Button(action: confirm) {
                    Text(mac ? "在 Mac 上生成" : "在本机生成").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent).tint(.white).foregroundStyle(.black).controlSize(.large)
                if !mac { editor.frame(maxWidth: .infinity) }
            }
            .frame(maxWidth: 600, alignment: .leading)
            .padding(Theme.margin)
            .frame(maxWidth: .infinity)
        }
    }

    private func readExisting() async {
        guard result == nil, generation == nil else { return }
        reading = true
        problem = nil
        approval = nil
        macState = nil
        busyOnMac = false
        defer { if !Task.isCancelled { reading = false } }
        waiting = model.waitingForMacSummary(item.id)
        let status = model.downloads.download(item.id)?.minutesStatus
        if let subtitles, let saved = model.downloads.minutes(item.id),
           saved.revision == (try? subtitles.summaryRevision()), saved.hostID == model.summaryOwner(item),
           status != .synced || route != .mac {
            offlineEdition = true
            result = saved.result
            model.syncMinutes()
            return
        }
        if waiting && route != .mac { return }
        if route == .mac, let host = model.pairing?.hostID {
            sourceHost = host
            await requestMac(.inspect, host: host)
            return
        }
        if let subtitles, let existing = PhoneMinutes.cached(item: item, subtitles: subtitles) {
            result = existing
            return
        }
        let service = model.streams.entries.first { $0.id == item.id }?.translation
        approval = service.flatMap { PhoneKey.approval($0) } ?? PhoneMinutes.approval()
    }

    private func requestMac(_ action: SummaryAction, host: String) async {
        busyOnMac = action != .inspect
        defer { if !Task.isCancelled { busyOnMac = false } }
        do {
            if model.can(.minutes) {
                var state = try await model.summaryState(item.id, action: action, hostID: host)
                while case .working(let job) = state {
                    busyOnMac = true
                    waiting = true
                    model.markMacGeneration(item.id, host: host, started: true)
                    try await Task.sleep(for: .seconds(2))
                    state = try await model.summaryState(item.id, action: .progress(job: job), hostID: host)
                }
                model.markMacGeneration(item.id, host: host, started: false)
                waiting = false
                macState = state
                switch state {
                case .offer:
                    // Never charge for an edition the phone already prepared.
                    if let subtitles, let local = PhoneMinutes.cached(item: item, subtitles: subtitles) {
                        result = local
                    }
                    return
                case .failed(let issue):
                    problem = issue.message
                    return
                case .ready: break
                case .working: return
                }
            }
            guard model.can(.summary), model.pairing?.hostID == host else { throw CancellationError() }
            let saved: RemoteSummary = try await model.connectedClient(for: item.id)
                .call(.summary(itemID: item.id), timeout: 45)
            try Task.checkCancellation()
            guard model.pairing?.hostID == host else { return }
            model.markMacGeneration(item.id, host: host, started: false)
            waiting = false
            result = saved
        } catch {
            guard !Task.isCancelled else { return }
            macState = nil
            problem = model.can(.minutes) ? "未能读取 Mac 上的总结，请检查连接后重试。" : "请更新 Mac 上的月之门。"
        }
    }

    private func generate(_ subtitles: RemoteSubtitles, approval: PhoneKey.Approval) {
        guard generation == nil else { return }
        problem = nil
        let owner = route == .offlineCopy ? model.summaryOwner(item) : nil
        generation = Task { @MainActor in
            do {
                try Task.checkCancellation()
                let summary = try await PhoneMinutes.generate(item: item, subtitles: subtitles, media: media, approval: approval)
                try Task.checkCancellation()
                if let owner, model.summaryOwner(item) == owner {
                    let saved = DownloadStore.SavedMinutes(hostID: owner, revision: try subtitles.summaryRevision(),
                                                          result: summary)
                    try model.downloads.storeMinutes(saved, for: item.id)
                    offlineEdition = true
                    model.syncMinutes()
                }
                result = summary
            } catch {
                guard !Task.isCancelled else { return }
                if let issue = error as? SubtitleEndpoint.Problem {
                    switch issue {
                    case .format: problem = "总结格式不正确，请检查模型后重试。"
                    case .changed: problem = "服务已更改，请重新确认。"
                    default: problem = issue.errorDescription
                    }
                } else if error is DecodingError {
                    problem = "总结格式不正确，请重试。"
                } else {
                    problem = "生成失败，请检查网络和服务设置后重试。"
                }
                self.approval = PhoneKey.approval(approval.endpoint.service)
            }
            generation = nil
        }
    }

    private func stop() {
        generation?.cancel()
        generation = nil
    }
}


private extension SummaryState.Issue {
    var message: String {
        switch self {
        case .settings: "请在 Mac 设置中检查 AI 服务和密钥。"
        case .subtitles: "Mac 上还没有完整字幕。"
        case .changed: "字幕或服务已更改，请重新确认。"
        case .format: "总结格式有误，请检查 Mac 上的模型。"
        case .image: "Mac 无法截取画面，请检查视频和 FFmpeg。"
        case .failed: "生成失败，请检查 Mac 上的服务和网络。"
        case .conflict: "Mac 已有总结，请重新读取。"
        case .busy: "Mac 正在处理这份总结，请稍后再试。"
        case .tooLarge: "总结过大，请在 Mac 上查看。"
        }
    }
}

private struct SummaryReader: View {
    let item: RemoteItem
    let summary: RemoteSummary
    let evidence: RemoteSummary.EvidenceContext?
    let hasSelectedTrack: Bool
    let play: (@MainActor (RemoteSummary.ReadingJump) -> Void)?
    let canSeekCitation: @MainActor (RemoteSummary.CueReference) -> Bool
    var offlineEdition = false
    var pictureCaptionControl: SummaryPictureCaptionControl? = nil
    @Environment(AppModel.self) private var model

    @ViewBuilder private var syncNote: some View {
        switch model.downloads.download(item.id)?.minutesStatus {
        case .pending: Label("等待同步到 Mac", systemImage: "arrow.triangle.2.circlepath")
        case .conflict: Text("Mac 已有另一份总结，已保留两份。")
        case .changed: Text("Mac 字幕已更改，总结仅保存在本机。")
        case .tooLarge: Text("总结过大，仅保存在本机。")
        case .invalid: Text("总结无法合并，已保存在本机。")
        case .failed:
            if model.can(.minutes) {
                Button("重试同步到 Mac") {
                    try? model.downloads.setMinutesStatus(.pending, for: item.id)
                    model.syncMinutes()
                }.frame(minHeight: 44)
            } else { Text("等待 Mac 重连") }
        default: EmptyView()
        }
    }

    /// Some editions use the chapter leads as their overview and the title
    /// as a common root. Show those branches once, as the timed chapter map.
    private var chapterMapOnly: Bool {
        summary.relations.map(\.to) == summary.chapters.map(\.title)
            && summary.relations.allSatisfy { $0.label.isEmpty && $0.from == String(item.title.prefix(60)) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                Text(item.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 4) {
                    Text("添加于 \(item.addedAt.formatted(date: .abbreviated, time: .shortened))")
                    Text("基于 \(summary.cueCount) 条字幕")
                    if offlineEdition { syncNote }
                }
                .font(.footnote).foregroundStyle(.secondary)
                if summary.overview != summary.chapters.map(\.lead).joined(separator: "\n") {
                    Text(summary.overview).font(.title3).textSelection(.enabled)
                }
                if !chapterMapOnly { SummaryRelations(edges: summary.relations, evidence: evidence) }
                if summary.chapters.count > 1 {
                    Text("章节地图").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    ForEach(summary.chapters.indices, id: \.self) { index in
                        let chapter = summary.chapters[index]
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            jump(chapter.seconds, citing: chapter.evidence)
                            Text(chapter.title).font(.headline)
                        }
                    }
                }
                ForEach(summary.chapters.indices, id: \.self) { index in
                    chapter(summary.chapters[index], evidence: evidence)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(Theme.margin)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func chapter(_ chapter: RemoteSummary.Chapter, evidence: RemoteSummary.EvidenceContext?) -> some View {
        Divider()
        HStack(alignment: .firstTextBaseline) {
            Text(chapter.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            jump(chapter.seconds, citing: chapter.evidence)
        }
        if let cue = evidence?.verified(chapter.evidence, reportedStart: chapter.seconds) {
            Text(summaryCitationLabel(cue)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        if !chapter.lead.isEmpty {
            Text(chapter.lead).font(.title3).textSelection(.enabled)
        }
        if let picture = chapter.pictureReference(in: evidence), let image = UIImage(data: chapter.jpeg) {
            Image(uiImage: image).resizable().scaledToFit()
                .clipShape(.rect(cornerRadius: 12))
                .accessibilityLabel(chapter.title)

            switch picture {
            case .archive:
                Text("存档截图，取帧时间未核实。").font(.caption).foregroundStyle(.secondary)
            case .subtitleHint(let cue):
                HStack(spacing: 8) {
                    Text("截图参考：\(summaryCitationLabel(cue))（不是取帧时间）")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let pictureCaptionControl, pictureCaptionControl.canJump(cue) {
                        Button {
                            pictureCaptionControl.jump(cue)
                        } label: {
                            Image(systemName: "play.fill")
                                .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("跳到字幕")
                    }
                }
            }
        }
        ForEach(chapter.paragraphs.indices, id: \.self) { i in
            let paragraph = chapter.paragraphs[i]
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    // OCR prose stays readable, without claiming a playback
                    // clock from an unproven screenshot.
                    if paragraph.kind != "画面" { jump(paragraph.seconds, citing: paragraph.evidence) }
                    Text(label(paragraph.kind)).font(.subheadline).foregroundStyle(.secondary)
                }
                if let cue = evidence?.verified(paragraph.evidence, reportedStart: paragraph.seconds) {
                    Text(summaryCitationLabel(cue)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if paragraph.kind == "代码" || paragraph.kind == "code" {
                    ScrollView(.horizontal) {
                        Text(verbatim: paragraph.text)
                            .font(.system(.callout, design: .monospaced))
                            .fixedSize(horizontal: true, vertical: true)
                            .textSelection(.enabled)
                            .padding(12)
                    }
                    .background(.quaternary, in: .rect(cornerRadius: 10))
                } else {
                    Text(paragraph.text).textSelection(.enabled).lineSpacing(4)
                }
            }
        }
        SummaryRelations(edges: chapter.relations, evidence: evidence)
    }

    private func label(_ kind: String) -> String {
        switch kind {
        case "example": "案例"
        case "question": "待解问题"
        case "suggestion": "总结者建议"
        case "explanation": "讲者原意"
        case "code": "代码"
        case "代码", "案例", "行动", "画面", "要点", "问题": kind
        default: "正文"
        }
    }

    @ViewBuilder private func jump(_ seconds: Double, citing cue: RemoteSummary.CueReference?) -> some View {
        if seconds.isFinite, seconds >= 0, seconds < Double(Int.max) {
            let navigation = RemoteSummary.ReadingJump.resolve(seconds, citing: cue, evidence: evidence)
            let stamp = Text(Format.clock(seconds)).font(.subheadline.monospacedDigit()).fixedSize()
            if let navigation, let play, cue.map({ canSeekCitation($0) }) ?? true {
                Button { play(navigation) } label: {
                    stamp.frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .accessibilityHint("从这里播放")
            } else if cue != nil, navigation == nil {
                let unavailable = hasSelectedTrack && evidence == nil
                    ? "存档 \(Format.clock(seconds))" : "字幕未核实"
                Text(unavailable).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                stamp
            }
        }
    }
}

private func summaryCitationLabel(_ cue: RemoteSummary.CueReference) -> String {
    // The existing timeline stays independent. This label describes the
    // precise subtitle start (displayed to milliseconds), not a decoded frame.
    let tick = Int64((cue.start * 1_000).rounded(.down))
    let clock = Format.clock(Double(tick / 1_000)) + String(format: ".%03lld", tick % 1_000)
    return "字幕 \(cue.index + 1) · \(clock)"
}

private struct SummaryRelations: View {
    let edges: [RemoteSummary.Relation]
    let evidence: RemoteSummary.EvidenceContext?
    @State private var enlarged = false

    var body: some View {
        if !edges.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("关系图").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button {
                        enlarged.toggle()
                    } label: {
                        Image(systemName: enlarged ? "minus.magnifyingglass" : "plus.magnifyingglass")
                            .frame(width: 44, height: 44).contentShape(.rect)
                    }
                    .accessibilityLabel(enlarged ? "缩小关系图" : "放大关系图")
                }
                ScrollView(.horizontal) {
                    VStack(spacing: 10) {
                        ForEach(edges.indices, id: \.self) { i in
                            let edge = edges[i]
                            HStack(spacing: 8) {
                                node(edge.from)
                                VStack(spacing: 3) {
                                    if !edge.label.isEmpty { Text(edge.label) }
                                    Image(systemName: "arrow.right").accessibilityHidden(true)
                                }
                                .font(enlarged ? .body : .caption)
                                .foregroundStyle(.secondary)
                                .frame(width: enlarged ? 96 : 66)
                                node(edge.to)
                            }
                            .containerRelativeFrame(.horizontal) { width, _ in enlarged ? width * 1.55 : width }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(edge.from)，\(edge.label)，\(edge.to)")
                            if let cue = evidence?.verified(edge.evidence) {
                                Text(summaryCitationLabel(cue)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        }
    }

    private func node(_ text: String) -> some View {
        Text(text)
            .font(enlarged ? .title3 : .subheadline)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(9)
            .background(.quaternary, in: .rect(cornerRadius: 9))
    }
}
