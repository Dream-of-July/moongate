import Foundation
import MoongateRemoteCore
import XCTest

/// These source-level tests verify reading order, not SwiftUI or VoiceOver delivery.
final class SummaryReaderChapterTests: XCTestCase {
    func testMacLeadsBelongToEveryChapterBeforeOptionalFrames() throws {
        let source = try read("Sources/Moongate/Detail/SummarySheet.swift")
        let reader = try block(source, after: "struct SummaryReader: View {", before: "\n}\n")
        let map = try block(String(reader), after: "ForEach(sections, id: \\.first)", before: "ForEach(sections.indices")
        XCTAssertTrue(map.contains("Text(chapter.title).bold()"))
        XCTAssertTrue(map.contains("jump(section.first)"))
        XCTAssertFalse(map.contains("Text(chapter.lead)"))
        XCTAssertTrue(reader.contains(#"summary.overview != sections.compactMap(\.chapter).map(\.lead).joined(separator: "\n")"#))

        let details = try block(String(reader), after: "ForEach(sections.indices", before: "@ViewBuilder private func jump")
        try checkLead(in: details, heading: ".accessibilityHeading(.h2)", optionalImage: "if frames.indices.contains(index)",
                      paragraphs: "ForEach(chapter.paragraphs.indices",
                      leadRendering: "Text(chapter.lead).font(.title3).textSelection(.enabled)")
    }

    func testMacSavedRelationshipsUseReadOnlyDisclosureAndARecheckedMountedReader() throws {
        let source = try read("Sources/Moongate/Detail/SummarySheet.swift")
        let saved = try block(source, after: "struct SavedSummarySheet: View {", before: "private extension VideoSummary")
        XCTAssertTrue(saved.contains("SummaryReader(saved: saved, title: request.title, savedEvidence: revealRelationshipEvidence)"))
        let reveal = try block(String(saved), after: "private func revealRelationshipEvidence(", before: "\n}")
        let detached = try XCTUnwrap(reveal.range(of: "Task.detached"))
        let finished = try XCTUnwrap(reveal.range(of: "let result = await"))
        XCTAssertTrue(reveal[..<detached.lowerBound].contains("guard current, let saved, !Task.isCancelled"))
        XCTAssertTrue(reveal[detached.upperBound..<finished.lowerBound].contains("saved.prepareRelationshipEvidence(for: edge)"))
        XCTAssertTrue(reveal[finished.upperBound...].contains("guard let result, current, capturedReader == readerID, self.saved != nil, !Task.isCancelled"))
        XCTAssertTrue(saved.contains(".id(readerID)"), "Expanded evidence state must not survive a new reader.")
        let publication = try block(source, after: "fileprivate struct SavedRelationshipPublication", before: "private struct SavedRelationshipAccess")
        XCTAssertTrue(publication.contains("guard readerIsCurrent(), !Task.isCancelled"))
        XCTAssertTrue(publication.contains("prepared.publishIfCurrent(publish)"))

        let reader = try block(source, after: "struct SummaryReader: View {", before: "\n}\n")
        XCTAssertTrue(reader.contains("savedEvidence = nil"), "The full reader does not gain a new action.")
        XCTAssertTrue(reader.contains("SummaryDiagram(diagram: summary.diagram, savedEvidence: savedEvidence)"))
        XCTAssertTrue(reader.contains("SummaryDiagram(diagram: graph, savedEvidence: savedEvidence)"))
        let disclosure = try XCTUnwrap(source.range(of: "private struct SummaryRelationshipDisclosure: View {"))
        let body = source[disclosure.upperBound...]
        XCTAssertTrue(source.contains("if let savedEvidence, let number = edge.cue, savedEvidence.offers(edge)"))
        XCTAssertTrue(body.contains("DisclosureGroup(isExpanded: expanded)"))
        XCTAssertTrue(body.contains("expansion = next ? UUID() : nil"))
        let surviving = try XCTUnwrap(body.range(of: "guard expansion == attempt, !Task.isCancelled"))
        let commit = try XCTUnwrap(body[surviving.upperBound...].range(of: "result?.publishIfCurrent { evidence = $0 }"))
        XCTAssertFalse(body[surviving.upperBound..<commit.lowerBound].contains("await "))
        XCTAssertTrue(body.contains(#".accessibilityLabel(Text(verbatim: "\(relation) · \(label)"))"#))
        XCTAssertTrue(body.contains("Text(verbatim: evidence.original)"))
        XCTAssertFalse(body.contains("play("))
        XCTAssertFalse(body.contains("Link("))

        let readerModel = try read("Sources/MoongateCore/SavedVideoSummary.swift")
        let admission = try block(readerModel, after: "private static func admittedEvidence(", before: "private static func withinByteBudget")
        let gate = try XCTUnwrap(admission.range(of: "withinByteBudget(rawOriginal)"))
        let sanitize = try XCTUnwrap(admission.range(of: "evidenceLine(cue.shownOriginal)"))
        XCTAssertLessThan(gate.lowerBound, sanitize.lowerBound)
        XCTAssertTrue(readerModel.contains("value.utf8.prefix(4_801).count <= 4_800"))
        let publish = try block(readerModel, after: "public func publishIfCurrent(", before: "\n    }\n")
        XCTAssertTrue(publish.contains("guard saved.isCurrent() else { return false }\n            publish(candidate)"))
    }

    func testPhoneLeadsBelongToEveryChapterBeforeOptionalFrames() throws {
        let source = try read("companion/iOS/MoongateCompanion/Views/PhoneSummaryPage.swift")
        let map = try block(source, after: #"Text("章节地图")"#, before: "chapter(summary.chapters[index], evidence: evidence)")
        XCTAssertTrue(map.contains("Text(chapter.title).font(.headline)"))
        XCTAssertTrue(map.contains("jump(chapter.seconds, citing: chapter.evidence)"))
        XCTAssertFalse(map.contains("Text(chapter.lead)"))
        XCTAssertTrue(source.contains(#"summary.overview != summary.chapters.map(\.lead).joined(separator: "\n")"#))

        let details = try block(source, after: "@ViewBuilder private func chapter(_ chapter: RemoteSummary.Chapter,",
                                before: "private func label(")
        try checkLead(in: details, heading: ".accessibilityAddTraits(.isHeader)", optionalImage: "if let picture = chapter.pictureReference(in: evidence), let image = UIImage(data: chapter.jpeg)",
                      paragraphs: "ForEach(chapter.paragraphs.indices",
                      leadRendering: "selectable(Text(chapter.lead).font(.title3))")
        XCTAssertFalse(details.contains("summary.chapters.count == 1"))

        let page = try block(source, after: "private var pageContent: some View {", before: "private func referenceReader(")
        let archiveRoute = try block(String(page), after: "} else if case let .reference(value, source)? = currentArchive {",
                                     before: "} else {")
        XCTAssertEqual(archiveRoute.trimmingCharacters(in: .whitespacesAndNewlines),
                       "referenceReader(for: value, source: source)")
        let archive = try block(source, after: "private func referenceReader(", before: "private func experimentalReader(")
        XCTAssertTrue(archive.contains("referenceOnly: true"))
        let selectable = try block(source, after: "private func selectable<V: View>(_ content: V) -> some View {",
                                   before: "\n    }")
        XCTAssertEqual(selectable.filter { !$0.isWhitespace },
                       "if referenceOnly { content } else { content.textSelection(.enabled) }".filter { !$0.isWhitespace },
                       "An unverified archive keeps its lead readable without text selection.")
    }

    func testAudioOnlyArchiveKeepsEachLeadRelationAndCodeWithoutImageReferences() throws {
        let track = RemoteSubtitles(originalLanguage: "en", targetLanguage: nil, cues: [
            .init(start: 0, end: 2, original: "Define a map."),
            .init(start: 2, end: 4, original: "Use an example."),
        ])
        let first = try XCTUnwrap(RemoteSummary.CueReference(index: 0, cues: track.cues))
        let second = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: track.cues))
        let summary = RemoteSummary(cueCount: 2, overview: "A practical overview", relations: [
            .init(from: "Map", label: "explained by", to: "Example", evidence: second),
        ], chapters: [
            .init(title: "Map", lead: "First chapter thesis", seconds: first.start,
                  jpeg: Data(), frameSeconds: first.start,
                  paragraphs: [.init(kind: "example", text: "Consider a graph", seconds: first.start, evidence: first)],
                  relations: [], evidence: first, pictureCue: first),
            .init(title: "Example", lead: "Second chapter thesis", seconds: second.start,
                  jpeg: Data(), frameSeconds: second.start,
                  paragraphs: [.init(kind: "code", text: "let x = 1", seconds: second.start, evidence: second)],
                  relations: [], evidence: second, pictureCue: second),
        ], sourceRevision: try track.summaryRevision())
        let report = try SummaryMarkdown(title: "Audio sample", summary: summary, selectedTrack: track)
        let map = try block(report.markdown, after: "## Map", before: "## Example")
        XCTAssertTrue(map.contains("First chapter thesis"))
        XCTAssertTrue(map.contains("Consider a graph"))
        XCTAssertFalse(map.contains("Second chapter thesis"))
        let example = try XCTUnwrap(report.markdown.range(of: "## Example"))
        let contents = report.markdown[example.upperBound...]
        XCTAssertTrue(contents.contains("Second chapter thesis"))
        XCTAssertTrue(contents.contains("let x = 1"))
        XCTAssertTrue(report.markdown.contains("Map explained by → Example"))
        XCTAssertTrue(report.frames.isEmpty)
        XCTAssertFalse(report.markdown.contains("images/"))
        XCTAssertFalse(report.markdown.contains("截图参考"))
    }

    private func checkLead(in source: Substring, heading: String, optionalImage: String,
                           paragraphs: String, leadRendering: String) throws {
        let head = try XCTUnwrap(source.range(of: heading))
        let lead = try XCTUnwrap(source.range(of: "if !chapter.lead.isEmpty {"))
        let image = try XCTUnwrap(source.range(of: optionalImage))
        let details = try XCTUnwrap(source.range(of: paragraphs))
        XCTAssertLessThan(head.lowerBound, lead.lowerBound)
        XCTAssertLessThan(lead.lowerBound, image.lowerBound)
        XCTAssertLessThan(image.lowerBound, details.lowerBound)

        let leadBody = try block(String(source), after: "if !chapter.lead.isEmpty {", before: "}")
        XCTAssertTrue(leadBody.contains(leadRendering))
    }

    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func block(_ source: String, after start: String, before end: String) throws -> Substring {
        let from = try XCTUnwrap(source.range(of: start))
        let to = try XCTUnwrap(source.range(of: end, range: from.upperBound..<source.endIndex))
        return source[from.upperBound..<to.lowerBound]
    }
}
