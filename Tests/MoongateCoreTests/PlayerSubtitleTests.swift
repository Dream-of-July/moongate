import AVFoundation
import Dispatch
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

    func testLeavingThePageDuringAReloadReadsTheNewSubtitleOnReturn() async {
        let session = PlaybackSession(defaults: defaults)
        let first = originalOnly
        let second = bilingual
        session.loadSubtitle(key: "v1") { first }
        await waitUntil { session.document == first }

        // A new version arrives while the old document is shown; the page
        // leaves before the read finishes.
        session.loadSubtitle(key: "v2") {
            Thread.sleep(forTimeInterval: 0.2)
            return nil
        }
        XCTAssertEqual(session.subtitleState, .loaded, "the old document stays on screen meanwhile")
        session.close()
        session.loadSubtitle(key: "v2") { second }
        await waitUntil { session.document == second }
        XCTAssertEqual(session.document, second, "the interrupted reload is started again")
    }

    func testLateFileReadCannotReplaceStreamCaptionsAndTheSameFileReloadsOnReturn() async throws {
        let session = PlaybackSession(defaults: defaults)
        let file = originalOnly
        let online = bilingual
        let started = Counter()
        let release = DispatchSemaphore(value: 0)
        let oldRead = try XCTUnwrap(session.loadSubtitle(key: "v1") {
            started.increment()
            _ = release.wait(timeout: .now() + 3)
            return file
        })
        await waitUntil { started.value == 1 }
        let url = try XCTUnwrap(URL(string: "https://example.invalid/video"))
        let lifetime = session.useStreamCaptions(at: url)
        session.publishStreamCaptions(online, from: lifetime)

        release.signal()
        await oldRead.value
        XCTAssertEqual(session.document, online, "The finished local read cannot publish to the online clock")
        XCTAssertNil(session.loadSubtitle(key: "v1") { file }, "An online owner does not start file reads")

        session.useFileCaptions()
        XCTAssertNil(session.document, "Old online cues must not stand in while the file is reloaded")
        let reopened = try XCTUnwrap(session.loadSubtitle(key: "v1") { file })
        await reopened.value
        XCTAssertEqual(session.document, file)
    }

    @MainActor
    private final class WebsiteClock: WebsitePlayback {
        var seeks: [Double] = []
        func seek(_ value: Double) { seeks.append(value) }
        func play() {}
        func pause() {}
        func speed(_ value: Float) {}
    }

    func testSameURLReplacedStreamCannotPublishOrUseItsOldClock() throws {
        let session = PlaybackSession(defaults: defaults)
        let url = try XCTUnwrap(URL(string: "https://example.invalid/video"))
        let first = WebsiteClock()
        let old = session.useStreamCaptions(at: url)
        session.attachWebsite(first)
        session.publishStreamCaptions(originalOnly, from: old)

        session.useFileCaptions()
        session.attachWebsite(nil)
        let current = session.useStreamCaptions(at: url)
        let second = WebsiteClock()
        session.attachWebsite(second)
        session.publishStreamCaptions(bilingual, from: current)
        session.seek(to: 50)

        XCTAssertNotEqual(old, current)
        session.publishStreamCaptions(originalOnly, from: old)
        session.followStreamWebsite(from: old, seconds: 0, total: 100, playing: true)
        XCTAssertEqual(session.document, bilingual)
        XCTAssertTrue(second.seeks.isEmpty, "The old page cannot satisfy current seek metadata")
        XCTAssertNil(session.duration)
        session.followStreamWebsite(from: current, seconds: 0, total: 200, playing: false)
        XCTAssertEqual(second.seeks, [50])
        XCTAssertEqual(session.duration, 200)

        session.close()
        session.publishStreamCaptions(originalOnly, from: current)
        XCTAssertNil(session.document, "A replayed callback cannot write through after closing the page")
    }

    func testSubtitleSwitchNeedsAPictureOnScreen() {
        let session = PlaybackSession(defaults: defaults)
        session.setDocument(bilingual)
        XCTAssertFalse(session.canSwitchMode, "the subtitle reads fine, but no picture is on screen")
        session.setVideo(URL(fileURLWithPath: "/nonexistent-clean.mp4"), hasBurnedSubtitles: false)
        XCTAssertTrue(session.canSwitchMode)
        session.setVideo(nil, hasBurnedSubtitles: false)
        XCTAssertFalse(session.canSwitchMode, "the picture went away (moved, undecodable)")

        let empty = PlaybackSession(defaults: defaults)
        empty.setVideo(URL(fileURLWithPath: "/nonexistent-clean.mp4"), hasBurnedSubtitles: false)
        XCTAssertFalse(empty.canSwitchMode, "still reading the subtitle")
        empty.setDocument(nil)
        XCTAssertFalse(empty.canSwitchMode, "no subtitle")
        session.close()
        empty.close()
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
        let em = SubtitleOverlayFrame.libassFontSizeScale(fontName: "PingFang SC")
        XCTAssertEqual(atScript.lines[0].pointSize, Double(layout.chineseSize) * em, accuracy: 0.001)
        XCTAssertEqual(atScript.lines[1].pointSize, Double(layout.originalSize) * em, accuracy: 0.001)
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
        XCTAssertEqual(tall.lines[0].pointSize, Double(layout.chineseSize) * 720 / 288 * em, accuracy: 0.001)
    }

    func testOverlayUsesLibassLineHeightForTheFontSize() {
        // libass sizes PingFang by its whole line (ascent 1.06 em + descent 0.34 em),
        // measured against a burned frame: the burned text is 0.71 of the ASS value as points.
        XCTAssertEqual(SubtitleOverlayFrame.libassFontSizeScale(fontName: "PingFang SC"), 1 / 1.4, accuracy: 0.01)
    }

    func testOverlayMatchesTheBurnedStyle() throws {
        let frame = try XCTUnwrap(SubtitleOverlayFrame.make(
            cue: bilingual.cues[0], mode: .bilingual,
            appearance: .init(fontScale: 1.4, alignment: SubtitleLayout.topAlignment, colorBGRHex: "00FFFF"),
            videoSize: CGSize(width: 1080, height: 1920), renderedSize: CGSize(width: 288, height: 512)
        ))
        let layout = SubtitleLayout(videoWidth: 1080, videoHeight: 1920, fontScale: 1.4, alignment: SubtitleLayout.topAlignment)
        XCTAssertTrue(frame.alignsTop)
        XCTAssertEqual(frame.lines[0].pointSize, layout.points(Double(layout.chineseSize), renderedHeight: 512)
                       * SubtitleOverlayFrame.libassFontSizeScale(fontName: "PingFang SC"), accuracy: 0.001,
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

    func testTranscriptInteraction() {
        XCTAssertEqual(TranscriptInteraction.escape(query: "hello"), .clearQuery)
        XCTAssertEqual(TranscriptInteraction.escape(query: ""), .leaveField,
                       "Esc in an empty field lets go, so the next Esc goes back")

        XCTAssertTrue(TranscriptInteraction.clickPlays(modifiers: []),
                      "a plain click plays, even on the row already selected")
        XCTAssertTrue(TranscriptInteraction.clickPlays(modifiers: [.option, .capsLock]))
        XCTAssertFalse(TranscriptInteraction.clickPlays(modifiers: [.command]), "⌘-click only extends the selection")
        XCTAssertFalse(TranscriptInteraction.clickPlays(modifiers: [.shift]))

        XCTAssertNil(TranscriptInteraction.scrollAnimation(reduceMotion: true), "Reduce Motion: no gliding")
        XCTAssertNotNil(TranscriptInteraction.scrollAnimation(reduceMotion: false))
    }

    func testPlayerStringsUseTheAppsOwnTerms() {
        let keys = [L.Subtitles.burnedVideoHelp, L.Subtitles.noSubtitleHelp, L.Subtitles.copyCue, L.Subtitles.copyAllCues]
        for language in ResolvedLanguage.allCases {
            for key in keys {
                let text = LocalizedStrings.string(key, language: language)
                // macOS says 拷贝 / 拷貝 for Copy, so 复制 / 複製 is the word to avoid.
                for avoided in ["软字幕", "軟字幕", "复制", "複製", "這個影片", "soft subtitle"] {
                    XCTAssertFalse(text.contains(avoided), "\(language) \(key): \(text)")
                }
            }
        }
        // macOS calls it 拷贝 / 拷貝.
        XCTAssertEqual(LocalizedStrings.string(L.Subtitles.copyCue, language: .zhHans), "拷贝")
        XCTAssertEqual(LocalizedStrings.string(L.Subtitles.copyCue, language: .zhHant), "拷貝")
        XCTAssertTrue(LocalizedStrings.string(L.Subtitles.burnedVideoHelp, language: .zhHans).contains("压进画面"))
        XCTAssertTrue(LocalizedStrings.string(L.Subtitles.burnedVideoHelp, language: .zhHant).contains("壓進畫面"))
    }

    // MARK: Library search

    func testLibrarySearchMatchesSubtitleText() {
        let talk = LibraryItem(title: "Talk")
        let other = LibraryItem(title: "Other")
        let envelope = LibraryEnvelope(items: [talk, other])
        XCTAssertTrue(LibraryProjection.items(in: envelope, searchQuery: "再见").isEmpty)
        let folded = [talk.id: LibraryProjection.foldedForSearch(bilingual.searchableText)]
        let matches = LibraryProjection.subtitleMatches(query: "再见", in: folded)
        XCTAssertEqual(matches, [talk.id])
        let found = LibraryProjection.items(in: envelope, searchQuery: "再见", subtitleMatches: matches)
        XCTAssertEqual(found.map(\.item.id), [talk.id])
        XCTAssertEqual(
            Set(LibraryProjection.items(in: envelope, searchQuery: "other", subtitleMatches: [talk.id]).map(\.item.id)),
            [other.id, talk.id],
            "titles are still searched; subtitle hits are added to them"
        )
        XCTAssertEqual(LibraryProjection.items(in: envelope, searchQuery: "  ", subtitleMatches: [talk.id]).count, 2,
                       "no search shows everything")
        XCTAssertEqual(bilingual.searchableText, "你好\nHello\nNASA is here\n再见\nBye now")
    }

    func testSubtitleMatchingIgnoresCaseAndAccentsLikeTitleSearch() {
        let id = UUID()
        let folded = [id: LibraryProjection.foldedForSearch("Un Café à Paris\nNASA")]
        XCTAssertEqual(LibraryProjection.subtitleMatches(query: "cafe a", in: folded), [id])
        XCTAssertEqual(LibraryProjection.subtitleMatches(query: "  nasa ", in: folded), [id], "the query is trimmed")
        XCTAssertEqual(LibraryProjection.subtitleMatches(query: "CAFÉ", in: folded), [id])
        XCTAssertTrue(LibraryProjection.subtitleMatches(query: "tokyo", in: folded).isEmpty)
        XCTAssertTrue(LibraryProjection.subtitleMatches(query: " ", in: folded).isEmpty)
    }

    func testSubtitleSearchIndexReadsEachVersionOnce() async throws {
        let reads = Counter()
        let index = SubtitleSearchIndex(debounce: .zero, read: { source in
            reads.increment()
            return searchDocument("Text of \(source.version.number)")
        })
        let root = URL(fileURLWithPath: "/lib")
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "a/Talk.en.zh-Hans.srt")
        var item = LibraryItem(title: "Talk", versions: [version(1, [srt])])
        let noSubtitle = LibraryItem(title: "Plain", versions: [version(1, [])])
        XCTAssertNil(SubtitleSource(item: noSubtitle, root: root), "an item without subtitles is not read")

        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        await index.settle()
        XCTAssertEqual(index.texts[item.id]?.firstMatch(for: "text of 1")?.text, "Text of 1")

        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        await index.settle()
        XCTAssertEqual(reads.value, 1, "the same version is not read again")

        item.versions.append(version(2, [srt]))
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        await index.settle()
        XCTAssertEqual(reads.value, 2)
        XCTAssertEqual(index.texts[item.id]?.firstMatch(for: "text of 2")?.text, "Text of 2", "a new version is read")

        index.prepare([])
        XCTAssertNil(index.texts[item.id], "a removed item is forgotten")
    }

    func testSubtitleSearchIndexMatchesOffTheMainThreadAndDropsStaleQueries() async throws {
        let root = URL(fileURLWithPath: "/lib")
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "a/Talk.en.zh-Hans.srt")
        let hello = LibraryItem(title: "A", versions: [version(1, [srt])])
        let bye = LibraryItem(title: "B", versions: [version(1, [srt])])
        let texts = [hello.id: "Hello there", bye.id: "Goodbye"]
        let index = SubtitleSearchIndex(debounce: .zero, read: { texts[$0.itemID].map(searchDocument) })
        var changes = 0
        index.onChange = { changes += 1 }

        index.search("hello")
        index.prepare([hello, bye].compactMap { SubtitleSource(item: $0, root: root) })
        XCTAssertEqual(index.matches(for: "hello"), [], "nothing is matched before the text is read")
        await index.settle()
        XCTAssertEqual(index.matches(for: "hello"), [hello.id], "text that arrives later is matched")
        XCTAssertEqual(changes, 1)

        index.search("hello")
        await index.settle()
        XCTAssertEqual(changes, 1, "asking again for the same query does not match again")

        index.search("hell")
        XCTAssertEqual(index.matches(for: "hell"), [hello.id],
                       "while a shorter query is matched, the longer query's hits still match it")
        index.search("o")
        XCTAssertEqual(index.matches(for: "o"), [hello.id], "still a subset of the real answer")
        index.search("bye")
        XCTAssertEqual(index.matches(for: "bye"), [], "an unrelated query never shows the old hits")
        await index.settle()
        XCTAssertEqual(index.matches(for: "bye"), [bye.id])
        XCTAssertEqual(index.matches(for: "hello"), [], "only the latest query keeps its answer")

        index.search("")
        await index.settle()
        XCTAssertEqual(index.matches(for: ""), [], "an empty query matches nothing by subtitle")

        index.search("goodbye")
        index.prepare([hello].compactMap { SubtitleSource(item: $0, root: root) })
        await index.settle()
        XCTAssertEqual(index.matches(for: "goodbye"), [], "a removed item is no longer a hit")
    }

    func testSubtitleSearchKeepsTheMainThreadFreeOnALargeLibrary() async throws {
        // 200 items with about 300 KB of subtitle text each (60 MB in all):
        // the old projection scanned all of it on the main thread per keystroke.
        let root = URL(fileURLWithPath: "/lib")
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "a/Talk.en.zh-Hans.srt")
        let items = (0 ..< 200).map { LibraryItem(title: "Item \($0)", versions: [version(1, [srt])]) }
        let target = items[137].id
        let filler = String(repeating: "Lorem ipsum dolor sit amet 你好世界 ", count: 8_000)
        let index = SubtitleSearchIndex(debounce: .zero, read: { source in
            searchDocument(source.itemID == target ? filler + "needle in the haystack" : filler)
        })
        index.prepare(items.compactMap { SubtitleSource(item: $0, root: root) })
        await index.settle()

        let envelope = LibraryEnvelope(items: items)
        let clock = ContinuousClock()
        let mainThreadCost = clock.measure {
            for query in ["n", "ne", "nee", "need", "needl", "needle"] {
                index.search(query)
                _ = LibraryProjection.items(in: envelope, searchQuery: query, subtitleMatches: index.matches(for: query))
            }
        }
        XCTAssertLessThan(mainThreadCost, .milliseconds(500), "typing only schedules work; no text is scanned here")
        await index.settle()
        XCTAssertEqual(index.matches(for: "needle"), [target])
        XCTAssertEqual(
            LibraryProjection.items(in: envelope, searchQuery: "needle", subtitleMatches: index.matches(for: "needle"))
                .map(\.item.id),
            [target]
        )
    }

    func testColdSearchWaitsForARealSubtitleHitButDoesNotWithholdTitles() async throws {
        let gate = DispatchSemaphore(value: 0)
        let artifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "a/Training.srt")
        let item = LibraryItem(title: "Training Clip", versions: [version(1, [artifact])])
        let root = URL(fileURLWithPath: "/synthetic")
        let index = SubtitleSearchIndex(debounce: .zero, read: { _ in
            guard gate.wait(timeout: .now() + 10) == .success else { return nil }
            return searchDocument("violet meteor 728")
        })
        let query = "violet meteor 728"
        let envelope = LibraryEnvelope(items: [item])
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        index.search(query)
        XCTAssertEqual(index.status(for: query), .searching)
        XCTAssertTrue(index.matches(for: query).isEmpty)
        XCTAssertEqual(LibraryProjection.items(in: envelope, searchQuery: "Training Clip").map(\.id), [item.id])

        gate.signal()
        await index.settle()
        XCTAssertEqual(index.status(for: query), .complete)
        XCTAssertEqual(index.matches(for: query), [item.id])
    }

    func testConfirmedMissPublishesReadinessEvenWhenTheHitSetNeverChanges() async throws {
        let gate = DispatchSemaphore(value: 0)
        let artifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "a/Training.srt")
        let item = LibraryItem(title: "Training Clip", versions: [version(1, [artifact])])
        let index = SubtitleSearchIndex(debounce: .zero, read: { _ in
            guard gate.wait(timeout: .now() + 10) == .success else { return nil }
            return searchDocument("something else")
        })
        var resultChanges = 0
        var statusChanges = 0
        index.onChange = { resultChanges += 1 }
        index.onStatusChange = { statusChanges += 1 }
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: URL(fileURLWithPath: "/synthetic")))])
        index.search("absent")
        XCTAssertEqual(index.status(for: "absent"), .searching)
        gate.signal()
        await index.settle()
        XCTAssertEqual(index.status(for: "absent"), .complete)
        XCTAssertTrue(index.matches(for: "absent").isEmpty)
        XCTAssertEqual(resultChanges, 0)
        XCTAssertEqual(statusChanges, 1)
    }

    func testUnreadableSubtitlesFinishWithRecoveryAndRetryOnlyFailedFiles() async throws {
        let reads = Counter()
        let artifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "a/Training.srt")
        let failed = LibraryItem(title: "Training Clip", versions: [version(1, [artifact])])
        let healthy = LibraryItem(title: "Other Clip", versions: [version(1, [artifact])])
        let index = SubtitleSearchIndex(debounce: .zero, read: { source in
            reads.increment()
            if source.itemID == healthy.id { return searchDocument("healthy subtitle") }
            return reads.value > 2 ? searchDocument("restored subtitle") : nil
        })
        let root = URL(fileURLWithPath: "/synthetic")
        let sources = try [failed, healthy].map { try XCTUnwrap(SubtitleSource(item: $0, root: root)) }
        index.prepare(sources)
        index.search("subtitle")
        await index.settle()
        XCTAssertEqual(index.status(for: "subtitle"), .incomplete)
        XCTAssertEqual(index.matches(for: "subtitle"), [healthy.id], "A real hit remains visible despite the partial read.")
        index.prepare(sources)
        await index.settle()
        XCTAssertEqual(reads.value, 2, "A render is not a retry.")

        index.allowRetryForUnreadableFiles()
        index.prepare(sources)
        XCTAssertEqual(index.status(for: "subtitle"), .searching)
        XCTAssertEqual(index.matches(for: "subtitle"), [healthy.id])
        await index.settle()
        XCTAssertEqual(index.status(for: "subtitle"), .complete)
        XCTAssertEqual(index.matches(for: "subtitle"), [failed.id, healthy.id])
        XCTAssertEqual(reads.value, 3, "Do not re-read the healthy subtitle.")
    }

    func testNewQueryOnlyQueuesTheLatestEditionBehindItsOwnPhysicalRead() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let artifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "a/Training.srt")
        let starter = version(1, [artifact])
        var item = LibraryItem(title: "Training Clip", versions: [starter])
        let otherArtifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "b/Another.srt")
        let other = LibraryItem(title: "Another Clip", versions: [version(1, [otherArtifact])])
        let root = URL(fileURLWithPath: "/synthetic")
        let calls = Counter()
        let index = SubtitleSearchIndex(debounce: .zero, read: { source in
            if source.itemID == other.id { return searchDocument("independent caption") }
            calls.increment()
            if source.version.number != 1 { return searchDocument("version \(source.version.number)") }
            guard gate.wait(timeout: .now() + 10) == .success else { return nil }
            return searchDocument("obsolete version")
        })
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        index.search("obsolete version")
        await waitUntil { calls.value == 1 }

        for revision in 2...6 {
            item.versions = [version(revision, [artifact])]
            index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        }
        index.prepare(try [item, other].map { try XCTUnwrap(SubtitleSource(item: $0, root: root)) })
        index.search("independent")
        await waitUntil { index.matches(for: "independent") == [other.id] }
        XCTAssertEqual(calls.value, 1, "A must not start a second physical parse while its old read is blocked.")
        XCTAssertEqual(index.status(for: "independent"), .searching, "Its independent hit is visible during the queue.")
        index.search("version")
        await index.settle(includingReads: false)
        XCTAssertTrue(index.matches(for: "version").isEmpty)
        gate.signal()
        await index.settle()
        XCTAssertEqual(calls.value, 2, "Release one latest version, not every observed intermediate version.")
        XCTAssertEqual(index.texts[item.id]?.firstMatch(for: "version 6")?.text, "version 6")
        XCTAssertEqual(index.status(for: "version"), .complete)
        XCTAssertEqual(index.matches(for: "version"), [item.id])
    }

    func testDeletingOrLeavingSearchDropsDeferredWorkWithoutPublishingItsOldRead() async throws {
        let root = URL(fileURLWithPath: "/synthetic")
        let artifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "a/waiting.srt")
        for remove in [true, false] {
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            let reads = Counter()
            var item = LibraryItem(title: "Training Clip", versions: [version(1, [artifact])])
            let index = SubtitleSearchIndex(debounce: .zero, read: { source in
                reads.increment()
                if source.version.number == 1 { _ = gate.wait(timeout: .now() + 10) }
                return searchDocument(source.version.number == 1 ? "old" : "last")
            })
            index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
            index.search("last")
            await waitUntil { reads.value == 1 }
            item.versions = [version(2, [artifact])]
            let desired = try XCTUnwrap(SubtitleSource(item: item, root: root))
            index.prepare([desired])
            if remove { index.prepare([]) } else { index.search(" \n") }

            gate.signal()
            await index.settle()
            XCTAssertEqual(index.status(for: remove ? "last" : " \n"), remove ? .complete : .idle)
            XCTAssertTrue(index.texts.isEmpty)
            XCTAssertEqual(reads.value, 1, "No deferred parse after deleting the item or clearing the search.")
            index.prepare([desired])
            index.search("last")
            await index.settle()
            XCTAssertEqual(reads.value, 2)
            XCTAssertEqual(index.matches(for: "last"), [item.id])
        }
    }

    func testRetiredCachedEditionCannotBeReusedOrMatchedWhileItsReplacementReads() async throws {
        let gate = DispatchSemaphore(value: 0)
        let artifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "a/Training.srt")
        var item = LibraryItem(title: "Training Clip", versions: [version(1, [artifact])])
        let root = URL(fileURLWithPath: "/synthetic")
        let index = SubtitleSearchIndex(debounce: .zero, read: { source in
            if source.version.number == 1 { return searchDocument("retired phrase A") }
            guard gate.wait(timeout: .now() + 10) == .success else { return nil }
            return searchDocument("current phrase B")
        })
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        index.search("retired phrase A")
        await index.settle()
        XCTAssertEqual(index.matches(for: "retired phrase A"), [item.id], "Prove A was already indexed and shown.")

        item.versions.append(version(2, [artifact]))
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        XCTAssertTrue(index.matches(for: "retired phrase A").isEmpty, "Do not reuse cached membership synchronously.")
        index.search("retired")
        await index.settle(includingReads: false)
        XCTAssertTrue(index.matches(for: "retired").isEmpty, "The finished query must not scan the retired text while B is still held.")
        XCTAssertEqual(index.status(for: "retired"), .searching)
        XCTAssertEqual(LibraryProjection.items(in: LibraryEnvelope(items: [item]), searchQuery: "Training Clip").map(\.id), [item.id])

        gate.signal()
        await index.settle()
        XCTAssertEqual(index.status(for: "retired"), .complete)
        XCTAssertTrue(index.matches(for: "retired").isEmpty)
        index.search("current phrase B")
        await index.settle()
        XCTAssertEqual(index.status(for: "current phrase B"), .complete)
        XCTAssertEqual(index.matches(for: "current phrase B"), [item.id])
    }

    func testSameVersionArtifactReplacementAndNormalizedRootChangeInvalidateSearch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let relocated = root.appendingPathComponent("relocated", isDirectory: true)
        try FileManager.default.createDirectory(at: relocated, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "Training.srt"
        func write(_ marker: String, to folder: URL) throws {
            try "1\n00:00:01,000 --> 00:00:02,000\n\(marker)\n".write(
                to: folder.appendingPathComponent(path), atomically: true, encoding: .utf8
            )
        }
        try write("retired caption A", to: root)
        let old = try LibraryArtifact(role: .sourceSubtitle, relativePath: path, modifiedAt: .distantPast)
        var item = LibraryItem(title: "Training Clip", versions: [version(1, [old])])
        let reads = Counter()
        let index = SubtitleSearchIndex(debounce: .zero, read: { source in
            reads.increment()
            return source.load()
        })
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        index.search("retired")
        await index.settle()
        XCTAssertEqual(index.matches(for: "retired"), [item.id])

        try write("repaired caption B", to: root)
        item.versions[0].artifacts = [try LibraryArtifact(role: .sourceSubtitle, relativePath: path, modifiedAt: Date())]
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        XCTAssertTrue(index.matches(for: "retired").isEmpty, "Same version and path do not make the replaced artifact current.")
        index.search("repaired")
        await index.settle()
        XCTAssertEqual(index.matches(for: "repaired"), [item.id])

        try write("relocated caption C", to: relocated)
        item.versions[0].rootPath = relocated.path
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        XCTAssertTrue(index.matches(for: "repaired").isEmpty, "The same artifact reference under another root describes different data.")
        index.search("relocated")
        await index.settle()
        XCTAssertEqual(index.matches(for: "relocated"), [item.id])

        item.versions[0].rootPath = relocated.path + "/."
        index.prepare([try XCTUnwrap(SubtitleSource(item: item, root: root))])
        for query in ["r", "relocated c", "relocated"] { index.search(query) }
        await index.settle()
        XCTAssertEqual(reads.value, 3, "Equivalent roots and typing do not re-read subtitles.")
    }

    func testNextActualPreparationFindsASubtitleRestoredWithoutRecordChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let artifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "missing.srt")
        let item = LibraryItem(title: "Training Clip", versions: [version(1, [artifact])])
        let source = try XCTUnwrap(SubtitleSource(item: item, root: root))
        let index = SubtitleSearchIndex(debounce: .zero)
        index.prepare([source])
        index.search("restored")
        await index.settle()
        XCTAssertEqual(index.status(for: "restored"), .incomplete)

        try "1\n00:00:01,000 --> 00:00:02,000\nrestored caption\n".write(
            to: root.appendingPathComponent("missing.srt"), atomically: true, encoding: .utf8
        )
        index.search("restored caption")
        await index.settle()
        XCTAssertEqual(index.status(for: "restored caption"), .incomplete, "Typing alone does not probe disk again.")
        index.prepare([source])
        await index.settle()
        XCTAssertEqual(index.status(for: "restored caption"), .complete)
        XCTAssertEqual(index.matches(for: "restored caption"), [item.id])
    }

    func testFileRewrittenDuringReadCannotPublishItsOldText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("race.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nold caption\n".write(to: url, atomically: true, encoding: .utf8)
        let artifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: "race.srt")
        let item = LibraryItem(title: "Training Clip", versions: [version(1, [artifact])])
        let source = try XCTUnwrap(SubtitleSource(item: item, root: root))
        let gate = DispatchSemaphore(value: 0)
        let reads = Counter()
        let index = SubtitleSearchIndex(debounce: .zero, read: { loaded in
            let text = loaded.load()
            reads.increment()
            if reads.value == 1 { _ = gate.wait(timeout: .now() + 10) }
            return text
        })
        index.prepare([source])
        index.search("old caption")
        await waitUntil { reads.value == 1 }
        try "1\n00:00:01,000 --> 00:00:02,000\nnew caption\n".write(to: url, atomically: true, encoding: .utf8)
        gate.signal()
        await index.settle()
        XCTAssertTrue(index.matches(for: "old caption").isEmpty)
        XCTAssertEqual(index.status(for: "old caption"), .incomplete)

        index.prepare([source])
        index.search("new caption")
        await index.settle()
        XCTAssertEqual(index.matches(for: "new caption"), [item.id])
        XCTAssertEqual(reads.value, 2, "Read the changed edition once, without automatically re-reading inside a race.")
    }

    func testBatchAdmitsOnlyCurrentFilesAndRefreshesOnlyWrittenSubtitles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        func srt(_ marker: String) -> String { "1\n00:00:01,000 --> 00:00:02,000\n\(marker)\n" }
        let aURL = root.appendingPathComponent("a.srt")
        let bURL = root.appendingPathComponent("b.srt")
        try srt("earlier caption").write(to: aURL, atomically: false, encoding: .utf8)
        try srt("steady caption").write(to: bURL, atomically: false, encoding: .utf8)
        let a = LibraryItem(title: "A", versions: [version(1, [try LibraryArtifact(role: .sourceSubtitle, relativePath: "a.srt")])])
        let b = LibraryItem(title: "B", versions: [version(1, [try LibraryArtifact(role: .sourceSubtitle, relativePath: "b.srt")])])
        let sources = try [a, b].map { try XCTUnwrap(SubtitleSource(item: $0, root: root)) }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let reads = Counter()
        let index = SubtitleSearchIndex(debounce: .zero, read: { source in
            let text = source.load()
            reads.increment()
            if source.itemID == b.id { _ = gate.wait(timeout: .now() + 10) }
            return text
        })
        index.prepare(sources)
        index.search("earlier")
        await waitUntil { reads.value == 2 } // A has been parsed, B still owns the pending completion.
        let replacement = srt("current caption")
        XCTAssertEqual(replacement.utf8.count, srt("earlier caption").utf8.count)
        let write = try FileHandle(forWritingTo: aURL)
        try write.write(contentsOf: Data(replacement.utf8))
        try write.close()
        index.search("caption")
        gate.signal()
        await index.settle()
        XCTAssertEqual(index.status(for: "caption"), .incomplete)
        XCTAssertEqual(index.matches(for: "caption"), [b.id], "Keep the healthy hit but reject A's completed obsolete bytes.")

        let unrelated = root.appendingPathComponent("clip.mp4").path
        XCTAssertFalse(index.refreshWrittenFiles([unrelated]), "Video writes do not index subtitles.")
        index.search("earlier")
        await index.settle()
        XCTAssertTrue(index.matches(for: "earlier").isEmpty)
        XCTAssertEqual(reads.value, 2)
        XCTAssertTrue(index.refreshWrittenFiles([aURL.path, unrelated]))
        XCTAssertFalse(index.refreshWrittenFiles([aURL.path]), "An unchanged repeated event does not restart the file read.")
        index.search("current")
        await index.settle()
        XCTAssertEqual(index.status(for: "current"), .complete)
        XCTAssertEqual(index.matches(for: "current"), [a.id])
        XCTAssertEqual(reads.value, 3, "Only the ordinary write's recorded subtitle owner is reparsed.")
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

private func searchDocument(_ text: String) -> SubtitleDocument {
    SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: [
        .init(start: 0, end: 1, original: text)
    ])
}
