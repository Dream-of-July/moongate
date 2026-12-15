import Foundation
import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// Reviewing and editing the on-screen translations and the term glosses in
/// the player's list: what an edit does to the document, what is written,
/// what the list shows, and how the player follows. Tested by behaviour
/// without a window.
@MainActor
final class ScreenTextEditTests: XCTestCase {
    private typealias Box = ScreenTextBox
    private typealias Item = ScreenTextDocument.Item
    private typealias Gloss = ScreenTextDocument.Gloss
    private typealias Key = SubtitleDocument.CueKey

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var folder: URL!

    override func setUp() {
        super.setUp()
        suiteName = "ScreenTextEditTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: Fixtures

    private let sign = Box(x: 0.2, y: 0.4, width: 0.2, height: 0.05)
    private let poster = Box(x: 0.6, y: 0.1, width: 0.2, height: 0.05)

    private func item(
        _ id: String, _ translation: String? = "营业中", box: Box? = nil, start: Double = 0, end: Double = 5,
        decision: ScreenTextDocument.Decision = .shown, reason: ScreenTextDocument.Reason? = nil,
        edited: Bool = false
    ) -> Item {
        Item(
            id: id, start: start, end: end, box: box ?? sign, original: "OPEN", translation: translation,
            decision: decision, reason: reason ?? (decision == .shown ? .important : .decorative), importance: 2,
            userEdited: edited
        )
    }

    private func gloss(
        _ id: String = "g", term: String = "山姆·奥特曼", sources: [String] = ["https://example.com/altman"],
        verified: Bool = true, removed: Bool = false, start: Double = 0
    ) -> Gloss {
        Gloss(
            id: id, term: term, gloss: "OpenAI CEO", sources: sources,
            cueKey: Key(index: 0, start: start), verified: verified, userRemoved: removed
        )
    }

    private func document(items: [Item] = [], glosses: [Gloss] = []) -> ScreenTextDocument {
        ScreenTextDocument(targetLanguage: "zh-Hans", items: items, glosses: glosses)
    }

    /// Records what a session asks to save, and answers as told.
    @MainActor
    private final class Saver {
        var saved: [ScreenTextDocument] = []
        var succeeds = true
        /// Held saves wait here until `release()`.
        var holds = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func save(_ document: ScreenTextDocument) async -> Bool {
            saved.append(document)
            if holds { await withCheckedContinuation { waiting.append($0) } }
            return succeeds
        }

        func release() {
            holds = false
            let held = waiting
            waiting = []
            held.forEach { $0.resume() }
        }
    }

    // MARK: Edit helpers

    func testHidingAndShowingAnItemRecordsThatThePersonDidIt() throws {
        let start = document(items: [item("a"), item("b", decision: .hidden)])

        let hidden = try XCTUnwrap(start.settingItem("a", shown: false))
        XCTAssertEqual(hidden.items[0].decision, .hidden)
        XCTAssertEqual(hidden.items[0].reason, .userHidden)
        XCTAssertTrue(hidden.items[0].userEdited)
        XCTAssertEqual(hidden.items[0].translation, "营业中", "the text stays for when it is shown again")
        XCTAssertEqual(hidden.items[1], start.items[1], "only the item asked for changes")
        XCTAssertNil(hidden.settingItem("a", shown: false), "already hidden by the person")

        let shown = try XCTUnwrap(hidden.settingItem("a", shown: true))
        XCTAssertEqual(shown.items[0].decision, .shown)
        XCTAssertEqual(shown.items[0].reason, .userShown)
        XCTAssertTrue(shown.items[0].userEdited)

        let filtered = try XCTUnwrap(start.settingItem("b", shown: true), "what a filter hid can be shown")
        XCTAssertEqual(filtered.items[1].reason, .userShown)
        XCTAssertTrue(filtered.items[1].isShown)

        XCTAssertNil(start.settingItem("a", shown: true), "already shown: nothing to record")
        XCTAssertFalse(start.items[0].userEdited)
        XCTAssertNil(start.settingItem("gone", shown: false))
    }

    func testAnItemWithoutATranslationCannotBeShown() {
        let start = document(items: [item("a", nil, decision: .hidden), item("b", "  \n ", decision: .hidden)])
        XCTAssertNil(start.settingItem("a", shown: true), "there is nothing to draw")
        XCTAssertNil(start.settingItem("b", shown: true))
    }

    func testATranslationIsStoredAsOneShortLine() throws {
        let start = document(items: [item("a")])

        let edited = try XCTUnwrap(start.settingTranslation(ofItem: "a", to: "  正在\n营业\u{0007}\t中  "))
        XCTAssertEqual(edited.items[0].translation, "正在 营业 中", "trimmed, one line, no control characters")
        XCTAssertTrue(edited.items[0].userEdited)
        XCTAssertEqual(edited.items[0].decision, .shown, "the decision is not the translation's business")
        XCTAssertEqual(edited.items[0].reason, .important)

        let long = try XCTUnwrap(start.settingTranslation(ofItem: "a", to: String(repeating: "长", count: 200)))
        XCTAssertEqual(long.items[0].translation?.count, 60)
        XCTAssertEqual(ScreenTextEdit.maximumTranslationLength, 60)

        XCTAssertNil(start.settingTranslation(ofItem: "a", to: " 营业中 "), "the same text is no edit")
        XCTAssertNil(start.settingTranslation(ofItem: "gone", to: "别的"))
    }

    func testAnEmptiedTranslationHidesTheItem() throws {
        let start = document(items: [item("a")])
        let emptied = try XCTUnwrap(start.settingTranslation(ofItem: "a", to: " \n "))
        XCTAssertEqual(emptied.items[0].decision, .hidden)
        XCTAssertEqual(emptied.items[0].reason, .userHidden)
        XCTAssertTrue(emptied.items[0].userEdited)
        XCTAssertEqual(emptied.items[0].translation, "营业中")
    }

    func testAGlossIsRemovedAndRestored() throws {
        let start = document(glosses: [gloss("g"), gloss("h", term: "NASA")])
        let removed = try XCTUnwrap(start.settingGloss("g", removed: true))
        XCTAssertTrue(removed.glosses[0].userRemoved)
        XCTAssertFalse(removed.glosses[0].isInjectable)
        XCTAssertEqual(removed.glosses[1], start.glosses[1])
        XCTAssertNil(removed.settingGloss("g", removed: true))

        let restored = try XCTUnwrap(removed.settingGloss("g", removed: false))
        XCTAssertEqual(restored, start)
        XCTAssertNil(start.settingGloss("gone", removed: true))
    }

    func testEditsAsValues() throws {
        let start = document(
            items: [item("a"), item("b", nil, decision: .hidden, reason: .notSelected)], glosses: [gloss("g")]
        )
        XCTAssertEqual(ScreenTextEdit.setItemShown(id: "a", shown: false).applied(to: start), start.settingItem("a", shown: false))
        XCTAssertEqual(
            ScreenTextEdit.setGlossRemoved(id: "g", removed: true).applied(to: start),
            start.settingGloss("g", removed: true)
        )
        XCTAssertNil(ScreenTextEdit.setItemShown(id: "a", shown: true).applied(to: start))

        // A translation typed for a text that had none, in order to see it.
        let typed = try XCTUnwrap(ScreenTextEdit.setItemTranslation(id: "b", text: "出口", show: true).applied(to: start))
        XCTAssertEqual(typed.items[1].translation, "出口")
        XCTAssertEqual(typed.items[1].decision, .shown)
        XCTAssertEqual(typed.items[1].reason, .userShown)
        // Without `show` a hidden item stays hidden.
        let quiet = try XCTUnwrap(ScreenTextEdit.setItemTranslation(id: "b", text: "出口", show: false).applied(to: start))
        XCTAssertEqual(quiet.items[1].decision, .hidden)
        XCTAssertEqual(quiet.items[1].reason, .notSelected)
        // The same text with `show` still shows.
        let same = try XCTUnwrap(ScreenTextEdit.setItemTranslation(id: "a", text: "营业中", show: true)
            .applied(to: try XCTUnwrap(start.settingItem("a", shown: false))))
        XCTAssertTrue(same.items[0].isShown)
    }

    func testARepeatedIdChangesEveryRecordThatCarriesIt() throws {
        let start = document(items: [item("a"), item("a", "海报", box: poster)])
        let hidden = try XCTUnwrap(start.settingItem("a", shown: false))
        XCTAssertEqual(hidden.items.map(\.reason), [.userHidden, .userHidden])
    }

    // MARK: Untrusted text and links

    func testOnlyWebAddressesAreSources() {
        XCTAssertEqual(ScreenTextEdit.webURL(" https://example.com/a?b=c ")?.absoluteString, "https://example.com/a?b=c")
        XCTAssertEqual(ScreenTextEdit.webURL("HTTP://Example.com")?.host?.lowercased(), "example.com")
        for bad in [
            "", "example.com", "javascript:alert(1)", "file:///etc/passwd", "ftp://example.com/a",
            "x-apple.systempreferences:com.apple.preference", "moongate://open", "https://", "http:///path",
            "https://user:secret@example.com", "https://exa mple.com", "https://example.com/\u{0007}",
            "data:text/html,hi", "https://example.com/" + String(repeating: "a", count: 3000),
        ] {
            XCTAssertNil(ScreenTextEdit.webURL(bad), bad)
        }
        XCTAssertEqual(
            ScreenTextEdit.sourceURL(of: gloss(sources: ["javascript:alert(1)", "维基百科", "https://example.org/x"]))?.absoluteString,
            "https://example.org/x", "the first one that is a web address"
        )
        XCTAssertNil(ScreenTextEdit.sourceURL(of: gloss(sources: ["file:///tmp/a"])))
    }

    func testListedTextIsOneCappedLine() {
        XCTAssertEqual(ScreenTextEdit.displayLine("第一行\n第二行\u{202E}\u{0000}"), "第一行 第二行")
        XCTAssertEqual(ScreenTextEdit.displayLine(String(repeating: "a", count: 500)).count, ScreenTextEdit.maximumDisplayLength)
    }

    // MARK: Saving

    private func futureFile() throws -> Data {
        let json = """
        {
          "schemaVersion": 1,
          "targetLanguage": "zh-Hans",
          "futureTop": {"kept": [1, 2, 3]},
          "items": [
            {"id": "a", "start": 0, "end": 5, "box": {"x": 0.2, "y": 0.4, "width": 0.2, "height": 0.05},
             "original": "OPEN", "translation": "营业中", "decision": "shown", "reason": "important",
             "userEdited": false, "vertical": false, "futureItem": "kept", "tracking": {"points": [0.1, 0.2]}},
            {"id": "b", "start": 6, "end": 9, "box": {"x": 0.6, "y": 0.1, "width": 0.2, "height": 0.05},
             "original": "SALE", "translation": "特卖", "decision": "pinned", "reason": "futureReason",
             "userEdited": false, "vertical": false, "futureItem": 7}
          ],
          "glosses": [
            {"id": "g", "term": "NASA", "gloss": "美国航天局", "sources": ["https://example.com/nasa"],
             "cueKey": {"index": 0, "startMilliseconds": 0}, "verified": true, "userRemoved": false, "futureGloss": ["kept"]}
          ],
          "stages": {"recognised": {"completedAt": 700000000, "futureStage": true}, "selected": {}, "glossed": {},
                     "futureStep": {"done": true}}
        }
        """
        return Data(json.utf8)
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testSavingAnEditKeepsEverythingThisBuildDoesNotUnderstand() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Talk.zh-Hans.screen.json")
        try futureFile().write(to: url)
        let read = try XCTUnwrap(ScreenTextDocument.load(from: url))

        var edited = try XCTUnwrap(ScreenTextEdit.setItemShown(id: "a", shown: false).applied(to: read))
        edited = try XCTUnwrap(ScreenTextEdit.setItemTranslation(id: "a", text: "开门了", show: false).applied(to: edited))
        edited = try XCTUnwrap(ScreenTextEdit.setGlossRemoved(id: "g", removed: true).applied(to: edited))
        try ScreenTextEditSave.write(edited, to: url)

        let before = try object(futureFile())
        let after = try object(Data(contentsOf: url))
        XCTAssertEqual(after["futureTop"] as? NSDictionary, before["futureTop"] as? NSDictionary)
        XCTAssertEqual(after["stages"] as? NSDictionary, before["stages"] as? NSDictionary, "stage markers and unknown stages")

        let items = try XCTUnwrap(after["items"] as? [[String: Any]])
        XCTAssertEqual(items[0]["decision"] as? String, "hidden")
        XCTAssertEqual(items[0]["reason"] as? String, "userHidden")
        XCTAssertEqual(items[0]["userEdited"] as? Bool, true)
        XCTAssertEqual(items[0]["translation"] as? String, "开门了")
        XCTAssertEqual(items[0]["futureItem"] as? String, "kept")
        XCTAssertEqual(items[0]["tracking"] as? NSDictionary, ["points": [0.1, 0.2]])
        let untouched = try XCTUnwrap(before["items"] as? [[String: Any]])[1]
        XCTAssertEqual(items[1] as NSDictionary, untouched as NSDictionary, "an unknown decision and reason stay as written")

        let glosses = try XCTUnwrap(after["glosses"] as? [[String: Any]])
        XCTAssertEqual(glosses[0]["userRemoved"] as? Bool, true)
        XCTAssertEqual(glosses[0]["futureGloss"] as? [String], ["kept"])

        // What was saved reads back as what was shown.
        XCTAssertEqual(ScreenTextDocument.load(from: url), edited)

        // An edit made on the document in memory (as the player holds it
        // between saves) still keeps them.
        let again = try XCTUnwrap(ScreenTextEdit.setItemShown(id: "a", shown: true).applied(to: edited))
        try ScreenTextEditSave.write(again, to: url)
        let later = try XCTUnwrap(try object(Data(contentsOf: url))["items"] as? [[String: Any]])
        XCTAssertEqual(later[0]["reason"] as? String, "userShown")
        XCTAssertEqual(later[0]["futureItem"] as? String, "kept")
        XCTAssertEqual(later[1] as NSDictionary, untouched as NSDictionary)
    }

    func testAFailedSaveLeavesTheFileAsItWas() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Talk.zh-Hans.screen.json")
        try futureFile().write(to: url)
        let read = try XCTUnwrap(ScreenTextDocument.load(from: url))
        let edited = try XCTUnwrap(read.settingItem("a", shown: false))

        struct Full: Error {}
        XCTAssertThrowsError(try ScreenTextEditSave.write(edited, to: url) { _, _ in throw Full() })
        XCTAssertEqual(try Data(contentsOf: url), try futureFile())

        // The real write, failing on a file that exists: nothing new can be
        // put into the folder, while the file itself could still be written
        // over in place. A write in one step fails and leaves every byte; a
        // write in place would go through and change the file.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        try XCTSkipIf(getuid() == 0, "root writes anywhere")
        XCTAssertTrue(FileManager.default.isWritableFile(atPath: url.path))
        XCTAssertThrowsError(try ScreenTextEditSave.write(edited, to: url))
        XCTAssertEqual(try Data(contentsOf: url), try futureFile(), "the file is as it was, byte for byte")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)

