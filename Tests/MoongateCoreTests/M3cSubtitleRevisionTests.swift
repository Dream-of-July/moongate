import Dispatch
import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// M3c: correcting subtitles, kept as revisions. Everything runs in a
/// temporary folder: nothing in the person's library or downloads.
@MainActor
final class M3cSubtitleRevisionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("m3c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testTranscriptActionsBelongToTheActuallyPresentedFileRead() async throws {
        let suite = "m3c-transcript-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = PlaybackSession(defaults: defaults)
        let itemID = UUID()
        func intent(versionID: UUID, key: String) -> TranscriptFileReads.Intent {
            .init(edition: .init(itemID: itemID, versionID: versionID, root: URL(fileURLWithPath: "/fixture"),
                                 targetLanguage: "zh-Hans", artifacts: []), key: key)
        }
        let versionA = UUID()
        let a = intent(versionID: versionA, key: "vA")
        let b = intent(versionID: UUID(), key: "vB")
        let docA = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 1, end: 2, original: "Hello", translation: "你好"),
        ])
        let docB = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 1, end: 2, original: "Another line", translation: "另一句"),
        ])
        XCTAssertEqual(docA.key(at: 0), docB.key(at: 0), "ordinal and millisecond cannot separate editions")
        let sourceA = LoadedSubtitleDocument(document: docA, origin: .sourceSubtitle, url: rootPath("a.srt"))
        let sourceB = LoadedSubtitleDocument(document: docB, origin: .translatedSubtitle, url: rootPath("b.srt"))
        let first = try XCTUnwrap(session.loadSubtitle(transcript: a) { sourceA })
        await first.value
        let firstRead = try XCTUnwrap(session.transcriptFileReads.current(matching: a))
        XCTAssertEqual(firstRead.loaded, sourceA)

        let release = DispatchSemaphore(value: 0)
        let second = try XCTUnwrap(session.loadSubtitle(transcript: b) {
            release.wait()
            return sourceB
        })
        let oldDocWhileReading = session.document
        let oldActionDuringRead = session.transcriptFileReads.current(matching: a)
        let newActionDuringRead = session.transcriptFileReads.current(matching: b)
        release.signal()
        await second.value
        XCTAssertEqual(oldDocWhileReading, docA, "the previous captions remain visible while the new edition is read")
        XCTAssertNil(oldActionDuringRead, "an already drawn Restore must not save")
        XCTAssertNil(newActionDuringRead, "the visible A cannot become the new B edit")
        XCTAssertEqual(session.document, docB)
        XCTAssertEqual(session.transcriptFileReads.current(matching: b)?.loaded, sourceB)
        XCTAssertNil(session.transcriptFileReads.current(matching: a))

        let back = try XCTUnwrap(session.loadSubtitle(transcript: a) { sourceA })
        await back.value
        XCTAssertNotEqual(session.transcriptFileReads.current(matching: a)?.read, firstRead.read)

        let revisedA = intent(versionID: versionA, key: "vA-reread")
        let reread = try XCTUnwrap(session.loadSubtitle(transcript: revisedA) { sourceA })
        XCTAssertEqual(session.transcriptFileReads.presentedEdition, revisedA.edition, "same edition keeps the draft")
        await reread.value
        let beforeSave = try XCTUnwrap(session.transcriptFileReads.current(matching: revisedA))
        XCTAssertNil(session.transcriptFileReads.current(matching: a), "old actions must still be recaptured")
        let ownSidecar = LoadedSubtitleDocument(document: docA, origin: .sidecar, url: rootPath("a.subtitles.json"))
        session.acceptTranscriptCorrection(ownSidecar, after: beforeSave.read)
        let afterSave = try XCTUnwrap(session.transcriptFileReads.current(matching: revisedA))
        XCTAssertNotEqual(afterSave.read, beforeSave.read, "a successful corrected receipt retires the previous action")
        XCTAssertEqual(afterSave.loaded, ownSidecar)
        XCTAssertEqual(session.transcriptFileReads.presentedEdition, revisedA.edition)
        session.close()
        XCTAssertNil(session.transcriptFileReads.current(matching: revisedA))
    }

    private func rootPath(_ name: String) -> URL {
        URL(fileURLWithPath: "/fixture").appendingPathComponent(name)
    }

    func testTranscriptDraftCannotCrossSourcesEvenWhenTheCueKeyMatches() throws {
        let bilingual = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 1, end: 2, original: "Hello", translation: "你好"),
        ])
        let root = URL(fileURLWithPath: "/fixture")
        func edition() -> TranscriptFileReads.Edition {
            .init(itemID: UUID(), versionID: UUID(), root: root, targetLanguage: "zh-Hans", artifacts: [])
        }
        let firstEdition = edition()
        let a = TranscriptFileReads.DraftScope(edition: firstEdition, source: root.appendingPathComponent("a.srt"))
        let b = TranscriptFileReads.DraftScope(edition: firstEdition, source: root.appendingPathComponent("b.srt"))
        var typed = try XCTUnwrap(TranscriptEditDraft(document: bilingual, row: 0, scope: a))
        typed.translation = "Only the A edit"
        let reparse = TranscriptEditorEnd.opening(row: 0, in: bilingual, over: typed, scope: a)
        XCTAssertEqual(reparse.draft, typed)
        let changed = TranscriptEditorEnd.opening(row: 0, in: bilingual, over: typed, scope: b)
        XCTAssertNil(changed.ended, "leaving the old edition never saves its typed text")
        XCTAssertEqual(changed.draft?.key, typed.key, "the matching cue key cannot admit the old editor")
        XCTAssertNotEqual(changed.draft?.id, typed.id)
        XCTAssertEqual(changed.draft?.translation, "你好")
        var externallyUpdated = bilingual
        XCTAssertTrue(externallyUpdated.revise(typed.key, original: nil, translation: "新的文本"))
        let samePath = TranscriptEditorEnd.opening(row: 0, in: externallyUpdated, over: typed, scope: a)
        XCTAssertNil(samePath.ended)
        XCTAssertEqual(samePath.draft?.translation, "新的文本", "same URL cannot revive a draft over a changed cue")
    }

    // MARK: - The document

    func testARevisionKeepsWhatWasProducedAndSurvivesAReload() throws {
        var document = sampleDocument()
        let key = try XCTUnwrap(document.key(at: 1))
        let date = Date(timeIntervalSinceReferenceDate: 1000)
        XCTAssertTrue(document.revise(key, original: "Second line, fixed", translation: "第二句（改）", at: date))

        let reloaded = try XCTUnwrap(SubtitleDocument.decode(try document.encodedData()))
        XCTAssertEqual(reloaded, document)
        let cue = reloaded.cues[1]
        XCTAssertEqual(cue.original, "Second line")
        XCTAssertEqual(cue.translation, "第二句")
        XCTAssertEqual(cue.shownOriginal, "Second line, fixed")
        XCTAssertEqual(cue.shownTranslation, "第二句（改）")
        XCTAssertEqual(cue.revision?.editedAt, date)
        XCTAssertTrue(reloaded.hasRevisions)
        XCTAssertFalse(reloaded.cues[0].isRevised)

        // Corrected again: the first change is kept.
        var again = reloaded
        let later = date.addingTimeInterval(60)
        XCTAssertTrue(again.revise(key, original: "Second line, fixed", translation: "第二句（再改）", at: later))
        XCTAssertEqual(again.cues[1].revision?.firstEditedAt, date)
        XCTAssertEqual(again.cues[1].revision?.editedAt, later)
        XCTAssertEqual(again.earliestRevision, date)
    }

    func testOnlyRealChangesAreRevisions() throws {
        var document = sampleDocument()
        let key = try XCTUnwrap(document.key(at: 0))
        // Unchanged text, blank text and surrounding spaces are not corrections.
        XCTAssertFalse(document.revise(key, original: "First line", translation: "第一句"))
        XCTAssertFalse(document.revise(key, original: "  ", translation: nil))
        XCTAssertFalse(document.revise(key, original: " First line \n", translation: " 第一句"))
        XCTAssertFalse(document.hasRevisions)

        // Only the translation changed: the original stays unrevised.
        XCTAssertTrue(document.revise(key, original: "First line", translation: "第一句！"))
        XCTAssertNil(document.cues[0].revision?.original)
        XCTAssertEqual(document.cues[0].revision?.translation, "第一句！")
        // Back to what was produced: the cue is restored.
        XCTAssertTrue(document.revise(key, original: "First line", translation: "第一句"))
        XCTAssertNil(document.cues[0].revision)

        // A cue the translator kept in the original has no translation to correct.
        let kept = try XCTUnwrap(document.key(at: 2))
        XCTAssertFalse(document.revise(kept, original: nil, translation: "新译文"))
        // Blank lines inside a correction are dropped, so the SRT stays well formed.
        XCTAssertTrue(document.revise(kept, original: "Kept\n\n  original ", translation: nil))
        XCTAssertEqual(document.cues[2].shownOriginal, "Kept\noriginal")

        // A key whose start no longer matches never lands on another cue.
        let stale = SubtitleDocument.CueKey(index: 1, start: 99)
        XCTAssertNil(document.index(of: stale))
        XCTAssertFalse(document.revise(stale, original: "x", translation: nil))
    }

    func testRestoreOneAndAll() throws {
        var document = sampleDocument()
        let first = try XCTUnwrap(document.key(at: 0))
        let second = try XCTUnwrap(document.key(at: 1))
        document.revise(first, original: nil, translation: "一")
        document.revise(second, original: "Two", translation: nil)

        XCTAssertTrue(document.restore(first))
        XCTAssertFalse(document.restore(first))
        XCTAssertNil(document.cues[0].revision)
        XCTAssertNotNil(document.cues[1].revision)

        document.revise(first, original: nil, translation: "一")
        XCTAssertEqual(document.restoreAll(), [0, 1])
        XCTAssertEqual(document, sampleDocument())
        XCTAssertTrue(document.restoreAll().isEmpty)
    }

    func testAnUneditedSidecarIsWrittenExactlyAsBefore() throws {
        let data = try sampleDocument().encodedData()
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(text.contains("revision"))
        // The same bytes the M3 sidecar format gives for these cues.
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cues = try XCTUnwrap(object["cues"] as? [[String: Any]])
        XCTAssertEqual(Set(cues[0].keys), ["start", "end", "original", "translation"])
        XCTAssertEqual(Set(cues[2].keys), ["start", "end", "original"])
    }

    func testAnOlderBuildStillReadsARevisedSidecar() throws {
        var document = sampleDocument()
        document.revise(try XCTUnwrap(document.key(at: 1)), original: nil, translation: "第二句（改）")
        let data = try document.encodedData()

        // The M3 reader, as it was: unknown keys are ignored.
        let old = try JSONDecoder().decode(M3SubtitleDocument.self, from: data)
        XCTAssertEqual(old.schemaVersion, 1)
        XCTAssertEqual(old.cues.map(\.original), ["First line", "Second line", "Kept original"])
        XCTAssertEqual(old.cues.map(\.translation), ["第一句", "第二句", nil])
        XCTAssertEqual(SubtitleDocument.currentSchemaVersion, 1)
    }

    // MARK: - The subtitle file

    func testSavingRewritesOnlyTheEditedCueOfTheTranslatorsSRT() throws {
        let folder = directory.appendingPathComponent("Talk", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let srt = folder.appendingPathComponent("Talk.en.zh-Hans.srt")
        let translator = try writeTranslatorOutput(to: srt)
        let originalBytes = try Data(contentsOf: srt)
        let originalSidecar = try Data(contentsOf: SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt))

        let item = try item(files: [
            ("Talk/Talk.en.srt", .sourceSubtitle),
            ("Talk/Talk.en.zh-Hans.srt", .translatedSubtitle),
            ("Talk/Talk.en.zh-Hans.subtitles.json", .subtitleDocument),
        ], writeFiles: false)
        XCTAssertEqual(try Data(contentsOf: srt), Data(translator.srt.utf8))
        let loaded = try XCTUnwrap(load(item))
        XCTAssertEqual(loaded.origin, .sidecar)
        let key = try XCTUnwrap(loaded.document.key(at: 1))

        let written = try SubtitleRevisionSave.write(
            .edit(key, original: "Second line", translation: "第二句（改）"), item: item, root: directory
        )
        XCTAssertTrue(written.outcome.rewroteSubtitle)
        XCTAssertFalse(written.outcome.paths.createsSidecar)

        let blocksBefore = try blocks(originalBytes)
        let blocksAfter = try blocks(try Data(contentsOf: srt))
        XCTAssertEqual(blocksAfter.count, blocksBefore.count)
        for index in blocksBefore.indices where index != 1 {
            XCTAssertEqual(blocksAfter[index], blocksBefore[index])
        }
        XCTAssertEqual(blocksAfter[1], "2\n00:00:02,000 --> 00:00:04,000\n第二句（改）\nSecond line")

        // Reloaded: the edit and what was produced, from the sidecar.
        let reloaded = try XCTUnwrap(load(item))
        XCTAssertEqual(reloaded.origin, .sidecar)
        XCTAssertEqual(reloaded.document.cues[1].shownTranslation, "第二句（改）")
        XCTAssertEqual(reloaded.document.cues[1].translation, "第二句")

        // Restoring puts back the translator's bytes exactly.
        _ = try SubtitleRevisionSave.write(.restoreAll, item: item, root: directory)
        XCTAssertEqual(try Data(contentsOf: srt), originalBytes)
        XCTAssertEqual(try Data(contentsOf: SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt)), originalSidecar)
    }

    func testATranslationOnlySRTKeepsItsLayout() throws {
        var document = SubtitleDocument(targetLanguage: "zh-Hans", style: .translationOnly, cues: [
            .init(start: 0, end: 1, original: "One", translation: "一"),
            .init(start: 1, end: 2, original: "Two", translation: "二"),
        ])
        let raw = SubtitleFormats.serializeSRT([
            SubtitleCue(index: 1, start: "00:00:00,000", end: "00:00:01,000", text: "一"),
            SubtitleCue(index: 2, start: "00:00:01,000", end: "00:00:02,000", text: "二"),
        ])
        document.revise(try XCTUnwrap(document.key(at: 1)), original: "Two!", translation: "贰")
        let patched = try XCTUnwrap(SubtitleRevisionFiles.patchedSRT(raw, document: document, changed: [1], kind: .translated))
        XCTAssertEqual(patched, raw.replacingOccurrences(of: "\n二\n", with: "\n贰\n"))
        // A changed cue that is not in the file: nothing half-matched is written.
        XCTAssertNil(SubtitleRevisionFiles.patchedSRT(
            "1\n00:00:05,000 --> 00:00:06,000\nx\n", document: document, changed: [1], kind: .translated
        ))
    }

    func testARecordedPreferredSubtitleBecomingReadableRefusesTheVisibleFallbackEdit() throws {
        let a = "1\n00:00:01,000 --> 00:00:02,000\nVisible fallback\n"
        let b = "1\n00:00:01,000 --> 00:00:02,000\n现在是首选\nPreferred track\n"
        let item = try item(files: [("F/F.en.srt", .sourceSubtitle), ("F/F.en.zh-Hans.srt", .translatedSubtitle)],
                            srtText: a)
        let preferred = directory.appendingPathComponent("F/F.en.zh-Hans.srt")
        let fallback = directory.appendingPathComponent("F/F.en.srt")
        try FileManager.default.removeItem(at: preferred)
        let selectedA = try XCTUnwrap(SubtitleSource(item: item, root: directory)?.loadResolved())
        XCTAssertEqual(selectedA.origin, .sourceSubtitle)
        try b.write(to: preferred, atomically: true, encoding: .utf8)
        let selectedB = try XCTUnwrap(SubtitleSource(item: item, root: directory)?.loadResolved())
        XCTAssertEqual(selectedB.origin, .translatedSubtitle)
        XCTAssertEqual(selectedA.document.key(at: 0), selectedB.document.key(at: 0))
        let key = try XCTUnwrap(selectedA.document.key(at: 0))
        XCTAssertThrowsError(try SubtitleRevisionSave.write(
            .edit(key, original: "An edit only meant for the visible fallback", translation: nil),
            item: item, root: directory, expectedDisplayed: selectedA
        )) { XCTAssertEqual($0 as? SubtitleRevisionSave.Failure, .sourceChanged) }
        XCTAssertEqual(try String(contentsOf: fallback, encoding: .utf8), a)
        XCTAssertEqual(try String(contentsOf: preferred, encoding: .utf8), b)
        XCTAssertFalse(FileManager.default.fileExists(atPath: SubtitleDocument.sidecarURL(forTranslatedSubtitle: preferred).path))
    }

    func testSelectedSidecarDoesNotAuthorizeRewritingAnIndependentlyChangedPairedSRT() throws {
        let produced = "1\n00:00:01,000 --> 00:00:02,000\n初始译文\nOriginal\n"
        let changed = "1\n00:00:01,000 --> 00:00:02,000\n别的内容\nUnrelated dialogue\n"
        let item = try item(files: [("P/P.en.zh-Hans.srt", .translatedSubtitle)], srtText: produced)
        let source = try XCTUnwrap(SubtitleSource(item: item, root: directory)?.loadResolved())
        let key = try XCTUnwrap(source.document.key(at: 0))
        let ownWrite = try SubtitleRevisionSave.write(
            .edit(key, original: nil, translation: "我自己的修订"), item: item, root: directory, expectedDisplayed: source
        )
        let recorded = try XCTUnwrap(try SubtitleRevisionSave.record(ownWrite, in: item, root: directory))
        let displayed = try XCTUnwrap(SubtitleSource(item: recorded, root: directory)?.loadResolved())
        let srt = try XCTUnwrap(ownWrite.outcome.paths.subtitle)
        let lastModified = try XCTUnwrap(SubtitleDocument.modificationDate(srt))
        try changed.write(to: srt, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: lastModified], ofItemAtPath: srt.path)
        XCTAssertEqual(SubtitleSource(item: recorded, root: directory)?.loadResolved(), displayed,
                       "metadata and selected sidecar really are unchanged")
        let oldSRT = try Data(contentsOf: srt)
        let oldSidecar = try Data(contentsOf: displayed.url)

        XCTAssertThrowsError(try SubtitleRevisionSave.write(
            .restore(key), item: recorded, root: directory, expectedDisplayed: displayed
        )) { XCTAssertEqual($0 as? SubtitleRevisionSave.Failure, .sourceChanged) }
        XCTAssertEqual(try Data(contentsOf: srt), oldSRT)
        XCTAssertEqual(try Data(contentsOf: displayed.url), oldSidecar)
    }

    func testAnOwnedSidecarSuccessorCanBeEditedButAChangedSidecarRefusesStaleRestore() throws {
        let srtText = "1\n00:00:01,000 --> 00:00:02,000\n旧译\nOriginal\n"
        let item = try item(files: [("S/S.en.zh-Hans.srt", .translatedSubtitle)], srtText: srtText)
        let source = try XCTUnwrap(SubtitleSource(item: item, root: directory)?.loadResolved())
        let key = try XCTUnwrap(source.document.key(at: 0))
        let accepted = try SubtitleRevisionSave.write(
            .edit(key, original: nil, translation: "我的改正"), item: item, root: directory,
            expectedDisplayed: source
        )
        let successor = try XCTUnwrap(accepted.nextDisplayed)
        XCTAssertEqual(successor.origin, .sidecar)
        XCTAssertEqual(successor, SubtitleSource(item: item, root: directory)?.loadResolved(), "only the actually selected correction sidecar succeeds")
        let recorded = try XCTUnwrap(try SubtitleRevisionSave.record(accepted, in: item, root: directory))
        let sourceBefore = try XCTUnwrap(SubtitleSource(item: item, root: directory))
        let sourceAfter = try XCTUnwrap(SubtitleSource(item: recorded, root: directory))
        XCTAssertEqual(sourceBefore.transcriptReadIntent.edition, sourceAfter.transcriptReadIntent.edition)
        XCTAssertNotEqual(sourceBefore.transcriptReadIntent, sourceAfter.transcriptReadIntent)
        let restored = try SubtitleRevisionSave.write(
            .restore(key), item: recorded, root: directory, expectedDisplayed: successor
        )
        XCTAssertEqual(restored.nextDisplayed?.document.cues[0].shownTranslation, "旧译")
        let restoredReceipt = try XCTUnwrap(restored.nextDisplayed)
        var overwritten = restoredReceipt.document
        XCTAssertTrue(overwritten.revise(key, original: nil, translation: "另一条改正"))
        try overwritten.encodedData().write(to: restoredReceipt.url, options: .atomic)
        let now = try XCTUnwrap(SubtitleSource(item: recorded, root: directory)?.loadResolved())
        XCTAssertEqual(now.origin, restoredReceipt.origin)
        XCTAssertEqual(now.url, restoredReceipt.url)
        XCTAssertNotEqual(now.document, restoredReceipt.document)
        let sidecarBytes = try Data(contentsOf: now.url)
        XCTAssertThrowsError(try SubtitleRevisionSave.write(
            .restoreAll, item: recorded, root: directory, expectedDisplayed: restoredReceipt
        )) { XCTAssertEqual($0 as? SubtitleRevisionSave.Failure, .sourceChanged) }
        XCTAssertEqual(try Data(contentsOf: now.url), sidecarBytes)
    }

    func testALegacyItemWithOnlyAnSRTGetsASidecarOnTheFirstEdit() throws {
        let srtText = "1\n00:00:00,000 --> 00:00:02,000\n你好\nHello\n\n2\n00:00:02,000 --> 00:00:04,000\n世界\nWorld\n"
        let item = try item(files: [("Old/Old.en.zh-Hans.srt", .translatedSubtitle)], srtText: srtText)
        let loaded = try XCTUnwrap(load(item))
        XCTAssertEqual(loaded.origin, .translatedSubtitle)
        let key = try XCTUnwrap(loaded.document.key(at: 0))

        let written = try SubtitleRevisionSave.write(.edit(key, original: "Hello", translation: "您好"), item: item, root: directory)
        XCTAssertTrue(written.outcome.paths.createsSidecar)
        let sidecar = directory.appendingPathComponent("Old/Old.en.zh-Hans.subtitles.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(
            try String(contentsOf: directory.appendingPathComponent("Old/Old.en.zh-Hans.srt"), encoding: .utf8),
            srtText.replacingOccurrences(of: "你好", with: "您好")
        )

        let recorded = try XCTUnwrap(try SubtitleRevisionSave.record(written, in: item, root: directory))
        let version = try XCTUnwrap(recorded.latestVersion)
        XCTAssertEqual(version.artifacts.filter { $0.role == .subtitleDocument }.map(\.relativePath),
                       ["Old/Old.en.zh-Hans.subtitles.json"])
        XCTAssertNotNil(version.subtitlesRevisedAt)
        let reloaded = try XCTUnwrap(load(recorded))
        XCTAssertEqual(reloaded.origin, .sidecar)
        XCTAssertEqual(reloaded.document.cues[0].shownTranslation, "您好")
        XCTAssertEqual(reloaded.document.cues[0].translation, "你好")
        // A second record does not list the document twice.
        let again = try XCTUnwrap(try SubtitleRevisionSave.record(written, in: recorded, root: directory))
        XCTAssertEqual(again.latestVersion?.artifacts.filter { $0.role == .subtitleDocument }.count, 1)
    }

    func testAnOriginalOnlyItemRewritesItsSourceSRT() throws {
        let srtText = "1\n00:00:00,000 --> 00:00:02,000\nHelo\n\n2\n00:00:02,000 --> 00:00:04,000\nWorld\n"
        let item = try item(files: [("Clip/Clip.en.srt", .sourceSubtitle)], srtText: srtText, configuration: .init(subtitleMode: "off"))
        let loaded = try XCTUnwrap(load(item))
        XCTAssertEqual(loaded.origin, .sourceSubtitle)
        let key = try XCTUnwrap(loaded.document.key(at: 0))

        let written = try SubtitleRevisionSave.write(.edit(key, original: "Hello", translation: nil), item: item, root: directory)
        XCTAssertEqual(written.outcome.paths.kind, .source)
        XCTAssertTrue(written.outcome.rewroteSubtitle)
        XCTAssertEqual(
            try String(contentsOf: directory.appendingPathComponent("Clip/Clip.en.srt"), encoding: .utf8),
            srtText.replacingOccurrences(of: "Helo", with: "Hello")
        )
        let recorded = try XCTUnwrap(try SubtitleRevisionSave.record(written, in: item, root: directory))
        let reloaded = try XCTUnwrap(load(recorded))
        XCTAssertEqual(reloaded.origin, .sidecar)
        XCTAssertEqual(reloaded.document.cues.map(\.shownOriginal), ["Hello", "World"])

        // The next edit finds the source file through the sidecar.
        let second = try SubtitleRevisionSave.write(
            .edit(try XCTUnwrap(reloaded.document.key(at: 1)), original: "World!", translation: nil),
            item: recorded, root: directory
        )
        XCTAssertEqual(second.outcome.paths.subtitle?.lastPathComponent, "Clip.en.srt")
        XCTAssertTrue(try String(contentsOf: directory.appendingPathComponent("Clip/Clip.en.srt"), encoding: .utf8)
            .contains("World!"))
    }

    func testADownloadedVTTIsKeptAsItIs() throws {
        let vtt = "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHelo\n"
        let item = try item(files: [("Clip/Clip.en.vtt", .sourceSubtitle)], srtText: vtt)
        let loaded = try XCTUnwrap(load(item))
        let written = try SubtitleRevisionSave.write(
            .edit(try XCTUnwrap(loaded.document.key(at: 0)), original: "Hello", translation: nil),
            item: item, root: directory
        )
        XCTAssertFalse(written.outcome.rewroteSubtitle)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("Clip/Clip.en.vtt"), encoding: .utf8), vtt)
        let recorded = try XCTUnwrap(try SubtitleRevisionSave.record(written, in: item, root: directory))
        XCTAssertEqual(try XCTUnwrap(load(recorded)).document.cues[0].shownOriginal, "Hello")
    }

    func testASidecarThatCannotBeWrittenPutsTheSRTBack() throws {
        let raw = "1\n00:00:00,000 --> 00:00:01,000\n一\nOne\n"
        var document = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0, end: 1, original: "One", translation: "一"),
        ])
        document.revise(try XCTUnwrap(document.key(at: 0)), original: nil, translation: "壹")
        let srt = directory.appendingPathComponent("A.en.zh-Hans.srt")
        let paths = SubtitleRevisionFiles.Paths(
            sidecar: SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt), subtitle: srt, kind: .translated, createsSidecar: false
        )
        var files: [URL: Data] = [srt: Data(raw.utf8)]
        struct Refused: Error {}
        XCTAssertThrowsError(try SubtitleRevisionFiles.write(
            document, changed: [0], to: paths, read: { files[$0] }
        ) { data, url in
            guard url == srt else { throw Refused() }
            files[url] = data
        })
        XCTAssertEqual(files[srt], Data(raw.utf8))
    }

    // MARK: - The stale-burn mark

    func testTheMarkFollowsBurnsAndEdits() throws {
        let burnedAt = Date(timeIntervalSinceReferenceDate: 100)
        var item = try item(files: [("V/V.en.zh-Hans.srt", .translatedSubtitle)],
                            srtText: "1\n00:00:00,000 --> 00:00:01,000\n一\nOne\n")
        item.versions[0].artifacts.append(try LibraryArtifact(
            role: .renderedVideo, relativePath: "V/V（字幕版）.mp4", modifiedAt: burnedAt
        ))
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(try XCTUnwrap(item.latestVersion)))

        let key = try XCTUnwrap(try XCTUnwrap(load(item)).document.key(at: 0))
        let editedAt = burnedAt.addingTimeInterval(50)
        let written = try SubtitleRevisionSave.write(.edit(key, original: nil, translation: "壹"), item: item, root: directory, now: editedAt)
        var edited = try XCTUnwrap(try SubtitleRevisionSave.record(written, in: item, root: directory))
        XCTAssertEqual(edited.latestVersion?.subtitlesRevisedAt, editedAt)
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(try XCTUnwrap(edited.latestVersion)))

        // Restoring everything: the download's burn predates the first edit,
        // so it matches again and the mark goes.
        let restored = try SubtitleRevisionSave.write(.restoreAll, item: edited, root: directory, now: editedAt.addingTimeInterval(5))
        let restoredItem = try XCTUnwrap(try SubtitleRevisionSave.record(restored, in: edited, root: directory))
        XCTAssertNil(restoredItem.latestVersion?.subtitlesRevisedAt)
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(try XCTUnwrap(restoredItem.latestVersion)))

        // Edited again, then a re-export after the edit clears it.
        let editedAgainAt = editedAt.addingTimeInterval(20)
        let again = try SubtitleRevisionSave.write(
            .edit(key, original: nil, translation: "壹"), item: restoredItem, root: directory, now: editedAgainAt
        )
        edited = try XCTUnwrap(try SubtitleRevisionSave.record(again, in: restoredItem, root: directory))
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(try XCTUnwrap(edited.latestVersion)))
        let exportFile = directory.appendingPathComponent("V/V（字幕版）-2.mp4")
        try Data("video".utf8).write(to: exportFile)
        try FileManager.default.setAttributes([.modificationDate: editedAt.addingTimeInterval(30)], ofItemAtPath: exportFile.path)
        edited = try XCTUnwrap(try BurnedExportPlan.record(
            output: exportFile, in: edited, versionID: try XCTUnwrap(edited.latestVersion?.id), root: directory
        )).item
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(try XCTUnwrap(edited.latestVersion)))

        // Restoring after that export: the export carries the edit, the file no longer does.
        let later = editedAt.addingTimeInterval(60)
        let undone = try SubtitleRevisionSave.write(.restoreAll, item: edited, root: directory, now: later)
        let undoneItem = try XCTUnwrap(try SubtitleRevisionSave.record(undone, in: edited, root: directory))
        XCTAssertEqual(undoneItem.latestVersion?.subtitlesRevisedAt, later)
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(try XCTUnwrap(undoneItem.latestVersion)))
    }

    func testNoBurnNoMark() throws {
        let version = LibraryVersion(number: 1, processing: completed(), subtitlesRevisedAt: Date())
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(version))
    }

    func testTheRevisionDateIsOptionalInTheLibrary() throws {
        let plain = LibraryVersion(number: 1, processing: completed())
        let plainJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        XCTAssertNil(plainJSON["subtitlesRevisedAt"])

        let date = Date(timeIntervalSinceReferenceDate: 12345)
        let revised = LibraryVersion(number: 1, processing: completed(), subtitlesRevisedAt: date)
        let decoded = try JSONDecoder().decode(LibraryVersion.self, from: JSONEncoder().encode(revised))
        XCTAssertEqual(decoded.subtitlesRevisedAt, date)
        XCTAssertEqual(decoded, revised)
    }

    func testAFinishedTaskOfTheVersionKeepsTheCreatedSidecar() throws {
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "A/A.en.zh-Hans.srt")
        let sidecar = try LibraryArtifact(role: .subtitleDocument, relativePath: "A/A.en.zh-Hans.subtitles.json")
        let version = LibraryVersion(number: 1, processing: completed(), artifacts: [srt, sidecar])
        let merged = LibraryWorkspaceModel.keepingExports(of: version, in: [srt])
        XCTAssertEqual(merged.map(\.relativePath), [srt.relativePath, sidecar.relativePath])
    }

    // MARK: - Editing is refused while files are in use

    func testEditingIsBlockedWhileATaskOrExportRuns() {
        XCTAssertTrue(SubtitleRevisionSave.canEdit(isTaskActive: false, isExporting: false, isUnsaved: false, isSaving: false))
        XCTAssertFalse(SubtitleRevisionSave.canEdit(isTaskActive: true, isExporting: false, isUnsaved: false, isSaving: false))
        XCTAssertFalse(SubtitleRevisionSave.canEdit(isTaskActive: false, isExporting: true, isUnsaved: false, isSaving: false))
        XCTAssertFalse(SubtitleRevisionSave.canEdit(isTaskActive: false, isExporting: false, isUnsaved: true, isSaving: false))
        XCTAssertFalse(SubtitleRevisionSave.canEdit(isTaskActive: false, isExporting: false, isUnsaved: false, isSaving: true))
    }

    func testApplyingAChangeToAMovedCueIsRefused() throws {
        let document = sampleDocument()
        XCTAssertThrowsError(try SubtitleRevisionSave.apply(
            .edit(.init(index: 0, start: 42), original: "x", translation: nil), to: document, at: Date()
        )) { XCTAssertEqual($0 as? SubtitleRevisionSave.Failure, .cueMoved) }
        XCTAssertThrowsError(try SubtitleRevisionSave.apply(.restoreAll, to: document, at: Date())) {
            XCTAssertEqual($0 as? SubtitleRevisionSave.Failure, .unchanged)
        }
    }

    // MARK: - What the person sees

    func testTheOverlayTranscriptSearchAndExportShowTheEdit() throws {
        var document = sampleDocument()
        document.revise(try XCTUnwrap(document.key(at: 1)), original: "Second line, fixed", translation: "第二句（改）")

        XCTAssertEqual(SubtitleDisplayMode.bilingual.text(for: document.cues[1]).translation, "第二句（改）")
        XCTAssertEqual(SubtitleDisplayMode.original.text(for: document.cues[1]).original, "Second line, fixed")
        XCTAssertEqual(SubtitleDisplayMode.translation.text(for: document.cues[1]).translation, "第二句（改）")

        let rows = Transcript.rows(document, mode: .bilingual)
        XCTAssertEqual(rows[1].primary, "第二句（改）")
        XCTAssertEqual(rows[1].secondary, "Second line, fixed")
        XCTAssertTrue(rows[1].isRevised)
        XCTAssertFalse(rows[0].isRevised)
        XCTAssertEqual(Transcript.filter(rows, query: "（改）").map(\.id), [1])
        XCTAssertTrue(Transcript.filter(rows, query: "第二句。").isEmpty)

        XCTAssertTrue(document.searchableText.contains("第二句（改）"))
        XCTAssertFalse(document.searchableText.contains("Second line\n"))
        XCTAssertTrue(SubtitleExport.render(document, format: .srt, content: .bilingual).contains("第二句（改）\nSecond line, fixed"))
        XCTAssertTrue(SubtitleExport.render(document, format: .txt, content: .bilingual).contains("第二句（改）"))
    }

    func testThePlayerShowsASavedDocumentAtOnce() throws {
        let session = PlaybackSession(defaults: UserDefaults(suiteName: "m3c-\(UUID().uuidString)")!)
        session.setDocument(sampleDocument())
        XCTAssertEqual(session.currentCue?.shownTranslation, "第一句")
        var revised = sampleDocument()
        revised.revise(try XCTUnwrap(revised.key(at: 0)), original: nil, translation: "第一句（改）")
        session.setDocument(revised)
        XCTAssertEqual(session.currentCue.map { SubtitleDisplayMode.bilingual.text(for: $0).translation }, "第一句（改）")
    }

    func testTheEditDraftStartsFromWhatIsShown() throws {
        var document = sampleDocument()
        document.revise(try XCTUnwrap(document.key(at: 1)), original: nil, translation: "第二句（改）")
        let draft = try XCTUnwrap(TranscriptEditDraft(document: document, row: 1))
        XCTAssertEqual(draft.translation, "第二句（改）")
        XCTAssertEqual(draft.original, "Second line")
        XCTAssertEqual(draft.change, .edit(try XCTUnwrap(document.key(at: 1)), original: "Second line", translation: "第二句（改）"))

        let kept = try XCTUnwrap(TranscriptEditDraft(document: document, row: 2))
        XCTAssertNil(kept.translation)
        XCTAssertEqual(kept.original, "Kept original")
        XCTAssertNil(TranscriptEditDraft(document: document, row: 9))

        let translationOnly = SubtitleDocument(targetLanguage: "zh-Hans", style: .translationOnly, cues: [
            .init(start: 0, end: 1, original: "", translation: "只有译文"),
        ])
        XCTAssertNil(try XCTUnwrap(TranscriptEditDraft(document: translationOnly, row: 0)).original)
    }

    func testLibrarySearchRereadsAfterAnEdit() throws {
        var item = try item(files: [("S/S.en.zh-Hans.srt", .translatedSubtitle)],
                            srtText: "1\n00:00:00,000 --> 00:00:01,000\n一\nOne\n")
        let before = try XCTUnwrap(SubtitleSource(item: item, root: directory))
        let key = try XCTUnwrap(try XCTUnwrap(load(item)).document.key(at: 0))
        let written = try SubtitleRevisionSave.write(.edit(key, original: nil, translation: "壹"), item: item, root: directory)
        item = try XCTUnwrap(try SubtitleRevisionSave.record(written, in: item, root: directory))
        let after = try XCTUnwrap(SubtitleSource(item: item, root: directory))
        XCTAssertNotEqual(before.key, after.key)
        XCTAssertTrue(try XCTUnwrap(after.load()).searchableText.contains("壹"))
    }

    // MARK: - Review fixes: produced text is never overwritten by a correction

    func testAPutBackSRTKeepsItsDateSoTheDocumentStaysInUse() throws {
        let folder = directory.appendingPathComponent("Talk", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let srt = folder.appendingPathComponent("Talk.en.zh-Hans.srt")
        _ = try writeTranslatorOutput(to: srt)
        let sidecar = SubtitleDocument.sidecarURL(forTranslatedSubtitle: srt)
        // Made by the translator a while ago.
        let made = Date().addingTimeInterval(-600)
        for url in [srt, sidecar] {
            try FileManager.default.setAttributes([.modificationDate: made], ofItemAtPath: url.path)
        }
        let item = try item(files: [
            ("Talk/Talk.en.srt", .sourceSubtitle),
            ("Talk/Talk.en.zh-Hans.srt", .translatedSubtitle),
            ("Talk/Talk.en.zh-Hans.subtitles.json", .subtitleDocument),
        ], writeFiles: false)
        var document = try XCTUnwrap(load(item)).document
        document.revise(try XCTUnwrap(document.key(at: 0)), original: nil, translation: "第一句（改）")
        let paths = SubtitleRevisionFiles.Paths(sidecar: sidecar, subtitle: srt, kind: .translated, createsSidecar: false)
        struct Refused: Error {}
        let before = try Data(contentsOf: srt)
        XCTAssertThrowsError(try SubtitleRevisionFiles.write(document, changed: [0], to: paths, write: { data, url in
            guard url != sidecar else { throw Refused() }
            try data.write(to: url, options: .atomic)
        }))
        XCTAssertEqual(try Data(contentsOf: srt), before)
        let date = try XCTUnwrap(SubtitleDocument.modificationDate(srt))
        XCTAssertEqual(date.timeIntervalSince(made), 0, accuracy: 1)
        // The document is still read, not set aside as older than its file.
        XCTAssertEqual(try XCTUnwrap(load(item)).origin, .sidecar)
    }

    func testASecondEditAfterAnUnrecordedFirstKeepsWhatWasProduced() throws {
        let srtText = "1\n00:00:00,000 --> 00:00:02,000\n你好\nHello\n\n2\n00:00:02,000 --> 00:00:04,000\n世界\nWorld\n"
        let item = try item(files: [("Old/Old.en.zh-Hans.srt", .translatedSubtitle)], srtText: srtText)
        let first = try XCTUnwrap(load(item))
        _ = try SubtitleRevisionSave.write(
            .edit(try XCTUnwrap(first.document.key(at: 0)), original: "Hello", translation: "您好"), item: item, root: directory
        )
        // The library record failed: the item still lists only the SRT, which
        // now carries the correction.
        let unrecorded = try XCTUnwrap(SubtitleRevisionFiles.load(for: try XCTUnwrap(item.latestVersion)) {
            LibraryFileLocation.url(for: $0, root: self.directory)
        })
        XCTAssertEqual(unrecorded.origin, .sidecar)
        XCTAssertEqual(unrecorded.document.cues[0].translation, "你好")
        XCTAssertEqual(unrecorded.document.cues[0].shownTranslation, "您好")

        let second = try SubtitleRevisionSave.write(
            .edit(try XCTUnwrap(unrecorded.document.key(at: 1)), original: "World", translation: "世界！"),
            item: item, root: directory
        )
        XCTAssertFalse(second.outcome.paths.createsSidecar)
        let saved = try XCTUnwrap(SubtitleDocument.decode(try Data(contentsOf:
            directory.appendingPathComponent("Old/Old.en.zh-Hans.subtitles.json"))))
        XCTAssertEqual(saved.cues[0].translation, "你好", "What was produced survives")
        XCTAssertTrue(saved.cues[0].isRevised)
        XCTAssertEqual(saved.cues[0].shownTranslation, "您好")
        XCTAssertEqual(saved.cues[1].translation, "世界")
        XCTAssertEqual(saved.cues[1].shownTranslation, "世界！")
        // This save records the document the first one could not.
        let recorded = try XCTUnwrap(try SubtitleRevisionSave.record(second, in: item, root: directory))
        XCTAssertEqual(recorded.latestVersion?.artifacts.filter { $0.role == .subtitleDocument }.map(\.relativePath),
                       ["Old/Old.en.zh-Hans.subtitles.json"])
        // The player and search read the corrections too, marked as such.
        let source = try XCTUnwrap(SubtitleSource(item: item, root: directory))
        XCTAssertEqual(try XCTUnwrap(source.load()).cues.filter(\.isRevised).count, 2)
    }

    func testADocumentBesideAStaleDatedFileIsUsedWhenItStillDescribesIt() throws {
        let folder = directory.appendingPathComponent("Talk", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let srt = folder.appendingPathComponent("Talk.en.zh-Hans.srt")
        _ = try writeTranslatorOutput(to: srt)
        let item = try item(files: [
            ("Talk/Talk.en.srt", .sourceSubtitle),
            ("Talk/Talk.en.zh-Hans.srt", .translatedSubtitle),
            ("Talk/Talk.en.zh-Hans.subtitles.json", .subtitleDocument),
        ], writeFiles: false)
        let key = try XCTUnwrap(try XCTUnwrap(load(item)).document.key(at: 1))
        _ = try SubtitleRevisionSave.write(.edit(key, original: nil, translation: "第二句（改）"), item: item, root: directory)
        // The file's date moved on (a put-back whose date could not be kept).
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: srt.path)
        XCTAssertEqual(try XCTUnwrap(load(item)).origin, .translatedSubtitle, "The plain loader sets it aside")

        let adopted = try XCTUnwrap(SubtitleRevisionFiles.load(for: try XCTUnwrap(item.latestVersion)) {
            LibraryFileLocation.url(for: $0, root: self.directory)
        })
        XCTAssertEqual(adopted.origin, .sidecar)
        XCTAssertEqual(adopted.document.cues[1].translation, "第二句")
        XCTAssertEqual(adopted.document.cues[1].shownTranslation, "第二句（改）")
    }

    func testADocumentTheFileHasOutgrownStaysSetAside() throws {
        let srtText = "1\n00:00:00,000 --> 00:00:02,000\n新译文\nHello\n"
        let item = try item(files: [("New/New.en.zh-Hans.srt", .translatedSubtitle)], srtText: srtText)
        // An older document beside it, from before an older build translated again.
        let old = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0, end: 2, original: "Hello", translation: "旧译文"),
        ])
        try old.encodedData().write(to: directory.appendingPathComponent("New/New.en.zh-Hans.subtitles.json"))
        let loaded = try XCTUnwrap(SubtitleRevisionFiles.load(for: try XCTUnwrap(item.latestVersion)) {
            LibraryFileLocation.url(for: $0, root: self.directory)
        })
        XCTAssertEqual(loaded.origin, .translatedSubtitle)
        XCTAssertEqual(loaded.document.cues[0].translation, "新译文")
    }

    // MARK: - Review fixes: editing in the transcript

    func testAnEmptiedFieldIsNeverSavedOrTakenAsARevert() throws {
        var document = sampleDocument()
        let key = try XCTUnwrap(document.key(at: 1))
        document.revise(key, original: nil, translation: "第二句（改）")
        XCTAssertThrowsError(try SubtitleRevisionSave.apply(
            .edit(key, original: "Second line", translation: "  \n"), to: document, at: Date()
        )) { XCTAssertEqual($0 as? SubtitleRevisionSave.Failure, .blank) }
        XCTAssertThrowsError(try SubtitleRevisionSave.apply(
            .edit(key, original: "", translation: "第二句（改）"), to: document, at: Date()
        )) { XCTAssertEqual($0 as? SubtitleRevisionSave.Failure, .blank) }

        var draft = try XCTUnwrap(TranscriptEditDraft(document: document, row: 1))
        draft.translation = " "
        XCTAssertTrue(draft.hasBlankField)
        guard case .keepOpen(let kept) = TranscriptEditorEnd.submit.outcome(for: draft) else {
            return XCTFail("Return on an emptied field keeps the editor open")
        }
        XCTAssertTrue(kept.showsBlankHint)
        XCTAssertEqual(kept.translation, " ")
        XCTAssertEqual(TranscriptEditorEnd.leave.outcome(for: draft), .discard)

        draft.translation = "第二句（再改）"
        XCTAssertFalse(draft.hasBlankField)
        XCTAssertEqual(TranscriptEditorEnd.submit.outcome(for: draft), .save(draft.change))
        XCTAssertEqual(TranscriptEditorEnd.leave.outcome(for: draft), .save(draft.change), "Leaving keeps what was typed")
    }

    func testOpeningALineKeepsWhatIsTypedAndSavesTheLineLeft() throws {
        let document = sampleDocument()
        var typing = try XCTUnwrap(TranscriptEditDraft(document: document, row: 0))
        typing.translation = "第一句（改）"

        // Return or a double-click on the same line (it may have been
        // scrolled away and back) does not start over.
        let same = TranscriptEditorEnd.opening(row: 0, in: document, over: typing)
        XCTAssertNil(same.ended)
        XCTAssertEqual(same.draft, typing)

        // Another line: the one left is saved first.
        let other = TranscriptEditorEnd.opening(row: 1, in: document, over: typing)
        XCTAssertEqual(other.ended, .save(typing.change))
        XCTAssertEqual(other.draft?.row, 1)
        XCTAssertEqual(other.draft?.translation, "第二句")

        let fresh = TranscriptEditorEnd.opening(row: 1, in: document, over: nil)
        XCTAssertNil(fresh.ended)
        XCTAssertEqual(fresh.draft?.row, 1)
    }

    func testFollowingPlaybackDoesNotScrollAnOpenEditorAway() {
        let rows = Transcript.rows(sampleDocument(), mode: .bilingual)
        let follow = TranscriptFollow()
        XCTAssertEqual(follow.scrollTarget(current: 2, visible: rows), 2)
        XCTAssertNil(follow.scrollTarget(current: 2, visible: rows, isEditing: true))
    }

    // MARK: - Review fixes: a new burned video carries the corrections

    func testABurnCarriesCorrectionsTheSubtitleFileLacks() throws {
        let vtt = "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHelo\n\n00:00:01.000 --> 00:00:02.000\nWorld\n"
        var item = try item(files: [("Clip/Clip.en.vtt", .sourceSubtitle)], srtText: vtt)
        let video = directory.appendingPathComponent("Clip/Clip.mp4")
        try Data("bytes".utf8).write(to: video)
        item.versions[0].artifacts.append(try LibraryArtifact(role: .video, relativePath: "Clip/Clip.mp4", size: 5))
        func plan(_ item: MoongateCore.LibraryItem) throws -> BurnedExportPlan {
            guard case .success(let plan) = BurnedExportPlan.make(
                item: item, root: directory, available: { _ in nil }
            ) else { throw XCTSkip("no plan") }
            return plan
        }
        XCTAssertNil(try plan(item).subtitleText, "Nothing corrected: the file itself is burned")

        let key = try XCTUnwrap(try XCTUnwrap(load(item)).document.key(at: 0))
        let written = try SubtitleRevisionSave.write(.edit(key, original: "Hello", translation: nil), item: item, root: directory)
        XCTAssertFalse(written.outcome.rewroteSubtitle)
        item = try XCTUnwrap(try SubtitleRevisionSave.record(written, in: item, root: directory))
        let corrected = try plan(item)
        XCTAssertEqual(corrected.subtitle.lastPathComponent, "Clip.en.vtt")
        let text = try XCTUnwrap(corrected.subtitleText)
        XCTAssertEqual(SubtitleFormats.parseSRT(text).map(\.text), ["Hello", "World"])
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("Clip/Clip.en.vtt"), encoding: .utf8), vtt)
    }

    func testABurnOfTheRewrittenSRTUsesTheFileAsItIs() throws {
        let srtText = "1\n00:00:00,000 --> 00:00:02,000\n你好\nHello\n"
        var item = try item(files: [("Old/Old.en.zh-Hans.srt", .translatedSubtitle)], srtText: srtText)
        try Data("bytes".utf8).write(to: directory.appendingPathComponent("Old/Old.mp4"))
        item.versions[0].artifacts.append(try LibraryArtifact(role: .video, relativePath: "Old/Old.mp4", size: 5))
        let key = try XCTUnwrap(try XCTUnwrap(load(item)).document.key(at: 0))
        let written = try SubtitleRevisionSave.write(.edit(key, original: nil, translation: "您好"), item: item, root: directory)
        item = try XCTUnwrap(try SubtitleRevisionSave.record(written, in: item, root: directory))
        guard case .success(let plan) = BurnedExportPlan.make(item: item, root: directory, available: { _ in nil }) else {
            return XCTFail("Expected a plan")
        }
        XCTAssertNil(plan.subtitleText, "The SRT already carries the correction")

        // A second copy of the translation, which the burn picks (the newest
        // listed), gets the correction patched in.
        let other = directory.appendingPathComponent("Old/Other.en.zh-Hans.srt")
        try srtText.write(to: other, atomically: true, encoding: .utf8)
        item.versions[0].artifacts.append(try LibraryArtifact(role: .translatedSubtitle, relativePath: "Old/Other.en.zh-Hans.srt"))
        guard case .success(let otherPlan) = BurnedExportPlan.make(item: item, root: directory, available: { _ in nil }) else {
            return XCTFail("Expected a plan")
        }
        XCTAssertEqual(otherPlan.subtitle.lastPathComponent, "Other.en.zh-Hans.srt")
        XCTAssertEqual(otherPlan.subtitleText, srtText.replacingOccurrences(of: "你好", with: "您好"))
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), srtText, "The other copy itself is left alone")
    }

    func testAnExportWithCorrectedTextBurnsThatText() async throws {
        let folder = directory.appendingPathComponent("Clip", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = folder.appendingPathComponent("Clip.mp4")
        let vtt = folder.appendingPathComponent("Clip.en.vtt")
        try Data("bytes".utf8).write(to: video)
        try "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHelo\n".write(to: vtt, atomically: true, encoding: .utf8)
        let queue = QueueManager(engine: M3cIdleEngine())
        let burner = M3cRecordingBurner()
        queue.makeExportBurner = { burner }
        let text = "1\n00:00:00,000 --> 00:00:01,000\nHello\n"
        let finished = expectation(description: "export finished")
        queue.startExport(
            libraryItemID: UUID(), libraryVersionID: UUID(), video: video, subtitle: vtt, subtitleText: text,
            settings: AppSettings()
        ) { _ in finished.fulfill() }
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(burner.texts, [text])
        XCTAssertEqual(burner.subtitles.first?.pathExtension, "srt")
        XCTAssertFalse(burner.subtitles.first?.path.hasPrefix(directory.path) ?? true, "Written outside the person's folder")
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertFalse(left.contains { $0.hasSuffix(".srt") })
    }

    // MARK: - Helpers

    private func sampleDocument() -> SubtitleDocument {
        SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0, end: 2, original: "First line", translation: "第一句"),
            .init(start: 2, end: 4, original: "Second line", translation: "第二句"),
            .init(start: 4, end: 6, original: "Kept original", translation: nil),
        ])
    }

    private func completed(_ configuration: LibraryProcessingConfiguration = LibraryProcessingConfiguration()) -> ProcessingSummary {
        ProcessingSummary(state: .completed, stage: .complete, progress: 1, configuration: configuration)
    }

    /// Writes an SRT and its sidecar the way the translator does.
    private func writeTranslatorOutput(to srt: URL) throws -> (source: String, srt: String) {
        let cues = [
            SubtitleCue(index: 1, start: "00:00:00,000", end: "00:00:02,000", text: "First line"),
            SubtitleCue(index: 2, start: "00:00:02,000", end: "00:00:04,000", text: "Second line"),
            SubtitleCue(index: 3, start: "00:00:04,000", end: "00:00:06,000", text: "Kept original"),
        ]
        let lines: [(text: String, usedSourceFallback: Bool)] = [("第一句", false), ("第二句", false), ("Kept original", true)]
        var output = cues
        for index in output.indices {
            output[index].text = lines[index].usedSourceFallback ? cues[index].text : lines[index].text + "\n" + cues[index].text
        }
        let text = SubtitleFormats.serializeSRT(output)
        try text.write(to: srt, atomically: true, encoding: .utf8)
        ConfiguredTranslator.writeSubtitleDocumentSidecar(
            cues: cues, translatedLines: lines, style: .bilingual, targetLanguage: "zh-Hans", besideTranslatedSubtitle: srt
        )
        let source = SubtitleFormats.serializeSRT(cues)
        try source.write(to: srt.deletingLastPathComponent().appendingPathComponent("Talk.en.srt"), atomically: true, encoding: .utf8)
        return (source, text)
    }

    private func item(
        files: [(String, LibraryArtifactRole)],
        writeFiles: Bool = true,
        srtText: String = "",
        configuration: LibraryProcessingConfiguration = LibraryProcessingConfiguration(targetLanguage: "zh-Hans")
    ) throws -> MoongateCore.LibraryItem {
        let artifacts = try files.map { path, role -> LibraryArtifact in
            let url = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if writeFiles { try srtText.write(to: url, atomically: true, encoding: .utf8) }
            return try LibraryArtifact(role: role, relativePath: path)
        }
        return MoongateCore.LibraryItem(
            title: "Item",
            versions: [LibraryVersion(number: 1, processing: completed(configuration), artifacts: artifacts)]
        )
    }

    private func load(_ item: MoongateCore.LibraryItem) -> LoadedSubtitleDocument? {
        guard let version = item.latestVersion else { return nil }
        let root = directory!
        return SubtitleDocument.load(for: version) { LibraryFileLocation.url(for: $0, root: root) }
    }

    /// SRT blocks, split as the translator joins them.
    private func blocks(_ data: Data) throws -> [String] {
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        return text.trimmingCharacters(in: .newlines).components(separatedBy: "\n\n")
    }
}

