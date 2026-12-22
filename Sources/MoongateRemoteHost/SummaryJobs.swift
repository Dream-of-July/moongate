import Foundation
import MoongateCore
import MoongateRemoteCore

public enum HostFeatures {
    public static let videoSummary = BetaFeatures.videoSummary
}

/// A model call outlives an individual network stream. Polls and reconnects
/// observe the same job. An upload never grants permission to use the API.
actor SummaryJobs {
    struct Input: Equatable, Sendable {
        let item: UUID
        let version: UUID
        let title: String
        let digest: String
        let service: VideoSummaryOffer
    }
    private struct Offer {
        let id: UUID
        let input: Input
        let expires: ContinuousClock.Instant
    }
    enum JobError: Error { case busy }
    private var offers: [String: Offer] = [:]
    private var active: [UUID: UUID] = [:]
    private var finished: [UUID: SummaryState] = [:]

    func status(item: UUID, job: UUID? = nil) -> SummaryState? {
        if let job { return active[item] == job ? .working(job) : finished[job] ?? .failed(.changed) }
        return active[item].map(SummaryState.working)
    }

    func offer(_ input: Input, device: String, count: Int) -> SummaryState {
        if let current = status(item: input.item) { return current }
        offers = offers.filter { $0.value.expires > .now }
        let id = UUID()
        offers[device + input.item.uuidString] = Offer(id: id, input: input, expires: .now + .seconds(600))
        let service = PaidStepPlanner.serviceName(baseURL: input.service.baseURL) ?? "AI"
        return .offer(id: id, service: service, model: input.service.model, count: count)
    }

    func begin(item: UUID, consent: (UUID, Input, String)?,
               operation: @escaping @Sendable () async throws -> Void) -> SummaryState {
        if let current = status(item: item) { return consent == nil ? .failed(.busy) : current }
        if let (id, input, device) = consent {
            let key = device + item.uuidString
            guard let offer = offers[key], offer.id == id, offer.input == input,
                  offer.expires > .now else { return .failed(.changed) }
            offers[key] = nil
        }
        let job = UUID()
        active[item] = job
        Task {
            let state: SummaryState
            do {
                try await operation()
                state = .ready
            } catch VideoSummary.Failure.missingModel { state = .failed(.settings) }
            catch VideoSummary.Failure.staleSubtitles, VideoSummary.Failure.confirmationRequired { state = .failed(.changed) }
            catch VideoSummary.Failure.noSubtitles { state = .failed(.subtitles) }
            catch is VideoSummary.Failure { state = .failed(.format) }
            catch JobError.busy { state = .failed(.busy) }
            catch is DecodingError { state = .failed(.format) }
            catch IllustratedSummary.Failure.destinationExists { state = .failed(.conflict) }
            catch IllustratedSummary.Failure.frameUnavailable { state = .failed(.image) }
            catch { state = .failed(.failed) }
            active[item] = nil
            if finished.count >= 128, let old = finished.keys.first { finished[old] = nil }
            finished[job] = state
        }
        return .working(job)
    }
}

extension AppLibrarySource {
    private struct Source: Sendable {
        let item: UUID
        let version: UUID
        let title: String
        let track: LoadedSubtitleDocument
        let video: URL?
        let videoStamp: Date?

        init?(_ record: HostLibraryRecord) {
            func path(_ f: HostArtifactFile) -> URL? {
                FileIndex.containedPath(.init(url: f.url, root: f.root, size: 0, modifiedAt: .distantPast))
            }
            guard let v = record.item.phoneVersion,
                  let loaded = SubtitleRevisionFiles.load(for: v, resolve: { artifact in
                      record.files.first(where: { $0.artifact.id == artifact.id }).flatMap(path)
                  }), !loaded.document.cues.isEmpty else { return nil }
            item = record.item.id
            version = v.id
            title = record.item.title
            track = loaded
            video = SnapshotMapper.playableFiles(record).compactMap { path($0.file) }.first
            videoStamp = video.flatMap { FileIndex.stamp(of: $0)?.modifiedAt }
        }

        func input(_ settings: AppSettings) throws -> SummaryJobs.Input {
            .init(item: item, version: version, title: title, digest: try VideoSummary.digest(track.document),
                  service: settings.videoSummaryOffer)
        }
    }