        // The real write replaces the file in one step, and fails loudly
        // where it cannot write at all.
        let nowhere = folder.appendingPathComponent("missing/Talk.zh-Hans.screen.json")
        XCTAssertThrowsError(try ScreenTextEditSave.write(edited, to: nowhere))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nowhere.path))
        var written: [URL] = []
        try ScreenTextEditSave.write(edited, to: url) { data, target in
            written.append(target)
            XCTAssertEqual(ScreenTextDocument.decode(data), edited)
        }
        XCTAssertEqual(written, [url])
    }

    func testASavedEditMarksAnEarlierBurnedVideoStale() throws {
        let processing = ProcessingSummary(
            state: .completed, stage: .complete, progress: 1,
            configuration: LibraryProcessingConfiguration(targetLanguage: "zh-Hans")
        )
        let version = LibraryVersion(number: 1, processing: processing, artifacts: [
            try LibraryArtifact(role: .video, relativePath: "Talk/Talk.mp4"),
            try LibraryArtifact(
                role: .renderedVideo, relativePath: "Talk/Talk（字幕版）.mp4", modifiedAt: Date(timeIntervalSince1970: 1_000)
            ),
        ])
        let stored = MoongateCore.LibraryItem(title: "Talk", versions: [version])
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(version))

        let recorded = try XCTUnwrap(ScreenTextEditSave.record(
            in: stored, versionID: version.id, at: Date(timeIntervalSince1970: 2_000)
        ))
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(recorded.versions[0]), "成片未含最新修改")
        XCTAssertEqual(recorded.versions[0].artifacts, version.artifacts)
        XCTAssertNil(ScreenTextEditSave.record(in: stored, versionID: UUID()))
    }

    // MARK: The mark survives subtitle corrections

    /// A translated video in `folder` with a burned copy made at `burn`, and
    /// the screen text file beside its subtitle.
    private func burnedTalk(burn: Date, number: Int = 1) throws -> (item: MoongateCore.LibraryItem, screenText: URL) {
        let srt = folder.appendingPathComponent("Talk/Talk.en.zh-Hans.srt")
        try FileManager.default.createDirectory(at: srt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "1\n00:00:00,000 --> 00:00:02,000\n你好\nHello\n\n2\n00:00:02,000 --> 00:00:04,000\n世界\nWorld\n"
            .write(to: srt, atomically: true, encoding: .utf8)
        let processing = ProcessingSummary(
            state: .completed, stage: .complete, progress: 1,
            configuration: LibraryProcessingConfiguration(targetLanguage: "zh-Hans")
        )
        let version = LibraryVersion(number: number, processing: processing, artifacts: [
            try LibraryArtifact(role: .translatedSubtitle, relativePath: "Talk/Talk.en.zh-Hans.srt"),
            try LibraryArtifact(role: .renderedVideo, relativePath: "Talk/Talk（字幕版）.mp4", modifiedAt: burn),
        ])
        return (
            MoongateCore.LibraryItem(title: "Talk", versions: [version]),
            ScreenTextDocument.sidecarURL(forTranslatedSubtitle: srt)
        )
    }

    /// Corrects the first cue at `time`, then puts everything back: the
    /// subtitle is as produced again.
    private func correctAndRestore(_ item: MoongateCore.LibraryItem, at time: Date) throws -> MoongateCore.LibraryItem {
        let version = try XCTUnwrap(item.latestVersion)
        let root = folder!
        let loaded = try XCTUnwrap(SubtitleDocument.load(for: version) { LibraryFileLocation.url(for: $0, root: root) })
        let key = try XCTUnwrap(loaded.document.key(at: 0))
        let edit = try SubtitleRevisionSave.write(.edit(key, original: "Hello", translation: "您好"), item: item, root: root, now: time)
        let edited = try XCTUnwrap(try SubtitleRevisionSave.record(edit, in: item, root: root))
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(try XCTUnwrap(edited.latestVersion)))
        let restore = try SubtitleRevisionSave.write(.restoreAll, item: edited, root: root, now: time.addingTimeInterval(10))
        XCTAssertFalse(restore.document.hasRevisions)
        return try XCTUnwrap(try SubtitleRevisionSave.record(restore, in: edited, root: root))
    }

    func testRestoringTheSubtitleKeepsTheMarkOfAScreenTextEdit() throws {
        let burn = Date(timeIntervalSince1970: 1_000)
        let (stored, url) = try burnedTalk(burn: burn)
        let produced = document(items: [item("a")], glosses: [gloss()])
        try ScreenTextEditSave.write(produced, to: url)

        // Without an edit of the screen text, restoring the subtitle takes
        // the mark away again, as it always did.
        let plain = try correctAndRestore(stored, at: Date())
        XCTAssertNil(plain.latestVersion?.subtitlesRevisedAt)
        XCTAssertFalse(SubtitleRevisionMark.burnIsStale(try XCTUnwrap(plain.latestVersion)))

        // The person hides a translation: the burned video lacks that.
        let hidden = try XCTUnwrap(ScreenTextEdit.setItemShown(id: "a", shown: false).applied(to: produced))
        try ScreenTextEditSave.write(hidden, to: url)
        let editedAt = Date()
        let marked = try XCTUnwrap(ScreenTextEditSave.record(in: plain, versionID: stored.versions[0].id, at: editedAt))
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(marked.versions[0]))

        // A cue corrected and restored afterwards: the picture still shows
        // what the person hid, so the mark stays.
        let restored = try correctAndRestore(marked, at: editedAt.addingTimeInterval(60))
        let version = try XCTUnwrap(restored.latestVersion)
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(version), "成片未含最新修改")
        XCTAssertEqual(version.subtitlesRevisedAt, SubtitleDocument.modificationDate(url), "the date of the screen text edit")

        // A gloss taken out counts the same way.
        try ScreenTextEditSave.write(try XCTUnwrap(produced.settingGloss("g", removed: true)), to: url)
        XCTAssertTrue(SubtitleRevisionMark.burnIsStale(
            try XCTUnwrap(try correctAndRestore(marked, at: editedAt.addingTimeInterval(120)).latestVersion)
        ))

        // A burned video made after the screen text edit carries it: only
        // the subtitle corrections count then.
        let (later, _) = try burnedTalk(burn: Date().addingTimeInterval(3_600))
        try ScreenTextEditSave.write(hidden, to: url)
        let exported = try correctAndRestore(later, at: Date().addingTimeInterval(7_200))
        XCTAssertNil(exported.latestVersion?.subtitlesRevisedAt)
    }

    func testTheMarkAfterASubtitleSaveKnowsAboutScreenTextEdits() throws {
        let (stored, url) = try burnedTalk(burn: Date(timeIntervalSince1970: 1_000))
        let version = stored.versions[0]
        let clean = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0, end: 2, original: "Hello", translation: "你好"),
        ])
        func mark(screenTextEditedAt: Date?) -> Date? {
            SubtitleRevisionMark.revisedAt(
                after: clean, earliestBefore: Date(timeIntervalSince1970: 3_000), version: version,
                now: Date(timeIntervalSince1970: 4_000), screenTextEditedAt: screenTextEditedAt
            )
        }
        XCTAssertNil(mark(screenTextEditedAt: nil))
        XCTAssertNil(mark(screenTextEditedAt: Date(timeIntervalSince1970: 500)), "edited before the video was made")
        XCTAssertEqual(mark(screenTextEditedAt: Date(timeIntervalSince1970: 2_000)), Date(timeIntervalSince1970: 2_000))

        // Only a file that carries the person's edits has such a date.
        let produced = document(items: [item("a")], glosses: [gloss()])
        XCTAssertFalse(produced.hasUserEdits)
        XCTAssertNil(ScreenTextEditSave.outstandingEditDate(at: url), "no file")
        try ScreenTextEditSave.write(produced, to: url)
        XCTAssertNil(ScreenTextEditSave.outstandingEditDate(at: url), "as produced")
        let hidden = try XCTUnwrap(produced.settingItem("a", shown: false))
        XCTAssertTrue(hidden.hasUserEdits)
        XCTAssertTrue(try XCTUnwrap(produced.settingGloss("g", removed: true)).hasUserEdits)
        try ScreenTextEditSave.write(hidden, to: url)
        XCTAssertEqual(ScreenTextEditSave.outstandingEditDate(at: url), SubtitleDocument.modificationDate(url))

        // A screen text edit recorded while a subtitle save was on its way
        // is not lost to that save's older view.
        let root = folder!
        let loaded = try XCTUnwrap(SubtitleDocument.load(for: version) { LibraryFileLocation.url(for: $0, root: root) })
        let key = try XCTUnwrap(loaded.document.key(at: 0))
        let savedAt = Date(timeIntervalSince1970: 5_000)
        try ScreenTextEditSave.write(produced, to: url)
        let edit = try SubtitleRevisionSave.write(.edit(key, original: "Hello", translation: "您好"), item: stored, root: root, now: savedAt)
        let edited = try XCTUnwrap(try SubtitleRevisionSave.record(edit, in: stored, root: root))
        let restore = try SubtitleRevisionSave.write(.restoreAll, item: edited, root: root, now: savedAt)
        XCTAssertNil(try XCTUnwrap(try SubtitleRevisionSave.record(restore, in: edited, root: root)).versions[0].subtitlesRevisedAt)
        let meanwhile = try XCTUnwrap(ScreenTextEditSave.record(in: edited, versionID: version.id, at: savedAt.addingTimeInterval(1)))
        let recorded = try XCTUnwrap(try SubtitleRevisionSave.record(restore, in: meanwhile, root: root))
        XCTAssertEqual(recorded.versions[0].subtitlesRevisedAt, savedAt.addingTimeInterval(1))
    }

    // MARK: An edit goes back to the file it was read from

    func testAnEditedDocumentIsSavedOnlyWhereItWasReadFrom() throws {
        let (stored, url) = try burnedTalk(burn: Date(timeIntervalSince1970: 1_000))
        let source = try XCTUnwrap(SubtitleSource(item: stored, root: folder))
        let origin = try XCTUnwrap(ScreenTextOrigin(source))
        XCTAssertEqual(origin.url, url.standardizedFileURL)
        XCTAssertEqual(ScreenTextOrigin.saveURL(for: origin, in: source), url.standardizedFileURL)

        // The video was processed again: the latest version is another one,
        // even with its files at the same paths.
        var rerun = stored
        rerun.versions.append(try burnedTalk(burn: Date(), number: 2).item.versions[0])
        let newer = try XCTUnwrap(SubtitleSource(item: rerun, root: folder))
        XCTAssertNotEqual(newer.version.id, source.version.id)
        XCTAssertEqual(newer.screenTextURL, source.screenTextURL)
        XCTAssertNil(ScreenTextOrigin.saveURL(for: origin, in: newer), "an old document never replaces a new one")
        XCTAssertNotNil(ScreenTextOrigin.saveURL(for: ScreenTextOrigin(newer), in: newer))

        // The same version, its screen text now elsewhere.
        XCTAssertNil(ScreenTextOrigin.saveURL(
            for: ScreenTextOrigin(versionID: source.version.id, url: folder.appendingPathComponent("Other.screen.json")),
            in: source
        ))
        // Not read from the library, or no source any more.
        XCTAssertNil(ScreenTextOrigin.saveURL(for: nil, in: source))
        XCTAssertNil(ScreenTextOrigin.saveURL(for: origin, in: nil))
    }

    func testAnEditMadeWhileANewVersionLoadsKeepsItsOldOrigin() async throws {
        let session = PlaybackSession(defaults: defaults)
        let old = ScreenTextOrigin(versionID: UUID(), url: folder.appendingPathComponent("v1.screen.json"))
        let new = ScreenTextOrigin(versionID: UUID(), url: folder.appendingPathComponent("v2.screen.json"))
        let first = document(items: [item("a")])
        let second = document(items: [item("a", "新译文"), item("b", "海报", box: poster)])

        session.loadSubtitle(key: "v1", screenTextOrigin: old, screenText: { first }) { nil }
        for _ in 0 ..< 200 where session.screenText != first { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(session.screenTextOrigin, old)

        // The new version's files are being read; the person edits what is
        // still on screen. The save is asked to write to the old file's
        // place, which the library refuses (see the test above).
        let gate = DispatchSemaphore(value: 0)
        session.loadSubtitle(key: "v2", screenTextOrigin: new, screenText: { gate.wait(); return second }) { nil }
        var origins: [ScreenTextOrigin?] = []
        session.editScreenText(.setItemShown(id: "a", shown: false)) { _ in
            origins.append(session.screenTextOrigin)
            gate.signal()
            // Time for the read to land while this save is still out.
            try? await Task.sleep(nanoseconds: 100_000_000)
            return false
        }
        await session.settleScreenTextEdits()
        XCTAssertEqual(origins, [old], "the document goes with the file it was read from")

        // The refused edit is gone; the new version's document is shown and
        // edits of it go to the new file.
        for _ in 0 ..< 200 where session.screenText != second { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(session.screenText, second)
        XCTAssertEqual(session.screenTextOrigin, new)
    }

    // MARK: Why editing is off

    func testADisabledControlOnlySaysToWaitWhenWaitingHelps() {
        XCTAssertNil(ScreenTextEditing.lock(isTaskActive: false, isExporting: false, isUnsaved: false))
        XCTAssertEqual(ScreenTextEditing.lock(isTaskActive: true, isExporting: false, isUnsaved: false), .busy)
        XCTAssertEqual(ScreenTextEditing.lock(isTaskActive: false, isExporting: true, isUnsaved: false), .busy)
        // A library that cannot be opened: no task will end.
        XCTAssertEqual(ScreenTextEditing.lock(isTaskActive: false, isExporting: false, isUnsaved: true), .unavailable)
        XCTAssertEqual(ScreenTextEditing.lock(isTaskActive: true, isExporting: true, isUnsaved: true), .unavailable)

        XCTAssertEqual(ScreenTextEditing.Lock.busy.helpKey, L.ScreenText.editBusy)
        XCTAssertNil(ScreenTextEditing.Lock.unavailable.helpKey, "nothing to wait for")
        XCTAssertTrue(ScreenTextEditing(lock: nil) { _ in }.canEdit)
        XCTAssertFalse(ScreenTextEditing(lock: .busy) { _ in }.canEdit)
        XCTAssertEqual(ScreenTextEditing.readOnly.lock, .unavailable)
    }

    func testScreenTextIsNotEditedWhileTheSubtitleClockIsRepaired() {
        // The repair moves the glosses to the new cue starts; a save from the
        // document read before would put them back on the old ones.
        XCTAssertEqual(ScreenTextEditing.lock(isTaskActive: false, isExporting: false, isUnsaved: false, isRetiming: true), .retiming)
        XCTAssertEqual(ScreenTextEditing.lock(isTaskActive: true, isExporting: false, isUnsaved: false, isRetiming: true), .busy)
        XCTAssertEqual(ScreenTextEditing.lock(isTaskActive: false, isExporting: false, isUnsaved: true, isRetiming: true), .unavailable)
        XCTAssertEqual(ScreenTextEditing.Lock.retiming.helpKey, L.Revisions.retiming, "waiting helps")
        XCTAssertFalse(ScreenTextEditing(lock: .retiming) { _ in }.canEdit)
    }

    func testTheTranscriptSaysWhyCorrectionsWaitForTheClockRepair() {
        XCTAssertEqual(TranscriptEditing.lockHelpKey(canEdit: false, lock: .retiming), L.Revisions.retiming)
        XCTAssertEqual(TranscriptEditing.lockHelpKey(canEdit: false, lock: .busy), L.Revisions.busy)
        XCTAssertNil(TranscriptEditing.lockHelpKey(canEdit: false, lock: .unavailable), "its own notice")
        XCTAssertNil(TranscriptEditing.lockHelpKey(canEdit: true, lock: nil))
        XCTAssertNil(TranscriptEditing.lockHelpKey(canEdit: true, lock: .retiming), "nothing is greyed out")
    }

    // MARK: A layer switched off

    func testTheListSaysWhenALayerIsSwitchedOff() {
        func notices(_ hasText: Bool, _ showsText: Bool, _ hasGlosses: Bool, _ showsGlosses: Bool) -> [ScreenTextLayerNotice] {
            ScreenTextLayerNotice.notices(
                hasScreenText: hasText, showsScreenText: showsText, hasGlosses: hasGlosses, showsGlosses: showsGlosses
            )
        }
        XCTAssertEqual(notices(true, true, true, true), [])
        XCTAssertEqual(notices(true, false, true, true), [.screenText])
        XCTAssertEqual(notices(true, true, true, false), [.glosses])
        XCTAssertEqual(notices(true, false, true, false), [.screenText, .glosses])
        // Nothing to draw: the switch would change nothing, so nothing is said.
        XCTAssertEqual(notices(false, false, false, false), [])
        XCTAssertEqual(ScreenTextLayerNotice.screenText.nameKey, L.Subtitles.screenTextLayer)
        XCTAssertEqual(ScreenTextLayerNotice.glosses.nameKey, L.Subtitles.glossLayer)
        XCTAssertEqual(
            String(format: LocalizedStrings.string(L.ScreenText.layerOff, language: .zhHans),
                   LocalizedStrings.string(L.Subtitles.screenTextLayer, language: .zhHans)),
            "画面翻译已关闭"
        )

        // The session's own switches feed it, and turning the layer on from
        // the list clears the notice.
        let session = PlaybackSession(defaults: defaults)
        session.setScreenText(document(items: [item("a")]))
        session.setShowsScreenText(false)
        XCTAssertEqual(notices(session.hasScreenText, session.showsScreenText, session.hasGlosses, session.showsGlosses), [.screenText])
        session.setShowsScreenText(true)
        XCTAssertEqual(notices(session.hasScreenText, session.showsScreenText, session.hasGlosses, session.showsGlosses), [])
    }

    // MARK: Reason labels

    func testEveryKnownReasonReadsInPlainWordsInAllThreeLanguages() {
        let reasons = ScreenTextDocument.Reason.known.union([.notSelected])
        XCTAssertEqual(Set(ScreenTextReasonLabel.keys.keys), reasons, "a new reason needs its words")
        var keys = Set<String>()
        for reason in reasons {
            let key = ScreenTextReasonLabel.key(for: reason)
            XCTAssertNotEqual(key, L.ScreenText.whyUnknown, reason.rawValue)
            keys.insert(key)
        }
        XCTAssertEqual(keys.count, reasons.count, "each reason has words of its own")

        XCTAssertEqual(
            ScreenTextReasonLabel.key(for: ScreenTextDocument.Reason(rawValue: "somethingNewer")), L.ScreenText.whyUnknown
        )
        XCTAssertEqual(LocalizedStrings.string(L.ScreenText.whyUnknown, language: .zhHans), "未显示")

        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            for key in keys.union([L.ScreenText.whyUnknown, L.ScreenText.whyNoTranslation]) {
                let text = LocalizedStrings.string(key, language: language)
                XCTAssertNotEqual(text, key, "\(key) is missing in \(language)")
                XCTAssertFalse(text.trimmingCharacters(in: .whitespaces).isEmpty)
                XCTAssertFalse(text.contains("\n"))
            }
        }
        // The unknown label is not a raw value in disguise.
        XCTAssertFalse(LocalizedStrings.string(L.ScreenText.whyUnknown, language: .en).contains("somethingNewer"))
    }

    func testTheListsWordsExistInAllThreeLanguages() {
        let keys = [
            L.ScreenText.listTab, L.ScreenText.listItemsSection, L.ScreenText.listGlossesSection,
            L.ScreenText.listShowAll, L.ScreenText.listShowAllHelp, L.ScreenText.listEmpty,
            L.ScreenText.itemToggle, L.ScreenText.itemShow, L.ScreenText.itemHide, L.ScreenText.itemEdit,
            L.ScreenText.itemUntranslated, L.ScreenText.itemShownValue,
            L.ScreenText.glossOpenSource, L.ScreenText.glossOpenSourceLabel, L.ScreenText.glossRemove,
            L.ScreenText.glossRestore, L.ScreenText.glossRemoveLabel, L.ScreenText.glossRestoreLabel,
            L.ScreenText.glossUnverified, L.ScreenText.glossRemoved,
            L.ScreenText.editBusy, L.ScreenText.editUnavailable, L.ScreenText.editOutdated,
            L.ScreenText.layerOff, L.ScreenText.layerTurnOn, L.ScreenText.layerTurnOnLabel,
        ]
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            for key in keys {
                XCTAssertNotEqual(LocalizedStrings.string(key, language: language), key, "\(key) is missing in \(language)")
            }
        }
        XCTAssertEqual(LocalizedStrings.string(L.ScreenText.listTab, language: .zhHans), "画面翻译")
        XCTAssertEqual(LocalizedStrings.string(L.ScreenText.listGlossesSection, language: .zhHans), "名词注释")
        XCTAssertEqual(LocalizedStrings.string(L.ScreenText.listShowAll, language: .zhHans), "显示全部")
        XCTAssertEqual(LocalizedStrings.string(L.ScreenText.glossUnverified, language: .zhHans), "没有来源，未显示")
        // The labels with a name in them take exactly one.
        for key in [
            L.ScreenText.itemToggle, L.ScreenText.glossOpenSourceLabel, L.ScreenText.glossRemoveLabel,
            L.ScreenText.glossRestoreLabel, L.ScreenText.layerOff, L.ScreenText.layerTurnOnLabel,
        ] {
            for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
                XCTAssertEqual(LocalizedStrings.string(key, language: language).components(separatedBy: "%@").count, 2, key)
            }
        }
    }

    // MARK: The list

    func testByDefaultTheListShowsWhatIsShownAndWhatThePersonTouched() {
        let screen = document(
            items: [
                item("late", start: 8, end: 12),
                item("decorative", start: 1, end: 3, decision: .hidden, reason: .decorative),
                item("mine", start: 2, end: 4, decision: .hidden, reason: .userHidden, edited: true),
                item("first", box: poster, start: 0, end: 2),
                item("retyped", "新译文", start: 5, end: 6, decision: .hidden, reason: .tooSmall, edited: true),
                item("newer", start: 6, end: 7, decision: .hidden, reason: ScreenTextDocument.Reason(rawValue: "somethingNewer")),
            ],
            glosses: [
                gloss("late", term: "NASA", start: 9),
                gloss("unchecked", term: "某人", verified: false, start: 1),
                gloss("nosource", term: "某事", sources: [" "], start: 2),
                gloss("removed", term: "某梗", removed: true, start: 3),
                gloss("first", start: 0),
            ]
        )

        let standard = ScreenTextList.make(document: screen, showsAll: false)
        XCTAssertEqual(standard.items.map(\.itemID), ["first", "mine", "retyped", "late"], "by time")
        XCTAssertEqual(standard.items.map(\.isOn), [true, false, false, true])
        XCTAssertEqual(standard.items.map(\.isDrawn), [true, false, false, true])
        XCTAssertEqual(standard.items.map(\.whyKey), [nil, L.ScreenText.whyUserHidden, L.ScreenText.whyTooSmall, nil])
        XCTAssertEqual(standard.items.map(\.isEdited), [false, true, true, false])
        XCTAssertEqual(standard.items.map(\.time), ["0:00", "0:02", "0:05", "0:08"])
        XCTAssertEqual(standard.glosses.map(\.glossID), ["first", "removed", "late"])
        XCTAssertEqual(standard.glosses.map(\.state), [.shown, .removed, .shown])
        XCTAssertEqual(standard.glosses.first?.source?.absoluteString, "https://example.com/altman")
        // Rows are told apart by their place in the document.
        XCTAssertEqual(standard.items.map(\.id), [.item(3), .item(2), .item(4), .item(0)])
        XCTAssertEqual(standard.glosses.map(\.id), [.gloss(4), .gloss(3), .gloss(0)])

        let everything = ScreenTextList.make(document: screen, showsAll: true)
        XCTAssertEqual(everything.items.map(\.itemID), ["first", "decorative", "mine", "retyped", "newer", "late"])
        XCTAssertEqual(everything.items[1].whyKey, L.ScreenText.whyDecorative)
        XCTAssertEqual(everything.items[4].whyKey, L.ScreenText.whyUnknown, "a reason from a later version")
        XCTAssertEqual(everything.glosses.map(\.glossID), ["first", "unchecked", "nosource", "removed", "late"])
        XCTAssertEqual(everything.glosses.map(\.state), [.shown, .unverified, .unverified, .removed, .shown])

        XCTAssertTrue(ScreenTextList.make(document: nil, showsAll: true).isEmpty)
        let nothingShown = document(items: [item("x", decision: .hidden)])
        XCTAssertTrue(ScreenTextList.make(document: nothingShown, showsAll: false).isEmpty)
        XCTAssertFalse(ScreenTextList.make(document: nothingShown, showsAll: true).isEmpty)
    }

    func testARowSaysWhenItsTranslationFoundNoPlace() {
        let screen = document(items: [
            item("fits"),
            item("crowded", box: poster),
            item("untranslated", nil, start: 6, end: 8),
            item("wasCrowded", start: 9, end: 12, decision: .hidden, reason: .capExceeded),
        ])
        // As the placement left them: one found no room, one found it again.
        var planned = screen.items
        planned[1].decision = .hidden
        planned[1].reason = .noRoom
        planned[3].decision = .shown
        planned[3].reason = .important

        let list = ScreenTextList.make(document: screen, planned: planned, showsAll: false)
        XCTAssertEqual(list.items.map(\.itemID), ["fits", "crowded", "untranslated", "wasCrowded"])
        XCTAssertEqual(list.items.map(\.isOn), [true, true, true, true], "the switch says what is wanted")
        XCTAssertEqual(list.items.map(\.isDrawn), [true, false, false, true])
        XCTAssertEqual(list.items.map(\.whyKey), [nil, L.ScreenText.whyNoRoom, L.ScreenText.whyNoTranslation, nil])

        // Before the placement ran, and with a plan for another document,
        // the document's own decisions are what is known.
        let stalePlans: [[Item]] = [[], Array(planned.dropLast()), Array(planned.reversed())]
        for stale in stalePlans {
            let unplanned = ScreenTextList.make(document: screen, planned: stale, showsAll: false)
            XCTAssertEqual(unplanned.items.map(\.isDrawn), [true, true, false, false])
            XCTAssertEqual(unplanned.items[3].whyKey, L.ScreenText.whyCapExceeded)
        }
    }

    func testATextThePersonShowedThatFindsNoRoomStaysTheirs() throws {
        // Where the subtitles go: no label fits beside it.
        let low = Box(x: 0.3, y: 0.8, width: 0.2, height: 0.05)
        let layout = SubtitleLayout(aspect: 16.0 / 9.0)
        let screen = try XCTUnwrap(
            document(items: [item("low", box: low, decision: .hidden, reason: .decorative)]).settingItem("low", shown: true)
        )
        let plan = ScreenTextPlacement.plan(items: screen.items, layout: layout)
        XCTAssertTrue(plan.labels.isEmpty)
        // Left out of this plan only, as the placement leaves anything it has no room for.
        XCTAssertEqual(plan.items[0].reason, .noRoom)
        XCTAssertEqual(screen.items[0].reason, .userShown, "the person's choice is not touched")
        let list = ScreenTextList.make(document: screen, planned: plan.items, showsAll: false)
        XCTAssertEqual(list.items.map(\.isOn), [true])
        XCTAssertEqual(list.items.map(\.isDrawn), [false])
        XCTAssertEqual(list.items.map(\.whyKey), [L.ScreenText.whyNoRoom])
        // With room, it is drawn.
        let top = SubtitleLayout(aspect: 16.0 / 9.0, alignment: SubtitleLayout.topAlignment)
        XCTAssertEqual(ScreenTextPlacement.plan(items: screen.items, layout: top).labels.map(\.itemID), ["low"])
    }

    func testListedTextIsFlattenedAndLinksAreWebAddressesOnly() {
        var odd = item("a", "第一行\n第二行")
        odd.original = "OPEN\u{2028}NOW\u{0000}"
        var note = gloss(sources: ["javascript:alert(1)"])
        note.term = "山姆\n奥特曼"
        let list = ScreenTextList.make(document: document(items: [odd], glosses: [note]), showsAll: true)
        XCTAssertEqual(list.items[0].translation, "第一行 第二行")
        XCTAssertEqual(list.items[0].original, "OPEN NOW")
        XCTAssertEqual(list.glosses[0].term, "山姆 奥特曼")
        XCTAssertNil(list.glosses[0].source, "no button for anything but http and https")
        XCTAssertEqual(list.glosses[0].state, .shown, "it has a source, just not one to open")
    }

    func testEndingTheEditor() {
        let draft = ScreenTextEditDraft(row: .item(0), itemID: "a", translation: "营业中")
        XCTAssertEqual(
            ScreenTextEditorEnd.submit.edit(for: draft, text: " 开门了\n"),
            .setItemTranslation(id: "a", text: "开门了", show: false)
        )
        XCTAssertEqual(
            ScreenTextEditorEnd.leave.edit(for: draft, text: "开门了"),
            .setItemTranslation(id: "a", text: "开门了", show: false), "leaving the field keeps what was typed"
        )
        XCTAssertNil(ScreenTextEditorEnd.submit.edit(for: draft, text: "营业中 "), "nothing changed")
        XCTAssertEqual(
            ScreenTextEditorEnd.submit.edit(for: draft, text: "  "),
            .setItemTranslation(id: "a", text: "", show: false), "Return on an emptied field hides the text"
        )
        XCTAssertNil(ScreenTextEditorEnd.leave.edit(for: draft, text: ""), "leaving never hides anything")

        // Opened by turning on a text without a translation.
        let blank = ScreenTextEditDraft(row: .item(1), itemID: "b", translation: "", showsAfterSave: true)
        XCTAssertEqual(
            ScreenTextEditorEnd.submit.edit(for: blank, text: "出口"),
            .setItemTranslation(id: "b", text: "出口", show: true)
        )
        XCTAssertNil(ScreenTextEditorEnd.submit.edit(for: blank, text: ""), "still nothing to show or hide")
    }

    // MARK: The inspector's switcher

    func testWithoutAScreenTextDocumentThereIsNoSwitcherEntry() {
        XCTAssertFalse(ScreenTextList.isAvailable(nil))
        XCTAssertFalse(ScreenTextList.isAvailable(document()), "a file with nothing in it lists nothing")
        XCTAssertTrue(ScreenTextList.isAvailable(document(items: [item("a", decision: .hidden)])))
        XCTAssertTrue(ScreenTextList.isAvailable(document(glosses: [gloss(verified: false)])))

        XCTAssertEqual(PlayerInspectorTab.available(hasScreenText: false), [.transcript, .info], "as before the feature")
        XCTAssertEqual(PlayerInspectorTab.available(hasScreenText: true), [.transcript, .screenText, .info])
        // The remembered tab of another video does not strand this one.
        XCTAssertEqual(PlayerInspectorTab.screenText.shown(hasScreenText: false), .transcript)
        XCTAssertEqual(PlayerInspectorTab.screenText.shown(hasScreenText: true), .screenText)
        XCTAssertEqual(PlayerInspectorTab.info.shown(hasScreenText: false), .info)
        XCTAssertEqual(PlayerInspectorTab(rawValue: "transcript"), .transcript, "what is remembered keeps its meaning")
        XCTAssertEqual(PlayerInspectorTab(rawValue: "info"), .info)

        let session = PlaybackSession(defaults: defaults)
        XCTAssertFalse(ScreenTextList.isAvailable(session.screenText))
        session.setScreenText(document(items: [item("a")]))
        XCTAssertTrue(ScreenTextList.isAvailable(session.screenText))
    }

    // MARK: The player follows

    func testAnEditShowsAtOnceAndIsSavedInTheBackground() async throws {
        let session = PlaybackSession(defaults: defaults)
        let start = document(items: [item("a"), item("b", "海报", box: poster)], glosses: [gloss()])
        session.setScreenText(start)
        session.updateTime(1)
        XCTAssertEqual(session.activeScreenLabels.map(\.label.itemID), ["a", "b"])
        XCTAssertEqual(session.plannedScreenItems.map(\.isShown), [true, true])

        let saver = Saver()
        saver.holds = true
        XCTAssertTrue(session.editScreenText(.setItemShown(id: "a", shown: false), save: saver.save))
        // Before anything is written.
        XCTAssertEqual(session.activeScreenLabels.map(\.label.itemID), ["b"], "the overlay drops the label at once")
        XCTAssertEqual(session.screenText?.items[0].reason, .userHidden)
        XCTAssertEqual(session.plannedScreenItems.map(\.isShown), [false, true])
        XCTAssertTrue(session.hasPendingScreenTextEdits)
        let list = ScreenTextList.make(document: session.screenText, planned: session.plannedScreenItems, showsAll: false)
        XCTAssertEqual(list.items.map(\.isOn), [false, true], "the list shows it too")

        await Task.yield()
        saver.release()
        await session.settleScreenTextEdits()
        XCTAssertEqual(saver.saved, [try XCTUnwrap(start.settingItem("a", shown: false))])
        XCTAssertFalse(session.hasPendingScreenTextEdits)
        XCTAssertEqual(session.screenText?.items[0].reason, .userHidden)

        // An edit that changes nothing saves nothing.
        XCTAssertFalse(session.editScreenText(.setItemShown(id: "a", shown: false), save: saver.save))
        XCTAssertFalse(session.editScreenText(.setItemShown(id: "gone", shown: false), save: saver.save))
        XCTAssertEqual(saver.saved.count, 1)

        // A translation is redrawn with its new text.
        saver.holds = false
        XCTAssertTrue(session.editScreenText(.setItemTranslation(id: "b", text: "新海报", show: false), save: saver.save))
        XCTAssertEqual(session.activeScreenLabels.first?.label.lines, ["新海报"])
        await session.settleScreenTextEdits()
        XCTAssertEqual(saver.saved.count, 2)
    }

    func testRemovingAGlossTakesItOutOfTheSubtitleAtOnce() async {
        let session = PlaybackSession(defaults: defaults)
        session.setDocument(SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0, end: 3, original: "Sam Altman announced a new plan today", translation: "山姆·奥特曼今天宣布了新计划"),
        ]))
        session.setScreenText(document(glosses: [gloss()]))
        session.select(.translation)
        session.updateTime(1)
        XCTAssertEqual(session.currentGlossedTranslation, "山姆·奥特曼（OpenAI CEO）今天宣布了新计划")

        let saver = Saver()
        XCTAssertTrue(session.editScreenText(.setGlossRemoved(id: "g", removed: true), save: saver.save))
        XCTAssertNil(session.currentGlossedTranslation)
        XCTAssertTrue(session.editScreenText(.setGlossRemoved(id: "g", removed: false), save: saver.save))
        XCTAssertNotNil(session.currentGlossedTranslation)
        await session.settleScreenTextEdits()
        XCTAssertEqual(saver.saved.last?.glosses.map(\.userRemoved), [false])
    }

    func testAFailedSaveGoesBackToWhatTheFileHolds() async throws {
        let session = PlaybackSession(defaults: defaults)
        let start = document(items: [item("a"), item("b", "海报", box: poster)])
        session.setScreenText(start)
        session.updateTime(1)

        let saver = Saver()
        saver.holds = true
        saver.succeeds = false
        session.editScreenText(.setItemShown(id: "a", shown: false), save: saver.save)
        await Task.yield()
        // A second edit made while the first is still being written.
        session.editScreenText(.setItemShown(id: "b", shown: false), save: saver.save)
        XCTAssertTrue(session.activeScreenLabels.isEmpty)

        saver.release()
        await session.settleScreenTextEdits()
        XCTAssertEqual(session.screenText, start, "both rows are back as the file has them")
        XCTAssertEqual(session.activeScreenLabels.map(\.label.itemID), ["a", "b"])
        XCTAssertEqual(saver.saved.count, 1, "what was built on the failed edit is not written either")
        XCTAssertFalse(session.hasPendingScreenTextEdits)

        // The next edit starts from the file again, and is saved.
        saver.holds = false
        saver.succeeds = true
        session.editScreenText(.setItemShown(id: "b", shown: false), save: saver.save)
        await session.settleScreenTextEdits()
        XCTAssertEqual(saver.saved.last, try XCTUnwrap(start.settingItem("b", shown: false)))
        XCTAssertEqual(session.activeScreenLabels.map(\.label.itemID), ["a"])
    }

    func testEditsMadeDuringASaveGoOutTogetherInOrder() async throws {
        let session = PlaybackSession(defaults: defaults)
        let start = document(items: [item("a"), item("b", "海报", box: poster)], glosses: [gloss()])
        session.setScreenText(start)

        let saver = Saver()
        saver.holds = true
        session.editScreenText(.setItemShown(id: "a", shown: false), save: saver.save)
        await Task.yield()
        session.editScreenText(.setItemTranslation(id: "b", text: "新海报", show: false), save: saver.save)
        session.editScreenText(.setGlossRemoved(id: "g", removed: true), save: saver.save)
        XCTAssertEqual(saver.saved.count, 1, "one write at a time")

        saver.release()
        await session.settleScreenTextEdits()
        XCTAssertEqual(saver.saved.count, 2, "the two later edits in one write")
        XCTAssertEqual(saver.saved.last, session.screenText, "the file ends as what is shown")
        XCTAssertEqual(saver.saved.last?.items.map(\.translation), ["营业中", "新海报"])
        XCTAssertEqual(saver.saved.last?.items[0].reason, .userHidden)
        XCTAssertEqual(saver.saved.last?.glosses[0].userRemoved, true)
    }

    func testARereadDuringASaveDoesNotUndoTheEdit() async throws {
        let session = PlaybackSession(defaults: defaults)
        let start = document(items: [item("a"), item("b", "海报", box: poster)])
        session.setScreenText(start)
        let saver = Saver()
        saver.holds = true
        session.editScreenText(.setItemShown(id: "a", shown: false), save: saver.save)
        await Task.yield()

        // The library changed (an earlier save was recorded): the files are
        // read again while this edit is still on its way.
        let talk = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0, end: 3, original: "Hello", translation: "你好"),
        ])
        session.loadSubtitle(key: "v1", screenText: { start }) { talk }
        for _ in 0 ..< 200 where session.subtitleState != .loaded { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(session.document, talk)
        XCTAssertEqual(session.screenText?.items[0].reason, .userHidden, "the edit is newer than what was read")

        saver.release()
        await session.settleScreenTextEdits()
        XCTAssertEqual(session.screenText?.items[0].reason, .userHidden)

        // With nothing on its way, a read is taken as it is.
        session.loadSubtitle(key: "v2", screenText: { start }) { talk }
        for _ in 0 ..< 200 where session.screenText != start { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(session.screenText, start)
    }

    // MARK: Long documents

    private func crowd(_ count: Int) -> [Item] {
        (0 ..< count).map { index in
            item("i\(index)", "译文\(index)", box: index.isMultiple(of: 2) ? sign : poster,
                 start: Double(index) * 10, end: Double(index) * 10 + 5)
        }
    }

    /// Where the session's placements ran.
    private final class PlanThreads: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain: [Bool] = []

        func note() {
            let isMain = Thread.isMainThread
            lock.withLock { onMain.append(isMain) }
        }

        var ranOnMain: [Bool] { lock.withLock { onMain } }
    }

    private func watchPlans(of session: PlaybackSession) -> PlanThreads {
        let threads = PlanThreads()
        session.screenPlanner = { items, layout, subtitles in
            threads.note()
            return ScreenTextPlacement.plan(items: items, layout: layout, subtitles: subtitles)
        }
        return threads
    }

    func testALongDocumentIsPlacedOffTheMainThread() async {
        let session = PlaybackSession(defaults: defaults)
        let threads = watchPlans(of: session)
        let many = document(items: crowd(PlaybackSession.backgroundPlanThreshold + 1))
        session.setScreenText(many)
        XCTAssertEqual(session.screenPlanCount, 1)
        XCTAssertFalse(session.hasScreenText, "setting the document does not wait for the placement")
        XCTAssertTrue(session.plannedScreenItems.isEmpty)

        await session.settleScreenPlan()
        XCTAssertTrue(session.hasScreenText)
        XCTAssertEqual(session.plannedScreenItems.count, many.items.count)
        XCTAssertEqual(session.screenTimeline.labels.count, many.items.count)
        session.updateTime(1)
        XCTAssertEqual(session.activeScreenLabels.map(\.label.itemID), ["i0"])

        // An edit keeps what is drawn until the new placement is ready, and
        // only the newest placement is used.
        let saver = Saver()
        session.editScreenText(.setItemTranslation(id: "i0", text: "第一版", show: false), save: saver.save)
        session.editScreenText(.setItemTranslation(id: "i0", text: "第二版", show: false), save: saver.save)
        XCTAssertEqual(session.activeScreenLabels.first?.label.lines, ["译文0"], "still the old label, not a gap")
        await session.settleScreenPlan()
        XCTAssertEqual(session.activeScreenLabels.first?.label.lines, ["第二版"])
        await session.settleScreenTextEdits()
        XCTAssertEqual(saver.saved.last?.items[0].translation, "第二版")

        // The same result as placing on the main thread.
        let expected = ScreenTextPlacement.plan(
            items: session.screenText?.items ?? [], layout: SubtitleOverlayAppearance().layout(videoSize: nil)
        )
        XCTAssertEqual(session.plannedScreenItems, expected.items)
        XCTAssertEqual(session.screenTimeline.labels.count, expected.labels.count)

        // Every placement of the long document ran away from the main thread.
        XCTAssertFalse(threads.ranOnMain.isEmpty)
        XCTAssertEqual(threads.ranOnMain.filter { $0 }, [], "a long document is never placed on the main thread")

        // Removing the document while a placement runs leaves nothing behind.
        session.setScreenText(document(items: crowd(PlaybackSession.backgroundPlanThreshold + 5)))
        session.setScreenText(nil)
        await session.settleScreenPlan()
        XCTAssertFalse(session.hasScreenText)
        XCTAssertTrue(session.plannedScreenItems.isEmpty)
        XCTAssertTrue(session.activeScreenLabels.isEmpty)
    }

    func testAShortDocumentIsPlacedAtOnce() {
        let session = PlaybackSession(defaults: defaults)
        let threads = watchPlans(of: session)
        session.setScreenText(document(items: crowd(PlaybackSession.backgroundPlanThreshold)))
        XCTAssertEqual(threads.ranOnMain, [true])
        XCTAssertTrue(session.hasScreenText)
        XCTAssertEqual(session.plannedScreenItems.count, PlaybackSession.backgroundPlanThreshold)
    }

    func testBuildingTheListOfALongDocumentIsQuick() {
        let many = document(
            items: crowd(2_000),
            glosses: (0 ..< 20).map { gloss("g\($0)", term: "词\($0)", start: Double($0)) }
        )
        let started = Date()
        let list = ScreenTextList.make(document: many, planned: many.items, showsAll: true)
        XCTAssertEqual(list.items.count, 2_000)
        XCTAssertEqual(list.glosses.count, 20)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "far below anything a person would notice")
    }
}
