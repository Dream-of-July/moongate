import AVFoundation
import Foundation
import MoongateCore
import XCTest
@testable import Moongate

/// The player page's soft subtitles, transcript and subtitle search, tested
/// by behaviour without a window.
@MainActor
final class PlayerSubtitleTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "PlayerSubtitleTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private let bilingual = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
        .init(start: 1, end: 2, original: "Hello", translation: "你好"),
        .init(start: 2, end: 4, original: "NASA is here", translation: nil),
        .init(start: 5, end: 6, original: "Bye now", translation: "再见"),
    ])
    private let originalOnly = SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: [
        .init(start: 0, end: 1, original: "Only English"),
    ])
    /// A Chinese-only SRT read back: translations, and one kept original.
    private let translationOnly = SubtitleDocument(targetLanguage: "zh-Hans", style: .translationOnly, cues: [
        .init(start: 0, end: 1, original: "", translation: "只有中文"),
        .init(start: 1, end: 2, original: "NASA", translation: nil),
    ])

    // MARK: Modes

    func testAvailabilityFollowsWhatTheSubtitleHas() {
        let both = SubtitleDisplayMode.Availability(bilingual)
        XCTAssertEqual(both, .init(hasOriginal: true, hasTranslation: true))
        XCTAssertEqual(both.preferred, .bilingual)

        let original = SubtitleDisplayMode.Availability(originalOnly)
        XCTAssertEqual(original, .init(hasOriginal: true, hasTranslation: false))
        XCTAssertEqual(original.preferred, .original)
        XCTAssertFalse(original.allows(.translation))
        XCTAssertFalse(original.allows(.bilingual))

        let translation = SubtitleDisplayMode.Availability(translationOnly)
        XCTAssertEqual(translation, .init(hasOriginal: false, hasTranslation: true),
                       "a kept original in a Chinese-only file does not make Original a real choice")
        XCTAssertEqual(translation.preferred, .translation)

        XCTAssertEqual(SubtitleDisplayMode.Availability(nil).preferred, .off)
        XCTAssertTrue(SubtitleDisplayMode.Availability(nil).allows(.off))
    }

    func testInitialModeUsesTheRememberedChoiceOnlyWhenTheVideoHasIt() {
        let both = SubtitleDisplayMode.Availability(hasOriginal: true, hasTranslation: true)
        let original = SubtitleDisplayMode.Availability(hasOriginal: true, hasTranslation: false)
        XCTAssertEqual(SubtitleDisplayMode.initial(remembered: nil, availability: both, videoHasBurnedSubtitles: false), .bilingual)
        XCTAssertEqual(SubtitleDisplayMode.initial(remembered: .translation, availability: both, videoHasBurnedSubtitles: false), .translation)
        XCTAssertEqual(SubtitleDisplayMode.initial(remembered: .off, availability: both, videoHasBurnedSubtitles: false), .off)
        XCTAssertEqual(SubtitleDisplayMode.initial(remembered: .translation, availability: original, videoHasBurnedSubtitles: false), .original)
        XCTAssertEqual(SubtitleDisplayMode.initial(remembered: .bilingual, availability: both, videoHasBurnedSubtitles: true), .off,
                       "a picture with burned subtitles starts with soft subtitles off")
    }

    func testModeTextShowsTheKeptOriginalWhereTheTranslationWouldBe() {
        let kept = bilingual.cues[1]
        XCTAssertEqual(SubtitleDisplayMode.translation.text(for: kept).translation, nil)
        XCTAssertEqual(SubtitleDisplayMode.translation.text(for: kept).original, "NASA is here")
        XCTAssertEqual(SubtitleDisplayMode.bilingual.text(for: bilingual.cues[0]).translation, "你好")
        XCTAssertEqual(SubtitleDisplayMode.bilingual.text(for: bilingual.cues[0]).original, "Hello")
        XCTAssertNil(SubtitleDisplayMode.original.text(for: bilingual.cues[0]).translation)
        XCTAssertNil(SubtitleDisplayMode.off.text(for: bilingual.cues[0]).original)
    }

    func testSessionDefaultsToBilingualAndRemembersTheChoiceForTheNextVideo() {
        let session = PlaybackSession(defaults: defaults)
        session.setDocument(bilingual)
        XCTAssertEqual(session.subtitleState, .loaded)
        XCTAssertEqual(session.mode, .bilingual)

        session.select(.original)
        XCTAssertEqual(session.mode, .original)
        XCTAssertEqual(defaults.string(forKey: PlaybackSession.modeKey), "original")

        let next = PlaybackSession(defaults: defaults)
        next.setDocument(bilingual)
        XCTAssertEqual(next.mode, .original, "the choice carries over to the next video")

        let other = PlaybackSession(defaults: defaults)
        other.setDocument(translationOnly)
        XCTAssertEqual(other.mode, .translation, "a remembered mode the video lacks falls back")
        other.select(.bilingual)
        XCTAssertEqual(other.mode, .translation, "a mode the subtitle does not have cannot be picked")
        XCTAssertEqual(defaults.string(forKey: PlaybackSession.modeKey), "original")
    }

    func testBurnedVideoStartsWithSoftSubtitlesOffButCanTurnThemOn() {
        let session = PlaybackSession(defaults: defaults)
        session.setVideo(URL(fileURLWithPath: "/nonexistent-burned.mp4"), hasBurnedSubtitles: true)
        session.setDocument(bilingual)
        XCTAssertTrue(session.videoHasBurnedSubtitles)
        XCTAssertEqual(session.mode, .off)
        session.select(.translation)
        XCTAssertEqual(session.mode, .translation)
        session.close()

        let clean = PlaybackSession(defaults: defaults)
        clean.setDocument(bilingual)
        clean.setVideo(URL(fileURLWithPath: "/nonexistent-clean.mp4"), hasBurnedSubtitles: false)
        XCTAssertEqual(clean.mode, .translation)
        clean.setVideo(URL(fileURLWithPath: "/nonexistent-clean.mp4"), hasBurnedSubtitles: true)
        XCTAssertEqual(clean.mode, .off, "learning the picture is burned turns soft subtitles off")
        clean.close()
    }

    func testNoSubtitleLeavesOnlyOff() {
        let session = PlaybackSession(defaults: defaults)
        XCTAssertEqual(session.subtitleState, .loading)
        session.setDocument(nil)
        XCTAssertEqual(session.subtitleState, .none)
        XCTAssertEqual(session.mode, .off)
        XCTAssertNil(session.currentCue)
    }

    func testSubtitleIsLoadedOffTheMainThreadOncePerKey() async {
        let session = PlaybackSession(defaults: defaults)
        let document = bilingual
        let calls = Counter()
        session.loadSubtitle(key: "v1") {
            calls.increment()
            XCTAssertFalse(Thread.isMainThread)
            return document
        }
        session.loadSubtitle(key: "v1") {
            calls.increment()
            return nil
        }
        await waitUntil { session.subtitleState == .loaded }
        XCTAssertEqual(session.document, document)
        XCTAssertEqual(calls.value, 1, "the same version is read once")
    }

    func testLeavingThePageMidReadReadsAgainOnReturn() async {
        let session = PlaybackSession(defaults: defaults)
        let document = originalOnly
        session.loadSubtitle(key: "v1") {
            Thread.sleep(forTimeInterval: 0.2)
            return nil
        }
        session.close()
        session.loadSubtitle(key: "v1") { document }
        await waitUntil { session.subtitleState == .loaded }
        XCTAssertEqual(session.document, document)
    }

    // MARK: Cue lookup

    func testSeekingFindsTheCueOnScreen() {
        let session = PlaybackSession(defaults: defaults)
        session.setDocument(bilingual)
        session.seek(to: 1.5)
        XCTAssertEqual(session.currentCueIndex, 0)
        XCTAssertEqual(session.currentCue?.translation, "你好")
        session.seek(to: 2)
        XCTAssertEqual(session.currentCueIndex, 1, "cues are half-open: the next one starts at the boundary")
        session.seek(to: 4.5)
        XCTAssertNil(session.currentCueIndex, "nothing is shown in a gap")
        session.seek(toCue: 2)
        XCTAssertEqual(session.currentCueIndex, 2)
        session.seek(to: -3)
        XCTAssertNil(session.currentCueIndex)
        session.updateTime(.nan)
        XCTAssertNil(session.currentCueIndex)
    }

    func testTimeUpdatesChangeTheCueOnlyAtItsEdges() {
        let session = PlaybackSession(defaults: defaults)
        session.setDocument(bilingual)
        let changes = Counter()
        func track() {
            withObservationTracking { _ = session.currentCueIndex } onChange: { changes.increment() }
        }
        track()
        session.updateTime(1.0)
        XCTAssertEqual(changes.value, 1)
        track()
        for tick in 1 ... 29 { session.updateTime(1.0 + Double(tick) / 30) }
        XCTAssertEqual(changes.value, 1, "thirty ticks inside one cue do not redraw anything")
        session.updateTime(2.01)
        XCTAssertEqual(changes.value, 2)
    }

    // MARK: Overlay layout

    func testOverlaySizesScaleWithTheDrawnPictureHeight() throws {
        let layout = SubtitleLayout(videoWidth: 1920, videoHeight: 1080)
        let cue = bilingual.cues[0]
        let atScript = try XCTUnwrap(SubtitleOverlayFrame.make(
            cue: cue, mode: .bilingual, appearance: .init(),
            videoSize: CGSize(width: 1920, height: 1080), renderedSize: CGSize(width: 512, height: 288)
        ))
        XCTAssertEqual(atScript.lines.map(\.role), [.translation, .original], "translation above the original")
        XCTAssertEqual(atScript.lines[0].pointSize, Double(layout.chineseSize), accuracy: 0.001)
        XCTAssertEqual(atScript.lines[1].pointSize, Double(layout.originalSize), accuracy: 0.001)
        XCTAssertEqual(atScript.lines[0].fontName, "PingFang SC")
        XCTAssertEqual(atScript.lines[0].outlineWidth, 1, accuracy: 0.001)
        XCTAssertEqual(atScript.verticalMargin, Double(layout.marginV), accuracy: 0.001)
        XCTAssertFalse(atScript.alignsTop)

        let doubled = try XCTUnwrap(SubtitleOverlayFrame.make(
            cue: cue, mode: .bilingual, appearance: .init(),
            videoSize: CGSize(width: 1920, height: 1080), renderedSize: CGSize(width: 1024, height: 576)
        ))
        XCTAssertEqual(doubled.lines[0].pointSize, atScript.lines[0].pointSize * 2, accuracy: 0.001)
        XCTAssertEqual(doubled.lines[0].outlineWidth, 2, accuracy: 0.001, "the outline scales like the text")
        XCTAssertEqual(doubled.horizontalMargin, atScript.horizontalMargin * 2, accuracy: 0.001)

        // 720 points high: size = assSize * 720 / 288.
        let tall = try XCTUnwrap(SubtitleOverlayFrame.make(
            cue: cue, mode: .translation, appearance: .init(),
            videoSize: CGSize(width: 1920, height: 1080), renderedSize: CGSize(width: 1280, height: 720)
        ))
        XCTAssertEqual(tall.lines.map(\.role), [.translation])
        XCTAssertEqual(tall.lines[0].pointSize, Double(layout.chineseSize) * 720 / 288, accuracy: 0.001)
    }

    func testOverlayMatchesTheBurnedStyle() throws {
        let frame = try XCTUnwrap(SubtitleOverlayFrame.make(
            cue: bilingual.cues[0], mode: .bilingual,
            appearance: .init(fontScale: 1.4, alignment: SubtitleLayout.topAlignment, colorBGRHex: "00FFFF"),
            videoSize: CGSize(width: 1080, height: 1920), renderedSize: CGSize(width: 288, height: 512)
        ))
        let layout = SubtitleLayout(videoWidth: 1080, videoHeight: 1920, fontScale: 1.4, alignment: SubtitleLayout.topAlignment)
        XCTAssertTrue(frame.alignsTop)
        XCTAssertEqual(frame.lines[0].pointSize, layout.points(Double(layout.chineseSize), renderedHeight: 512), accuracy: 0.001,
                       "portrait and size scaling come from the shared layout")
        XCTAssertEqual(frame.lines[1].fillOpacity, 0.8, accuracy: 0.001, "the original under a translation is 80 % opaque")
        XCTAssertEqual(frame.lines[1].outlineOpacity, 0.8, accuracy: 0.001)
        XCTAssertEqual(frame.lines[0].outlineOpacity, 1)

        let contrast = try XCTUnwrap(SubtitleOverlayFrame.make(
            cue: bilingual.cues[0], mode: .bilingual, appearance: .init(),
            videoSize: nil, renderedSize: CGSize(width: 512, height: 288), increasedContrast: true
        ))
        XCTAssertEqual(contrast.lines[1].fillOpacity, 1, "Increase Contrast drops the fade")
        XCTAssertGreaterThan(contrast.lines[0].outlineWidth, 1, "and thickens the outline")

        let yellow = SubtitleOverlayAppearance(colorBGRHex: "00FFFF").fillRGB
        XCTAssertEqual(yellow.red, 1)
        XCTAssertEqual(yellow.green, 1)
        XCTAssertEqual(yellow.blue, 0)
        XCTAssertEqual(SubtitleOverlayAppearance(settings: AppSettings()), SubtitleOverlayAppearance())
    }

    func testOverlayDrawsNothingWhenOffOrBetweenCues() {
        XCTAssertNil(SubtitleOverlayFrame.make(
            cue: bilingual.cues[0], mode: .off, appearance: .init(), videoSize: nil, renderedSize: CGSize(width: 100, height: 100)
        ))
        XCTAssertNil(SubtitleOverlayFrame.make(
            cue: nil, mode: .bilingual, appearance: .init(), videoSize: nil, renderedSize: CGSize(width: 100, height: 100)
        ))
        XCTAssertNil(SubtitleOverlayFrame.make(
            cue: bilingual.cues[0], mode: .bilingual, appearance: .init(), videoSize: nil, renderedSize: .zero
        ))
    }

    func testOverlaySitsOnThePictureNotTheLetterbox() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let fitted = SubtitleOverlayFrame.videoRect(videoBounds: nil, videoSize: CGSize(width: 1920, height: 1080), in: bounds)
        XCTAssertEqual(fitted.minX, 0, accuracy: 0.001)
        XCTAssertEqual(fitted.minY, 218.75, accuracy: 0.001)
        XCTAssertEqual(fitted.width, 1000, accuracy: 0.001)
        XCTAssertEqual(fitted.height, 562.5, accuracy: 0.001)
        let reported = CGRect(x: 10, y: 20, width: 900, height: 500)
        XCTAssertEqual(SubtitleOverlayFrame.videoRect(videoBounds: reported, videoSize: nil, in: bounds), reported,
                       "before the picture's size is known, AVKit's own video bounds are used")
        let stale = CGRect(x: 0, y: 0, width: 500, height: 281.25)
        XCTAssertEqual(
            SubtitleOverlayFrame.videoRect(videoBounds: stale, videoSize: CGSize(width: 1920, height: 1080), in: bounds).width,
            1000, accuracy: 0.001, "bounds left over from before a resize do not shrink the subtitle"
        )
        XCTAssertEqual(SubtitleOverlayFrame.videoRect(videoBounds: .zero, videoSize: nil, in: bounds), bounds)
    }

    // MARK: Transcript

    func testTranscriptRowsFollowTheMode() {
        let bilingualRows = Transcript.rows(bilingual, mode: .bilingual)
        XCTAssertEqual(bilingualRows.map(\.primary), ["你好", "NASA is here", "再见"])
        XCTAssertEqual(bilingualRows.map(\.secondary), ["Hello", nil, "Bye now"])
        XCTAssertEqual(bilingualRows.map(\.time), ["0:01", "0:02", "0:05"])
        XCTAssertEqual(Transcript.rows(bilingual, mode: .off), bilingualRows, "with soft subtitles off it lists everything")
        XCTAssertEqual(Transcript.rows(bilingual, mode: .original).map(\.primary), ["Hello", "NASA is here", "Bye now"])
        XCTAssertEqual(Transcript.rows(bilingual, mode: .translation).map(\.primary), ["你好", "NASA is here", "再见"])
        XCTAssertTrue(Transcript.rows(nil, mode: .bilingual).isEmpty)
        XCTAssertEqual(Transcript.timeLabel(3725), "1:02:05")
    }

    func testTranscriptSearchMatchesEitherLanguage() {
        let rows = Transcript.rows(bilingual, mode: .bilingual)
        XCTAssertEqual(Transcript.filter(rows, query: "hello").map(\.id), [0])
        XCTAssertEqual(Transcript.filter(rows, query: "再见").map(\.id), [2])
        XCTAssertEqual(Transcript.filter(rows, query: "  ").count, 3)
        XCTAssertTrue(Transcript.filter(rows, query: "nothing").isEmpty)
        let originalRows = Transcript.rows(bilingual, mode: .original)
        XCTAssertTrue(Transcript.filter(originalRows, query: "你好").isEmpty, "only what is shown is searched")
    }

    func testTranscriptCopyText() {
        let rows = Transcript.rows(bilingual, mode: .bilingual)
        XCTAssertEqual(Transcript.copyText([rows[0]]), "你好\nHello")
        XCTAssertEqual(Transcript.copyText(rows), "你好\nHello\n\nNASA is here\n\n再见\nBye now")
        XCTAssertEqual(Transcript.copyText(Transcript.rows(bilingual, mode: .original)), "Hello\nNASA is here\nBye now")
    }

    func testTranscriptFollowsUntilScrolledByHand() {
        let rows = Transcript.rows(bilingual, mode: .bilingual)
        var follow = TranscriptFollow()
        XCTAssertEqual(follow.scrollTarget(current: 1, visible: rows), 1)
        XCTAssertFalse(follow.showsReturnButton(current: 1, visible: rows))
        XCTAssertNil(follow.scrollTarget(current: nil, visible: rows))

        follow.userScrolled()
        XCTAssertNil(follow.scrollTarget(current: 2, visible: rows), "a manual scroll stops following")
        XCTAssertTrue(follow.showsReturnButton(current: 2, visible: rows))
        XCTAssertFalse(follow.showsReturnButton(current: 2, visible: Transcript.filter(rows, query: "hello")),
                       "no way back to a cue the search hides")

        follow.resume()
        XCTAssertEqual(follow.scrollTarget(current: 2, visible: rows), 2)
        XCTAssertNil(follow.scrollTarget(current: 2, visible: Transcript.filter(rows, query: "hello")))
    }

    // MARK: Library search

    func testLibrarySearchMatchesSubtitleText() {
        let talk = LibraryItem(title: "Talk")
        let other = LibraryItem(title: "Other")
        let envelope = LibraryEnvelope(items: [talk, other])
        XCTAssertTrue(LibraryProjection.items(in: envelope, searchQuery: "再见").isEmpty)
        let found = LibraryProjection.items(
            in: envelope, searchQuery: "再见", subtitleText: [talk.id: bilingual.searchableText]
        )
        XCTAssertEqual(found.map(\.item.id), [talk.id])
        XCTAssertEqual(
            LibraryProjection.items(in: envelope, searchQuery: "other", subtitleText: [talk.id: bilingual.searchableText])
                .map(\.item.id),
            [other.id],
            "titles are still searched"
        )
        XCTAssertEqual(bilingual.searchableText, "你好\nHello\nNASA is here\n再见\nBye now")
    }

    func testSubtitleSearchIndexReadsEachVersionOnce() async throws {
        let reads = Counter()
        let index = SubtitleSearchIndex(read: { source in
            reads.increment()
            return "text of \(source.version.number)"
        })
        let root = URL(fileURLWithPath: "/lib")
        var changes = 0
        index.onChange = { changes += 1 }
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "a/Talk.en.zh-Hans.srt")
        var item = LibraryItem(title: "Talk", versions: [version(1, [srt])])
        let noSubtitle = LibraryItem(title: "Plain", versions: [version(1, [])])
        XCTAssertNil(SubtitleSource(item: noSubtitle, root: root), "an item without subtitles is not read")

        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        await index.settle()
        XCTAssertEqual(index.texts[item.id], "text of 1")
        XCTAssertEqual(changes, 1)

        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        await index.settle()
        XCTAssertEqual(reads.value, 1, "the same version is not read again")

        item.versions.append(version(2, [srt]))
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        await index.settle()
        XCTAssertEqual(reads.value, 2)
        XCTAssertEqual(index.texts[item.id], "text of 2", "a new version is read")

        index.prepare([])
        XCTAssertNil(index.texts[item.id], "a removed item is forgotten")
    }

    func testSubtitleSourceReadsTheFilesBesideTheVideo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PlayerSubtitleTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("v1"), withIntermediateDirectories: true)
        try "1\n00:00:01,000 --> 00:00:02,000\n你好\nHello\n"
            .write(to: root.appendingPathComponent("v1/Talk.en.zh-Hans.srt"), atomically: true, encoding: .utf8)
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "v1/Talk.en.zh-Hans.srt")
        let item = LibraryItem(title: "Talk", versions: [version(1, [srt])])
        let document = try XCTUnwrap(SubtitleSource(item: item, root: root)?.load())
        XCTAssertEqual(document.cues.first?.translation, "你好")
        XCTAssertEqual(document.cues.first?.original, "Hello")
    }

    func testLibraryFilesNeverResolveOutsideTheLibraryFolder() {
        let root = URL(fileURLWithPath: "/Users/me/Downloads/Moongate")
        XCTAssertEqual(LibraryFileLocation.url(forRelativePath: "Talk/Talk.mp4", root: root)?.path,
                       "/Users/me/Downloads/Moongate/Talk/Talk.mp4")
        XCTAssertNil(LibraryFileLocation.url(forRelativePath: "../Secrets.txt", root: root))
        XCTAssertNil(LibraryFileLocation.url(forRelativePath: "../MoongateOther/Talk.mp4", root: root),
                     "a sibling folder sharing the prefix is outside too")
        XCTAssertNil(LibraryFileLocation.url(forRelativePath: "a/../../x", root: root))
    }

    // MARK: Helpers

    private func version(_ number: Int, _ artifacts: [LibraryArtifact]) -> LibraryVersion {
        LibraryVersion(
            number: number,
            processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1),
            artifacts: artifacts
        )
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0 ..< 200 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition())
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
