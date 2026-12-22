import MoongateRemoteCore
import MoongateRemoteKit
import SwiftUI
import UIKit

/// 存到手机: copies the video and its subtitles from the Mac into the app,
/// where it plays with the Mac away. Sharing it to Photos, Files or another
/// app is a separate step, from here or the video's menu, whenever wanted.
/// The copy belongs to the app, not to this sheet: closing the sheet leaves
/// it running. Only 停止拷贝 stops it.
struct SaveToPhoneSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let itemID: String
    @State private var sharing = false
    @State private var confirmingRemove = false
    @State private var retryingSubtitles = false
    @State private var subtitleRetryFailed = false

    private var canTranscribe: Bool {
        model.downloads.canTranscribe(itemID) && SpeechJobs.shared.ready
    }

    private var saver: PhoneSaver { model.saver }
    /// This video is the one being copied (or failed).
    private var isThis: Bool { saver.itemID == itemID }
    /// Another video is being copied now.
    private var busyWithOther: Bool { !isThis && saver.isCopying }
    private var kept: Bool { model.downloads.has(itemID) && !(isThis && saver.isCopying) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                if let item = model.item(itemID) ?? model.downloads.download(itemID)?.item {
                    header(item)
                }
                status
                actions
            }
            .padding(.horizontal, Theme.margin)
            .padding(.top, 4)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .navigationTitle(kept ? "已存至本机" : "存至本机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Closing never stops the copy.
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .tint(.primary)
        .presentationDetents([.height(kept ? (canTranscribe ? 376 : 308) : 270), .large])
        .presentationDragIndicator(.visible)
        // A big copy waits for a word first: it takes a while and the room.
        .task { if !kept, !needsWord, !isThis || saver.state == .idle, !busyWithOther { start() } }
        .onDisappear { saver.sheetClosed(for: itemID) }
        .sheet(isPresented: $sharing) { VideoShareSheet(itemID: itemID) }
        .alert("从本机移除？", isPresented: $confirmingRemove) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                model.downloads.remove(itemID)
                dismiss()
            }
        } message: {
            if model.isOnline, let item = model.item(itemID), model.isListedOnMac(item) {
                Text("将移除本机视频和字幕。Mac 上的视频不受影响。")
            } else {
                Text("将移除本机视频和字幕。如果没有其他副本，将无法恢复。")
            }
        }
    }

    /// The picture, the title and how big the file is, as a file row.
    private func header(_ item: RemoteItem) -> some View {
        HStack(spacing: 14) {
            Color.clear
                .aspectRatio(Theme.cardAspect, contentMode: .fit)
                .frame(width: 96)
                .overlay { CoverImage(item: item, points: 96) }
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if let size = fileSize {
                    Text(size.formatted(.byteCount(style: .file)))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        if kept {
            if let download = model.downloads.download(itemID) {
                if download.file.role == .burned {
                    Text("字幕已压进画面").font(.subheadline).foregroundStyle(.secondary)
                } else if SaveToPhone.needsSubtitles(for: download.item, cached: download.subtitles) {
                    missingSubtitles(download)
                } else if download.subtitles?.screenLabels?.isEmpty == false, download.subtitles?.cues.isEmpty != false {
                    Text("分享时会把画面翻译压进视频。").font(.subheadline).foregroundStyle(.secondary)
                } else if download.subtitles?.cues.isEmpty == false {
                    Text("字幕可切换，分享时会压进画面。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if busyWithOther {
            Text("正在拷贝“\(saver.title)”，拷完再存这个")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            switch isThis ? saver.state : .idle {
            case .idle:
                // Only mobile data needs a word: the size is right above.
                if !NetworkCost.shared.isUnmetered {
                    Label("正在用蜂窝网络", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            case .preparing:
                progress(received: 0, size: fileSize ?? 0, note: "")
            case let .saving(received, size):
                progress(received: received, size: size, note: saver.pace(received: received, size: size))
            case let .failed(message):
                Label {
                    Text(message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.subheadline)
            }
        }
    }

    private func missingSubtitles(_ saved: DownloadStore.Download) -> some View {
        let item = saved.item
        return HStack {
            if retryingSubtitles {
                ProgressView().controlSize(.small)
                Text("正在获取字幕")
            } else if model.isOnline, let host = model.pairing?.hostID, model.canFetchSubtitles(item.id, from: host) {
                Text(subtitleRetryFailed ? "未能获取完整字幕" : "字幕不完整")
                Spacer()
                Button {
                    retryingSubtitles = true
                    Task {
                        defer { retryingSubtitles = false }
                        _ = await model.subtitles(for: item)
                        guard let current = model.downloads.download(item.id), current.savedAt == saved.savedAt else { return }
                        subtitleRetryFailed = SaveToPhone.needsSubtitles(for: current.item, cached: current.subtitles)
                        let presenter = PlayerPresenter.shared
                        if let track = current.subtitles, track != saved.subtitles,
                           let player = presenter.controller ?? presenter.docked, player.item.id == item.id,
                           player.file == current.file {
                            player.loadSubtitles { track }
                        }
                    }
                } label: {
                    Text("重试").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("重新获取字幕")
            } else if model.isOnline, let source = saved.sourceHost, model.pairing?.hostID == source {
                Text("字幕不完整，Mac 上的原视频已更改或移除")
            } else {
                Text("字幕不完整，连上原来的 Mac 后可重试")
            }
        }
        .font(.subheadline)
    }

    private func progress(received: Int64, size: Int64, note: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: Double(received), total: Double(max(size, 1)))
                .tint(.white)
            HStack {
                Text("\(received.formatted(.byteCount(style: .file))) / \(size.formatted(.byteCount(style: .file)))")
                Spacer(minLength: 8)
                if !note.isEmpty { Text(note) }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var actions: some View {
        Group {
            if kept {
                // One main action; removing stays apart from it, in red
                // under it, as a destructive choice does in Apple's sheets.
                VStack(spacing: 6) {
                    Button { sharing = true } label: {
                        Label("分享视频", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(ActionCapsuleStyle(kind: .prominent))
                    if canTranscribe {
                        Button {
                            SpeechJobs.shared.transcribe(itemID, in: model.downloads)
                            dismiss()
                        } label: {
                            Label("转写字幕", systemImage: "waveform")
                                .frame(minHeight: 44)
                        }.disabled(SpeechJobs.shared.busy)
                    }
                    Button("从本机移除", role: .destructive) { confirmingRemove = true }
                        .font(.body)
                        .foregroundStyle(.red)
                        .frame(minHeight: 44)
                }
                .frame(maxWidth: Theme.maxButtonWidth)
            } else if busyWithOther {
                wide("停止那个，存这个", kind: .plain) { start() }
            } else {
                switch isThis ? saver.state : .idle {
                case .idle:
                    wide("开始拷贝", kind: .prominent) { start() }
                        .disabled(!model.isOnline)
                case .preparing, .saving:
                    wide("停止拷贝", kind: .plain) { saver.discard() }
                case .failed:
                    wide("再试一次", kind: .prominent) { start() }
                        .disabled(!model.isOnline)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func wide(_ title: String, kind: ActionCapsuleStyle.Kind, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(ActionCapsuleStyle(kind: kind))
            .frame(maxWidth: Theme.maxButtonWidth)
    }

    /// The file kept here, or the one that would be copied, as large as the
    /// Mac says it is.
    private var fileSize: Int64? {
        if kept, let file = model.downloads.download(itemID)?.file { return file.size }
        return model.item(itemID).flatMap { SaveToPhone.file(in: $0.files, decoders: DeviceInfo.decoders) }?.size
    }

    /// Past 500 MB, or on mobile data at any size, the sheet says how much
    /// and waits; smaller ones on Wi-Fi start at once. Hundreds of MB are
    /// a lot of a phone's space and of a data plan.
    private var needsWord: Bool {
        (fileSize ?? 0) >= 500_000_000 || !NetworkCost.shared.isUnmetered
    }

    private func start() {
        guard let item = model.item(itemID) else {
            saver.fail(itemID: itemID, "这个视频已不在 Mac 上")
            return
        }
        saver.start(item, model: model)
    }
}

/// The one copy from the Mac, the app's for as long as it runs: its
/// progress and why it stopped. Done, it is the download store's.
@MainActor
@Observable
final class PhoneSaver {
    enum State: Equatable {
        case idle
        case preparing
        case saving(received: Int64, size: Int64)
        case failed(String)
    }

    private(set) var state: State = .idle
    /// The video copied, and its title for "正在拷贝…" elsewhere.
    private(set) var itemID: String?
    private(set) var title = ""

    var isCopying: Bool {
        switch state {
        case .preparing, .saving: return true
        case .idle, .failed: return false
        }
    }

    /// The share of the file on the phone, while copying.
    var fraction: Double? {
        if case let .saving(received, size) = state, size > 0 { return Double(received) / Double(size) }
        return nil
    }

    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var writer: SaveWriter?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var startedAt: ContinuousClock.Instant?
    /// This save turned the idle timer off, so it turns it back on.
    @ObservationIgnored private var holdsScreen = false
    /// Time the system gives to finish after the app leaves the screen.
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var activity: TransferActivity?
    @ObservationIgnored private var linkWatch: Task<Void, Never>?
    @ObservationIgnored private var linkWatchID: UUID?

    func start(_ item: RemoteItem, model: AppModel) {
        discard()
        itemID = item.id
        title = item.title
        guard let file = SaveToPhone.file(in: item.files, decoders: DeviceInfo.decoders) else {
            state = .failed("这个视频还没有可以存的文件")
            return
        }
        let client: RemoteClient
        do {
            client = try model.connectedClient(for: item.id)
        } catch {
            state = .failed(model.offlineTitle)
            return
        }
        guard let generation = model.savePairingGeneration(for: client.hostID) else {
            state = .failed(Words.lost)
            return
        }
        state = .preparing
        startedAt = .now
        holdScreenAwake(true)
        holdBackgroundTime(true)
        let activity = TransferActivity(
            didStart: { [weak self] in
                self?.holdBackgroundTime(false)
                self?.holdScreenAwake(false)
            },
            expired: { [weak self] in self?.stop("后台拷贝已停止，可以重新存至本机") }
        )
        self.activity = activity
        activity.start()
        watchLink(model)
        let name = SaveToPhone.fileName(title: item.title, file: file)
        let route = client.readsOverLan ? "局域网" : client.route.logDescription
        let store = model.downloads
        // The subtitles come alongside, so the video reads the same with
        // the Mac away.
        let subtitles = Task { [weak model] in await model?.subtitles(for: item, copying: file) ?? nil }
        work = Task { [weak self, weak model] in
            await self?.run(item: item, file: file, name: name, client: client, route: route, store: store,
                            subtitles: subtitles, generation: generation,
                            currentGeneration: { [weak model] in model?.savePairingGeneration(for: client.hostID) })
        }
    }

    func fail(itemID: String, _ message: String) {
        discard()
        self.itemID = itemID
        state = .failed(message)
    }

    /// Stops any copy, deletes what is on the phone, and forgets it.
    func discard() {
        cancelWork()
        removeCopy()
        state = .idle
        itemID = nil
    }

    func sheetClosed(for itemID: String) {
        // A copy that failed has nothing left to wait for.
        if self.itemID == itemID, case .failed = state { discard() }
    }

    /// "340 MB/s · 约 2 分钟" from the average so far.
    func pace(received: Int64, size: Int64) -> String {
        guard let startedAt, received > 4_000_000 else { return "" }
        let seconds = Double((ContinuousClock.now - startedAt).components.seconds) + 0.001
        let rate = Double(received) / max(seconds, 0.5)
        guard rate > 0 else { return "" }
        let left = Double(size - received) / rate
        let speed = "\(Int64(rate).formatted(.byteCount(style: .file)))/s"
        if left < 60 { return "\(speed) · 不到 1 分钟" }
        return "\(speed) · 约 \(Int((left / 60).rounded(.up))) 分钟"
    }

    private func run(item: RemoteItem, file: RemoteFile, name: String, client: RemoteClient, route: String,
                     store: DownloadStore, subtitles: Task<RemoteSubtitles?, Never>,
                     generation: SaveToPhone.PairingGeneration,
                     currentGeneration: @MainActor () -> SaveToPhone.PairingGeneration?) async {
        defer { subtitles.cancel() }
        do {
            // The Mac's size now; an id from an older listing fails here.
            let size = try await client.fileSize(fileID: file.id)
            try Task.checkCancellation()
            guard generation == currentGeneration() else { throw SaveToPhone.Problem.pairingChanged }
            guard size > 0 else { throw SaveToPhone.Problem.fileChanged }
            // Copies a closed app left half done.
            store.clearPartials()
            let available = store.availableCapacity
            guard SaveToPhone.fits(size: size, available: available) else {
                finish(.failed("本机空间不足：需要 \(size.formatted(.byteCount(style: .file)))，还剩 \(max(available, 0).formatted(.byteCount(style: .file)))"))
                return
            }
            let folder = try store.partialFolder()
            self.folder = folder
            let url = folder.appendingPathComponent(name)
            let transfer = activity
            let writer = try SaveWriter(url: url, size: size) { [weak self] received in
                Task { @MainActor [weak self, weak transfer] in
                    guard let transfer, self?.activity === transfer else { return }
                    self?.update(received: received, size: size)
                }
            }
            self.writer = writer
            state = .saving(received: 0, size: size)
            activity?.update(received: 0, total: size)
            startedAt = .now
            // Off the main actor: the bytes never wait on the screen.
            let copying = Task.detached(priority: .userInitiated) {
                try await Self.copy(file: file, size: size, client: client, writer: writer)
            }
            try await withTaskCancellationHandler {
                try await copying.value
            } onCancel: {
                copying.cancel()
            }
            try Task.checkCancellation()
            guard generation == currentGeneration() else { throw SaveToPhone.Problem.pairingChanged }
            writer.close()
            self.writer = nil
            let subtitles = await subtitles.value
            try Task.checkCancellation()
            var kept = file
            kept.size = size
            // Check pairing identity, not route or link state.
            // The disk commit is synchronous.
            try generation.commit(ifCurrent: currentGeneration()) {
                try store.keep(.init(item: item, file: kept, fileName: url.lastPathComponent, subtitles: subtitles,
                                     savedAt: .now, sourceHost: client.hostID), from: folder)
            }
            self.folder = nil
            if let startedAt {
                let seconds = Double((ContinuousClock.now - startedAt).components.seconds)
                PlaybackLog.note("存到手机：\(size.formatted(.byteCount(style: .file)))，\(Int(seconds)) 秒，\(route)，字幕\(subtitles == nil ? "无" : "有")")
            }
            finish(.idle)
            itemID = nil
        } catch is CancellationError {
            if !Task.isCancelled { stop(Words.lost) }
        } catch {
            guard !Task.isCancelled else { return }
            // A read left running past its deadline must not write on.
            writer?.close()
            writer = nil
            removeCopy()
            PlaybackLog.note("存到手机失败：\(PlaybackLog.errorCode(error))，\(route)")
            finish(.failed(Self.explain(error)))
        }
    }

    /// Up to `SaveToPhone.concurrentReads` pieces at once, each on its own
    /// stream, each written where it belongs.
    nonisolated private static func copy(file: RemoteFile, size: Int64, client: RemoteClient, writer: SaveWriter) async throws {
        let pieces = SaveToPhone.pieces(size: size)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            func add() {
                guard next < pieces.count else { return }
                let piece = pieces[next]
                next += 1
                group.addTask {
                    try Task.checkCancellation()
                    // A read the connection lets hang still ends here.
                    let total = try await withHardDeadline(180, "存至本机") {
                        try await client.read(fileID: file.id, offset: piece.offset, length: piece.length) { data in
                            writer.append(data, in: piece)
                        }
                    }
                    try writer.finish(piece, totalSize: total)
                }
            }
            for _ in 0..<SaveToPhone.concurrentReads { add() }
            while try await group.next() != nil { add() }
        }
    }

    private func update(received: Int64, size: Int64) {
        guard case let .saving(previous, _) = state, received >= previous else { return }
        activity?.update(received: received, total: size)
        state = .saving(received: received, size: size)
    }

    private func finish(_ state: State) {
        stopWatchingLink()
        activity?.finish(success: state == .idle)
        activity = nil
        holdScreenAwake(false)
        holdBackgroundTime(false)
        work = nil
        self.state = state
    }

    private func cancelWork() {
        stopWatchingLink()
        activity?.finish(success: false)
        activity = nil
        work?.cancel()
        work = nil
        writer?.close()
        writer = nil
        holdScreenAwake(false)
        holdBackgroundTime(false)
    }

    /// Stops the copy with a reason when it cannot go on.
    private func stop(_ message: String) {
        guard isCopying else { return }
        cancelWork()
        removeCopy()
        state = .failed(message)
    }

    private func removeCopy() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }

    /// The link went down: the copy cannot finish, so it says so at once.
    private func watchLink(_ model: AppModel) {
        stopWatchingLink()
        let owner = UUID()
        linkWatchID = owner
        linkWatch = Task { [weak self, weak model] in
            await SaveToPhone.watchLink(
                waitForPoll: { try await Task.sleep(for: .milliseconds(500)) },
                ownsWatch: { self?.linkWatchID == owner },
                isOnline: { model?.isOnline },
                onLost: { self?.stop(Words.lost) }
            )
        }
    }

    private func stopWatchingLink() {
        linkWatchID = nil
        linkWatch?.cancel()
        linkWatch = nil
    }

    /// The screen stays on while copying: a locked phone would stop it.
    private func holdScreenAwake(_ hold: Bool) {
        guard hold != holdsScreen else { return }
        holdsScreen = hold
        ScreenAwake.hold(hold)
    }

    /// A quick trip to another app leaves the copy going for as long as the
    /// system allows; when that time is up, it stops and says why.
    private func holdBackgroundTime(_ hold: Bool) {
        let app = UIApplication.shared
        if hold, backgroundTask == .invalid {
            backgroundTask = app.beginBackgroundTask(withName: "存至本机") { [weak self] in
                MainActor.assumeIsolated {
                    self?.stop(Words.background)
                    self?.holdBackgroundTime(false)
                }
            }
        } else if !hold, backgroundTask != .invalid {
            app.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private enum Words {
        static let lost = "和 Mac 的连接断了，没存完。连上后再试一次"
        static let background = "月之门在后台太久，拷贝停了。请再试一次"
        static let changed = "Mac 上的文件变了，请再试一次"
        static let disk = "无法写入本机，请看看存储空间后再试"
    }

    private static func explain(_ error: Error) -> String {
        switch error {
        case let problem as SaveToPhone.Problem:
            return problem == .fileChanged ? Words.changed : Words.lost
        case let failure as RemoteFailure:
            switch failure.code {
            // Ids change with the Mac's file.
            case .notFound, .outOfRange: return Words.changed
            default: return AppModel.describe(failure)
            }
        case is RemoteTransportError:
            return Words.lost
        case is CocoaError:
            return Words.disk
        default:
            return Words.lost
        }
    }

}

/// Writes the pieces as they arrive, each at its place in the file, off the
/// main actor, and refuses bytes once closed or past a piece's end
/// (`SaveToPhone.Progress`).
private final class SaveWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?
    private var progress: SaveToPhone.Progress
    private var failure: Error?
    private var reported: Int64 = 0
    private let report: @Sendable (Int64) -> Void

    init(url: URL, size: Int64, report: @escaping @Sendable (Int64) -> Void) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
        progress = SaveToPhone.Progress(size: size)
        self.report = report
    }

    /// False stops the read.
    func append(_ data: Data, in piece: SaveToPhone.Piece) -> Bool {
        let received: Int64? = lock.withLock {
            guard let handle, failure == nil else { return nil }
            do {
                let at = try progress.accept(data.count, in: piece)
                try handle.seek(toOffset: UInt64(at))
                try handle.write(contentsOf: data)
            } catch {
                failure = error
                return nil
            }
            // A few times a second at a good speed; never every chunk.
            guard progress.received - reported >= 4_000_000 || progress.isComplete else { return -1 }
            reported = progress.received
            return progress.received
        }
        guard let received else { return false }
        if received >= 0 { report(received) }
        return true
    }

    func finish(_ piece: SaveToPhone.Piece, totalSize: Int64) throws {
        try lock.withLock {
            if let failure { throw failure }
            try progress.finish(piece, totalSize: totalSize)
        }
    }

    func close() {
        lock.withLock {
            try? handle?.close()
            handle = nil
        }
    }
}

/// A copy and an import can run at once: the screen may sleep again only when
/// the last of them is done.
@MainActor enum ScreenAwake {
    private static var holders = 0

    static func hold(_ on: Bool) {
        holders = max(0, holders + (on ? 1 : -1))
        UIApplication.shared.isIdleTimerDisabled = holders > 0
    }
}
