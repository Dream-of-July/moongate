import Foundation
import MoongateCore
import MoongateRemoteCore

/// Serves the app's library and queue to paired phones.
///
/// Requests come in on the server's own tasks. Everything the app owns is read
/// and changed on the main actor through the bridge; file checks, probing and
/// frame grabs run here, off it. A control is checked and run in one main-actor
/// turn, so the task cannot change between the check and the action.
public final class AppLibrarySource: RemoteHostSource, @unchecked Sendable {
    public let hostName: String
    public let hostVersion: String
    public let capabilities: Set<HostCapability> = Set(HostCapability.allCases)

    let box: BridgeBox
    let files: FileIndex
    let probe: MediaProbe
    let hub = EventHub()
    private let feed: ChangeFeed
    private let reindexGate = ReindexGate()

    @MainActor
    public init(bridge: RemoteAppBridge, hostName: String, fileIDSalt: Data, probe: MediaProbe) {
        self.hostName = hostName
        self.hostVersion = bridge.hostVersion
        self.box = BridgeBox(bridge: bridge)
        self.files = FileIndex(salt: fileIDSalt)
        self.probe = probe
        self.feed = ChangeFeed(box: box, hub: hub)
        let feed = self.feed
        bridge.observeChanges { [weak feed] change in feed?.changed(change) }
    }

    /// Tells every phone the Mac is going away, and ends their event streams.
    public func close(reason: String) {
        hub.close(reason: reason)
    }

    /// Ends every event stream without a reason; phones reconnect and find
    /// out with their hello whether they are still paired.
    public func dropSubscribers() {
        hub.finishAll()
    }

    // MARK: Library

    public func librarySnapshot() async throws -> LibrarySnapshot {
        let (records, tasks) = await MainActor.run { [box] in (box.bridge.libraryRecords(resolvingFiles: true), box.tasksByItem()) }
        let built = await withTaskGroup(of: (Int, RemoteItem, [String: FileIndex.Entry], [String]).self) { group in
            for (index, record) in records.enumerated() {
                group.addTask { [self] in
                    let (remoteFiles, entries, duration, probed) = await self.files(of: record, probing: true)
                    let item = SnapshotMapper.item(record, files: remoteFiles, duration: duration, task: tasks[record.item.id])
                    return (index, item, entries, probed)
                }
            }
            var items = [RemoteItem?](repeating: nil, count: records.count)
            var entries: [String: FileIndex.Entry] = [:]
            var probed = Set<String>()
            for await (index, item, found, paths) in group {
                items[index] = item
                entries.merge(found) { first, _ in first }
                probed.formUnion(paths)
            }
            return (items.compactMap { $0 }, entries, probed)
        }
        files.replace(with: built.1)
        // Only what the library has now; a removed video's result goes.
        await probe.save(keeping: built.2)
        return LibrarySnapshot(revision: SnapshotMapper.revision(records), items: built.0)
    }

    /// The playable files of one record that are on disk and inside their
    /// library folder.
    /// Also the paths it probed, which `MediaProbe.save(keeping:)` keeps.
    func files(of record: HostLibraryRecord, probing: Bool) async -> ([RemoteFile], [String: FileIndex.Entry], Double?, [String]) {
        var remote: [RemoteFile] = []
        var entries: [String: FileIndex.Entry] = [:]
        var duration: Double?
        var probed: [String] = []
        for playable in SnapshotMapper.playableFiles(record) {
            let file = playable.file
            guard let stamp = FileIndex.stamp(of: file.url) else { continue }
            let entry = FileIndex.Entry(url: file.url, root: file.root, size: stamp.size, modifiedAt: stamp.modifiedAt)
            guard case .success(let served) = FileIndex.validate(entry) else { continue }
            let id = files.id(artifactID: file.artifact.id, size: stamp.size, modifiedAt: stamp.modifiedAt)
            entries[id] = entry
            guard probing else { continue }
            let result = await probe.probe(served.url, stamp: Self.stamp(size: stamp.size, modifiedAt: stamp.modifiedAt))
            probed.append(served.url.path)
            duration = duration ?? result.duration
            remote.append(RemoteFile(
                id: id,
                name: file.url.lastPathComponent,
                role: playable.role,
                size: stamp.size,
                container: file.url.pathExtension.lowercased(),
                video: result.video
            ))
        }
        return (remote, entries, duration, probed)
    }

