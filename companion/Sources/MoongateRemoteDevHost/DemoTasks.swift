import Foundation
import MoongateRemoteCore

/// Development only (`serve --demo`): wraps the folder library and pretends
/// to run tasks, so the phone's add sheet, task list and controls can be
/// checked without the Moongate app. Nothing is downloaded. The first added
/// link that needs translation stops once to ask for paid confirmation.
/// While a task runs, its video is in the library as a processing item, as
/// the Mac lists one, so cards and shelves show the work.
public final class DemoTaskSource: RemoteHostSource, @unchecked Sendable {
    private let base: FolderSource
    public var hostName: String { base.hostName }
    public var hostVersion: String { "dev-demo" }
    public var capabilities: Set<HostCapability> { base.capabilities.union([.add, .control, .removeItem, .upload]) }

    private let lock = NSLock()
    private var tasks: [RemoteTask] = []
    private var subscribers: [UUID: AsyncStream<RemoteEvent>.Continuation] = [:]
    private var ticker: Task<Void, Never>?
    private var askedForPayment = false
    private var addedAt: [String: Date] = [:]
    private var uploads: [RemoteItem] = []

    public init(base: FolderSource) {
        self.base = base
        VideoUpload.cleanInterrupted(in: base.cacheDir)
    }

    // MARK: Library, passed through

    public func librarySnapshot() async throws -> LibrarySnapshot {
        let snap = try await base.librarySnapshot()
        let (working, revision) = lock.withLock {
            let active = Set(tasks.compactMap(\.itemID))
            return (processingItems() + uploads.filter { !active.contains($0.id) }, workRevision())
        }
        guard !working.isEmpty else { return snap }
        return LibrarySnapshot(revision: snap.revision + "+" + revision, items: working + snap.items)
    }

    /// The videos being worked on, newest first. Caller holds the lock.
    private func processingItems() -> [RemoteItem] {
        tasks.reversed().map { task in
            let added = addedAt[task.id] ?? Date()
            let state: RemoteItem.State = task.state == .failed ? .failed : task.attention != nil ? .needsAttention : .processing
            return RemoteItem(
                id: "demo-\(task.id)", title: task.title, site: task.site, addedAt: added, updatedAt: added,
                state: state, stage: task.stage, progress: task.progress
            )
        }
    }

    /// Changes as the work moves, in steps of 2 %, so the phone refetches
    /// the library about once a second, not on every tick. Caller holds the lock.
    private func workRevision() -> String {
        (uploads.map(\.id) + tasks.map { "\($0.id)|\($0.stage.rawValue)|\(Int(($0.progress ?? 0) * 50))" }).joined(separator: ";")
    }

    /// Demo uploads consume the real stream but keep only synthetic metadata.
    /// The folder served by the dev host remains strictly read-only.
    public func upload(_ upload: VideoUpload, device: PairedDevice) async throws -> UploadReply {
        let request = upload.request
        guard FolderNaming.video(request.fileName) != nil else { throw VideoUpload.invalidVideo }
        if request.transcribe { try request.approve([.cloudRecognition], service: "演示服务") }
        return try await upload.receive(in: base.cacheDir) { _ in
            let id = upload.itemID.uuidString
            let item = RemoteItem(id: "demo-" + id, title: request.fileName, addedAt: Date(), updatedAt: Date())
            try lock.withLock {
                try upload.check()
                uploads.append(item)
                if request.transcribe {
                    var task = RemoteTask(id: id, title: item.title, state: .queued, stage: .recognizing, progress: 0, actions: [.cancel])
                    task.itemID = item.id
                    tasks.append(task)
                }
            }
            if request.transcribe { startTicking() }
            publish()
            return UploadReply(itemID: item.id, taskID: request.transcribe ? id : nil)
        }
    }

    public func remove(_ request: RemoveItemRequest, device: PairedDevice, check: @escaping PairingCheck) async throws -> RemoveItemReply {
        let result = try lock.withLock { () -> RemoveItemReply in
            try check()
            if tasks.contains(where: { $0.itemID == request.itemID }) { return .busy }
            guard let index = uploads.firstIndex(where: { $0.id == request.itemID }) else { return .missing }
            uploads.remove(at: index)
            return .completed
        }
        publish()
        return result
    }
    public func subtitles(itemID: String) async throws -> RemoteSubtitles { try await base.subtitles(itemID: itemID) }
    public func cover(itemID: String, maxPixelWidth: Int) async throws -> Data { try await base.cover(itemID: itemID, maxPixelWidth: maxPixelWidth) }
    public func file(id: String) async throws -> ServedFile { try await base.file(id: id) }