    public func minutes(itemID: String, action: SummaryAction, device: PairedDevice) async throws -> SummaryState {
        if case let .receive(revision, text) = action {
            guard acceptsSummaryUploads else {
                throw RemoteFailure(.unsupported, "这台 Mac 不接收手机上的总结")
            }
            let snapshot = try await subtitleSnapshot(itemID: itemID)
            return try await receiveSummary(text, revision: revision, snapshot: snapshot)
        }
        let record = try await record(itemID)
        let id = record.item.id
        if case let .progress(job) = action {
            return await summaryJobs.status(item: id, job: job) ?? .failed(.changed)
        }
        if let state = await summaryJobs.status(item: id) { return state }
        guard let source = Source(record) else { return .failed(.subtitles) }
        let track = source.track
        if (try? IllustratedSummary.load(beside: track.url, document: track.document)) != nil { return .ready }
        guard source.video != nil, source.videoStamp != nil else { return .failed(.image) }
        switch action {
        case .progress, .receive: return .failed(.changed)
        case .inspect:
            let settings = await box.bridge.summarySettings(confirmed: false)
            let config = settings.videoSummaryConfig
            guard config.engine.canGenerateText, !config.model.isEmpty, !config.baseURL.isEmpty else {
                return .failed(.settings)
            }
            return try await summaryJobs.offer(source.input(settings), device: device.id, count: track.document.cues.count)
        case .generate(let offer):
            let settings = await box.bridge.summarySettings(confirmed: false)
            let input = try source.input(settings)
            return await summaryJobs.begin(item: id, consent: (offer, input, device.id)) { [self] in
                try await publish(source, importing: nil) {
                    let latest = await box.bridge.summarySettings(confirmed: false)
                    guard try source.input(latest) == input else { throw VideoSummary.Failure.staleSubtitles }
                    let approved = try await box.bridge.resolveSummaryService(input.service)
                    try await checkSource(source)
                    guard try source.input(approved) == input else { throw VideoSummary.Failure.staleSubtitles }
                    return try await VideoSummaryGenerator(settings: approved).generate(
                        document: track.document, title: source.title, description: nil, confirmed: true)
                }
            }
        }
    }

    func receiveSummary(_ text: RemoteSummary, revision: String, snapshot: SubtitleSnapshot) async throws -> SummaryState {
        guard let track = snapshot.track, try snapshot.subtitles.summaryRevision() == revision else {
            return .failed(.changed)
        }
        if await summaryJobs.status(item: snapshot.item) != nil { return .failed(.busy) }
        let record = try await record(snapshot.item.uuidString)
        guard let source = Source(record), source.version == snapshot.version, source.track == track else {
            return .failed(.changed)
        }
        // Import against the track that produced the verified phone revision,
        // never a fresh track with coincidentally matching cue times.
        guard let imported = try? Self.importText(text, document: track.document) else { return .failed(.format) }
        if let saved = try? IllustratedSummary.load(beside: track.url, document: track.document) {
            // A repeated upload can be an acknowledgement lost in transit.
            return saved.summary == imported ? .ready : .failed(.conflict)
        }
        let file = IllustratedSummary.url(beside: track.url)
        guard !FileManager.default.fileExists(atPath: file.path) else { return .failed(.conflict) }
        guard source.video != nil, source.videoStamp != nil else { return .failed(.image) }
        return await summaryJobs.begin(item: snapshot.item, consent: nil) { [self] in
            try await publish(source, importing: imported) { throw VideoSummary.Failure.confirmationRequired }
        }
    }

    private func checkSource(_ source: Source) async throws {
        let record = try await self.record(source.item.uuidString)
        guard let now = Source(record), now.version == source.version, now.track == source.track,
              now.video == source.video, now.videoStamp == source.videoStamp, now.title == source.title else {
            throw VideoSummary.Failure.staleSubtitles
        }
    }