    static func stamp(size: Int64, modifiedAt: Date) -> String {
        "\(size)-\(FileIndex.milliseconds(modifiedAt))"
    }

    public func file(id: String) async throws -> ServedFile {
        var result = files.file(id: id)
        if case .failure(.unknown) = result, reindexGate.mayReindex() {
            // A phone may ask before this launch listed anything; list the
            // files again (no probing) and look once more. At most every few
            // seconds, so unknown ids cannot keep the Mac busy.
            await reindexFiles()
            result = files.file(id: id)
        }
        switch result {
        case .success(let served): return served
        case .failure(.unknown): throw RemoteFailure(.notFound, "找不到这个文件，请刷新资料库")
        case .failure(.changed): throw RemoteFailure(.notFound, "这个文件在 Mac 上变了，请刷新资料库")
        case .failure(.outside): throw RemoteFailure(.refused, "这个文件不在资料库里")
        }
    }

    func reindexFiles() async {
        let records = await MainActor.run { [box] in box.bridge.libraryRecords(resolvingFiles: true) }
        var entries: [String: FileIndex.Entry] = [:]
        for record in records {
            let found = await files(of: record, probing: false).1
            entries.merge(found) { first, _ in first }
        }
        files.replace(with: entries)
    }

    public func subtitles(itemID: String) async throws -> RemoteSubtitles {
        let record = try await record(itemID)
        guard let version = record.item.latestVersion else {
            throw RemoteFailure(.notFound, "这个视频还没有字幕")
        }
        var resolved: [UUID: URL] = [:]
        for file in record.files {
            let entry = FileIndex.Entry(url: file.url, root: file.root, size: 0, modifiedAt: .distantPast)
            if let path = FileIndex.containedPath(entry) { resolved[file.artifact.id] = path }
        }
        guard let loaded = SubtitleRevisionFiles.load(for: version, resolve: { resolved[$0.id] }) else {
            throw RemoteFailure(.notFound, "这个视频还没有字幕")
        }
        let document = loaded.document
        return RemoteSubtitles(
            originalLanguage: nil,
            targetLanguage: document.targetLanguage,
            cues: document.cues.map {
                RemoteCue(start: $0.start, end: $0.end, original: $0.shownOriginal, translation: Self.nonEmpty($0.shownTranslation))
            }
        )
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// Covers up to 640 px come from the app's cover cache; larger ones are
    /// grabbed from the video. Nothing is fetched from the internet.
    public func cover(itemID: String, maxPixelWidth: Int) async throws -> Data {
        let record = try await record(itemID)
        let itemUUID = record.item.id
        if maxPixelWidth <= 640, let cached = await box.cachedCover(itemUUID) {
            return cached
        }
        if let file = SnapshotMapper.coverFile(record), let stamp = FileIndex.stamp(of: file.url) {
            let entry = FileIndex.Entry(url: file.url, root: file.root, size: stamp.size, modifiedAt: stamp.modifiedAt)
            if case .success(let served) = FileIndex.validate(entry) {
                let stampText = Self.stamp(size: stamp.size, modifiedAt: stamp.modifiedAt)
                let duration = await probe.probe(served.url, stamp: stampText).duration
                if let frame = await probe.frame(of: served.url, stamp: stampText, width: maxPixelWidth, duration: duration) {
                    return frame
                }
            }
        }
        if maxPixelWidth > 640, let cached = await box.cachedCover(itemUUID) {
            return cached
        }
        throw RemoteFailure(.notFound, "这个视频还没有封面")
    }

    private func record(_ itemID: String) async throws -> HostLibraryRecord {
        guard let uuid = UUID(uuidString: itemID),
              let record = await MainActor.run(body: { [box] in box.bridge.libraryRecord(id: uuid) }) else {
            throw RemoteFailure(.notFound, "找不到这个视频，它可能已从 Mac 上移除")
        }
        return record
    }

    // MARK: Events

    public func events() -> AsyncStream<RemoteEvent> {
        let (stream, continuation) = AsyncStream<RemoteEvent>.makeStream(bufferingPolicy: .bufferingNewest(8))
        guard let id = hub.add(continuation) else {
            continuation.yield(.closing(reason: "Mac 上的月之门已停止连接手机"))
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak hub] _ in hub?.remove(id) }
        let feed = self.feed
        Task { @MainActor in feed.greet(id) }
        return stream
    }

