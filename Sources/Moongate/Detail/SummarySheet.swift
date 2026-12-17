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
            try book.export(to: folder, title: title, sourceNote: localizer.t(L.Summary.source, document.cues.count),
                            document: document) { localizer.t($0.labelKey) }
            NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent("summary.md")])
        } catch { exportFailed = true }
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
    let result: IllustratedSummary
    let document: SubtitleDocument
    let title: String
    let play: (Double) -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        let sections = result.summary.sections.filter { $0.chapter != nil }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                Text(title).font(.largeTitle.bold())
                Text(localizer.t(L.Summary.source, document.cues.count)).foregroundStyle(.secondary)
                Text(result.summary.overview).font(.title3).textSelection(.enabled)
                Text(localizer.t(L.Summary.map)).font(.title2.bold())
                SummaryDiagram(diagram: result.summary.diagram)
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
                        Text(chapter.title).font(.title2.bold())
                        if let image = NSImage(data: result.frames[index]) {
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
            Button(String(format: "%02ld:%02ld:%02ld", t / 3600, t / 60 % 60, t % 60)) { play(seconds) }
                .buttonStyle(.link).monospacedDigit()
        }
    }

    private func seek(_ number: Int) {
        if let seconds = VideoSummary.timestamp(for: number, in: document) { play(seconds) }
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
