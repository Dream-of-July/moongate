import AppKit
import MoongateCore
import MoongateRemoteHost
import SwiftUI

/// Only an explicit Generate press sends subtitle text. Opening or exporting
/// a saved summary works offline.
struct SummarySheet: View {
    let source: SubtitleSource
    let title: String
    let video: URL
    let sourceIsCurrent: @MainActor () -> Bool
    let settings: @MainActor () -> AppSettings
    let play: (Double) -> Void

    @EnvironmentObject private var localizer: Localizer
    @Environment(\.dismiss) private var dismiss
    @State private var loaded: LoadedSubtitleDocument?
    @State private var result: IllustratedSummary?
    @State private var errorKey: String?
    @State private var loading = true
    @State private var request: VideoSummaryOffer?
    @State private var hasDraft = false
    @State private var exportFailed = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(localizer.t(L.Summary.title)).font(.headline)
                Spacer()
                if let result, let loaded {
                    Button(localizer.t(L.Summary.export)) { export(result, document: loaded.document) }
                }
                Button(localizer.t(L.Common.close)) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            if let result, let loaded {
                SummaryReader(result: result, document: loaded.document, title: title) { seconds in
                    dismiss()
                    play(seconds)
                }
            } else {
                VStack(spacing: 16) {
                    if loading || request != nil {
                        ProgressView(localizer.t(loading ? L.Summary.loading : L.Summary.writing))
                    } else {
                        Text(title).font(.title2.bold()).lineLimit(3)
                        if let errorKey { Text(localizer.t(errorKey)).foregroundStyle(.secondary) }
                        if loaded != nil {
                            let offer = settings().videoSummaryOffer
                            let service = PaidStepPlanner.serviceName(baseURL: offer.baseURL)
                            let ready = offer.engine.canGenerateText && service != nil && !offer.model.isEmpty
                            if ready, let service {
                                Text(verbatim: "\(service) · \(offer.model)").font(.headline)
                                Text(localizer.t(L.Summary.consent)).foregroundStyle(.secondary)
                            } else if !hasDraft && errorKey != L.Summary.model {
                                Text(localizer.t(L.Summary.model)).foregroundStyle(.secondary)
                            }
                            if ready || hasDraft {
                                Button(localizer.t(L.Summary.generate)) { request = offer }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 410)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            }
        }
        .frame(minWidth: 540, idealWidth: 680, minHeight: 380, idealHeight: 620)
        .task { await open() }
        .task(id: request) {
            if let request, let loaded { await generate(loaded, offer: request) }
        }
        .alert(localizer.t(L.Summary.exportFailed), isPresented: $exportFailed) {
            Button(localizer.t(L.Common.close), role: .cancel) {}
        }
    }

    private func open() async {
        let source = source
        defer { loading = false }
        guard let subtitle = await Task.detached(priority: .userInitiated, operation: {
            SubtitleRevisionFiles.load(for: source.version, resolve: { LibraryFileLocation.url(for: $0, root: source.root) })
        }).value, !subtitle.document.cues.isEmpty else {
            errorKey = L.Summary.missing
            return
        }
        loaded = subtitle
        let draft = IllustratedSummary.url(beside: subtitle.url).appendingPathExtension("draft")
        hasDraft = FileManager.default.fileExists(atPath: draft.path)
        do {
            result = try await Task.detached(priority: .userInitiated) {
                try IllustratedSummary.load(beside: subtitle.url, document: subtitle.document)
            }.value
        } catch { errorKey = L.Summary.stale }
    }

    private func generate(_ subtitle: LoadedSubtitleDocument, offer: VideoSummaryOffer) async {
        defer { request = nil }
        do {
            guard IllustratedSummary.claim(subtitle.url) else {
                errorKey = L.Summary.writing
                return
            }
            defer { IllustratedSummary.release(subtitle.url) }
            if let saved = try? IllustratedSummary.load(beside: subtitle.url, document: subtitle.document) {
                result = saved
                return
            }
            let source = source
            let verifySource: @Sendable () throws -> Void = {
                try VideoSummary.verifySource(subtitle, in: source.version) {
                    LibraryFileLocation.url(for: $0, root: source.root)
                }
            }
            let summary = try await IllustratedSummary.prepareText(
                beside: subtitle.url, document: subtitle.document, video: video
            ) {
                // Probe and draft checks can span a reprocess. Verify again
                // before touching the Keychain or sending any subtitle text.
                try await Task.detached(priority: .userInitiated, operation: verifySource).value
                try Task.checkCancellation()
                guard sourceIsCurrent() else { throw VideoSummary.Failure.staleSubtitles }
                guard PaidStepPlanner.serviceName(baseURL: offer.baseURL) != nil else {
                    throw VideoSummary.Failure.missingModel
                }
                let current = try await AppSettings.resolveSummaryService(offer, settings: settings)
                guard sourceIsCurrent() else { throw VideoSummary.Failure.staleSubtitles }
                try await Task.detached(priority: .userInitiated, operation: verifySource).value
                try Task.checkCancellation()
                return try await VideoSummaryGenerator(settings: current).generate(
                    document: subtitle.document, title: title, description: nil, confirmed: true
                )
            }
            let book = try await IllustratedSummary.illustrate(summary, document: subtitle.document, video: video)
            try Task.checkCancellation()
            guard sourceIsCurrent() else { throw VideoSummary.Failure.staleSubtitles }
            try await Task.detached(priority: .userInitiated) {
                try verifySource()
                try book.save(beside: subtitle.url, document: subtitle.document)
            }.value
            result = book
        } catch VideoSummary.Failure.confirmationRequired { errorKey = L.Summary.serviceChanged }
        catch VideoSummary.Failure.missingModel { errorKey = L.Summary.model }
        catch VideoSummary.Failure.invalidResponse { errorKey = L.Summary.invalid }
        catch VideoSummary.Failure.staleSubtitles {
            errorKey = L.Summary.stale
            loaded = nil
            if sourceIsCurrent() { await open() }
        }
        catch IllustratedSummary.Failure.frameUnavailable { errorKey = L.Summary.imageError }
        catch { errorKey = L.Summary.failed }
    }

    private func export(_ book: IllustratedSummary, document: SubtitleDocument) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = localizer.t(L.Summary.title)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do {
            let cueLabel: String = switch localizer.resolved {
            case .en: "Subtitle cue"
            case .zhHans: "字幕位置"
            case .zhHant: "字幕位置"
            }
            try book.export(to: folder, title: title, sourceNote: localizer.t(L.Summary.source, document.cues.count),
                            document: document, subtitleCueLabel: cueLabel) { localizer.t($0.labelKey) }
            NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent("summary.md")])
        } catch { exportFailed = true }
    }
}

