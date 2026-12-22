import AVKit
@testable import Moongate
import MoongateCore
import MoongateMobileCore
import SwiftUI
import XCTest

/// TV3b: Up Next, subtitles clear of the playback bar, subtitles shown for a
/// moment after going back, and the transcript and screen text inspectors.
@MainActor
final class PlayerDetailsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "PlayerDetailsTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/Moongate/" + path), encoding: .utf8)
    }

    private final class Clock {
        var time: Double = 0
    }

    private func readySession(burned: Bool = false) throws -> (PlaybackSession, Clock) {
        let session = PlaybackSession(defaults: defaults)
        let clock = Clock()
        session.playerTime = { _ in clock.time }
        session.setVideo(URL(fileURLWithPath: "/nonexistent-details.mp4"), hasBurnedSubtitles: burned)
        session.itemBecameReady(duration: 60)
        let cues = [0.0, 5, 10, 15].map {
            SubtitleDocument.Cue(start: $0, end: $0 + 4, original: "line \($0)", translation: "译 \($0)")
        }
        session.setDocument(SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: cues))
        _ = try XCTUnwrap(session.player)
        return (session, clock)
    }

    // MARK: Going back shows the subtitles for a moment

    func testGoingBackWithSubtitlesOffShowsThemForAMoment() throws {
        let (session, clock) = try readySession()
        session.select(.off)
        XCTAssertEqual(session.shownMode, .off)

        clock.time = 30
        session.skip(by: 10)
        XCTAssertNil(session.peekMode, "Going forward shows nothing")

        clock.time = 30
        session.skip(by: -10)
        XCTAssertEqual(session.peekMode, .bilingual, "Both languages when there are both")
        XCTAssertEqual(session.shownMode, .bilingual)
        XCTAssertEqual(session.mode, .off, "The choice itself stays off")

        session.endPeek()
        XCTAssertEqual(session.shownMode, .off)

        clock.time = 12
        session.stepLine(forward: false)
        XCTAssertEqual(session.peekMode, .bilingual, "Previous Line goes back too")
        session.select(.original)
        XCTAssertNil(session.peekMode, "A choice ends it")
        XCTAssertEqual(session.shownMode, .original)
    }

    func testGoingBackWithSubtitlesOnOrBurnedInShowsNothingMore() throws {
        let (session, clock) = try readySession()
        session.select(.translation)
        clock.time = 30
        session.skip(by: -10)
        XCTAssertNil(session.peekMode)
        XCTAssertEqual(session.shownMode, .translation)

        let (burned, burnedClock) = try readySession(burned: true)
        burned.select(.off)
        burnedClock.time = 30
        burned.skip(by: -10)
        XCTAssertNil(burned.peekMode, "The picture already carries subtitles")
    }

    func testTheMediaKeysBackShowsTheSubtitlesToo() throws {
        let (session, clock) = try readySession()
        session.select(.off)
        clock.time = 30
        NowPlayingCommand.skipBack.perform(on: session)
        XCTAssertEqual(session.peekMode, .bilingual)
    }

    // MARK: Up Next

    func testUpNextWaitsForTheEndOfCaptionedVideoEvenBetweenCues() throws {
        let (session, clock) = try readySession()
        session.select(.bilingual)
        session.updateTime(55)
        XCTAssertTrue(session.isNearEnd)
        XCTAssertFalse(session.canOfferUpNext)
        clock.time = 60
        session.playbackReachedEnd()
        XCTAssertTrue(session.canOfferUpNext)
        session.updateTime(54)
        XCTAssertFalse(session.canOfferUpNext)
        session.select(.off)
        XCTAssertTrue(session.canOfferUpNext)

        let (burned, _) = try readySession(burned: true)
        burned.select(.off)
        burned.updateTime(55)
        XCTAssertFalse(burned.canOfferUpNext)
    }

    func testTheEndOfAVideoIsItsLastSecondsOrItsEnd() throws {
        XCTAssertFalse(PlaybackSession.isNearEnd(40, duration: 60))
        XCTAssertTrue(PlaybackSession.isNearEnd(50, duration: 60))
        XCTAssertFalse(PlaybackSession.isNearEnd(50, duration: nil), "Length unknown")
        XCTAssertFalse(PlaybackSession.isNearEnd(5, duration: 8), "A clip shorter than the window never offers it")

        let (session, _) = try readySession()
        session.updateTime(55)
        XCTAssertTrue(session.isNearEnd)
        session.updateTime(20)
        XCTAssertFalse(session.isNearEnd, "Going back takes the card away")
        session.playbackReachedEnd()
        XCTAssertTrue(session.isNearEnd)
    }

    /// PLAYER-4: the player reports its time once more as it stops at the
    /// end. For a clip shorter than the last-seconds window that report took
    /// the card away again right after the end showed it.
    func testAShortClipKeepsTheCardWhenThePlayerReportsItsEndOnceMore() throws {
        let session = PlaybackSession(defaults: defaults)
        let clock = Clock()
        session.playerTime = { _ in clock.time }
        session.setVideo(URL(fileURLWithPath: "/nonexistent-short.mp4"), hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 8)
        _ = try XCTUnwrap(session.player)
        clock.time = 8
        session.playbackReachedEnd()
        XCTAssertTrue(session.isNearEnd)
        session.updateTime(8)
        XCTAssertTrue(session.isNearEnd, "The report as playback stops keeps the card")
        session.updateTime(7.99)
        XCTAssertTrue(session.isNearEnd, "Still the end")
        session.updateTime(2)
        XCTAssertFalse(session.isNearEnd, "Going back takes the card away")
        session.updateTime(8)
        XCTAssertFalse(session.isNearEnd, "Only the end itself shows it again for a short clip")
    }

    func testUpNextIsTheNextPlayableVideoOfTheSameRowAndNeverWraps() {
        let ids = (0 ..< 4).map { _ in UUID() }
        let all: (UUID) -> Bool = { _ in true }
        XCTAssertEqual(UpNext.next(after: ids[0], in: ids, canPlay: all), ids[1])
        XCTAssertNil(UpNext.next(after: ids[3], in: ids, canPlay: all), "The end of the row")
        XCTAssertEqual(UpNext.next(after: ids[0], in: ids, canPlay: { $0 != ids[1] }), ids[2], "One still downloading is skipped")
        XCTAssertNil(UpNext.next(after: UUID(), in: ids, canPlay: all), "Not opened from this row")
        XCTAssertNil(UpNext.next(after: ids[0], in: [], canPlay: all), "No row: no card")
    }

    func testTheRowAVideoCameFromIsTheFirstShelfWithItElseTheGrid() {
        func card(_ id: UUID) -> ItemCard {
            ItemCard(
                id: id, title: "", coverURL: nil,
                status: LibraryStatusLine(text: "", symbol: "", tone: .normal),
                activity: nil, failure: nil, isPinned: false, site: "", addedAt: Date(timeIntervalSince1970: 0)
            )
        }
        let ids = (0 ..< 5).map { _ in UUID() }
        var layout = HomeLayout()
        layout.hero = [card(ids[4])]
        layout.shelves = [
            HomeShelf(kind: .continueWatching, cards: [card(ids[0]), card(ids[1])]),
            HomeShelf(kind: .recentlyAdded, cards: [card(ids[1]), card(ids[2])]),
        ]
        XCTAssertEqual(layout.upNextOrder(containing: ids[1]), [ids[0], ids[1]], "The first row that has it")
        XCTAssertEqual(layout.upNextOrder(containing: ids[2]), [ids[1], ids[2]])
        XCTAssertEqual(layout.upNextOrder(containing: ids[4]), [], "The large picture is no row")

        var small = HomeLayout()
        small.grid = [card(ids[0]), card(ids[3])]
        XCTAssertEqual(small.upNextOrder(containing: ids[3]), [ids[0], ids[3]])
    }

    func testTheNextVideoPlaysInTheSameWindowFromTheSameRow() {
        let a = UUID(), b = UUID(), c = UUID()
        let player = PlayerWindowModel(defaults: defaults, showMainWindow: {})
        player.show(a, upNext: [a, b, c], videoURL: nil)
        player.windowDidAppear()
        XCTAssertEqual(player.upNextItemID(playsHere: { _ in true }), b)
        XCTAssertEqual(player.upNextItemID(playsHere: { $0 != b }), c, "One that cannot play here is skipped")

        let page = player.pageID
        player.showNext(b)
        XCTAssertEqual(player.itemID, b, "Played in the same window")
        XCTAssertNotEqual(player.pageID, page, "A fresh session for the next video")
        XCTAssertEqual(player.upNextOrder, [a, b, c], "Still the row it came from")
        XCTAssertEqual(player.upNextItemID(playsHere: { _ in true }), c)
        player.showNext(c)
        XCTAssertNil(player.upNextItemID(playsHere: { _ in true }), "The row has nothing after its last video")
    }

    /// 12-16: a video plays in the player window, whatever page the main
    /// window shows, and the main window stays on that page; closing the
    /// player returns to it as it was left.
    func testPlayingLeavesTheMainWindowOnItsPage() throws {
        let model = try source("Presentation/BrowseModel.swift")
        let open = try XCTUnwrap(model.range(of: "func open(_ id: UUID, fromBeginning: Bool = false, upNext: [UUID]? = nil) {").map {
            String(model[$0.upperBound...]).components(separatedBy: "\n    }\n").first ?? ""
        })
        XCTAssertTrue(open.contains("showForPlayback(id, upNext: upNext, videoURL: workspace.fileStatus(for: id).videoURL)"))
        let show = try XCTUnwrap(model.range(of: "private func showForPlayback(_ id: UUID, upNext: [UUID]?, videoURL: URL?) {").map {
            String(model[$0.upperBound...]).components(separatedBy: "\n    }\n").first ?? ""
        })
        XCTAssertTrue(show.contains("playerWindow.show(id, upNext: row, videoURL: videoURL)"))
        // A found subtitle line opens the same way as the cover.
        let match = try XCTUnwrap(model.range(of: "func openSubtitleMatch(_ match: SubtitleSearchMatch) {").map {
            String(model[$0.upperBound...]).components(separatedBy: "\n    }\n").first ?? ""
        })
        for body in [open, show, match] {
            for change in ["navigation.show", "navigation.close", "navigation.goBack", "path ="] {
                XCTAssertFalse(body.contains(change), "No page is pushed or closed: \(change)")
            }
            XCTAssertFalse(body.contains("selection ="), "The main window's selection stays")
        }
        let play = try XCTUnwrap(model.range(of: "private func play(_ id: UUID, fromBeginning: Bool) {").map {
            String(model[$0.upperBound...]).components(separatedBy: "\n    }\n").first ?? ""
        })
        XCTAssertFalse(play.contains("selection"))
        let workspace = try source("LibraryWorkspaceModel.swift")
        let request = try XCTUnwrap(workspace.range(of: "func play(itemID: UUID, explainsInPlace: Bool = false").map {
            String(workspace[$0.upperBound...].prefix(2600))
        })
        XCTAssertFalse(request.contains("selectedItemID = itemID"), "Playing does not select")
        XCTAssertTrue(request.contains("guard playerItemID == itemID, playbackIntentID == intentID else { return }"),
                      "A file still being examined plays if the player still shows it")
    }

    /// The player's files are kept like the selection's, so the player never
    /// reads the disk as it draws, even for a video the main window has not selected.
    func testThePlayersVideoHasItsFilesKeptLikeTheSelections() throws {
        let workspace = try source("LibraryWorkspaceModel.swift")
        XCTAssertTrue(workspace.contains("if itemID == playerItemID { return playerFiles }"))
        XCTAssertTrue(workspace.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .contains("didSet { if playerItemID != oldValue { cancelSubtitlePlayback() refreshSelectedFiles() } }"))
        let model = try source("Player/PlayerWindowModel.swift")
        XCTAssertTrue(model.contains("didSet { if itemID != oldValue { browse?.workspace.playerItemID = itemID } }"))
    }

    /// The thumbnail's hairline follows its rounded corners, whatever the
    /// cover's shape, and the glass around it is concentric with them.
    func testTheUpNextCardsThumbnailKeepsItsWholeHairline() throws {
        let page = try source("Player/PlayerPage.swift")
        let card = try XCTUnwrap(page.range(of: "struct UpNextCard").map { String(page[$0.lowerBound...]) })
        XCTAssertTrue(card.contains(".padding(-Stroke.hairline)"), "The thumbnail's own square line lies outside the clip")
        XCTAssertTrue(card.contains("RoundedRectangle(cornerRadius: Radius.thumbnailCard, style: .continuous)\n                    .strokeBorder(.quaternary, lineWidth: Stroke.hairline)"))
        XCTAssertTrue(card.contains(".buttonBorderShape(.roundedRectangle(radius: Self.cornerRadius))"))
        let shown = NSHostingView(rootView: UpNextCard(title: "下一个视频", coverURL: nil, coverFileURL: nil) {}
            .environmentObject(Localizer(language: .zhHans)))
        XCTAssertEqual(shown.fittingSize.height, Thumbnail.cardHeight + 2 * UpNextCard.thumbnailInset,
                       "The glass is as far from the thumbnail above and below as at its side")
        XCTAssertTrue(card.contains(".font(.title3.weight(.semibold))"), "A step up from 13 pt")
        XCTAssertTrue(page.contains(".padding(.bottom, ControlBarClearance.clearance(for: chrome.playerHeight) + Spacing.md)"),
                      "Still clear of the playback bar")
    }

    func testTheUpNextCardIsWiredAndWordedInEveryLanguage() throws {
        let page = try source("Player/PlayerPage.swift")
        XCTAssertTrue(page.contains("session.canOfferUpNext, !chrome.pictureControlsHidden"))
        XCTAssertTrue(page.contains("let nextID = browse.upNextItemID"))
        XCTAssertTrue(page.contains("browse.playNext(nextID)"), "It plays only when clicked")
        XCTAssertTrue(page.contains(".buttonStyle(.glass)"), "A system glass button, no new glass surface")
        let model = try source("Presentation/BrowseModel.swift")
        XCTAssertTrue(model.contains("row = cards.map(\\.id)"), "From the library: its order as filtered")
        for key in [L.Playback.upNext, L.Playback.upNextLabel, L.Subtitles.noSubtitlesTitle, L.Revisions.undoEditName] {
            for language in ResolvedLanguage.allCases {
                let text = LocalizedStrings.string(key, language: language)
                XCTAssertNotEqual(text, key, "\(key) in \(language)")
                XCTAssertFalse(text.isEmpty)
            }
        }
        XCTAssertEqual(LocalizedStrings.string(L.Playback.upNext, language: .zhHans), "接着看")
        XCTAssertEqual(LocalizedStrings.string(L.Playback.upNext, language: .zhHant), "接著看")
    }

    // MARK: Clear of the playback bar

    func testBottomSubtitlesRiseOnlyAsFarAsTheBarReaches() {
        let height = ControlBarClearance.clearance(for: 450)
        XCTAssertEqual(ControlBarClearance.lift(controlsShown: false, alignsTop: false, playerHeight: 450, letterbox: 0, verticalMargin: 20), 0)
        XCTAssertEqual(
            ControlBarClearance.lift(controlsShown: true, alignsTop: false, playerHeight: 450, letterbox: 0, verticalMargin: 20), height - 20
        )
        XCTAssertEqual(
            ControlBarClearance.lift(controlsShown: true, alignsTop: false, playerHeight: 450, letterbox: 30, verticalMargin: 20), height - 50,
            "A letterbox under the picture takes part of it"
        )
        XCTAssertEqual(
            ControlBarClearance.lift(controlsShown: true, alignsTop: false, playerHeight: 450, letterbox: 200, verticalMargin: 20), 0,
            "The bar sits in the letterbox"
        )
        XCTAssertEqual(
            ControlBarClearance.lift(controlsShown: true, alignsTop: true, playerHeight: 450, letterbox: 0, verticalMargin: 20), 0,
            "Top subtitles are clear of it"
        )
    }

    func testBottomSubtitlesClearTheMeasuredFloatingBarWithoutExcessiveTravel() {
        // Actual distance from window bottom to AVKit's top edge, at 2 pt resolution.
        let measured: [(Double, Double)] = [(302, 140), (450, 170), (648, 208),
                                            (800, 238), (828, 244), (1080, 292)]
        for (height, top) in measured {
            let clearance = ControlBarClearance.clearance(for: height)
            XCTAssertTrue((8...20).contains(clearance - top))
        }
    }

    func testTheBarIsGuessedFromThePointer() {
        XCTAssertTrue(ControlBarClearance.controlsShown(pointerInside: true, movedRecently: true, isPlaying: true))
        XCTAssertFalse(ControlBarClearance.controlsShown(pointerInside: true, movedRecently: false, isPlaying: true),
                       "Resting during playback hides it")
        XCTAssertTrue(ControlBarClearance.controlsShown(pointerInside: true, movedRecently: false, isPlaying: false),
                      "Paused, it stays")
        XCTAssertFalse(ControlBarClearance.controlsShown(pointerInside: false, movedRecently: true, isPlaying: false))
    }

    func testTheOverlayFollowsTheShownModeAndThePointer() throws {
        let overlay = try source("Player/SubtitleOverlay.swift")
        XCTAssertTrue(overlay.contains("mode: session.shownMode,"))
        XCTAssertTrue(overlay.contains("frame.verticalMargin + lift"))
        XCTAssertTrue(overlay.contains("override func hitTest(_ point: NSPoint) -> NSView? { nil }"),
                      "The pointer is followed without taking clicks from the player")
        XCTAssertFalse(overlay.contains("NSTrackingArea"),
                       "A tracking area inside AVKit's overlay keeps the playback bar from ever hiding")
    }

    func testThePointerSamplesSayWhetherItRested() {
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        XCTAssertEqual(ControlBarPointer.state(inside: false, lastMoveAt: now, now: now), .init(),
                       "Outside the player nothing shows")
        XCTAssertEqual(ControlBarPointer.state(inside: true, lastMoveAt: now.addingTimeInterval(-1), now: now),
                       .init(inside: true, movedRecently: true))
        XCTAssertEqual(
            ControlBarPointer.state(
                inside: true, lastMoveAt: now.addingTimeInterval(-ControlBarClearance.restSeconds), now: now
            ),
            .init(inside: true, movedRecently: false),
            "Resting as long as AVKit waits counts as rested"
        )
    }

    // MARK: Transcript

    func testACorrectedLineUndoesBackToWhatItRead() throws {
        let cues = [SubtitleDocument.Cue(start: 0, end: 2, original: "hello", translation: "你好")]
        var document = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: cues)
        let key = try XCTUnwrap(document.key(at: 0))

        // First correction: undo restores the line.
        let first = SubtitleRevisionChange.edit(key, original: "hello", translation: "您好")
        XCTAssertEqual(Transcript.undoing(first, in: document), .restore(key))
        document.revise(key, original: "hello", translation: "您好")

        // A second correction: undo goes back to the first, not to the original.
        let second = SubtitleRevisionChange.edit(key, original: "hallo", translation: "您好")
        let undo = try XCTUnwrap(Transcript.undoing(second, in: document))
        document.revise(key, original: "hallo", translation: "您好")
        guard case .edit(_, let original, let translation) = undo else { return XCTFail("\(undo)") }
        document.revise(key, original: original, translation: translation)
        XCTAssertEqual(document.cues[0].shownOriginal, "hello")
        XCTAssertEqual(document.cues[0].shownTranslation, "您好")
        XCTAssertNil(document.cues[0].revision?.original, "The original is as produced again")

        XCTAssertNil(Transcript.undoing(.edit(key, original: "hello", translation: " 您好 "), in: document),
                     "Nothing changed: nothing to undo")
        XCTAssertNil(Transcript.undoing(.restore(key), in: document), "Revert registers its own undo")
    }

    func testTheMarksShareOneLine() {
        XCTAssertEqual(Transcript.marks(edited: "已修改", fromLyrics: "歌词"), "已修改 · 歌词")
        XCTAssertEqual(Transcript.marks(edited: nil, fromLyrics: "歌词"), "歌词")
        XCTAssertEqual(Transcript.marks(edited: nil, fromLyrics: nil), "")
    }

    func testBackToCurrentLinePointsWhereTheLineIs() {
        XCTAssertTrue(TranscriptFollow.currentIsAbove(current: 2, shown: [10, 11, 12]))
        XCTAssertFalse(TranscriptFollow.currentIsAbove(current: 40, shown: [10, 11, 12]))
        XCTAssertFalse(TranscriptFollow.currentIsAbove(current: 2, shown: []), "Not known: down, as before")
        XCTAssertFalse(TranscriptFollow.currentIsAbove(current: nil, shown: [1]))
    }

    func testTheInspectorsUseSystemControlsAndSayWhyTheyAreLocked() throws {
        let inspector = try source("Player/PlayerInspector.swift")
        XCTAssertFalse(inspector.contains("L.Revisions.editorHelp"), "No tooltip for Return and Esc")
        XCTAssertFalse(inspector.contains("Color.accentColor.opacity"), "The current line is not a second selection")
        XCTAssertTrue(inspector.contains(".fill(.quaternary)"))
        XCTAssertTrue(inspector.contains("TranscriptSearchField("), "The system search field")
        XCTAssertTrue(inspector.contains("Button(localizer.t(L.Common.cancel), role: .cancel)"))
        XCTAssertTrue(inspector.contains("if !editing.canEdit, let lockHelp = editing.lockHelp"))
        XCTAssertTrue(inspector.contains("ContentUnavailableView"))
        XCTAssertTrue(inspector.contains("undoManager?.setActionName(localizer.t(L.Revisions.undoEditName))"))
        XCTAssertTrue(try source("Player/TranscriptSearchField.swift").contains("NSSearchField()"))

        let screenText = try source("Player/ScreenTextListView.swift")
        XCTAssertFalse(screenText.contains("L.Revisions.editorHelp"))
        XCTAssertFalse(screenText.contains(".toggleStyle(.switch)"), "Checkboxes, as the Show All above them")
        XCTAssertFalse(screenText.contains("\"safari\""), "The default browser need not be Safari")
        XCTAssertTrue(screenText.contains("ContentUnavailableView"))
        XCTAssertTrue(screenText.contains("if !editing.canEdit, let lockHelp"))

        for file in ["Player/PlayerPage.swift", "Shell/BrowseShell.swift"] {
            XCTAssertTrue(try source(file).contains("min: Layout.inspectorMinWidth, ideal: Layout.inspectorIdealWidth"),
                          "\(file): one inspector width for every page")
        }
    }

    // MARK: Review fixes

    func testAnOldRowIsNotOfferedForAVideoOpenedFromElsewhere() {
        let a = UUID(), b = UUID()
        XCTAssertTrue(BrowseModel.keepsUpNextOrder(page: .detail, openItemID: a, opening: a),
                      "Play on a video's page keeps the row the page came from")
        XCTAssertTrue(BrowseModel.keepsUpNextOrder(page: .player, openItemID: a, opening: a),
                      "Play from Beginning in the player window keeps it")
        XCTAssertFalse(BrowseModel.keepsUpNextOrder(page: .player, openItemID: a, opening: b),
                       "Another video from the activity popover: the library's order")
        let model = try? source("Presentation/BrowseModel.swift")
        XCTAssertEqual(model?.contains("Self.keepsUpNextOrder(page: .player, openItemID: playerWindow.itemID, opening: id)"), true,
                       "The player window's own video keeps its row")
        XCTAssertFalse(BrowseModel.keepsUpNextOrder(page: .detail, openItemID: a, opening: b))
        XCTAssertFalse(BrowseModel.keepsUpNextOrder(page: .library, openItemID: nil, opening: a))
    }

    func testACorrectionsUndoLeavesWithItsPage() throws {
        let page = try source("Player/PlayerPage.swift")
        XCTAssertTrue(page.contains("undoManager?.removeAllActions(withTarget: session)"),
                      "⌘Z off the player must not change a video no longer on screen")
    }

    /// PLAYER-9: the empty list used to offer a Show All button right under
    /// the always-shown Show All checkbox, both doing the same thing.
    func testShowAllIsTheOneCheckboxNotASecondButtonInTheEmptyList() throws {
        XCTAssertTrue(ScreenTextList.make(document: nil, showsAll: true).isEmpty, "Nothing at all: nothing to show")
        let view = try source("Player/ScreenTextListView.swift")
        XCTAssertTrue(view.contains("Toggle(localizer.t(L.ScreenText.listShowAll), isOn: $showsAll)"))
        XCTAssertFalse(view.contains("Button(localizer.t(L.ScreenText.listShowAll))"),
                       "One control for Show All, not two side by side")
    }
}