    // MARK: Adding

    public func addOptions(device: PairedDevice) async throws -> AddOptions {
        let defaults = await MainActor.run { [box] in box.bridge.addDefaults() }
        let choice = defaults.choice
        let translationService: String? = PipelineRunner.translationCostsMoney(defaults.settings)
            ? (PaidStepPlanner.service(for: [.translation], settings: defaults.settings))
            : nil
        return AddOptions(
            defaults: AddRequest(
                links: [],
                output: Self.output(choice.output),
                targetLanguage: choice.targetLanguage,
                resolution: choice.resolution?.rawValue,
                screenText: choice.screenText,
                glosses: choice.glosses
            ),
            languages: defaults.languages.map { AddOptions.Language(code: $0.code, name: $0.name) },
            resolutions: DownloadResolution.allCases.map(\.rawValue),
            canTranslate: defaults.canTranslate,
            translationService: translationService
        )
    }

    public func previewAdd(_ request: AddRequest, device: PairedDevice) async throws -> AddPreview {
        let choice = try Self.choice(from: request)
        let plan = await MainActor.run { [box] in box.bridge.addPlan(for: choice) }
        guard let plan else {
            return AddPreview(links: [], rejected: request.links.map { Rejection(link: $0, reason: Self.cannotAdd) })
        }
        if let problem = PaidStepPlanner.problem(with: plan, choice: choice) {
            return AddPreview(links: [], rejected: request.links.map { Rejection(link: $0, reason: problem) })
        }
        let paid = plan.paidPlan
        return AddPreview(links: request.links, paidSteps: paid.steps, paidService: paid.service)
    }

    /// The handler has asked `previewAdd` a hop earlier; the Mac's settings
    /// may have changed since, so the paid steps are worked out again here,
    /// in the same main-actor turn that hands the links to the app.
    public func add(_ request: AddRequest, device: PairedDevice) async throws -> AddReply {
        let choice = try Self.choice(from: request)
        return try await MainActor.run { [box] in
            guard let plan = box.bridge.addPlan(for: choice) else {
                return AddReply(started: [], rejected: request.links.map { Rejection(link: $0, reason: Self.cannotAdd) })
            }
            if let problem = PaidStepPlanner.problem(with: plan, choice: choice) {
                return AddReply(started: [], rejected: request.links.map { Rejection(link: $0, reason: problem) })
            }
            try Self.checkPaidConfirmation(plan.paidPlan, request: request)
            guard box.bridge.submitAdd(links: request.links, choice: choice) else {
                throw RemoteFailure(.refused, Self.notReady)
            }
            let paid = plan.paidPlan
            DiagnosticLog.shared.info(
                RemoteAudit.added(request.links.count, by: device.id, paid: paid.steps, service: paid.service),
                category: "remote"
            )
            return AddReply(started: request.links)
        }
    }

    /// A run that pays needs the phone's explicit yes for every paid step it
    /// has now. A run that would pay for more than the person saw (the
    /// Mac's settings changed) is refused, so the phone asks again.
    static func checkPaidConfirmation(_ paid: PaidStepPlanner.Plan, request: AddRequest) throws {
        guard paid.isPaid else { return }
        guard request.paidStepsConfirmed else {
            throw RemoteFailure(.needsPaidConfirmation, "这次会用到付费服务，需要在手机上单独确认")
        }
        guard Set(paid.steps).isSubset(of: Set(request.confirmedPaidSteps)) else {
            throw RemoteFailure(.needsPaidConfirmation, "要付费的步骤变了，请在手机上重新确认")
        }
        guard paid.service == nil || paid.service == request.confirmedPaidService else {
            throw RemoteFailure(.needsPaidConfirmation, "付费服务换了，请在手机上重新确认")
        }
    }

