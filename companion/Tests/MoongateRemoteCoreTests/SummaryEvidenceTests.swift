import Foundation
import XCTest
@testable import MoongateRemoteCore

final class SummaryEvidenceTests: XCTestCase {
    private var cues: [RemoteCue] { [
        .init(start: 12.221, end: 12.890, original: "Question"),
        .init(start: 12.221, end: 14.000, original: "Reply"),
    ] }

    private func track(_ cues: [RemoteCue]) -> RemoteSubtitles {
        var result = RemoteSubtitles(originalLanguage: nil, targetLanguage: nil, cues: [])
        result.cues = cues
        return result
    }

    func testExactOrdinalAndFractionalClocksArePinnedToOneEdition() throws {
        let actual = track(cues)
        let first = try XCTUnwrap(RemoteSummary.CueReference(index: 0, cues: actual.cues))
        let reply = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: actual.cues))
        let edge = RemoteSummary.Relation(from: "Question", label: "answered by", to: "Reply", evidence: reply)
        let paragraph = RemoteSummary.Paragraph(kind: "example", text: "Reply", seconds: reply.start, evidence: reply)
        let note = try RemoteSummary(cueCount: 2, overview: "Example", relations: [edge], chapters: [
            .init(title: "Example", lead: "Reply", seconds: first.start, jpeg: Data([1, 2]),
                  frameSeconds: reply.start, paragraphs: [paragraph], relations: [edge], evidence: first, pictureCue: reply)
        ], sourceRevision: actual.summaryRevision())
        let restored = try JSONDecoder().decode(RemoteSummary.self, from: JSONEncoder().encode(note))
        XCTAssertEqual(restored, note)
        let checked = try XCTUnwrap(restored.evidence(in: actual))
        XCTAssertEqual(checked.verified(restored.relations[0].evidence)?.index, 1)
        XCTAssertEqual(checked.verified(paragraph.evidence, reportedStart: 12.221)?.end, 14.000)
        XCTAssertNil(checked.verified(paragraph.evidence, reportedStart: 12.222))
        XCTAssertNotEqual(checked.verified(first), checked.verified(reply))
        var swapped = actual.cues
        swapped[1].original = "A different reply at exactly the same time"
        XCTAssertNil(restored.evidence(in: track(swapped)))
        XCTAssertNil(restored.evidence(in: track(Array(actual.cues.reversed()))))
        let forwarded = restored.textOnly
        XCTAssertTrue(forwarded.chapters[0].jpeg.isEmpty)
        XCTAssertEqual(forwarded.chapters[0].pictureCue, reply)
        XCTAssertEqual(forwarded.chapters[0].paragraphs[0].evidence, reply)
        XCTAssertEqual(forwarded.relations[0].evidence, reply)
        XCTAssertNotNil(forwarded.evidence(in: actual))
    }

    func testLegacySummaryCanDecodeButHasNoCitationAuthority() throws {
        let old = Data(#"{"cueCount":1,"overview":"Old","relations":[],"chapters":[{"title":"Old","lead":"Text","seconds":1,"jpeg":"","frameSeconds":1,"paragraphs":[{"kind":"example","text":"Text","seconds":1}],"relations":[]}]}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteSummary.self, from: old)
        XCTAssertEqual(decoded.overview, "Old")
        XCTAssertEqual(decoded.chapters[0].paragraphs[0].text, "Text")
        XCTAssertNil(decoded.chapters[0].evidence)
        XCTAssertNil(decoded.evidence(in: track([.init(start: 1, end: 2, original: "Text")])))
        XCTAssertEqual(try JSONDecoder().decode(RemoteSummary.self, from: JSONEncoder().encode(decoded)), decoded)
    }

    func testPictureReferenceIsAProvenSubtitleHintNotTheArchivedClock() throws {
        let active = track(cues)
        let cue = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: active.cues))
        let note = try RemoteSummary(cueCount: 2, overview: "Notes", relations: [], chapters: [
            .init(title: "Photo", lead: "Legacy note", seconds: 12.221, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                  frameSeconds: 42.411, paragraphs: [], relations: [], pictureCue: cue),
        ], sourceRevision: active.summaryRevision())
        let chapter = try XCTUnwrap(note.chapters.first)
        XCTAssertEqual(chapter.pictureReference(in: note.evidence(in: active)), .subtitleHint(cue))
        XCTAssertNotEqual(chapter.frameSeconds, cue.start)

        var changed = active
        changed.cues[1].original = "Same clocks, different recording text"
        XCTAssertEqual(chapter.pictureReference(in: note.evidence(in: changed)), .archive)
        XCTAssertEqual(chapter.pictureReference(in: nil), .archive)
        let textOnly = try XCTUnwrap(note.textOnly.chapters.first)
        XCTAssertNil(textOnly.pictureReference(in: note.evidence(in: active)),
                     "A requested cue without a picture grants no image action")
        XCTAssertEqual(chapter.lead, "Legacy note")
    }

    func testCaptionActionIsExactForSameMountedRouteAndReplacedGenerationCannotBorrowIt() throws {
        let active = track(cues)
        let owner = NSObject(), otherOwner = NSObject(), native = NSObject(), replacement = NSObject()
        let edition = UUID()
        func identity(_ controller: NSObject, _ item: NSObject, _ revision: UUID? = nil) -> SummaryCaptionPlaybackIdentity {
            .init(controller: ObjectIdentifier(controller), playerItem: ObjectIdentifier(item), edition: revision ?? edition)
        }
        let sealed = identity(owner, native)
        let cue = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: active.cues))
        XCTAssertEqual(sealed.destination(for: cue, current: sealed, track: active, lastSeekableTime: 100), 12.221)
        XCTAssertNil(sealed.destination(for: cue, current: nil, track: active, lastSeekableTime: 100))
        XCTAssertNil(sealed.destination(for: cue, current: identity(owner, replacement), track: active, lastSeekableTime: 100))
        XCTAssertNil(sealed.destination(for: cue, current: identity(otherOwner, native), track: active, lastSeekableTime: 100))
        XCTAssertNil(sealed.destination(for: cue, current: identity(owner, native, UUID()), track: active, lastSeekableTime: 100))
        XCTAssertNil(sealed.destination(for: cue, current: sealed, track: active, lastSeekableTime: 12.220))
        XCTAssertNil(sealed.destination(for: cue, current: sealed, track: active, lastSeekableTime: .infinity))
        var changed = active
        changed.cues[1].end = 14.001
        XCTAssertNil(sealed.destination(for: cue, current: sealed, track: changed, lastSeekableTime: 100))
        let zero = track([.init(start: 1, end: 1, original: "Not a time span")])
        let zeroCue = try XCTUnwrap(RemoteSummary.CueReference(index: 0, cues: zero.cues))
        XCTAssertNil(sealed.destination(for: zeroCue, current: sealed, track: zero, lastSeekableTime: 100))
    }

    func testStockReaderDoesNotConvertSavedImageOrOCRClocksIntoPlaybackActions() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ios = root.appendingPathComponent("iOS/MoongateCompanion")
        let reader = try String(contentsOf: ios.appendingPathComponent("Views/PhoneSummaryPage.swift"), encoding: .utf8)
        let player = try String(contentsOf: ios.appendingPathComponent("Player/PlayerScreen.swift"), encoding: .utf8)
        let controls = try String(contentsOf: ios.appendingPathComponent("Player/PlayerControls.swift"), encoding: .utf8)
        let stockChapter = try XCTUnwrap(reader.range(of: "private func chapter(_ chapter: RemoteSummary.Chapter,"))
        let body = reader[stockChapter.upperBound...]
        XCTAssertFalse(body.contains("chapter.frameSeconds"))
        XCTAssertTrue(body.contains("chapter.pictureReference(in: evidence)"))
        XCTAssertTrue(body.contains("jump(chapter.seconds, citing: chapter.evidence)"))
        XCTAssertTrue(body.contains(#"if paragraph.kind != "画面" { jump(paragraph.seconds, citing: paragraph.evidence) }"#))
        XCTAssertTrue(reader.contains("guard summary.evidence(in: currentExportTrack())?.verified(ref) == ref else { return }"))
        XCTAssertTrue(player.contains("Self.readyLocalItem(controller, owner: owner) === item"))
        XCTAssertTrue(player.contains("summaryOwnerMounted, case let .summary(_, activeRoute, _)? = reading.page"))
        XCTAssertTrue(player.contains("activeRoute === route"))
        XCTAssertTrue(controls.contains("reading.showSummary(on: controller, model: model)"))
    }

    func testReaderRetainsArchivedGraphAndProseButRejectsCitationsFromAChangedTrack() throws {
        let selected = track(cues)
        let cite = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: selected.cues))
        let neighbor = try XCTUnwrap(RemoteSummary.CueReference(index: 0, cues: selected.cues))
        XCTAssertEqual(cite.start, neighbor.start)
        XCTAssertNotEqual(cite, neighbor)
        let relationship = RemoteSummary.Relation(from: "Question", label: "is answered", to: "Reply", evidence: cite)
        let chapter = RemoteSummary.Chapter(title: "An answer", lead: "Keep this archived text", seconds: cite.start,
            jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]), frameSeconds: 43.123, paragraphs: [
                .init(kind: "example", text: "The archived explanation", seconds: cite.start, evidence: cite)
            ], relations: [relationship], evidence: cite, pictureCue: cite)
        let saved = try RemoteSummary(cueCount: selected.cues.count, overview: "Original relationship", relations: [relationship],
                                      chapters: [chapter], sourceRevision: selected.summaryRevision())
        let reopened = try RemoteJSON.decoder.decode(RemoteSummary.self, from: RemoteJSON.encoder.encode(saved))
        let ready = try XCTUnwrap(reopened.evidence(in: selected))
        XCTAssertEqual(ready.verified(reopened.relations.first?.evidence), cite)
        XCTAssertEqual(ready.verified(reopened.chapters.first?.relations.first?.evidence), cite)
        let clicked = try XCTUnwrap(RemoteSummary.ReadingJump.resolve(chapter.seconds, citing: chapter.evidence, evidence: ready))
        XCTAssertEqual(clicked.verifiedCitation(in: selected), cite)
        XCTAssertNil(clicked.unlinkedDestination, "A cited action cannot be sent through ordinary raw playback.")
        XCTAssertNil(RemoteSummary.ReadingJump.resolve(12.222, citing: chapter.evidence, evidence: ready))
        XCTAssertNil(RemoteSummary.ReadingJump.resolve(chapter.frameSeconds, citing: chapter.pictureCue, evidence: ready))

        var replacement = selected
        replacement.cues[1].original = "A different answer at the same time"
        XCTAssertEqual(replacement.cues.map(\.start), selected.cues.map(\.start))
        XCTAssertNil(reopened.evidence(in: replacement))
        XCTAssertNil(RemoteSummary.ReadingJump.resolve(chapter.seconds, citing: chapter.evidence, evidence: reopened.evidence(in: replacement)))
        XCTAssertNil(clicked.verifiedCitation(in: replacement), "A tap before the change cannot survive its later dismissal.")
        let partial = track([replacement.cues[0]])
        XCTAssertNil(reopened.evidence(in: partial), "A partial live packet cannot fall back to archived citations.")
        XCTAssertNil(clicked.verifiedCitation(in: partial))
        XCTAssertNil(reopened.evidence(in: nil))
        XCTAssertNil(clicked.verifiedCitation(in: nil))
        XCTAssertEqual(reopened.overview, "Original relationship")
        XCTAssertEqual(reopened.chapters.first?.lead, "Keep this archived text")
        XCTAssertEqual(reopened.chapters.first?.paragraphs.first?.text, "The archived explanation")
        XCTAssertEqual(reopened.chapters.first?.jpeg, chapter.jpeg)
        XCTAssertEqual(reopened.chapters.first?.pictureReference(in: reopened.evidence(in: replacement)), .archive)

        let legacy = try XCTUnwrap(RemoteSummary.ReadingJump.resolve(5, citing: nil, evidence: nil))
        XCTAssertEqual(legacy.unlinkedDestination, 5, "Unlinked legacy positions keep their existing action.")
        XCTAssertNil(legacy.verifiedCitation(in: selected))
    }

    func testCitedReaderCannotRepinAnIdenticalTrackOnReplacementBeforeTap() throws {
        let selected = track(cues)
        let cue = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: selected.cues))
        let saved = try RemoteSummary(cueCount: selected.cues.count, overview: "Example", relations: [], chapters: [],
                                      sourceRevision: selected.summaryRevision())
        let firstController = NSObject(), secondController = NSObject()
        let firstNative = NSObject(), secondNative = NSObject()
        let edition = UUID()
        let opened = SummaryCaptionPlaybackIdentity(controller: ObjectIdentifier(firstController),
                                                     playerItem: ObjectIdentifier(firstNative), edition: edition)
        let replacement = SummaryCaptionPlaybackIdentity(controller: ObjectIdentifier(secondController),
                                                           playerItem: ObjectIdentifier(secondNative), edition: edition)

        func visibleAction(openedWith opening: SummaryCaptionPlaybackIdentity?,
                           current: SummaryCaptionPlaybackIdentity) -> RemoteSummary.ReadingJump? {
            guard let opening, current == opening else { return nil }
            return RemoteSummary.ReadingJump.resolve(cue.start, citing: cue, evidence: saved.evidence(in: selected))
        }

        XCTAssertNotNil(visibleAction(openedWith: opened, current: opened))
        XCTAssertNil(visibleAction(openedWith: opened, current: replacement),
                     "Same item ID, exact cue clocks and subtitle bytes do not let a replacement adopt an open reader.")
        XCTAssertNil(visibleAction(openedWith: nil, current: replacement),
                     "A reader opened without a route cannot gain one when a player arrives later.")
        XCTAssertNotNil(visibleAction(openedWith: replacement, current: replacement),
                        "Reopening on the new current player can establish a new route.")
    }

    @MainActor
    func testCitedJumpAfterSecondDismissalCannotUseSupersededTrackOrMountedItem() async throws {
        let oldTrack = track(cues)
        let cue = try XCTUnwrap(RemoteSummary.CueReference(index: 1, cues: oldTrack.cues))
        let note = try RemoteSummary(cueCount: oldTrack.cues.count, overview: "Example", relations: [], chapters: [],
                                     sourceRevision: oldTrack.summaryRevision())
        let tapped = try XCTUnwrap(RemoteSummary.ReadingJump.resolve(cue.start, citing: cue, evidence: note.evidence(in: oldTrack)))
        let controller = NSObject(), nativeItem = NSObject(), replacementItem = NSObject()
        let edition = UUID()
        let pinned = SummaryCaptionPlaybackIdentity(controller: ObjectIdentifier(controller),
                                                    playerItem: ObjectIdentifier(nativeItem), edition: edition)

        func destination(_ track: RemoteSubtitles?, owner: SummaryCaptionPlaybackIdentity?, limit: Double) -> Double? {
            guard let track, let accepted = tapped.verifiedCitation(in: track) else { return nil }
            return pinned.destination(for: accepted, current: owner, track: track, lastSeekableTime: limit)
        }

        XCTAssertEqual(destination(oldTrack, owner: pinned, limit: 13), 12.221, "A passes the first sheet dismissal.")
        var replacement = oldTrack
        replacement.cues[1].original = "B: a new selected line with the same bounds"
        let next = replacement
        // The test selects B after the first validation, before the final
        // dismissal returns. This core fixture doesn't claim an AV seek ran.
        let selectedAfterDismissal = await Task { @MainActor in next }.value
        XCTAssertEqual(selectedAfterDismissal.cues.map(\.start), oldTrack.cues.map(\.start))
        XCTAssertEqual(selectedAfterDismissal.cues.map(\.end), oldTrack.cues.map(\.end))
        XCTAssertNil(destination(selectedAfterDismissal, owner: pinned, limit: 13))
        XCTAssertNil(destination(nil, owner: nil, limit: 13), "A's cached remote packet supplies no active owner.")
        XCTAssertNil(destination(oldTrack, owner: nil, limit: 13), "Matching cached bytes cannot synthesize a mounted owner.")
        let otherNative = SummaryCaptionPlaybackIdentity(controller: ObjectIdentifier(controller),
                                                          playerItem: ObjectIdentifier(replacementItem), edition: edition)
        XCTAssertNil(destination(oldTrack, owner: otherNative, limit: 13))
        XCTAssertNil(destination(oldTrack, owner: pinned, limit: cue.start - 0.001))
        XCTAssertEqual(destination(oldTrack, owner: pinned, limit: cue.start), 12.221,
                       "An exact current cue at the real clamp boundary remains clickable.")
        XCTAssertNil(tapped.unlinkedDestination)
    }

    func testReadOnlySummaryInExistingMenusCannotAcquireCredentialsIssueOffersOrUpload() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = root.appendingPathComponent("iOS/MoongateCompanion")
        let detail = try String(contentsOf: app.appendingPathComponent("Views/ItemDetailView.swift"), encoding: .utf8)
        let reader = try String(contentsOf: app.appendingPathComponent("Views/PhoneSummaryPage.swift"), encoding: .utf8)
        let model = try String(contentsOf: app.appendingPathComponent("Model/AppModel.swift"), encoding: .utf8)
        let primary = try XCTUnwrap(detail.range(of: "primary(item, task: task)"))
        let tags = try XCTUnwrap(detail.range(of: "if !item.tags.isEmpty", range: primary.upperBound..<detail.endIndex))
        let entry = #"Button("AI 总结", systemImage: "text.document") { openSummary(item) }"#
        XCTAssertFalse(detail[primary.upperBound..<tags.lowerBound].contains("AI 总结"))
        let infoMenu = try XCTUnwrap(detail.range(of: "private func moreMenu("))
        let infoMenuEnd = try XCTUnwrap(detail.range(of: "// MARK: Data", range: infoMenu.upperBound..<detail.endIndex))
        XCTAssertTrue(detail[infoMenu.upperBound..<infoMenuEnd.lowerBound].contains(entry))
        XCTAssertEqual(detail.components(separatedBy: entry).count, 2, "There is exactly one Info summary action.")
        let toolbar = try String(contentsOf: app.appendingPathComponent("Player/PlayerControls.swift"), encoding: .utf8)
        let screen = try String(contentsOf: app.appendingPathComponent("Player/PlayerScreen.swift"), encoding: .utf8)
        XCTAssertFalse(toolbar.contains("BetaFeatures.videoSummary"))
        let moreMenu = try XCTUnwrap(toolbar.range(of: "struct MoreMenu: View"))
        let moreMenuEnd = try XCTUnwrap(toolbar.range(of: "// MARK: - Subtitles", range: moreMenu.upperBound..<toolbar.endIndex))
        let portraitAndLandscapeMenu = toolbar[moreMenu.upperBound..<moreMenuEnd.lowerBound]
        XCTAssertEqual(portraitAndLandscapeMenu.components(separatedBy: #"UIAction(title: "AI 总结""#).count, 2)
        XCTAssertTrue(portraitAndLandscapeMenu.contains("reading.showSummary(on: controller, model: model)"))
        XCTAssertTrue(screen.contains("PhoneSummaryPage(item: controller.item"))
        XCTAssertTrue(detail.contains("return PhoneSummaryPage(item: item"))

        XCTAssertTrue(reader.contains("if BetaFeatures.videoSummary { await readExisting() }"))
        XCTAssertTrue(reader.contains("if BetaFeatures.videoSummary {\n            if let result { experimentalReader(for: result) } else { generationStatus }"))
        XCTAssertTrue(reader.contains("} else if case let .reference(value, source)? = currentArchive {"))
        XCTAssertTrue(reader.contains("mayRead: generation != nil && model.can(.summary)"))
        let offer = try XCTUnwrap(reader.range(of: "func offersSummary(for item: RemoteItem)"))
        let offerEnd = try XCTUnwrap(reader.range(of: "\n    }", range: offer.upperBound..<reader.endIndex))
        XCTAssertFalse(reader[offer.upperBound..<offerEnd.lowerBound].contains("subtitleTracks"))
        XCTAssertTrue(reader.contains("pendingOnMac: model.waitingForMacSummary(item.id)"))
        XCTAssertTrue(model.contains("Self.enabledCapabilities.contains(capability) && host?.capabilities.contains(capability)"))
        let start = try XCTUnwrap(reader.range(of: "private func readArchive("))
        let end = try XCTUnwrap(reader.range(of: "private func readingTrack()", range: start.upperBound..<reader.endIndex))
        let archive = reader[start.upperBound..<end.lowerBound]
        for forbidden in ["PhoneKey", ".minutes(itemID:", "generate(", "summaryState(", "syncMinutes(", ".receive("] {
            XCTAssertFalse(archive.contains(forbidden), forbidden)
        }
        XCTAssertEqual(archive.components(separatedBy: "client.call(").count, 2)
        XCTAssertTrue(archive.contains("client.call(.summary(itemID: scope.itemID)"))
        XCTAssertTrue(archive.contains("model.connectedClient(for: scope.itemID)"))
        XCTAssertTrue(archive.contains("model.summaryRoute(item) == .mac"))
        XCTAssertTrue(archive.contains("client.hostID == host"))
        XCTAssertTrue(archive.contains("client === model.client, archiveSelection.currentGeneration(model) == generation"))
        XCTAssertTrue(archive.contains("saved.revision == revision"))
        XCTAssertTrue(archive.contains("archiveOrigin == owner"))
        XCTAssertTrue(archive.contains("case .tooLargeOnMac: return .tooLargeOnMac"))
        XCTAssertTrue(reader.contains("case .tooLargeOnMac:\n            ContentUnavailableView(\"请在 Mac 上查看总结\""))
        XCTAssertTrue(screen.contains("SummaryArchiveSelection(model: model, item: controller.item, playing: controller.file)"))
    }

    func testStockArchiveReferenceHasNoEvidenceAndExperimentalReaderRetainsSelectedTrackAtEachTap() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = root.appendingPathComponent("iOS/MoongateCompanion")
        let reader = try String(contentsOf: app.appendingPathComponent("Views/PhoneSummaryPage.swift"), encoding: .utf8)
        let detail = try String(contentsOf: app.appendingPathComponent("Views/ItemDetailView.swift"), encoding: .utf8)
        let player = try String(contentsOf: app.appendingPathComponent("Player/PlayerScreen.swift"), encoding: .utf8)
        func section(_ source: String, _ start: String, _ end: String) throws -> Substring {
            let first = try XCTUnwrap(source.range(of: start))
            let rest = source[first.upperBound...]
            let last = try XCTUnwrap(rest.range(of: end))
            return rest[..<last.lowerBound]
        }

        let readOnlyReader = try section(reader, "private func referenceReader(", "private func experimentalReader(")
        XCTAssertTrue(readOnlyReader.contains("evidence: nil, hasSelectedTrack: false"))
        XCTAssertTrue(readOnlyReader.contains("play: nil, canSeekCitation: { _ in false }"))
        XCTAssertTrue(readOnlyReader.contains("referenceOnly: true"))
        for untrustedAction in ["readingTrack()", "readerNavigation", "currentPictureCaptionControl(", "prepareExport("] {
            XCTAssertFalse(readOnlyReader.contains(untrustedAction), untrustedAction)
        }
        XCTAssertTrue(reader.contains("仅供参考 · 未核实与当前视频对应"))
        XCTAssertTrue(reader.contains("if !referenceOnly, seconds.isFinite"))
        XCTAssertTrue(reader.contains("if referenceOnly { content } else { content.textSelection(.enabled) }"))
        XCTAssertTrue(reader.contains("if BetaFeatures.videoSummary, let result {"))
        XCTAssertTrue(reader.contains("private func prepareExport(_ summary: RemoteSummary) {\n        guard BetaFeatures.videoSummary else { return }"))
        XCTAssertTrue(reader.contains("return .reference(value, source: label)"))
        XCTAssertTrue(reader.contains("func readingTrack() -> RemoteSubtitles? { currentReadingTrack?() }"))
        XCTAssertTrue(player.contains("guard summaryOwnerMounted, PlayerPresenter.shared.controller === controller,"))
        let active = try section(reader, "private func experimentalReader(", "@ToolbarContentBuilder ")
        XCTAssertTrue(active.contains("let evidence = summary.evidence(in: selected)"))
        XCTAssertTrue(active.contains("hasSelectedTrack: selected != nil"))
        XCTAssertFalse(reader.contains("let evidence = summary.evidence(in: subtitles)"))
        XCTAssertTrue(reader.contains("SummaryRelations(edges: summary.relations, evidence: evidence)"))
        XCTAssertTrue(reader.contains("SummaryRelations(edges: chapter.relations, evidence: evidence)"))
        XCTAssertTrue(reader.contains("guard let cue = anchor.verifiedCitation(in: readingTrack()), canSeekCitation(cue)"))
        XCTAssertTrue(reader.contains("if let navigation, let play, cue.map({ canSeekCitation($0) }) ?? true"))
        XCTAssertTrue(reader.contains("else if cue != nil, navigation == nil"))
        XCTAssertTrue(reader.contains("hasSelectedTrack && evidence == nil"))
        XCTAssertTrue(reader.contains(#": "字幕未核实""#))
        XCTAssertTrue(reader.contains("guard let control = pictureCaptionControl, let active = evidence"))

        let readingSource = try section(detail, "private var summaryCitationSource:", "private struct SummaryPresentation:")
        XCTAssertTrue(readingSource.contains("let route = summaryCitationRoute, let docked, let track = route.selectedTrack(on: docked)"))
        XCTAssertFalse(readingSource.contains("PlayerSummaryCaptionRoute("), "Display cannot pin a replacement route.")
        let open = try section(detail, "private func openSummary(", "private func stageSummaryJump(")
        let pin = try XCTUnwrap(open.range(of: "PlayerSummaryCaptionRoute(current, track: current.subtitles, owner: .docked)"))
        let show = try XCTUnwrap(open.range(of: "summaryPresentation = SummaryPresentation(archiveSelection: archiveSelection)"))
        XCTAssertLessThan(pin.lowerBound, show.lowerBound, "Pin the exact dock once, before the reader opens.")
        XCTAssertTrue(open.contains("playing: player?.file"))
        XCTAssertFalse(detail.contains("showingSummary"), "A Boolean must not present without the selected media payload.")
        XCTAssertTrue(detail.contains(#"Button("AI 总结", systemImage: "text.document") { openSummary(item) }"#))
        XCTAssertEqual(detail.components(separatedBy: "PlayerSummaryCaptionRoute(").count, 2)
        let stage = try section(detail, "private func stageSummaryJump(", "private func finishSummaryJump(")
        XCTAssertTrue(stage.contains("let (current, track, route) = summaryCitationSource"))
        XCTAssertFalse(stage.contains("PlayerSummaryCaptionRoute("), "Tapping cannot pin a replacement route.")
        XCTAssertFalse(readingSource.contains("model.downloads"))
        XCTAssertFalse(readingSource.contains("return subtitles"))
        XCTAssertTrue(detail.contains("PlayerPresenter.shared.docked, current.item.id == itemID"))
        XCTAssertTrue(detail.contains("currentExportTrack: { summaryTrack }, play: nil"))
        XCTAssertTrue(detail.contains("currentReadingTrack: { summaryCitationSource?.1 }"))
        let initial = try section(detail, ".sheet(item: $summaryPresentation, onDismiss:", ".sheet(isPresented: sheetsTranscript)")
        XCTAssertTrue(initial.contains("summaryCitationRoute = nil"))
        XCTAssertTrue(initial.contains("summarySeek = nil"))
        XCTAssertTrue(initial.contains("finishSummaryJump(pending, item: item)"))
        XCTAssertTrue(initial.contains("}) { presentation in\n            summarySheet(item, archiveSelection: presentation.archiveSelection)"))
        XCTAssertFalse(initial.contains("if let summary"), "Only deferred dismissal may be conditional; the presented reader requires a bound item.")
        let summarySheet = try section(detail, "private func summarySheet(", "private func openSummary(")
        XCTAssertTrue(summarySheet.contains("jump = { anchor in stageSummaryJump(anchor, itemID: item.id) }"))
        XCTAssertTrue(summarySheet.contains("deferredJump: jump"))
        XCTAssertTrue(summarySheet.contains("return route.destination(cue, on: current) != nil"))

        let finish = try section(detail, "private func finishSummaryJump(", "private func citedDestination(")
        XCTAssertTrue(finish.contains("case let .unlinked(id, seconds):"))
        XCTAssertTrue(finish.contains("play(item, from: seconds)"))
        XCTAssertTrue(finish.contains("citedDestination(anchor, route: route, itemID: id) != nil"))
        let delayed = try section(String(finish), "try await Task.sleep(for: .milliseconds(450))", "\n                }")
        XCTAssertTrue(delayed.contains("guard !Task.isCancelled, opener.info == nil"))
        XCTAssertTrue(delayed.contains("playSummaryCitation(anchor, route: route, itemID: id)"))
        XCTAssertFalse(delayed.contains("opener.play"))
        let commit = try section(detail, "private func playSummaryCitation(", "private func play(_ item:")
        XCTAssertTrue(commit.contains("citedDestination(anchor, route: route, itemID: itemID)"))
        XCTAssertTrue(commit.contains("PlayerReading.jump(to: seconds, on: current)"))
        XCTAssertFalse(commit.contains("await "))
        let checked = try section(detail, "private func citedDestination(", "private func playSummaryCitation(")
        XCTAssertTrue(checked.contains("model.item(itemID) != nil, let current = docked"))
        XCTAssertTrue(checked.contains("let track = route.selectedTrack(on: current), let cue = anchor.verifiedCitation(in: track)"))
        XCTAssertTrue(checked.contains("route.destination(cue, on: current)"))
        let verified = try section(player, "private func verifiedSelection(on controller:", "func destination(_ cue:")
        XCTAssertTrue(verified.contains("self.controller === controller, let item"))
        XCTAssertTrue(verified.contains("Self.readyLocalItem(controller, owner: owner) === item"))
        XCTAssertTrue(verified.contains("guard current == identity"))
        XCTAssertTrue(player.contains("presenter.controller == nil, presenter.docked === controller"))
        XCTAssertTrue(player.contains("lastSeekableTime: max(0, controller.duration - 0.5)"))
    }

    func testWellShapedButWrongCueClockCannotBeClaimed() throws {
        let actual = track(cues)
        let note = try RemoteSummary(cueCount: 2, overview: "Example", relations: [], chapters: [],
                                     sourceRevision: actual.summaryRevision())
        let forged = try JSONDecoder().decode(RemoteSummary.CueReference.self,
            from: Data(#"{"index":1,"start":12.221,"end":12.890}"#.utf8))
        XCTAssertNil(note.evidence(in: actual)?.verified(forged))
        XCTAssertNil(RemoteSummary.CueReference(index: -1, cues: cues))
    }
}