struct SavedSummaryRequest: Identifiable, Equatable, Sendable {
    var id: UUID { version.id }
    let itemID: UUID
    let version: LibraryVersion
    let root: URL
    let title: String
}

@MainActor
struct SavedSummarySheet: View {
    let request: SavedSummaryRequest
    let currentRequest: @MainActor () -> SavedSummaryRequest?
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.dismiss) private var dismiss
    @State private var saved: SavedVideoSummary?
    @State private var loading = true

    private var current: Bool { currentRequest() == request }

    static func label(_ language: ResolvedLanguage) -> String {
        switch language {
        case .en: "Saved Summary"
        case .zhHans: "已保存的总结"
        case .zhHant: "已儲存的總結"
        }
    }

    private func unavailable(_ language: ResolvedLanguage) -> String {
        switch language {
        case .en: "No readable saved summary for these subtitles."
        case .zhHans: "当前字幕没有可读的已保存总结。"
        case .zhHant: "目前的字幕沒有可讀的已儲存總結。"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(Self.label(localizer.resolved)).font(.headline)
                Spacer()
                Button(localizer.t(L.Common.close)) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            if current, let saved {
                SummaryReader(saved: saved, title: request.title)
            } else if current && loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(unavailable(localizer.resolved)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding()
            }
        }
        .frame(minWidth: 540, idealWidth: 680, minHeight: 380, idealHeight: 620)
        .onChange(of: current) { _, active in if !active { saved = nil; dismiss() } }
        .task(id: request) { await read() }
    }

    private func read() async {
        guard current, !Task.isCancelled else { return }
        let request = request
        let job = Task.detached(priority: .userInitiated) {
            SavedVideoSummary.open(request.version, root: request.root)
        }
        let found = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard current, !Task.isCancelled else { return }
        saved = found
        loading = false
        guard let found else { return }
        // Watch only while this reader is actually open; never adopt another edition.
        while current && !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard current, !Task.isCancelled else { return }
            let probe = Task.detached(priority: .utility) { found.isCurrent() }
            let intact = await withTaskCancellationHandler { await probe.value } onCancel: { probe.cancel() }
            guard current, !Task.isCancelled else { return }
            if !intact { saved = nil; return }
        }
    }
}

