import MoongateRemoteCore
import MoongateRemoteKit
import MoongateStream
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension AppModel {
    /// Mac may already have a summary even if its transcript hasn't arrived yet.
    func offersSummary(for item: RemoteItem) -> Bool {
        (can(.summary) || can(.minutes)) && summaryRoute(item) == .mac
    }
}

/// Freeze the exact item, file and pairing when the person opens the reader.
@MainActor
struct SummaryArchiveSelection {
    let hostID: String?
    let generation: SaveToPhone.PairingGeneration?
    let media: SavedSummaryLookup.Media?

    init(model: AppModel, item: RemoteItem, playing: RemoteFile? = nil) {
        hostID = model.pairing?.hostID
        generation = hostID.flatMap { model.savePairingGeneration(for: $0) }
        media = item.isStream ? nil : .init(item: item, playing: playing)
    }

    func currentGeneration(_ model: AppModel) -> SaveToPhone.PairingGeneration? {
        guard let hostID, let generation, model.savePairingGeneration(for: hostID) == generation else { return nil }
        return generation
    }
}

/// A separate subtitle action, never a jump to a frame's reported clock.
struct SummaryPictureCaptionControl {
    let canJump: @MainActor (RemoteSummary.CueReference) -> Bool
    let jump: @MainActor (RemoteSummary.CueReference) -> Void
}

/// Opening the reader only looks up an existing edition, and picks up a job
/// the person already confirmed. A model request starts exclusively from the
/// confirmation button and never from a view task.
struct PhoneSummaryPage: View {
    let item: RemoteItem
    let archiveSelection: SummaryArchiveSelection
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
    @State private var archive: (scope: ArchiveScope, contents: ArchiveContents)?
    @State private var pairingAgain = false
    @State private var macRequest = MacSummaryRequest()
    /// The running question to the Mac, and the connection it went out on.
    @State private var macTask: (task: Task<Void, Never>, connection: ObjectIdentifier?)?

    // A late reply, a changed track or a different pairing must never become
    // a result for the newly selected item. Keep UI and task on the same key.
    private struct ArchiveScope: Equatable {
        let itemID: String
        let updatedAt: Date
        let hostID: String?
        let pairingGeneration: SaveToPhone.PairingGeneration?
        let connection: ObjectIdentifier?
        let ownerID: String?
        let origin: SavedSummaryLookup.Origin?
        let route: SummaryRoute
        let mayRead: Bool
        let pendingOnMac: Bool
        let track: RemoteSubtitles?
        let status: DownloadStore.MinutesStatus?
        let retry: Int
    }
    private enum ArchiveContents {
        case reference(RemoteSummary, source: String)
        case missing(String)
        /// The paired Mac has this video, its summary is not made yet.
        case notMade
        case waitingForMac
        case notPaired
        case tooLargeOnMac
        case retry(String)
    }
    private var archiveOrigin: SavedSummaryLookup.Origin? {
        guard archiveSelection.currentGeneration(model) != nil else { return nil }
        let kept = model.downloads.download(item.id)
        return .prove(host: archiveSelection.hostID, media: archiveSelection.media,
                      listing: model.library?.items.first { $0.id == item.id },
                      kept: kept?.file, storedHost: kept?.sourceHost)
    }
    private var archiveScope: ArchiveScope {
        let generation = archiveSelection.currentGeneration(model)
        return .init(itemID: item.id, updatedAt: item.updatedAt, hostID: archiveSelection.hostID,
              pairingGeneration: generation, connection: model.client.map(ObjectIdentifier.init),
              ownerID: generation == nil ? nil : model.summaryOwner(item), origin: archiveOrigin, route: route,
              mayRead: generation != nil && model.can(.summary),
              pendingOnMac: model.waitingForMacSummary(item.id), track: subtitles,
              status: model.downloads.download(item.id)?.minutesStatus, retry: attempt)
    }
    private var currentArchive: ArchiveContents? {
        guard let archive, archive.scope == archiveScope else { return nil }
        return archive.contents
    }
    private var route: SummaryRoute { model.summaryRoute(item) }