    static let cannotAdd = "Mac 上的月之门现在不能这样添加"
    static let notReady = "Mac 上的月之门还在打开资料库，请稍后再试"

    static func choice(from request: AddRequest) throws -> HostAddChoice {
        var resolution: DownloadResolution?
        if let raw = request.resolution?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty {
            // "2160" is how an early phone build named "2160p".
            guard let parsed = DownloadResolution(rawValue: raw) ?? DownloadResolution(rawValue: raw + "p") else {
                throw RemoteFailure(.badRequest, "清晰度不对")
            }
            resolution = parsed
        }
        let output: HostAddChoice.Output
        switch request.output {
        case .videoOnly: output = .videoOnly
        case .subtitleFile: output = .subtitleFile
        case .burnIn: output = .burnIn
        }
        let target = request.targetLanguage.flatMap { $0.isEmpty ? nil : $0 }
        return HostAddChoice(
            output: output,
            targetLanguage: output == .videoOnly ? nil : target,
            resolution: resolution,
            screenText: request.screenText,
            glosses: request.glosses
        )
    }

    static func output(_ output: HostAddChoice.Output) -> AddRequest.Output {
        switch output {
        case .videoOnly: return .videoOnly
        case .subtitleFile: return .subtitleFile
        case .burnIn: return .burnIn
        }
    }

    // MARK: Tasks

    public func task(id: String) async -> RemoteTask? {
        await MainActor.run { [box] in HostTaskRef(id: id).flatMap { box.task($0) } }
    }

    public func control(_ request: ControlRequest, device: PairedDevice) async throws {
        try await MainActor.run { [box] in
            guard let ref = HostTaskRef(id: request.taskID), let task = box.task(ref) else {
                throw RemoteFailure(.notFound, "找不到这个任务")
            }
            switch ControlGate.decide(request, task: task) {
            case .failure(let failure):
                throw failure
            case .success(let action):
                guard box.bridge.perform(action, on: ref) else {
                    throw RemoteFailure(.refused, "Mac 没能执行这个操作，请稍后再试")
                }
                let paid = request.paidStepsConfirmed ? task.paidPlan(for: request.action) : nil
                DiagnosticLog.shared.info(
                    RemoteAudit.control(request.action, task: request.taskID, by: device.id,
                                        paid: paid?.steps ?? [], service: paid?.service),
                    category: "remote"
                )
            }
        }
    }
}

/// The bridge, on the main actor.
@MainActor
final class BridgeBox {
    let bridge: RemoteAppBridge

    init(bridge: RemoteAppBridge) {
        self.bridge = bridge
    }

    func tasks() -> [RemoteTask] {
        bridge.taskFacts().map(TaskMapper.task) + bridge.pendingAdds().map(pendingTask)
    }

    func task(_ ref: HostTaskRef) -> RemoteTask? {
        switch ref {
        case .queue(let id):
            return bridge.taskFacts().first { $0.id == id }.map(TaskMapper.task)
        case .pendingAdd(let id):
            return bridge.pendingAdds().first { $0.id == id }.map(pendingTask)
        }
    }

    func tasksByItem() -> [UUID: RemoteTask] {
        var byItem: [UUID: RemoteTask] = [:]
        for facts in bridge.taskFacts() {
            byItem[facts.libraryItemID] = TaskMapper.task(facts)
        }
        return byItem
    }

    /// The library's revision, from the records alone (no file is resolved).
    func revision() -> String {
        SnapshotMapper.revision(bridge.libraryRecords(resolvingFiles: false))
    }

    func cachedCover(_ id: UUID) async -> Data? {
        await bridge.cachedCover(itemID: id)
    }