private extension VideoSummary.Paragraph.Kind {
    var labelKey: String {
        switch self {
        case .explanation: L.Summary.explanation
        case .example: L.Summary.example
        case .question: L.Summary.question
        case .suggestion: L.Summary.suggestion
        }
    }
}

struct SummaryReader: View {
    let summary: VideoSummary
    let frames: [Data]
    let document: SubtitleDocument
    let title: String
    let play: ((Double) -> Void)?
    @EnvironmentObject private var localizer: Localizer

    init(result: IllustratedSummary, document: SubtitleDocument, title: String, play: @escaping (Double) -> Void) {
        summary = result.summary
        frames = result.frames
        self.document = document
        self.title = title
        self.play = play
    }

    init(saved: SavedVideoSummary, title: String) {
        summary = saved.summary
        frames = []
        document = saved.document
        self.title = title
        play = nil
    }

    var body: some View {
        let sections = summary.sections.filter { $0.chapter != nil }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                Text(title).font(.largeTitle.bold()).accessibilityHeading(.h1)
                Text(localizer.t(L.Summary.source, document.cues.count)).foregroundStyle(.secondary)
                Text(summary.overview).font(.title3).textSelection(.enabled)
                Text(localizer.t(L.Summary.map)).font(.title2.bold()).accessibilityHeading(.h2)
                SummaryDiagram(diagram: summary.diagram)
                ForEach(sections, id: \.first) { section in
                    if let chapter = section.chapter {
                        HStack(alignment: .firstTextBaseline) {
                            jump(section.first)
                            VStack(alignment: .leading) {
                                Text(chapter.title).bold()
                                Text(chapter.lead).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                ForEach(sections.indices, id: \.self) { index in
                    if let chapter = sections[index].chapter {
                        Divider()
                        Text(chapter.title).font(.title2.bold()).accessibilityHeading(.h2)
                        if frames.indices.contains(index), let image = NSImage(data: frames[index]) {
                            Button { seek(chapter.frameCue) } label: {
                                Image(nsImage: image).resizable().scaledToFit()
                                    .frame(maxHeight: 360).clipShape(.rect(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(chapter.title)
                        }
                        ForEach(chapter.paragraphs.indices, id: \.self) { i in
                            let paragraph = chapter.paragraphs[i]
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    jump(paragraph.cue)
                                    Text(localizer.t(paragraph.kind.labelKey)).foregroundStyle(.secondary)
                                }
                                Text(paragraph.text).textSelection(.enabled).lineSpacing(4)
                            }
                        }
                        if let graph = chapter.diagram { SummaryDiagram(diagram: graph) }
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 740)
        }
    }

    @ViewBuilder private func jump(_ number: Int) -> some View {
        if let seconds = VideoSummary.timestamp(for: number, in: document), seconds < Double(Int.max) {
            let t = Int(seconds)
            let label = String(format: "%02ld:%02ld:%02ld", t / 3600, t / 60 % 60, t % 60)
            if let play {
                Button(label) { play(seconds) }.buttonStyle(.link).monospacedDigit()
            } else {
                Text(verbatim: label).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private func seek(_ number: Int) {
        if let seconds = VideoSummary.timestamp(for: number, in: document) { play?(seconds) }
    }
}

/// Each directed edge has a spoken label and remains legible at any zoom.
private struct SummaryDiagram: View {
    let diagram: VideoSummary.Diagram
    @EnvironmentObject private var localizer: Localizer
    @State private var scale = 1.0

    var body: some View {
        VStack(alignment: .leading) {
            ScrollView(.horizontal) {
                Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                    ForEach(diagram.edges.indices, id: \.self) { index in
                        let edge = diagram.edges[index]
                        GridRow {
                            node(edge.from)
                            VStack(spacing: 3) {
                                Text(edge.label).foregroundStyle(.secondary)
                                Image(systemName: "arrow.right").accessibilityHidden(true)
                            }
                            node(edge.to)
                        }
                    }
                }
                .font(.system(size: 13 * scale))
                .padding(.vertical, 6)
            }
            Slider(value: $scale, in: 0.9...2) { Text(localizer.t(L.Summary.scale)) }
                .controlSize(.small).frame(width: 200)
        }
    }

    private func node(_ number: Int) -> some View {
        Text(diagram.nodes[number - 1]).multilineTextAlignment(.center)
            .frame(width: 140 * scale).padding(8)
            .background(.quaternary, in: .rect(cornerRadius: 8))
    }
}
