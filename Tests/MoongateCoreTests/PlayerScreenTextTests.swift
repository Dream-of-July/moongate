import AppKit
import Foundation
import MoongateCore
import SwiftUI
import XCTest
@testable import Moongate

/// The player's two extra layers: translations of on-screen text beside their
/// source, and term glosses in the translation line. Tested by behaviour
/// without a window.
@MainActor
final class PlayerScreenTextTests: XCTestCase {
    private typealias Box = ScreenTextBox
    private typealias Item = ScreenTextDocument.Item
    private typealias Gloss = ScreenTextDocument.Gloss
    private typealias Key = SubtitleDocument.CueKey

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var folder: URL!

    override func setUp() {
        super.setUp()
        suiteName = "PlayerScreenTextTests.\(UUID().uuidString)"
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

    /// On the left half at 40 % of the height: its label goes to the right.
    private let sign = Box(x: 0.2, y: 0.4, width: 0.2, height: 0.05)
    /// On the right half: its label goes to the left.
    private let poster = Box(x: 0.6, y: 0.1, width: 0.2, height: 0.05)

    private func item(
        _ id: String, _ box: Box, _ translation: String? = "营业中", start: Double = 0, end: Double = 5,
        decision: ScreenTextDocument.Decision = .shown
    ) -> Item {
        Item(
            id: id, start: start, end: end, box: box, original: "OPEN", translation: translation,
            decision: decision, reason: decision == .shown ? .important : .decorative, importance: 2
        )
    }

    private func gloss(
        _ term: String = "山姆·奥特曼", _ text: String = "OpenAI CEO", id: String = "g", cue: Int = 0, start: Double = 0,
        sources: [String] = ["https://example.com/altman"], verified: Bool = true, removed: Bool = false
    ) -> Gloss {
        Gloss(
            id: id, term: term, gloss: text, sources: sources,
            cueKey: Key(index: cue, start: start), verified: verified, userRemoved: removed
        )
    }

    private let talk = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
        .init(start: 0, end: 3, original: "Sam Altman announced a new plan today", translation: "山姆·奥特曼今天宣布了新计划"),
        .init(start: 4, end: 7, original: "Sam Altman said more", translation: "山姆·奥特曼还说了更多"),
        .init(start: 8, end: 11, original: "NASA is here", translation: nil),
    ])

    private func screenText(items: [Item] = [], glosses: [Gloss] = []) -> ScreenTextDocument {
        ScreenTextDocument(targetLanguage: "zh-Hans", items: items, glosses: glosses)
    }

    private func label(
        _ id: String, start: Double, end: Double, box: Box = Box(x: 0.2, y: 0.4, width: 0.2, height: 0.05)
    ) -> ScreenTextLabel {
        ScreenTextLabel(
            itemID: id, start: start, end: end, side: .right, lines: ["营业中"], fontSize: 14,
            anchorX: box.maxX, anchorY: box.midY, alignment: 4,
            frame: Box(x: box.maxX, y: box.y, width: 0.1, height: box.height)
        )
    }

    private func version(_ artifacts: [LibraryArtifact], target: String? = "zh-Hans") -> LibraryVersion {
        let configuration = LibraryProcessingConfiguration(targetLanguage: target)
        return LibraryVersion(
            number: 1,
            processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1, configuration: configuration),
            artifacts: artifacts
        )
    }

    private func frame(
        _ session: PlaybackSession, appearance: SubtitleOverlayAppearance = .init(),
        size: CGSize = CGSize(width: 512, height: 288)
    ) -> SubtitleOverlayFrame? {
        SubtitleOverlayFrame.make(
            cue: session.currentCue, mode: session.mode, appearance: appearance,
            videoSize: session.videoSize, renderedSize: size,
            glossedTranslation: session.currentGlossedTranslation
        )
    }

    // MARK: Reading the file

    func testTheKeyChangesWhenTheScreenTextFileChanges() throws {
        let root = folder!
        try FileManager.default.createDirectory(at: root.appendingPathComponent("v1"), withIntermediateDirectories: true)
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "v1/Talk.en.zh-Hans.srt")
        let video = LibraryItem(title: "Talk", versions: [version([srt])])
        let sidecar = root.appendingPathComponent("v1/Talk.en.zh-Hans.screen.json")

        let before = try XCTUnwrap(SubtitleSource(item: video, root: root))
        XCTAssertEqual(before.screenTextURL?.path, sidecar.path, "the file beside the translated subtitle")
        XCTAssertFalse(before.key.contains("screenText"), "without the file the key is what it always was")
        XCTAssertNil(before.loadScreenText(), "no file, nothing shown, no error")

        try screenText(items: [item("a", sign)]).write(to: sidecar)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: 1000)], ofItemAtPath: sidecar.path)
        let written = try XCTUnwrap(SubtitleSource(item: video, root: root))
        XCTAssertNotEqual(written.key, before.key, "the file appearing is a change")
        XCTAssertTrue(written.key.hasPrefix(before.key), "what search keyed on is still there")
        XCTAssertEqual(written.loadScreenText()?.items.map(\.id), ["a"])

        XCTAssertEqual(try XCTUnwrap(SubtitleSource(item: video, root: root)).key, written.key, "unchanged file, same key")

        try screenText(items: [item("a", sign), item("b", poster)]).write(to: sidecar)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: 2000)], ofItemAtPath: sidecar.path)
        let edited = try XCTUnwrap(SubtitleSource(item: video, root: root))
        XCTAssertNotEqual(edited.key, written.key, "an edit reloads")
        XCTAssertEqual(edited.loadScreenText()?.items.map(\.id), ["a", "b"])

        try Data("{ not json".utf8).write(to: sidecar)
        XCTAssertNil(try XCTUnwrap(SubtitleSource(item: video, root: root)).loadScreenText(), "a broken file shows nothing")
    }

    func testTheRecordedScreenTextFileIsUsedAndIsNotASubtitle() throws {
        let root = URL(fileURLWithPath: "/lib")
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "a/Talk.en.zh-Hans.srt")
        let other = try LibraryArtifact(role: .screenText, relativePath: "a/Talk.en.ja.screen.json")
        let recorded = try LibraryArtifact(role: .screenText, relativePath: "a/Talk.en.zh-Hans.screen.json")

        XCTAssertFalse(SubtitleSource.subtitleRoles.contains(.screenText), "search and the nil guard do not read it")
        XCTAssertNil(
            SubtitleSource(item: LibraryItem(title: "Only", versions: [version([recorded])]), root: root),
            "a screen text file alone is not a subtitle"
        )

        let dates: (URL) -> Date? = { $0.lastPathComponent.contains("zh-Hans") ? Date(timeIntervalSinceReferenceDate: 5) : nil }
        let video = LibraryItem(title: "Talk", versions: [version([srt, other, recorded])])
        let source = try XCTUnwrap(SubtitleSource(item: video, root: root, modificationDate: dates))
        XCTAssertEqual(source.screenTextURL?.path, "/lib/a/Talk.en.zh-Hans.screen.json", "the one of the version's target language")
        XCTAssertTrue(source.key.hasSuffix("screenText:/lib/a/Talk.en.zh-Hans.screen.json@5.0"))

        let later = try XCTUnwrap(SubtitleSource(item: video, root: root, modificationDate: { _ in Date(timeIntervalSinceReferenceDate: 6) }))
        XCTAssertNotEqual(later.key, source.key)

        let elsewhere = LibraryItem(title: "Talk", versions: [version([
            try LibraryArtifact(role: .sourceSubtitle, relativePath: "a/Talk.en.srt"),
            try LibraryArtifact(role: .screenText, relativePath: "b/Kept.screen.json"),
        ])])
        XCTAssertEqual(
            SubtitleSource(item: elsewhere, root: root, modificationDate: { _ in nil })?.screenTextURL?.path,
            "/lib/b/Kept.screen.json", "a recorded file is used wherever it is in the library"
        )
        let sourceOnly = LibraryItem(title: "Talk", versions: [version([
            try LibraryArtifact(role: .sourceSubtitle, relativePath: "a/Talk.en.srt"),
        ])])
        XCTAssertNil(SubtitleSource(item: sourceOnly, root: root, modificationDate: { _ in nil })?.screenTextURL,
                     "no translation, no screen text")
    }

    func testTheScreenTextIsReadOffTheMainThreadWithTheSubtitle() async {
        let session = PlaybackSession(defaults: defaults)
        let document = talk
        let read = screenText(items: [item("a", sign)], glosses: [gloss()])
        session.loadSubtitle(key: "v1", screenText: {
            XCTAssertFalse(Thread.isMainThread)
            return read
        }) { document }
        for _ in 0 ..< 200 where session.subtitleState != .loaded { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(session.document, document)
        XCTAssertEqual(session.screenText, read)
        XCTAssertTrue(session.hasScreenText)
        XCTAssertTrue(session.hasGlosses)
        XCTAssertEqual(session.screenPlanCount, 1)
        XCTAssertEqual(session.glossPlanCount, 1)

        // The next version has none: everything goes away.
        session.loadSubtitle(key: "v2") { document }
        for _ in 0 ..< 200 where session.screenText != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(session.screenText)
        XCTAssertFalse(session.hasScreenText)
        XCTAssertFalse(session.hasGlosses)
        XCTAssertTrue(session.activeScreenLabels.isEmpty)
    }

    // MARK: Which labels are on screen

    func testTheTimelineFindsOverlappingLabelsAndTheirEdges() {
        let timeline = ScreenTextTimeline(labels: [
            label("late", start: 20, end: 22),
            label("long", start: 0, end: 30),
            label("b", start: 5, end: 8),
            label("a", start: 5, end: 6),
            label("broken", start: 9, end: 9),
            label("nan", start: .nan, end: 4),
        ])
        XCTAssertEqual(timeline.labels.map(\.itemID), ["long", "b", "a", "late"], "by start, the file's order within one start")
        func ids(_ time: Double) -> [String] { timeline.activeIndices(at: time).map { timeline.labels[$0].itemID } }

        XCTAssertEqual(ids(-1), [])
        XCTAssertEqual(ids(0), ["long"], "a label is on screen from its start")
        XCTAssertEqual(ids(4.999), ["long"])
        XCTAssertEqual(ids(5), ["long", "b", "a"])
        XCTAssertEqual(ids(6), ["long", "b"], "and off at its end")
        XCTAssertEqual(ids(8), ["long"])
        XCTAssertEqual(ids(21), ["long", "late"], "a long label under later short ones is still found")
        XCTAssertEqual(ids(22), ["long"])
        XCTAssertEqual(ids(30), [])
        XCTAssertEqual(ids(.nan), [])
        XCTAssertEqual(ids(.infinity), [])

        XCTAssertTrue(timeline.isActiveSet([0, 1, 2], at: 5.5))
        XCTAssertFalse(timeline.isActiveSet([0, 1], at: 5.5))
        XCTAssertFalse(timeline.isActiveSet([0, 2, 1], at: 5.5))
        XCTAssertFalse(timeline.isActiveSet([0, 1, 2, 3], at: 5.5))
        XCTAssertFalse(timeline.isActiveSet([0, 1, 2], at: 6))
        XCTAssertTrue(timeline.isActiveSet([], at: 40))
        XCTAssertFalse(timeline.isActiveSet([0], at: 40))
        XCTAssertTrue(ScreenTextTimeline.empty.isActiveSet([], at: 1))
        XCTAssertEqual(ScreenTextTimeline.empty.activeIndices(at: 1), [])

        // Agrees with a plain scan at every edge.
        let all = timeline.labels
        for time in stride(from: -1.0, through: 31, by: 0.25) {
            XCTAssertEqual(Set(ids(time)), Set(all.filter { $0.start <= time && time < $0.end }.map(\.itemID)), "at \(time)")
        }
    }

    func testTheSessionPublishesTheLabelsOnlyWhenOneComesOrGoes() {
        let session = PlaybackSession(defaults: defaults)
        session.setScreenText(screenText(items: [
            item("a", sign, start: 1, end: 3),
            item("b", poster, "海报", start: 2, end: 4),
            item("hidden", Box(x: 0.1, y: 0.1, width: 0.2, height: 0.05), start: 0, end: 9, decision: .hidden),
            item("untranslated", Box(x: 0.1, y: 0.6, width: 0.2, height: 0.05), nil, start: 0, end: 9),
        ]))
        XCTAssertTrue(session.hasScreenText)
        XCTAssertEqual(session.screenTimeline.labels.map(\.itemID), ["a", "b"], "only what the plan draws")
        XCTAssertTrue(session.activeScreenLabels.isEmpty)

        let changes = Counter()
        func track() {
            withObservationTracking { _ = session.activeScreenLabels } onChange: { changes.increment() }
        }
        track()
        for tick in 0 ... 29 { session.updateTime(Double(tick) / 30) }
        XCTAssertEqual(changes.value, 0, "nothing on screen yet, nothing published")
        session.updateTime(1)
        XCTAssertEqual(changes.value, 1)
        XCTAssertEqual(session.activeScreenLabels.map(\.label.itemID), ["a"])
        track()
        for tick in 1 ... 29 { session.updateTime(1 + Double(tick) / 30) }
        XCTAssertEqual(changes.value, 1, "thirty ticks under one label do not redraw anything")
        session.updateTime(2)
        XCTAssertEqual(changes.value, 2)
        XCTAssertEqual(session.activeScreenLabels.map(\.label.itemID), ["a", "b"])
        track()
        session.updateTime(3)
        XCTAssertEqual(session.activeScreenLabels.map(\.label.itemID), ["b"])
        session.seek(to: 10)
        XCTAssertTrue(session.activeScreenLabels.isEmpty)
        session.seek(to: 2.5)
        XCTAssertEqual(session.activeScreenLabels.map(\.label.itemID), ["a", "b"], "seeking finds them at once")
        XCTAssertEqual(session.screenPlanCount, 1, "placed once for the document, never per tick")
    }

    func testLabelsArePlacedAgainOnlyWhenTheDocumentOrTheLayoutChanges() {
        let session = PlaybackSession(defaults: defaults)
        // In the band bottom subtitles keep free, with room only at its sides.
        let low = Box(x: 0.4, y: 0.85, width: 0.2, height: 0.05)
        session.setScreenText(screenText(items: [item("low", low)], glosses: [gloss()]))
        session.setDocument(talk)
        XCTAssertFalse(session.hasScreenText, "bottom subtitles own that part of the picture")
        XCTAssertEqual(session.screenPlanCount, 2, "placed again around the subtitle lines that came")
        XCTAssertEqual(session.glossPlanCount, 1)

        session.setAppearance(SubtitleOverlayAppearance())
        session.updateVideoSize(CGSize(width: 1920, height: 1080))
        XCTAssertEqual(session.screenPlanCount, 2, "the same layout plans nothing again")
        XCTAssertEqual(session.glossPlanCount, 1)

        session.setAppearance(SubtitleOverlayAppearance(alignment: SubtitleLayout.topAlignment))
        XCTAssertEqual(session.screenPlanCount, 3, "moving the subtitles to the top frees the bottom")
        XCTAssertTrue(session.hasScreenText)
        XCTAssertEqual(session.glossPlanCount, 2)

        session.updateVideoSize(CGSize(width: 1080, height: 1920))
        XCTAssertEqual(session.screenPlanCount, 4, "a picture of other proportions is planned for")

        session.setDocument(talk)
        XCTAssertEqual(session.screenPlanCount, 4, "the same subtitle lines do not move the labels")
        XCTAssertEqual(session.glossPlanCount, 4)
    }

    // MARK: Where a label is drawn

    func testLabelFrameMathsFollowsThePlan() throws {
        let appearance = SubtitleOverlayAppearance()
        let layout = SubtitleLayout(videoWidth: 1920, videoHeight: 1080)
        let plan = ScreenTextPlacement.plan(items: [item("right", sign), item("left", poster, "电影海报")], layout: layout)
        let timeline = ScreenTextTimeline(labels: plan.labels)
        let rendered = CGSize(width: 1024, height: 576)
        let frame = ScreenTextOverlayFrame.make(
            entries: timeline.entries(timeline.activeIndices(at: 1)), appearance: appearance,
            videoSize: CGSize(width: 1920, height: 1080), renderedSize: rendered
        )
        let picture = CGRect(origin: .zero, size: rendered)
        let right = try XCTUnwrap(frame.labels.first { $0.side == .right })
        let left = try XCTUnwrap(frame.labels.first { $0.side == .left })
        let em = SubtitleOverlayFrame.libassFontSizeScale(fontName: "PingFang SC")

        // The sign is 5 % of 288 high: size 14, drawn at twice the script size.
        XCTAssertEqual(right.lines.map(\.text), ["营业中"])
        XCTAssertEqual(right.lines[0].pointSize, 14 * 2 * em, accuracy: 0.001, "the conversion subtitles use")
        XCTAssertEqual(right.lines[0].fontName, "PingFang SC")
        XCTAssertEqual(right.lines[0].outlineWidth, 2, accuracy: 0.001)
        XCTAssertEqual(right.lines[0].fillOpacity, 1 - 10.0 / 255, accuracy: 0.001, "the subtitle's own fill")
        XCTAssertEqual(right.lines[0].outlineOpacity, 1)
        // Hung by its middle-left, 0.4 em to the right of the sign.
        XCTAssertEqual(right.unitAnchor, UnitPoint(x: 0, y: 0.5))
        XCTAssertEqual(right.lineAlignment, .leading)
        XCTAssertEqual(right.anchor.x, 0.4 * 1024 + 5.6 * 2, accuracy: 0.001)
        XCTAssertEqual(right.anchor.y, 0.425 * 576, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(right.room.minX, sign.maxX * 1024, "right of its source")
        XCTAssertEqual(right.room.midY, sign.midY * 576, accuracy: 0.001, "at its height")
        XCTAssertEqual(right.room.width, 44 * 2, accuracy: 0.001)
        XCTAssertTrue(picture.contains(right.room), "inside the picture")

        XCTAssertEqual(left.unitAnchor, UnitPoint(x: 1, y: 0.5))
        XCTAssertEqual(left.lineAlignment, .trailing)
        XCTAssertLessThanOrEqual(left.room.maxX, poster.x * 1024, "left of its source")
        XCTAssertTrue(picture.contains(left.room))

        let contrast = ScreenTextOverlayFrame.make(
            entries: timeline.entries([0]), appearance: appearance, videoSize: nil, renderedSize: rendered, increasedContrast: true
        )
        XCTAssertEqual(contrast.labels[0].lines[0].fillOpacity, 1, "Increase Contrast as subtitles have it")
        XCTAssertGreaterThan(contrast.labels[0].lines[0].outlineWidth, 2)

        XCTAssertEqual(ScreenTextOverlayFrame.make(entries: [], appearance: appearance, videoSize: nil, renderedSize: rendered), .empty)
        XCTAssertEqual(
            ScreenTextOverlayFrame.make(entries: timeline.entries([0]), appearance: appearance, videoSize: nil, renderedSize: .zero),
            .empty
        )
    }

    func testEveryPlannedLabelStaysInsideThePicture() {
        let rendered = CGSize(width: 1000, height: 562.5)
        let picture = CGRect(origin: .zero, size: rendered).insetBy(dx: -0.001, dy: -0.001)
        for alignment in [SubtitleLayout.bottomAlignment, SubtitleLayout.topAlignment] {
            let appearance = SubtitleOverlayAppearance(alignment: alignment)
            let layout = appearance.layout(videoSize: CGSize(width: 1920, height: 1080))
            var items: [Item] = []
            for row in 0 ..< 6 {
                for column in 0 ..< 6 {
                    let box = Box(x: Double(column) * 0.17 - 0.02, y: Double(row) * 0.17, width: 0.16, height: 0.05)
                    let start = Double(items.count) * 10
                    items.append(item("\(row)-\(column)", box, "这是一条比较长的画面译文", start: start, end: start + 5))
                }
            }
            let timeline = ScreenTextTimeline(labels: ScreenTextPlacement.plan(items: items, layout: layout).labels)
            XCTAssertGreaterThan(timeline.labels.count, 10)
            let frame = ScreenTextOverlayFrame.make(
                entries: timeline.entries(Array(timeline.labels.indices)), appearance: appearance,
                videoSize: CGSize(width: 1920, height: 1080), renderedSize: rendered
            )
            XCTAssertEqual(frame.labels.count, timeline.labels.count)
            for label in frame.labels {
                XCTAssertTrue(picture.contains(label.room), "\(label.id) \(label.room)")
                XCTAssertLessThanOrEqual(label.lines.count, 2)
                // Drawn at its planned size or a little wider, it still does not leave the picture.
                for size in [label.room.size, CGSize(width: label.room.width * 1.5, height: label.room.height * 1.2)] {
                    let origin = ScreenTextOverlayFrame.origin(
                        anchor: label.anchor, unitAnchor: label.unitAnchor, size: size, in: rendered
                    )
                    XCTAssertTrue(picture.contains(CGRect(origin: origin, size: size)), "\(label.id) \(origin) \(size)")
                }
            }
        }
    }

    func testAnchorsAndClamping() {
        XCTAssertEqual(ScreenTextOverlayFrame.unitAnchor(assAlignment: 4), UnitPoint(x: 0, y: 0.5))
        XCTAssertEqual(ScreenTextOverlayFrame.unitAnchor(assAlignment: 6), UnitPoint(x: 1, y: 0.5))
        XCTAssertEqual(ScreenTextOverlayFrame.unitAnchor(assAlignment: 8), UnitPoint(x: 0.5, y: 0))
        XCTAssertEqual(ScreenTextOverlayFrame.unitAnchor(assAlignment: 2), UnitPoint(x: 0.5, y: 1))
        XCTAssertEqual(ScreenTextOverlayFrame.unitAnchor(assAlignment: 7), UnitPoint(x: 0, y: 0))
        XCTAssertEqual(ScreenTextOverlayFrame.unitAnchor(assAlignment: 9), UnitPoint(x: 1, y: 0))
        XCTAssertEqual(ScreenTextOverlayFrame.unitAnchor(assAlignment: 42), .center, "a value from a file that means nothing")

        let bounds = CGSize(width: 400, height: 200)
        let size = CGSize(width: 100, height: 20)
        func origin(_ x: Double, _ y: Double, _ unit: UnitPoint) -> CGPoint {
            ScreenTextOverlayFrame.origin(anchor: CGPoint(x: x, y: y), unitAnchor: unit, size: size, in: bounds)
        }
        XCTAssertEqual(origin(200, 100, UnitPoint(x: 0, y: 0.5)), CGPoint(x: 200, y: 90), "middle-left on the anchor")
        XCTAssertEqual(origin(200, 100, UnitPoint(x: 1, y: 0.5)), CGPoint(x: 100, y: 90))
        XCTAssertEqual(origin(200, 100, UnitPoint(x: 0.5, y: 0)), CGPoint(x: 150, y: 100))
        XCTAssertEqual(origin(200, 100, UnitPoint(x: 0.5, y: 1)), CGPoint(x: 150, y: 80))
        XCTAssertEqual(origin(350, 195, UnitPoint(x: 0, y: 0.5)), CGPoint(x: 300, y: 180), "never past the right or bottom edge")
        XCTAssertEqual(origin(20, 5, UnitPoint(x: 1, y: 0.5)), CGPoint(x: 0, y: 0), "nor the left or top one")
        XCTAssertEqual(
            ScreenTextOverlayFrame.origin(
                anchor: CGPoint(x: 10, y: 10), unitAnchor: .center, size: CGSize(width: 900, height: 20), in: bounds
            ).x, 0, "wider than the picture starts at its edge"
        )
    }

    func testTextFromTheFileIsDrawnAsPlainText() {
        XCTAssertEqual(ScreenTextOverlayFrame.displayText("  营业中\u{0007}\u{202E}\n第二行 "), "营业中第二行")
        XCTAssertEqual(ScreenTextOverlayFrame.displayText("{\\an8}**bold** <b>x</b>"), "{\\an8}**bold** <b>x</b>",
                       "markup is only ever characters here")
        XCTAssertEqual(ScreenTextOverlayFrame.displayText("👨‍👩‍👧"), "👨‍👩‍👧", "joined emoji stay whole")
        XCTAssertEqual(ScreenTextOverlayFrame.displayText(String(repeating: "长", count: 500)).count, 120)

        // Whatever the file claims, a label is two lines at most and empty lines are gone.
        var wild = label("x", start: 0, end: 5)
        wild.lines = ["一", "\u{0000}", "二", "三"]
        let frame = ScreenTextOverlayFrame.make(
            entries: [.init(index: 0, label: wild)], appearance: .init(), videoSize: nil, renderedSize: CGSize(width: 512, height: 288)
        )
        XCTAssertEqual(frame.labels.first?.lines.map(\.text), ["一", "二"])
        wild.anchorX = .nan
        XCTAssertEqual(
            ScreenTextOverlayFrame.make(
                entries: [.init(index: 0, label: wild)], appearance: .init(), videoSize: nil, renderedSize: CGSize(width: 512, height: 288)
            ), .empty, "a label without a place is not drawn"
        )

        // Two items with one id are two labels, each with an identity of its own.
        let timeline = ScreenTextTimeline(labels: [label("same", start: 0, end: 5), label("same", start: 0, end: 5)])
        XCTAssertEqual(timeline.entries(timeline.activeIndices(at: 1)).map(\.id), [0, 1])
        XCTAssertEqual(timeline.entries([7, -1]), [], "positions outside the plan are dropped")
    }

    func testLabelsFadeUnlessMotionIsReduced() {
        XCTAssertNil(ScreenTextOverlayFrame.fadeAnimation(reduceMotion: true))
        XCTAssertEqual(ScreenTextOverlayFrame.fadeAnimation(reduceMotion: false), .linear(duration: 0.12))
    }

    // MARK: Rendering

    /// The bounding box of what was drawn, in points from the top-left corner.
    private func drawnBounds(_ frame: ScreenTextOverlayFrame, size: CGSize) throws -> CGRect {
        let scale: CGFloat = 2
        // Over plain blue, so every pixel is defined: the white fill and the
        // black outline are whatever is not blue.
        let renderer = ImageRenderer(
            content: ScreenTextLabelsView(frame: frame, fill: .white)
                .frame(width: size.width, height: size.height)
                .background(Color(red: 0, green: 0, blue: 1))
        )
        renderer.scale = scale
        let data = try XCTUnwrap(renderer.nsImage?.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(bitmap.pixelsWide, Int(size.width * scale), "the layer is exactly the picture")
        XCTAssertEqual(bitmap.pixelsHigh, Int(size.height * scale))
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        for y in 0 ..< bitmap.pixelsHigh {
            for x in 0 ..< bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y), color.redComponent > 0.5 || color.blueComponent < 0.5 else { continue }
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard minX <= maxX else { return .null }
        return CGRect(
            x: CGFloat(minX) / scale, y: CGFloat(minY) / scale,
            width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxY - minY + 1) / scale
        )
    }

    func testALabelIsDrawnBesideItsSourceOnThePlannedSide() throws {
        let size = CGSize(width: 512, height: 288)
        let layout = SubtitleLayout(videoWidth: 512, videoHeight: 288)
        func drawn(_ item: Item) throws -> (bounds: CGRect, label: ScreenTextOverlayFrame.Label) {
            let timeline = ScreenTextTimeline(labels: ScreenTextPlacement.plan(items: [item], layout: layout).labels)
            let frame = ScreenTextOverlayFrame.make(
                entries: timeline.entries([0]), appearance: .init(), videoSize: size, renderedSize: size
            )
            return (try drawnBounds(frame, size: size), try XCTUnwrap(frame.labels.first))
        }

        let right = try drawn(item("a", sign))
        XCTAssertFalse(right.bounds.isNull, "something was drawn")
        XCTAssertGreaterThanOrEqual(right.bounds.minX, sign.maxX * 512, "to the right of the sign, not over it")
        XCTAssertLessThan(right.bounds.minX, sign.maxX * 512 + 14, "and right beside it")
        XCTAssertEqual(right.bounds.midY, sign.midY * 288, accuracy: 3, "at the sign's height")
        XCTAssertEqual(right.bounds.height, 14, accuracy: 5, "about as tall as the sign's own text")
        XCTAssertTrue(right.label.room.insetBy(dx: -4, dy: -4).contains(right.bounds), "within the room the plan kept: \(right.bounds)")

        let left = try drawn(item("b", poster, "电影海报"))
        XCTAssertLessThanOrEqual(left.bounds.maxX, poster.x * 512, "to the left of the poster")
        XCTAssertGreaterThan(left.bounds.maxX, poster.x * 512 - 14)
        XCTAssertEqual(left.bounds.midY, poster.midY * 288, accuracy: 3)

        // A sign in the middle of the bottom band has room only above it.
        let above = try drawn(item("c", Box(x: 0.05, y: 0.7, width: 0.9, height: 0.05), "很宽的横幅"))
        XCTAssertEqual(above.label.side, .above)
        XCTAssertLessThanOrEqual(above.bounds.maxY, 0.7 * 288)
        XCTAssertEqual(above.bounds.midX, 256, accuracy: 3)

        XCTAssertTrue(try drawnBounds(.empty, size: size).isNull, "nothing to show draws nothing")
    }

    func testALabelWiderThanPlannedStaysInThePicture() throws {
        let size = CGSize(width: 512, height: 288)
        // Hung at the right edge with far more text than there is room for.
        var wide = label("w", start: 0, end: 5)
        wide.lines = [String(repeating: "宽", count: 60)]
        wide.fontSize = 20
        wide.anchorX = 0.9
        let frame = ScreenTextOverlayFrame.make(
            entries: [.init(index: 0, label: wide)], appearance: .init(), videoSize: size, renderedSize: size
        )
        let bounds = try drawnBounds(frame, size: size)
        XCTAssertFalse(bounds.isNull)
        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(bounds), "\(bounds)")
        XCTAssertLessThan(bounds.height, 40, "still one line")
    }

    // MARK: Glosses

    func testATermIsExplainedOnceWhereItIsFirstSaid() throws {
        let session = PlaybackSession(defaults: defaults)
        session.setDocument(talk)
        XCTAssertEqual(session.mode, .bilingual)
        session.updateTime(1)
        let plain = try XCTUnwrap(frame(session))
        XCTAssertEqual(plain.lines.map(\.text), ["山姆·奥特曼今天宣布了新计划", "Sam Altman announced a new plan today"])

        session.setScreenText(screenText(glosses: [gloss()]))
        XCTAssertTrue(session.hasGlosses)
        XCTAssertFalse(session.hasScreenText)
        let glossed = try XCTUnwrap(frame(session))
        XCTAssertEqual(glossed.lines.map(\.text), ["山姆·奥特曼（OpenAI CEO）今天宣布了新计划", "Sam Altman announced a new plan today"])
        XCTAssertEqual(glossed.lines.map(\.role), plain.lines.map(\.role))
        XCTAssertEqual(glossed.lines.map(\.pointSize), plain.lines.map(\.pointSize), "only the text of the translation changes")

        session.updateTime(5)
        XCTAssertNil(session.currentGlossedTranslation, "the second time the term is said, it is not explained again")
        XCTAssertEqual(frame(session)?.lines.first?.text, "山姆·奥特曼还说了更多")
        session.updateTime(9)
        XCTAssertEqual(frame(session)?.lines.map(\.text), ["NASA is here"], "a cue kept in the original is untouched")

        // Only where a translation is shown.
        session.updateTime(1)
        session.select(.translation)
        XCTAssertEqual(frame(session)?.lines.map(\.text), ["山姆·奥特曼（OpenAI CEO）今天宣布了新计划"])
        session.select(.original)
        XCTAssertNil(session.currentGlossedTranslation)
        XCTAssertEqual(frame(session)?.lines.map(\.text), ["Sam Altman announced a new plan today"])
        session.select(.off)
        XCTAssertNil(frame(session))
        XCTAssertNil(SubtitleOverlayFrame.make(
            cue: talk.cues[0], mode: .off, appearance: .init(), videoSize: nil,
            renderedSize: CGSize(width: 512, height: 288), glossedTranslation: "x"
        ))
        XCTAssertEqual(
            SubtitleOverlayFrame.make(
                cue: talk.cues[2], mode: .translation, appearance: .init(), videoSize: nil,
                renderedSize: CGSize(width: 512, height: 288), glossedTranslation: "x"
            )?.lines.map(\.text), ["NASA is here"], "a gloss never replaces an original"
        )

        // A correction of the cue is planned for again.
        session.select(.bilingual)
        var corrected = talk
        XCTAssertTrue(corrected.revise(Key(index: 0, start: 0), original: nil, translation: "他今天宣布了新计划"))
        session.setDocument(corrected)
        session.updateTime(1)
        XCTAssertEqual(frame(session)?.lines.first?.text, "他今天宣布了新计划", "the term is gone from this cue")
        session.updateTime(5)
        XCTAssertEqual(frame(session)?.lines.first?.text, "山姆·奥特曼（OpenAI CEO）还说了更多", "so its next occurrence explains it")
    }

    func testOnlyCheckedGlossesWithASourceAreShown() {
        let shown = PlayerGlosses.shown([
            gloss(id: "ok"),
            gloss(id: "unverified", verified: false),
            gloss(id: "no-source", sources: []),
            gloss(id: "blank-source", sources: ["  "]),
            gloss(id: "removed", removed: true),
        ])
        XCTAssertEqual(shown.map(\.id), ["ok"])

        for hidden in [gloss(verified: false), gloss(sources: []), gloss(removed: true)] {
            let session = PlaybackSession(defaults: defaults)
            session.setDocument(talk)
            session.setScreenText(screenText(glosses: [hidden]))
            session.updateTime(1)
            XCTAssertFalse(session.hasGlosses)
            XCTAssertNil(session.currentGlossedTranslation)
            XCTAssertEqual(session.glossPlanCount, 0, "nothing to plan")
        }
        XCTAssertTrue(PlayerGlosses.texts(document: nil, glosses: [gloss()], layout: SubtitleLayout(aspect: 16.0 / 9.0)).isEmpty)
    }

    // MARK: Nothing changes without the data or with the switches off

    func testWithoutAScreenTextDocumentEverythingIsAsBefore() throws {
        let plainSession = PlaybackSession(defaults: defaults)
        plainSession.setDocument(talk)
        let withEmpty = PlaybackSession(defaults: defaults)
        withEmpty.setDocument(talk)
        withEmpty.setScreenText(screenText())

        for session in [plainSession, withEmpty] {
            XCTAssertFalse(session.hasScreenText)
            XCTAssertFalse(session.hasGlosses)
            XCTAssertEqual(session.screenPlanCount, 0)
            XCTAssertEqual(session.glossPlanCount, 0)
            for mode in SubtitleDisplayMode.allCases {
                session.select(mode)
                for time in [0.5, 1, 3.5, 5, 9, 20] {
                    session.updateTime(time)
                    XCTAssertTrue(session.activeScreenLabels.isEmpty)
                    XCTAssertNil(session.currentGlossedTranslation)
                    XCTAssertEqual(
                        frame(session),
                        SubtitleOverlayFrame.make(
                            cue: session.currentCue, mode: mode, appearance: .init(), videoSize: nil,
                            renderedSize: CGSize(width: 512, height: 288)
                        ),
                        "\(mode) at \(time)"
                    )
                }
            }
        }
        XCTAssertTrue(try drawnBounds(
            ScreenTextOverlayFrame.make(
                entries: plainSession.activeScreenLabels, appearance: .init(), videoSize: nil,
                renderedSize: CGSize(width: 512, height: 288)
            ), size: CGSize(width: 512, height: 288)
        ).isNull)
    }

    func testTheSwitchesAreIndependentRememberedAndDisabledWithoutData() {
        let empty = PlaybackSession(defaults: defaults)
        XCTAssertTrue(empty.showsScreenText, "both are on until turned off")
        XCTAssertTrue(empty.showsGlosses)
        empty.setVideo(URL(fileURLWithPath: "/nonexistent-clean.mp4"), hasBurnedSubtitles: false)
        empty.setDocument(talk)
        XCTAssertFalse(empty.canToggleScreenText, "this video has no on-screen translations")
        XCTAssertFalse(empty.canToggleGlosses)
        empty.setShowsScreenText(false)
        empty.setShowsGlosses(false)
        XCTAssertTrue(empty.showsScreenText, "a disabled switch changes nothing")
        XCTAssertNil(defaults.object(forKey: PlaybackSession.screenTextKey))
        XCTAssertNil(defaults.object(forKey: PlaybackSession.glossesKey))
        empty.close()

        let session = PlaybackSession(defaults: defaults)
        session.setDocument(talk)
        session.setScreenText(screenText(items: [item("a", sign)], glosses: [gloss()]))
        XCTAssertFalse(session.canToggleScreenText, "no picture on screen")
        XCTAssertFalse(session.canToggleGlosses)
        session.setVideo(URL(fileURLWithPath: "/nonexistent-clean.mp4"), hasBurnedSubtitles: false)
        XCTAssertTrue(session.canToggleScreenText)
        XCTAssertTrue(session.canToggleGlosses)
        session.updateTime(1)
        XCTAssertEqual(session.activeScreenLabels.count, 1)
        let both = frame(session)

        // Subtitles off: the picture's translations stay, they are a layer of their own.
        session.select(.off)
        XCTAssertNil(frame(session))
        XCTAssertTrue(session.showsScreenText)
        XCTAssertEqual(session.activeScreenLabels.count, 1)
        XCTAssertTrue(session.canToggleScreenText)
        session.select(.bilingual)

        session.setShowsGlosses(false)
        XCTAssertEqual(defaults.object(forKey: PlaybackSession.glossesKey) as? Bool, false)
        XCTAssertNil(session.currentGlossedTranslation)
        XCTAssertEqual(
            frame(session),
            SubtitleOverlayFrame.make(
                cue: talk.cues[0], mode: .bilingual, appearance: .init(), videoSize: nil, renderedSize: CGSize(width: 512, height: 288)
            ),
            "glosses off: the subtitle exactly as before"
        )
        XCTAssertTrue(session.showsScreenText, "the other switch is untouched")
        XCTAssertNil(defaults.object(forKey: PlaybackSession.screenTextKey))

        session.setShowsScreenText(false)
        XCTAssertEqual(defaults.object(forKey: PlaybackSession.screenTextKey) as? Bool, false)
        XCTAssertFalse(session.showsScreenText)
        XCTAssertEqual(session.mode, .bilingual, "and the subtitle mode too")

        let next = PlaybackSession(defaults: defaults)
        XCTAssertFalse(next.showsScreenText, "remembered for the next video")
        XCTAssertFalse(next.showsGlosses)
        next.setDocument(talk)
        next.setScreenText(screenText(items: [item("a", sign)], glosses: [gloss()]))
        next.updateTime(1)
        XCTAssertNil(next.currentGlossedTranslation)
        next.setShowsGlosses(true)
        next.setShowsScreenText(true)
        XCTAssertEqual(frame(next), both, "turned back on, they show again")
        XCTAssertEqual(defaults.object(forKey: PlaybackSession.screenTextKey) as? Bool, true)
        session.close()
    }

    func testTheOverlayNeverTakesClicks() {
        let session = PlaybackSession(defaults: defaults)
        session.setScreenText(screenText(items: [item("a", sign)]))
        session.updateTime(1)
        let hosting = PassthroughHostingView(rootView: SubtitleOverlayView(session: session, appearance: .init()))
        hosting.frame = CGRect(x: 0, y: 0, width: 512, height: 288)
        hosting.layoutSubtreeIfNeeded()
        // On the label, on the sign and in a corner.
        for point in [CGPoint(x: 230, y: 288 - 122), CGPoint(x: 150, y: 288 - 122), CGPoint(x: 5, y: 5)] {
            XCTAssertNil(hosting.hitTest(point))
        }
    }

    // MARK: Wording

    func testLayerNamesAreTheSameEverywhere() {
        XCTAssertEqual(LocalizedStrings.string(L.Subtitles.screenTextLayer, language: .zhHans), "画面翻译")
        XCTAssertEqual(LocalizedStrings.string(L.Subtitles.glossLayer, language: .zhHans), "名词注释")
        XCTAssertEqual(LocalizedStrings.string(L.Subtitles.screenTextLayer, language: .zhHant), "畫面翻譯")
        XCTAssertEqual(LocalizedStrings.string(L.Subtitles.glossLayer, language: .zhHant), "名詞註釋")
        let keys = [
            L.Subtitles.screenTextLayer, L.Subtitles.glossLayer, L.Subtitles.layersMenu,
            L.Subtitles.layersHelp, L.Subtitles.layersUnavailableHelp,
        ]
        for language in ResolvedLanguage.allCases {
            XCTAssertEqual(
                LocalizedStrings.string(L.Subtitles.screenTextLayer, language: language),
                LocalizedStrings.string(L.ScreenText.artifact, language: language),
                "the layer is called what its file is called"
            )
            for key in keys {
                let text = LocalizedStrings.string(key, language: language)
                XCTAssertFalse(text.isEmpty)
                XCTAssertNotEqual(text, key, "\(language) has \(key)")
            }
        }
        XCTAssertNotEqual(SubtitleLayerToggles.screenTextShortcut, SubtitleLayerToggles.glossShortcut)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
