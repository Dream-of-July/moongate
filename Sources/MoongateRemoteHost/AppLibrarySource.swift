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
    public let capabilities: Set<HostCapability>

    let box: BridgeBox
    let files: FileIndex
    let probe: MediaProbe
    /// How long a subtitle request waits for the Mac's time check (see
    /// `RemoteAppBridge.prepareSubtitlesForPhone`). Past it the phone gets the
    /// files as they are, well inside its own 20 s, and the check carries on.
    let subtitleCheckWait: Duration
    let hub = EventHub()
    let summaryJobs = SummaryJobs()
    /// Summaries written on a phone. Asking this Mac to generate one is
    /// separate and always needs a confirmed offer.
    let acceptsSummaryUploads: Bool
    private let feed: ChangeFeed
    private let reindexGate = ReindexGate()

    @MainActor
    public convenience init(
        bridge: RemoteAppBridge, hostName: String, fileIDSalt: Data, probe: MediaProbe,
        subtitleCheckWait: Duration = .seconds(10), acceptsSummaryRequests: Bool = false
    ) {
        self.init(bridge: bridge, hostName: hostName, fileIDSalt: fileIDSalt, probe: probe,
                  subtitleCheckWait: subtitleCheckWait,
                  capabilities: acceptsSummaryRequests ? BetaFeatures.summaryRequests : BetaFeatures.capabilities,
                  acceptsSummaryUploads: BetaFeatures.videoSummary)
    }

    @MainActor
    init(
        bridge: RemoteAppBridge, hostName: String, fileIDSalt: Data, probe: MediaProbe,
        subtitleCheckWait: Duration = .seconds(10), capabilities: Set<HostCapability>,
        acceptsSummaryUploads: Bool = true
    ) {
        self.acceptsSummaryUploads = acceptsSummaryUploads
        self.capabilities = capabilities
        self.subtitleCheckWait = subtitleCheckWait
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

    public func remove(_ request: RemoveItemRequest, device: PairedDevice, check: @escaping PairingCheck) async throws -> RemoveItemReply {
        guard let id = UUID(uuidString: request.itemID) else { return .missing }
        return try await box.bridge.removeVideo(id: id, check: check)
    }

    public func upload(_ upload: VideoUpload, device: PairedDevice) async throws -> UploadReply {
        let ext = (upload.request.fileName as NSString).pathExtension.lowercased()
        guard PipelineRunner.videoExtensions.contains(ext) else { throw VideoUpload.invalidVideo }
        // Recover the narrow crash window between library insertion and receipt.
        if let existing = await box.bridge.libraryRecord(id: upload.itemID) {
            let task = await box.tasksByItem()[existing.item.id]
            guard existing.files.contains(where: { file in
                guard file.artifact.role == .video, let stamp = FileIndex.stamp(of: file.url),
                      stamp.size == upload.request.byteCount else { return false }
                return FileIndex.containedPath(.init(url: file.url, root: file.root, size: stamp.size, modifiedAt: stamp.modifiedAt)) != nil
            }) else {
                throw RemoteFailure(.refused, "无法核实已导入的视频，请在 Mac 上检查")
            }
            if upload.request.transcribe, task == nil, existing.processing?.state != .completed {
                throw RemoteFailure(.refused, "视频已导入，但处理未完成，请在 Mac 上检查任务")
            }
            return UploadReply(itemID: existing.item.id.uuidString, taskID: task?.id)
        }
        let root = try await box.bridge.prepareUpload(upload)
        return try await upload.receive(in: root) { file in
            guard await UploadVideoCheck.accepts(file, extension: ext) else { throw VideoUpload.invalidVideo }
            try upload.check()
            return try await box.bridge.importUpload(upload, file: file, root: root)
        }
    }

    public func librarySnapshot() async throws -> LibrarySnapshot {
        let (records, tasks) = await MainActor.run { [box] in (box.bridge.libraryRecords(resolvingFiles: true).filter(\.availableToPhone), box.tasksByItem()) }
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

    public func summary(itemID: String) async throws -> RemoteSummary {
        let record = try await record(itemID)
        guard let version = record.item.phoneVersion else {
            throw RemoteFailure(.notFound, "这个视频还没有字幕")
        }
        let loaded = SubtitleRevisionFiles.load(for: version, resolve: { artifact in
            guard let file = record.files.first(where: { $0.artifact.id == artifact.id }) else { return nil }
            return FileIndex.containedPath(.init(url: file.url, root: file.root, size: 0, modifiedAt: .distantPast))
        })
        guard let loaded,
              let book = try? IllustratedSummary.load(beside: loaded.url, document: loaded.document) else {
            throw RemoteFailure(.notFound, "请先在 Mac 上为当前版本生成总结")
        }
        let result = try Self.summaryProjection(book.summary, frames: book.frames, document: loaded.document)
        return try Self.fitSummary(result)
    }

    /// Attach subtitle evidence from the exact selected saved document.
    /// Caption references do not certify the legacy JPEG or its timestamp.
    static func summaryProjection(_ summary: VideoSummary, frames: [Data], document: SubtitleDocument) throws -> RemoteSummary {
        let checked = try VideoSummary.validated(JSONEncoder().encode(summary), against: document)
        let cues = document.cues.map { cue in
            var line = RemoteCue(start: cue.start, end: cue.end, original: cue.shownOriginal,
                                 translation: Self.nonEmpty(cue.shownTranslation))
            line.voice = cue.voice
            return line
        }
        // Keep the exact selected document order, including duplicate starts.
        var track = RemoteSubtitles(originalLanguage: nil, targetLanguage: document.targetLanguage, cues: [])
        track.cues = cues
        func reference(_ oneBased: Int) -> RemoteSummary.CueReference? {
            guard oneBased > 0 else { return nil }
            return .init(index: oneBased - 1, cues: cues)
        }
        func relations(_ diagram: VideoSummary.Diagram?) -> [RemoteSummary.Relation] {
            guard let diagram else { return [] }
            return diagram.edges.map { edge in
                .init(from: diagram.nodes[edge.from - 1], label: edge.label, to: diagram.nodes[edge.to - 1],
                      evidence: edge.cue.flatMap(reference))
            }
        }
        let sections = checked.sections.filter { $0.chapter != nil }
        guard frames.count == sections.count else { throw IllustratedSummary.Failure.invalidFile }
        let chapters = zip(sections, frames).compactMap { section, frame -> RemoteSummary.Chapter? in
            guard let chapter = section.chapter else { return nil }
            let paragraphs = chapter.paragraphs.map {
                RemoteSummary.Paragraph(kind: $0.kind.rawValue, text: $0.text,
                                        seconds: cues[$0.cue - 1].start, evidence: reference($0.cue))
            }
            return .init(title: chapter.title, lead: chapter.lead, seconds: cues[section.first - 1].start,
                         jpeg: frame, frameSeconds: cues[chapter.frameCue - 1].start,
                         paragraphs: paragraphs, relations: relations(chapter.diagram), evidence: reference(section.first),
                         pictureCue: reference(chapter.frameCue))
        }
        return .init(cueCount: cues.count, overview: checked.overview, relations: relations(checked.diagram),
                     chapters: chapters, sourceRevision: try track.summaryRevision())
    }

    static func fitSummary(_ summary: RemoteSummary, limit: Int = RemoteProtocol.maxFrameBytes) throws -> RemoteSummary {
        if try RemoteJSON.encoder.encode(summary).count <= limit { return summary }
        for width in [768, 480, 256, 128] {
            let chapters = summary.chapters.map { chapter -> RemoteSummary.Chapter in
                let resized = MediaProbe.summaryThumbnail(chapter.jpeg, width: width)
                return .init(title: chapter.title, lead: chapter.lead, seconds: chapter.seconds,
                             jpeg: resized.flatMap { $0.count < chapter.jpeg.count ? $0 : nil } ?? chapter.jpeg,
                             frameSeconds: chapter.frameSeconds, paragraphs: chapter.paragraphs, relations: chapter.relations,
                             evidence: chapter.evidence, pictureCue: chapter.pictureCue)
            }
            let result = RemoteSummary(cueCount: summary.cueCount, overview: summary.overview,
                                       relations: summary.relations, chapters: chapters, sourceRevision: summary.sourceRevision)
            if try RemoteJSON.encoder.encode(result).count <= limit { return result }
        }
        throw RemoteFailure(.outOfRange, "这份总结较大，请在 Mac 上查看")
    }

    public func subtitles(itemID: String) async throws -> RemoteSubtitles {
        try await subtitleSnapshot(itemID: itemID).subtitles
    }

    /// Keep the phone's view (including glosses) and the exact track it was
    /// derived from together. A later load can have new text at the same times.
    struct SubtitleSnapshot: Sendable {
        let item: UUID
        let version: UUID
        let track: LoadedSubtitleDocument?
        let subtitles: RemoteSubtitles
    }

    func subtitleSnapshot(itemID: String) async throws -> SubtitleSnapshot {
        let uuid = try await record(itemID).item.id
        await Self.wait(atMost: subtitleCheckWait) { [box] in await box.prepareSubtitles(uuid) }
        // Read again: the check may have rewritten the files and the record.
        let record = try await record(itemID)
        guard let version = record.item.phoneVersion else {
            throw RemoteFailure(.notFound, "这个视频还没有字幕")
        }
        var resolved: [UUID: URL] = [:]
        for file in record.files {
            let entry = FileIndex.Entry(url: file.url, root: file.root, size: 0, modifiedAt: .distantPast)
            if let path = FileIndex.containedPath(entry) { resolved[file.artifact.id] = path }
        }
        let track = SubtitleRevisionFiles.load(for: version, resolve: { resolved[$0.id] })
        let document = track?.document
        let screens = version.artifacts.filter { $0.role == .screenText }.compactMap { resolved[$0.id] }
        let translated = version.artifacts.filter { $0.role == .translatedSubtitle }.compactMap { resolved[$0.id] }
        let sidecar = translated.lazy.compactMap { url in
            screens.first { $0.standardizedFileURL == ScreenTextDocument.sidecarURL(forTranslatedSubtitle: url).standardizedFileURL }
        }.first ?? (translated.isEmpty && screens.count == 1 ? screens.first : nil)
        let screen = sidecar.flatMap(ScreenTextDocument.load)
        guard document != nil || screen != nil else {
            throw RemoteFailure(.notFound, "这个视频还没有字幕")
        }
        let overlay = BurnOverlay.make(
            document: screen, cues: document.map(BurnOverlay.cues) ?? [], includeScreenText: true, includeGlosses: true
        )
        let video = overlay == nil ? nil : await files(of: record, probing: true).0.compactMap(\.video).first
        let layout = SubtitleLayout(videoWidth: video.map { Double($0.width) }, videoHeight: video.map { Double($0.height) })
        let cues = document?.cues ?? []
        let plan = overlay?.resolved(layout: layout, subtitles: cues.map {
            .init(start: $0.start, end: $0.end, text: .roles(translation: $0.shownTranslation, original: $0.shownOriginal))
        })
        let labels = plan?.labels.map {
            RemoteScreenLabel(start: $0.start, end: $0.end, x: $0.frame.x, y: $0.frame.y,
                              width: $0.frame.width, height: $0.frame.height, text: $0.lines.joined(separator: "\n"))
        }
        let subtitles = RemoteSubtitles(
            originalLanguage: nil, targetLanguage: document?.targetLanguage ?? screen?.targetLanguage,
            cues: cues.enumerated().map { index, cue in
                let key = SubtitleDocument.CueKey(index: index, start: cue.start)
                let text = plan?.glossPlan.assignments[key]?.text ?? cue.shownTranslation
                var line = RemoteCue(start: cue.start, end: cue.end, original: cue.shownOriginal, translation: Self.nonEmpty(text))
                line.voice = cue.voice
                return line
            },
            screenLabels: labels ?? (screen == nil ? nil : [])
        )
        return SubtitleSnapshot(item: uuid, version: version.id, track: track, subtitles: subtitles)
    }

    /// Returns when `work` ends or `limit` passes, whichever is first; past
    /// the limit `work` goes on by itself.
    static func wait(atMost limit: Duration, for work: @escaping @Sendable () async -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ResumeOnce(continuation)
            let timer = Task {
                try? await Task.sleep(for: limit)
                once.resume()
            }
            Task {
                await work()
                timer.cancel()
                once.resume()
            }
        }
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

    func record(_ itemID: String) async throws -> HostLibraryRecord {
        guard let uuid = UUID(uuidString: itemID),
              let record = await MainActor.run(body: { [box] in box.bridge.libraryRecord(id: uuid) }), record.availableToPhone else {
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
        return await MainActor.run { [box] in
            let intake = AddIntake(request.links, queued: box.bridge.queuedAddLinks(in: request.links))
            func rejecting(_ reason: String) -> AddPreview {
                AddPreview(links: intake.duplicates, rejected: intake.fresh.map { Rejection(link: $0, reason: reason) },
                           alreadyQueued: intake.previewDuplicates)
            }
            guard !intake.fresh.isEmpty else {
                return AddPreview(links: intake.duplicates, alreadyQueued: intake.previewDuplicates)
            }
            guard let plan = box.bridge.addPlan(for: choice) else { return rejecting(Self.cannotAdd) }
            if let problem = PaidStepPlanner.problem(with: plan, choice: choice) { return rejecting(problem) }
            let paid = plan.paidPlan
            return AddPreview(links: request.links, paidSteps: paid.steps, paidService: paid.service,
                              alreadyQueued: intake.previewDuplicates)
        }
    }

    /// The handler has asked `previewAdd` a hop earlier; the Mac's settings
    /// may have changed since, so the paid steps are worked out again here,
    /// in the same main-actor turn that hands the links to the app.
    public func add(_ request: AddRequest, device: PairedDevice) async throws -> AddReply {
        let choice = try Self.choice(from: request)
        return try await MainActor.run { [box] in
            // Partition again in the ownership turn. A job may have ended
            // since preview, and then its link is subject to the paid check.
            let intake = AddIntake(request.links, queued: box.bridge.queuedAddLinks(in: request.links))
            guard !intake.fresh.isEmpty else { return intake.reply() }
            guard let plan = box.bridge.addPlan(for: choice) else { return intake.rejecting(Self.cannotAdd) }
            if let problem = PaidStepPlanner.problem(with: plan, choice: choice) { return intake.rejecting(problem) }
            try Self.checkPaidConfirmation(plan.paidPlan, request: request)
            guard let admissions = box.bridge.submitAdd(links: intake.fresh, choice: choice) else {
                throw RemoteFailure(.refused, Self.notReady)
            }
            let queued = admissions.filter { $0.disposition != .alreadyQueued }.count
            if queued > 0 {
                let paid = plan.paidPlan
                DiagnosticLog.shared.info(
                    RemoteAudit.added(queued, by: device.id, paid: paid.steps, service: paid.service),
                    category: "remote"
                )
            }
            return intake.reply(with: admissions)
        }
    }

    private struct AddIntake {
        let links: [String]
        let duplicates: [String]
        let fresh: [String]

        init(_ links: [String], queued: Set<String>) {
            self.links = links
            duplicates = links.filter(queued.contains)
            fresh = links.filter { !queued.contains($0) }
        }

        var previewDuplicates: [String]? { duplicates.isEmpty ? nil : duplicates }

        func rejecting(_ reason: String) -> AddReply {
            var reply = self.reply()
            reply.rejected = fresh.map { Rejection(link: $0, reason: reason) }
            return reply
        }

        func reply(with admissions: [HostAddAdmission] = []) -> AddReply {
            let order = Dictionary(links.enumerated().map { ($0.element, $0.offset) },
                                   uniquingKeysWith: { first, _ in first })
            let existing = duplicates.map { HostAddAdmission(link: $0, disposition: .alreadyQueued) }
            let ordered = (existing + admissions).sorted {
                (order[$0.link] ?? links.count) < (order[$1.link] ?? links.count)
            }
            return AddReply(started: ordered.map(\.link), admissions: ordered)
        }
    }

    /// A run that pays needs the phone's explicit yes for every paid step it
    /// has now. A run that would pay for more than the person saw (the
    /// Mac's settings changed) is refused, so the phone asks again.
    static func checkPaidConfirmation(_ paid: PaidStepPlanner.Plan, request: AddRequest) throws {
        guard paid.isPaid else { return }
        guard request.paidStepsConfirmed else {
            throw RemoteFailure(.needsPaidConfirmation, "这次可能产生费用，需要在手机上单独确认")
        }
        guard Set(paid.steps).isSubset(of: Set(request.confirmedPaidSteps)) else {
            throw RemoteFailure(.needsPaidConfirmation, "会产生费用的步骤变了，请在手机上重新确认")
        }
        guard paid.service == nil || paid.service == request.confirmedPaidService else {
            throw RemoteFailure(.needsPaidConfirmation, "用到的服务换了，请在手机上重新确认")
        }
    }

    static let cannotAdd = "Mac 上的月之门现在不能这样添加"
    static let notReady = "Mac 上的月之门还在打开资料库，请稍后再试"

    static func choice(from request: AddRequest) throws -> HostAddChoice {
        var resolution: DownloadResolution?
        if let raw = request.resolution?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty {
            // "2160" is how an early phone build named "2160p".
            guard let parsed = DownloadResolution(rawValue: raw) ?? DownloadResolution(rawValue: raw + "p") else {
                throw RemoteFailure(.badRequest, "画质不对")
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

    // MARK: Processing again

    public func reprocessOptions(itemID: String, device: PairedDevice) async throws -> RemoteReprocessOptions {
        let uuid = try Self.itemUUID(itemID)
        guard let defaults = await MainActor.run(body: { [box] in box.bridge.reprocessDefaults(itemID: uuid) }) else {
            throw RemoteFailure(.notFound, Self.itemGone)
        }
        if let refusal = defaults.unavailable { throw RemoteFailure(.refused, refusal.message) }
        return Self.options(itemID: itemID, defaults)
    }

    /// The bridge works out the paid steps in the same main-actor turn that
    /// starts the pass, and starts nothing unless the request said yes to
    /// all of them (and the handler's `approve` agrees).
    public func reprocess(_ request: RemoteReprocessRequest, device: PairedDevice, approve: @escaping ReprocessApproval) async throws -> ReprocessReply {
        let uuid = try Self.itemUUID(request.itemID)
        let choice = try Self.choice(from: request)
        let outcome = try await box.submitReprocess(itemID: uuid, choice: choice) { plan in
            // The phone's own yes, whoever passed the request on.
            try RemoteRequestHandler.approve(request, paidSteps: plan.steps, service: plan.service)
            try approve(plan.steps, plan.service)
        }
        switch outcome {
        case .refused(.gone):
            throw RemoteFailure(.notFound, HostReprocessRefusal.gone.message)
        case .refused(let refusal):
            throw RemoteFailure(.refused, refusal.message)
        case .started(let paid):
            DiagnosticLog.shared.info(
                RemoteAudit.reprocessed(by: device.id, paid: paid.steps, service: paid.service),
                category: "remote"
            )
            return ReprocessReply(itemID: request.itemID)
        }
    }

    static let itemGone = HostReprocessRefusal.gone.message

    static func itemUUID(_ itemID: String) throws -> UUID {
        guard let uuid = UUID(uuidString: itemID) else { throw RemoteFailure(.notFound, itemGone) }
        return uuid
    }

    static func options(itemID: String, _ defaults: HostReprocessDefaults) -> RemoteReprocessOptions {
        let choice = defaults.choice
        return RemoteReprocessOptions(
            current: RemoteReprocessRequest(
                itemID: itemID,
                output: output(choice.output),
                targetLanguage: choice.targetLanguage,
                resolution: choice.resolution?.rawValue,
                format: choice.format.flatMap { RemoteReprocessRequest.Format(rawValue: $0.rawValue) },
                subtitleStyle: choice.subtitleStyle.map(style),
                recognition: choice.recognition.flatMap { RemoteReprocessRequest.Recognition(rawValue: $0.rawValue) }
            ),
            languages: defaults.languages.map { AddOptions.Language(code: $0.code, name: $0.name) },
            resolutions: DownloadResolution.allCases.map(\.rawValue),
            keepsCurrentQuality: defaults.keepsCurrentQuality,
            formats: RemoteReprocessRequest.Format.allCases,
            offersUntranslatedFile: defaults.offersUntranslatedFile
        )
    }

    static func choice(from request: RemoteReprocessRequest) throws -> HostReprocessChoice {
        var resolution: DownloadResolution?
        if let raw = request.resolution?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty {
            guard let parsed = DownloadResolution(rawValue: raw) else { throw RemoteFailure(.badRequest, "画质不对") }
            resolution = parsed
        }
        let output: HostAddChoice.Output
        switch request.output {
        case .videoOnly: output = .videoOnly
        case .subtitleFile: output = .subtitleFile
        case .burnIn: output = .burnIn
        }
        let target = request.targetLanguage.flatMap { $0.isEmpty ? nil : $0 }
        let subtitleStyle: SubtitleStyle?
        switch request.subtitleStyle {
        case .bilingual?: subtitleStyle = .bilingual
        case .translationOnly?: subtitleStyle = .chineseOnly
        case nil: subtitleStyle = nil
        }
        return HostReprocessChoice(
            output: output,
            targetLanguage: output == .videoOnly ? nil : target,
            resolution: resolution,
            format: request.format.flatMap { HostReprocessChoice.Format(rawValue: $0.rawValue) },
            subtitleStyle: subtitleStyle,
            recognition: request.recognition.flatMap { HostReprocessChoice.Recognition(rawValue: $0.rawValue) }
        )
    }

    static func style(_ style: SubtitleStyle) -> RemoteReprocessRequest.Style {
        switch style {
        case .bilingual: return .bilingual
        case .chineseOnly: return .translationOnly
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

    func submitReprocess(
        itemID: UUID, choice: HostReprocessChoice, approve: @escaping @Sendable (PaidStepPlanner.Plan) throws -> Void
    ) async throws -> HostReprocessOutcome {
        try await bridge.submitReprocess(itemID: itemID, choice: choice, approve: approve)
    }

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
        SnapshotMapper.revision(bridge.libraryRecords(resolvingFiles: false).filter(\.availableToPhone))
    }

    func cachedCover(_ id: UUID) async -> Data? {
        await bridge.cachedCover(itemID: id)
    }

    func prepareSubtitles(_ id: UUID) async {
        await bridge.prepareSubtitlesForPhone(itemID: id)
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

/// Resumes a continuation the first time it is asked to, and never again.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume()
    }
}

private extension HostLibraryRecord {
    var availableToPhone: Bool { item.onlinePlayback != true || !item.versions.isEmpty }
}