    private func publish(_ source: Source, importing: VideoSummary?,
                         generate: () async throws -> VideoSummary) async throws {
        guard let video = source.video else { throw IllustratedSummary.Failure.frameUnavailable }
        let track = source.track
        guard IllustratedSummary.claim(track.url) else { throw SummaryJobs.JobError.busy }
        defer { IllustratedSummary.release(track.url) }
        try await checkSource(source)
        let text: VideoSummary
        if let importing {
            text = importing
        } else {
            if (try? IllustratedSummary.load(beside: track.url, document: track.document)) != nil { return }
            text = try await IllustratedSummary.prepareText(beside: track.url, document: track.document, video: video) {
                try await checkSource(source)
                return try await generate()
            }
        }
        let book = try await IllustratedSummary.illustrate(text, document: track.document, video: video)
        try await checkSource(source)
        if let saved = try? IllustratedSummary.load(beside: track.url, document: track.document) {
            if let importing, saved.summary == importing { return }
            throw IllustratedSummary.Failure.destinationExists
        }
        try book.save(beside: track.url, document: track.document, replacing: importing == nil)
    }
}

extension AppLibrarySource {
    /// Times refer to the matching subtitle track, never to a path supplied
    /// by a peer. Reconstruct one-based anchors and run the normal validator.
    static func importText(_ text: RemoteSummary, document: SubtitleDocument) throws -> VideoSummary {
        typealias Summary = VideoSummary
        let invalid = Summary.Failure.invalidResponse
        let cues = document.cues
        guard text.cueCount == cues.count, !cues.isEmpty, !text.chapters.isEmpty,
              text.chapters.count <= cues.count, text.chapters.allSatisfy({ $0.jpeg.isEmpty }) else { throw invalid }
        func graph(_ relations: [RemoteSummary.Relation]) -> Summary.Diagram? {
            var nodes = [String]()
            var edges = [Summary.Diagram.Edge]()
            for link in relations.prefix(32) {
                let a = String(link.from.prefix(100)), b = String(link.to.prefix(100))
                guard a != b, !a.isEmpty, !b.isEmpty else { continue }
                let missing = [a,b].filter { !nodes.contains($0) }
                if nodes.count + missing.count > 16 { continue }
                nodes += missing
                guard let from = nodes.firstIndex(of: a), let to = nodes.firstIndex(of: b) else { continue }
                edges.append(.init(from: from + 1, to: to + 1, label: link.label.isEmpty ? "包含" : String(link.label.prefix(80))))
            }
            return edges.isEmpty ? nil : .init(nodes: nodes, edges: edges)
        }
        var sections = [Summary.Section]()
        var first = 0
        for (index, part) in text.chapters.enumerated() {
            guard first < cues.count, part.seconds == cues[first].start else { throw invalid }
            let end: Int
            if index + 1 < text.chapters.count {
                let next = text.chapters[index + 1].seconds
                guard let boundary = cues[(first+1)...].firstIndex(where: { $0.start == next }) else { throw invalid }
                end = boundary
            } else { end = cues.count }
            let span = first..<end
            guard let frame = span.first(where: { cues[$0].start <= part.frameSeconds && cues[$0].end >= part.frameSeconds })
                    ?? span.first(where: { cues[$0].start <= part.frameSeconds + 0.3 && cues[$0].end + 0.3 >= part.frameSeconds })
            else { throw invalid }
            let paragraphs = try part.paragraphs.map { p -> Summary.Paragraph in
                let kind: Summary.Paragraph.Kind
                switch p.kind {
                case "问题": kind = .question
                case "案例": kind = .example
                case "要点", "代码", "行动", "画面": kind = .explanation
                default: throw invalid
                }
                let cue = p.kind == "画面" ? frame : span.first(where: { cues[$0].start == p.seconds })
                guard let cue else { throw invalid }
                return .init(kind: kind, text: p.text, cue: cue + 1)
            }
            let chapter = Summary.Chapter(title: part.title, lead: part.lead, frameCue: frame + 1,
                                          paragraphs: paragraphs, diagram: graph(part.relations))
            sections.append(.init(first: first + 1, last: end, disposition: .chapter, chapter: chapter))
            first = end
        }
        let fallback = Summary.Diagram(
            nodes: ["章节", String(text.chapters[0].title.prefix(100)) == "章节" ? "本章" : String(text.chapters[0].title.prefix(100))],
            edges: [.init(from: 1, to: 2, label: "主题")])
        let diagram = graph(text.relations) ?? sections.first?.chapter?.diagram ?? fallback
        let summary = try Summary(sourceDigest: Summary.digest(document), overview: String(text.overview.prefix(4000)),
                                  diagram: diagram, sections: sections)
        return try Summary.validated(JSONEncoder().encode(summary), against: document)
    }
}