    var body: some View {
        NavigationStack {
            pageContent
                .navigationTitle("AI 总结")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { pageToolbar }
                // Held here, not in the button: a re-read must not close the
                // scanner under the person.
                .navigationDestination(isPresented: $pairingAgain) { PairingView() }
        }
        .onChange(of: model.pairing?.pairedAt) { _, paired in
            if paired != nil { pairingAgain = false }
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
        .task(id: archiveScope) {
            guard !BetaFeatures.videoSummary else { return }
            let scope = archiveScope
            let contents = await readArchive(scope)
            if !Task.isCancelled, scope == archiveScope {
                archive = (scope, contents)
                archiveChanged(contents, scope: scope)
            }
        }
        .onChange(of: macRequest.phase) { _, phase in
            if phase == .finished { attempt += 1 }
        }
        .onChange(of: archiveSelection.currentGeneration(model) == nil) { _, changed in
            if changed { dropMacRequest() }
        }
        .task(id: attempt) { if BetaFeatures.videoSummary { await readExisting() } }
        .onChange(of: route) { if BetaFeatures.videoSummary && generation == nil && result == nil { attempt += 1 } }
        .onChange(of: model.pairing?.hostID) { if BetaFeatures.videoSummary && generation == nil && result == nil { attempt += 1 } }
        .onDisappear {
            stop()
            // The Mac carries on; opening the page again picks the job up.
            dropMacRequest()
        }
    }

    @ViewBuilder private var pageContent: some View {
        if BetaFeatures.videoSummary {
            if let result { experimentalReader(for: result) } else { generationStatus }
        } else if case let .reference(value, source)? = currentArchive {
            referenceReader(for: value, source: source)
        } else {
            archiveStatus
        }
    }

    private func referenceReader(for summary: RemoteSummary, source: String) -> SummaryReader {
        // A successful archive response and matching subtitles do not prove
        // the currently mounted file. Do not attach any live player controls
        // (including chapter times, picture hints or extractable citations).
        SummaryReader(
            item: item, summary: summary, evidence: nil, hasSelectedTrack: false,
            play: nil, canSeekCitation: { _ in false }, archiveLabel: source, referenceOnly: true
        )
    }

    private func experimentalReader(for summary: RemoteSummary) -> SummaryReader {
        let selected = readingTrack()
        let evidence = summary.evidence(in: selected)
        return SummaryReader(
            item: item, summary: summary, evidence: evidence, hasSelectedTrack: selected != nil,
            play: readerNavigation, canSeekCitation: canSeekCitation, offlineEdition: offlineEdition,
            pictureCaptionControl: currentPictureCaptionControl(for: summary, evidence: evidence)
        )
    }

    @ToolbarContentBuilder private var pageToolbar: some ToolbarContent {
        if BetaFeatures.videoSummary, let result {
            ToolbarItem(placement: .topBarLeading) {
                Button("存储总结", systemImage: "square.and.arrow.down") { prepareExport(result) }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(role: .close) { stop(); dismiss() }
        }
    }

    @ViewBuilder private var generationStatus: some View {
        if busyOnMac {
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

    /// Finished here means the Mac has it: the archive read that follows
    /// decides what to show.
    private var showsMacRequest: Bool {
        guard route == .mac, archiveSelection.currentGeneration(model) != nil else { return false }
        if macRequest.phase == .idle || macRequest.phase == .finished { return false }
        return switch currentArchive {
        case .none, .notMade: true
        default: false
        }
    }

    @ViewBuilder private var macRequestStatus: some View {
        switch macRequest.phase {
        case .offer(let ask):
            offer(service: ask.service, name: ask.model, count: ask.lines, mac: true) { confirmOnMac(ask) }
        case .starting, .working:
            VStack(spacing: 12) {
                ProgressView("Mac 正在生成总结…")
                Text("关闭后仍会继续").font(.footnote).foregroundStyle(.secondary)
            }
        case .failed(.notPaired):
            pairAgain
        case .failed(let problem):
            ContentUnavailableView {
                Label("总结未生成", systemImage: "exclamationmark.circle")
            } description: { Text(problem.message) } actions: {
                Button("重试") { askMac() }
            }
        case .idle, .checking, .finished:
            ProgressView("正在询问 Mac…")
        }
    }

    /// The same page as 设置 → 连接 Mac. Nothing is unpaired from here.
    private var pairAgain: some View {
        ContentUnavailableView {
            Label("需要重新配对", systemImage: "laptopcomputer.slash")
        } description: {
            Text(MacSummaryRequest.Problem.notPaired.message)
        } actions: {
            Button("重新配对") { pairingAgain = true }.primaryButton()
        }
    }

    @ViewBuilder private var archiveStatus: some View {
        if showsMacRequest { macRequestStatus } else { savedStatus }
    }

    @ViewBuilder private var savedStatus: some View {
        switch currentArchive {
        case .missing(let message):
            ContentUnavailableView("暂无可读的总结", systemImage: "text.document", description: Text(message))
        case .notMade where macRequest.phase == .finished:
            ContentUnavailableView {
                Label("未能读取总结", systemImage: "text.document")
            } description: { Text("Mac 已处理完，但总结暂时读不到。") } actions: { Button("重试") { attempt += 1 } }
        case .notMade:
            ContentUnavailableView {
                Label("暂无可读的总结", systemImage: "text.document")
            } description: { Text("可以让 Mac 生成一份。") } actions: {
                Button("生成") { askMac() }.primaryButton()
            }
        case .waitingForMac:
            ContentUnavailableView("等待 Mac 重连", systemImage: "laptopcomputer",
                                   description: Text("Mac 可能仍在生成，重连后会自动检查。"))
        case .notPaired:
            pairAgain
        case .tooLargeOnMac:
            ContentUnavailableView("请在 Mac 上查看总结", systemImage: "laptopcomputer",
                                   description: Text("这份总结太大，无法在 iPhone 上打开。"))
        case .retry(let message):
            ContentUnavailableView {
                Label("未能读取总结", systemImage: "wifi.exclamationmark")
            } description: { Text(message) } actions: { Button("重试") { attempt += 1 } }
        case .none, .reference:
            ProgressView("正在读取总结…")
        }
    }

    // MARK: Asking the Mac

    /// What the archive read found decides whether an earlier yes still
    /// needs following. A readable summary always wins.
    private func archiveChanged(_ contents: ArchiveContents, scope: ArchiveScope) {
        guard let host = scope.hostID, scope.pairingGeneration != nil else { return dropMacRequest() }
        switch contents {
        case .reference:
            dropMacRequest()
            if scope.route == .mac, scope.pendingOnMac { model.macSummaryMemory(item.id, host: host).write(nil) }
        case .notMade where scope.pendingOnMac:
            switch macRequest.phase {
            case .checking, .starting, .working:
                // Still waiting for its answer on this same connection.
                if macTask?.connection == scope.connection { return }
            case .idle, .offer, .finished, .failed: break
            }
            runMac { await $0.resume(memory: $1, send: $2) }
        default: break
        }
    }

    private func askMac() {
        runMac { await $0.prepare(memory: $1, send: $2) }
    }

    private func confirmOnMac(_ offer: MacSummaryRequest.Offer) {
        // A second tap must not cancel the first one's request.
        guard macRequest.phase == .offer(offer), macTask == nil else { return }
        runMac { await $0.confirm(offer, memory: $1, send: $2) }
    }

    private func runMac(
        _ body: @escaping @MainActor (MacSummaryRequest, MacSummaryRequest.Memory, @escaping MacSummaryRequest.Send) async -> Void
    ) {
        guard let host = archiveSelection.hostID, let generation = archiveSelection.currentGeneration(model),
              let origin = archiveOrigin, model.can(.minutes) else { return }
        let memory = model.macSummaryMemory(item.id, host: host)
        let connection = model.client.map(ObjectIdentifier.init)
        // The same pairing and the same file as when the page opened, before
        // the question and again before its answer counts.
        func unchanged() throws {
            guard archiveSelection.currentGeneration(model) == generation, archiveOrigin == origin else { throw CancellationError() }
        }
        macTask?.task.cancel()
        let task = Task { @MainActor in
            await body(macRequest, memory) { action in
                try unchanged()
                let state = try await model.summaryState(item.id, action: action, hostID: host)
                try unchanged()
                return state
            }
            if !Task.isCancelled { macTask = nil }
        }
        macTask = (task, connection)
    }

    private func dropMacRequest() {
        macTask?.task.cancel()
        macTask = nil
        macRequest.reset()
    }

    /// No provider, keychain, generation, upload, or sync. Only a paired Mac
    /// that owns and lists this item may be asked for its already saved edition.
    private func readArchive(_ scope: ArchiveScope) async -> ArchiveContents {
        if scope.hostID != nil, scope.pairingGeneration == nil,
           scope.route == .mac || scope.route == .offlineCopy {
            return .missing("配对已更改，请重新打开总结。")
        }
        // The Mac let this phone go, here or before the page opened.
        let letGo = !item.isStream && model.pairing == nil && (scope.hostID != nil || model.wasForgotten)
        let revision = try? scope.track?.summaryRevision()
        let local: (RemoteSummary, SavedSummaryLookup.Copy)?
        if let track = scope.track, !track.cues.isEmpty, let revision,
           let owner = scope.ownerID, let saved = model.downloads.minutes(scope.itemID),
           owner == saved.hostID, saved.revision == revision,
           saved.result.sourceRevision == nil || saved.result.sourceRevision == revision {
            let state: SavedSummaryLookup.Copy = switch scope.status {
            case .synced: .synced
            case .conflict: .conflict
            case .changed: .changed
            default: .unsynced
            }
            local = (saved.result, state)
        } else if let track = scope.track, !track.cues.isEmpty,
                  scope.route == .phone || scope.route == .offlineCopy,
                  let cached = PhoneMinutes.cached(item: item, subtitles: track),
                  cached.sourceRevision == nil || cached.sourceRevision == revision {
            local = (cached, .phone)
        } else { local = nil }

        do {
            let selection = try await SavedSummaryLookup.resolve(
                route: scope.route, mayRead: scope.mayRead, local: local, selectedRevision: revision, originVerified: scope.origin != nil
            ) {
                guard let host = scope.hostID, let generation = scope.pairingGeneration,
                      archiveSelection.currentGeneration(model) == generation,
                      model.summaryRoute(item) == .mac, let owner = scope.origin, archiveOrigin == owner else { throw CancellationError() }
                let client = try model.connectedClient(for: scope.itemID)
                guard client.hostID == host else { throw CancellationError() }
                let value: RemoteSummary = try await client.call(.summary(itemID: scope.itemID), timeout: 45)
                try Task.checkCancellation()
                guard client === model.client, archiveSelection.currentGeneration(model) == generation,
                      model.summaryRoute(item) == .mac, archiveOrigin == owner else { throw CancellationError() }
                return value
            }
            switch selection {
            case .reference(let value, let source):
                let label = switch source {
                case .mac: "Mac 存档"
                case .legacyMac: "Mac 存档 · 字幕版本未核实"
                case .local(.phone), .local(.synced): "本机存档"
                case .local(.unsynced): "本机存档 · 尚未同步"
                case .local(.conflict): "本机存档 · 与 Mac 版本冲突"
                case .local(.changed): "本机存档 · Mac 字幕已更改"
                case .connectionFallback: "未能连接 Mac，显示本机存档"
                case .differentMacFile: "来源文件不同，显示本机存档"
                case .unlinkedMacEdition: "Mac 存档 · 与当前字幕不同"
                case .differentMacTrack: "Mac 字幕版本不同，显示本机存档"
                }
                return .reference(value, source: label)
            case .noLocal: return letGo ? .notPaired : .missing("本机没有已保存的总结。")
            case .reconnect:
                if letGo { return .notPaired }
                return scope.pendingOnMac ? .waitingForMac
                    : .missing("Mac 未连接。连接后可查看或生成总结。")
            case .unsupported: return .missing("当前连接的 Mac 不支持读取已保存的总结。")
            case .differentItem: return .missing("无法确认是同一份视频，请重新打开总结。")
            case .noRemote:
                return model.can(.minutes) ? .notMade
                    : .missing("Mac 上没有这条视频的总结。更新 Mac 上的月之门后，可从这里生成。")
            case .tooLargeOnMac: return .tooLargeOnMac
            case .notPaired: return .notPaired
            case .retry: return .retry("请检查与 Mac 的连接，然后重试。")
            }
        } catch { return .retry("连接已更改，请重试。") }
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
        guard BetaFeatures.videoSummary else { return }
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
                Text("将标题和 \(count) 条字幕文字发送至 \(service)，可能产生费用。")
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

private struct SummaryReader: View {
    let item: RemoteItem
    let summary: RemoteSummary
    let evidence: RemoteSummary.EvidenceContext?
    let hasSelectedTrack: Bool
    let play: (@MainActor (RemoteSummary.ReadingJump) -> Void)?
    let canSeekCitation: @MainActor (RemoteSummary.CueReference) -> Bool
    var offlineEdition = false
    var archiveLabel: String? = nil
    var pictureCaptionControl: SummaryPictureCaptionControl? = nil
    var referenceOnly = false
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
    private var chapterMapOnly: Bool { summary.onlyRepeatsChapterTitles(videoTitle: item.title) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                Text(referenceOnly ? "已保存的总结" : item.title)
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 4) {
                    if referenceOnly {
                        Text("仅供参考 · 未核实与当前视频对应")
                        if let archiveLabel { Text(archiveLabel) }
                    } else {
                        Text("添加于 \(item.addedAt.formatted(date: .abbreviated, time: .shortened))")
                        Text("基于 \(summary.cueCount) 条字幕")
                        if offlineEdition { syncNote }
                    }
                }
                .font(.footnote).foregroundStyle(.secondary)
                if summary.overview != summary.chapters.map(\.lead).joined(separator: "\n") {
                    selectable(Text(summary.overview).font(.title3))
                }
                if !chapterMapOnly { SummaryRelations(edges: summary.relations, evidence: evidence) }
                if summary.chapters.count > 1 {
                    Text("章节地图").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    // Only one ForEach may number the lazy stack's own rows:
                    // rows sharing an ID with another list were left blank.
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(summary.chapters.indices, id: \.self) { index in
                            let chapter = summary.chapters[index]
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                jump(chapter.seconds, citing: chapter.evidence)
                                Text(chapter.title).font(.headline)
                            }
                        }
                    }
                }
                ForEach(summary.chapters.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 18) {
                        chapter(summary.chapters[index], evidence: evidence)
                    }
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
            selectable(Text(chapter.lead).font(.title3))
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
                        selectable(Text(verbatim: paragraph.text)
                            .font(.system(.callout, design: .monospaced))
                            .fixedSize(horizontal: true, vertical: true))
                            .padding(12)
                    }
                    .background(.quaternary, in: .rect(cornerRadius: 10))
                } else {
                    selectable(Text(paragraph.text).lineSpacing(4))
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
        case "explanation": referenceOnly ? "解释" : "讲者原意"
        case "code": "代码"
        case "代码", "案例", "行动", "画面", "要点", "问题": kind
        default: "正文"
        }
    }

    @ViewBuilder private func selectable<V: View>(_ content: V) -> some View {
        if referenceOnly { content } else { content.textSelection(.enabled) }
    }

    @ViewBuilder private func jump(_ seconds: Double, citing cue: RemoteSummary.CueReference?) -> some View {
        if !referenceOnly, seconds.isFinite, seconds >= 0, seconds < Double(Int.max) {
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