    private func pendingTask(_ add: HostPendingAdd) -> RemoteTask {
        TaskMapper.task(add, retryPlan: add.plan?.paidPlan ?? .free)
    }
}

/// Sends `tasks` at most twice a second, and `library` only when the
/// library's revision (which leaves progress out) changes.
@MainActor
final class ChangeFeed {
    static let interval: Duration = .milliseconds(500)

    private let box: BridgeBox
    private let hub: EventHub
    private var lastTasks: [RemoteTask]?
    private var lastRevision: String?
    private var scheduled = false
    private var lastFlush: ContinuousClock.Instant?
    private var libraryChanged = false
    private var tasksChanged = false

    init(box: BridgeBox, hub: EventHub) {
        self.box = box
        self.hub = hub
    }

    func changed(_ change: HostChange) {
        switch change {
        case .library: libraryChanged = true
        case .tasks: tasksChanged = true
        }
        guard !scheduled else { return }
        scheduled = true
        let wait = lastFlush.map { Self.interval - (ContinuousClock.now - $0) } ?? .zero
        Task { @MainActor [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            self?.flush()
        }
    }

    func flush() {
        scheduled = false
        lastFlush = .now
        let library = libraryChanged, tasks = tasksChanged
        libraryChanged = false
        tasksChanged = false
        guard !hub.isEmpty else {
            // Nobody listens; a new subscriber is greeted with fresh values.
            lastTasks = nil
            lastRevision = nil
            return
        }
        if tasks {
            let current = box.tasks()
            if current != lastTasks {
                lastTasks = current
                hub.send(.tasks(current))
            }
        }
        if library {
            let revision = box.revision()
            if revision != lastRevision {
                if lastRevision != nil { hub.send(.library(revision: revision)) }
                lastRevision = revision
            }
        }
    }

    /// A new subscriber starts from the task list and revision as they are now.
    func greet(_ id: UUID) {
        let tasks = box.tasks()
        let revision = box.revision()
        hub.send(.tasks(tasks), to: id)
        hub.send(.library(revision: revision), to: id)
        if lastTasks == nil { lastTasks = tasks }
        if lastRevision == nil { lastRevision = revision }
    }
}

/// The open event streams.
final class EventHub: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<RemoteEvent>.Continuation] = [:]
    private var closed = false

    /// nil once the host has stopped.
    func add(_ continuation: AsyncStream<RemoteEvent>.Continuation) -> UUID? {
        lock.withLock {
            guard !closed else { return nil }
            let id = UUID()
            subscribers[id] = continuation
            return id
        }
    }

    func remove(_ id: UUID) {
        _ = lock.withLock { subscribers.removeValue(forKey: id) }
    }

    var isEmpty: Bool { lock.withLock { subscribers.isEmpty } }
    var count: Int { lock.withLock { subscribers.count } }

    func send(_ event: RemoteEvent) {
        for continuation in lock.withLock({ Array(subscribers.values) }) {
            continuation.yield(event)
        }
    }

    func send(_ event: RemoteEvent, to id: UUID) {
        lock.withLock { subscribers[id] }?.yield(event)
    }

    func finishAll() {
        let all = lock.withLock { () -> [AsyncStream<RemoteEvent>.Continuation] in
            defer { subscribers.removeAll() }
            return Array(subscribers.values)
        }
        all.forEach { $0.finish() }
    }

    func close(reason: String) {
        let all = lock.withLock { () -> [AsyncStream<RemoteEvent>.Continuation] in
            closed = true
            defer { subscribers.removeAll() }
            return Array(subscribers.values)
        }
        for continuation in all {
            continuation.yield(.closing(reason: reason))
            continuation.finish()
        }
    }
}

/// Lets a full re-listing of the files run at most every few seconds.
final class ReindexGate: @unchecked Sendable {
    static let minimumInterval: TimeInterval = 5

    private let lock = NSLock()
    private var last: Date?
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    func mayReindex() -> Bool {
        let time = now()
        return lock.withLock {
            if let last, time.timeIntervalSince(last) < Self.minimumInterval { return false }
            last = time
            return true
        }
    }
}