/// The M3 sidecar reader as it shipped before M3c, kept here to prove that
/// a revised sidecar still reads in older builds.
private struct M3SubtitleDocument: Decodable {
    struct Cue: Decodable {
        var start: Double
        var end: Double
        var original: String
        var translation: String?
    }

    enum CodingKeys: String, CodingKey { case schemaVersion, targetLanguage, style, cues }
    var schemaVersion: Int
    var cues: [Cue]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion >= 1, schemaVersion <= 1 else {
            throw DecodingError.dataCorruptedError(forKey: .schemaVersion, in: container, debugDescription: "newer")
        }
        cues = try container.decode([Cue].self, forKey: .cues)
    }
}

/// Downloads nothing; only the export entry point is used.
private actor M3cIdleEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult { DownloadResult(files: []) }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    nonisolated func invalidateInfoCache(for url: String) {}
}

/// Records the subtitle it is given (path and text) and writes a stand-in video.
private final class M3cRecordingBurner: SubtitleBurner, @unchecked Sendable {
    private let lock = NSLock()
    private var storedSubtitles: [URL] = []
    private var storedTexts: [String] = []

    var subtitles: [URL] { lock.withLock { storedSubtitles } }
    var texts: [String] { lock.withLock { storedTexts } }

    func burn(
        video: URL,
        subtitle: URL,
        maxHeight: Int?,
        backend: EncodeBackend,
        alwaysH264: Bool,
        control: TaskControlToken?,
        outputTag: String?,
        subtitleFontScale: Double,
        subtitleAlignment: Int,
        subtitleColorBGRHex: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let text = (try? String(contentsOf: subtitle, encoding: .utf8)) ?? ""
        lock.withLock {
            storedSubtitles.append(subtitle)
            storedTexts.append(text)
        }
        let output = video.deletingLastPathComponent().appendingPathComponent("burned-\(UUID().uuidString).mp4")
        try Data("burned".utf8).write(to: output)
        return output
    }
}