    public func events() -> AsyncStream<RemoteEvent> {
        let id = UUID()
        let upstream = base.events()
        return AsyncStream { continuation in
            let forward = Task {
                for await event in upstream {
                    if case .tasks = event { continue }
                    continuation.yield(event)
                }
            }
            lock.withLock { subscribers[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                forward.cancel()
                guard let self else { return }
                _ = self.lock.withLock { self.subscribers.removeValue(forKey: id) }
            }
            continuation.yield(.tasks(lock.withLock { tasks }))
        }
    }

    // MARK: Adding

    public func addOptions(device: PairedDevice) async throws -> AddOptions {
        AddOptions(
            defaults: AddRequest(links: [], output: .subtitleFile, targetLanguage: "zh-Hans", resolution: "best"),
            languages: [
                .init(code: "zh-Hans", name: "简体中文"), .init(code: "zh-Hant", name: "繁体中文"),
                .init(code: "en", name: "英语"), .init(code: "ja", name: "日语"),
            ],
            resolutions: ["best", "2160p", "1080p", "720p"],
            canTranslate: true,
            translationService: "DeepSeek"
        )
    }

    public func previewAdd(_ request: AddRequest, device: PairedDevice) async throws -> AddPreview {
        let paid = request.output != .videoOnly && request.targetLanguage != nil
        return AddPreview(links: request.links, paidSteps: paid ? [.translation] : [], paidService: paid ? "DeepSeek" : nil)
    }

    public func add(_ request: AddRequest, device: PairedDevice) async throws -> AddReply {
        let translate = request.output != .videoOnly && request.targetLanguage != nil
        lock.withLock {
            for link in request.links {
                let host = URL(string: link)?.host ?? "视频"
                let site = host.contains("youtu") ? "YouTube" : host.contains("bilibili") ? "Bilibili" : nil
                var task = RemoteTask(
                    id: UUID().uuidString, title: "演示：\(host) 上的视频", site: site, state: .queued, stage: .preparing,
                    progress: 0, actions: [.pause, .cancel]
                )
                task.message = translate ? "translate" : nil
                task.itemID = "demo-\(task.id)"
                addedAt[task.id] = Date()
                tasks.append(task)
            }
        }
        startTicking()
        publish()
        return AddReply(started: request.links, admissions: request.links.map { .init(link: $0, disposition: .added) })
    }

    // MARK: Controls

    public func task(id: String) async -> RemoteTask? {
        lock.withLock { tasks.first { $0.id == id } }
    }

    public func control(_ request: ControlRequest, device: PairedDevice) async throws {
        lock.withLock {
            guard let i = tasks.firstIndex(where: { $0.id == request.taskID }) else { return }
            switch request.action {
            case .pause:
                tasks[i].state = .paused
                tasks[i].stage = .paused
                tasks[i].actions = [.resume, .cancel]
            case .resume, .confirmPaid:
                tasks[i].state = .running
                tasks[i].attention = nil
                tasks[i].stage = tasks[i].progress ?? 0 < 0.5 ? .downloading : .translating
                tasks[i].actions = [.pause, .cancel]
            case .cancel, .remove:
                tasks.remove(at: i)
            case .retry:
                tasks[i].state = .running
                tasks[i].stage = .downloading
                tasks[i].progress = 0
                tasks[i].actions = [.pause, .cancel]
            case .usePlatformSubtitles, .useGeneratedSubtitles:
                tasks[i].attention = nil
                tasks[i].state = .running
                tasks[i].actions = [.pause, .cancel]
            }
        }
        publish()
    }

    // MARK: Pretend work

    private func startTicking() {
        lock.lock()
        defer { lock.unlock() }
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.step() else { continue }
                self.publish()
            }
        }
    }

    /// Advances running tasks by half a second; true when anything changed.
    private func step() -> Bool {
        lock.withLock {
            var changed = false
            var finished: [Int] = []
            for i in tasks.indices where tasks[i].state == .running || tasks[i].state == .queued {
                let translate = tasks[i].message == "translate"
                var p = (tasks[i].progress ?? 0) + (translate ? 0.008 : 0.016)
                if translate, p >= 0.55, !askedForPayment {
                    askedForPayment = true
                    tasks[i].state = .waiting
                    tasks[i].stage = .needsAttention
                    tasks[i].attention = .paidConfirmation
                    tasks[i].actions = [.confirmPaid, .cancel]
                    tasks[i].paidPlans = [RemoteTask.PaidPlan(action: .confirmPaid, steps: [.translation], service: "DeepSeek")]
                    changed = true
                    continue
                }
                p = min(p, 1)
                tasks[i].state = .running
                tasks[i].progress = p
                tasks[i].stage = p < 0.06 ? .preparing : p < 0.5 ? .downloading : (translate ? (p < 0.75 ? .recognizing : .translating) : .converting)
                tasks[i].remainingSeconds = (1 - p) / (translate ? 0.016 : 0.032)
                if p >= 1 { finished.append(i) }
                changed = true
            }
            for i in finished.reversed() { tasks.remove(at: i) }
            return changed
        }
    }

    private func publish() {
        let (list, subs, revision) = lock.withLock {
            let revision = workRevision()
            defer { lastPublishedRevision = revision }
            return (tasks.map { var t = $0; t.message = nil; return t }, Array(subscribers.values),
                    revision == lastPublishedRevision ? nil : revision)
        }
        for c in subs { c.yield(.tasks(list)) }
        if let revision {
            for c in subs { c.yield(.library(revision: "demo:" + revision)) }
        }
    }

    private var lastPublishedRevision = ""
}
