import AppKit
import AVFoundation
import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// Where a video was left: the rules, the store, and the player going back
/// there (or to the beginning).
final class PlaybackResumePolicyTests: XCTestCase {
    func testNothingBeforeTenSecondsIsWorthResuming() {
        XCTAssertEqual(PlaybackResumePolicy.save(9.9, duration: 600), .clear)
        XCTAssertEqual(PlaybackResumePolicy.save(10, duration: 600), .save)
        XCTAssertNil(PlaybackResumePolicy.save(90, duration: nil), "Unknown length: change nothing")
        XCTAssertNil(PlaybackResumePolicy.save(90, duration: 0))
    }

    func testTheEndCountsAsWatchedInProportionToTheLength() {
        XCTAssertEqual(PlaybackResumePolicy.endWindow(duration: 120), 6, accuracy: 0.001, "A two-minute song: 6 s")
        XCTAssertEqual(PlaybackResumePolicy.endWindow(duration: 60), 5, "Never less than 5 s")
        XCTAssertEqual(PlaybackResumePolicy.endWindow(duration: 3600), 30, "Never more than 30 s")
        XCTAssertTrue(PlaybackResumePolicy.isFinished(114, duration: 120))
        XCTAssertFalse(PlaybackResumePolicy.isFinished(113.9, duration: 120))
        XCTAssertEqual(PlaybackResumePolicy.save(114, duration: 120), .clear, "Finished: start over next time")
        XCTAssertEqual(PlaybackResumePolicy.save(3569, duration: 3600), .save)
        XCTAssertEqual(PlaybackResumePolicy.save(3570, duration: 3600), .clear)
    }

    func testALengthThatDiffersByMoreThanTwoSecondsOrOnePercentIsAnotherFile() {
        XCTAssertTrue(PlaybackResumePolicy.sameVideo(storedDuration: 100, currentDuration: 102))
        XCTAssertFalse(PlaybackResumePolicy.sameVideo(storedDuration: 100, currentDuration: 102.5))
        XCTAssertTrue(PlaybackResumePolicy.sameVideo(storedDuration: 600, currentDuration: 605.9), "1 % of ten minutes")
        XCTAssertFalse(PlaybackResumePolicy.sameVideo(storedDuration: 600, currentDuration: 610))
    }

    func testResumingChecksTheFileAndThePlace() {
        let position = PlaybackPosition(seconds: 90, duration: 600, savedAt: Date())
        XCTAssertEqual(PlaybackResumePolicy.resume(position, duration: 600.4), .resume(90))
        XCTAssertEqual(PlaybackResumePolicy.resume(position, duration: 300), .discard, "Another file")
        XCTAssertEqual(PlaybackResumePolicy.resume(position, duration: nil), .keep, "Not sure: keep it, start at 0")
        let nearEnd = PlaybackPosition(seconds: 590, duration: 600, savedAt: Date())
        XCTAssertEqual(PlaybackResumePolicy.resume(nearEnd, duration: 600), .discard)
    }
}

@MainActor
final class PlaybackPositionStoreTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "PlaybackPositionStoreTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testAPositionIsReadBackByTheNextLaunch() {
        let id = UUID()
        PlaybackPositionStore(defaults: defaults).record(90, duration: 600, for: id, commits: true)
        let again = PlaybackPositionStore(defaults: defaults)
        XCTAssertEqual(again.position(for: id)?.seconds, 90)
        XCTAssertEqual(again.position(for: id)?.duration, 600)
        XCTAssertNil(again.position(for: UUID()))
    }

    func testOnlyCommittedSavesRedrawTheCovers() {
        let store = PlaybackPositionStore(defaults: defaults)
        let id = UUID()
        store.record(30, duration: 600, for: id, commits: false)
        XCTAssertEqual(store.revision, 0, "Saves while playing do not redraw the grid")
        XCTAssertEqual(store.position(for: id)?.seconds, 30)
        store.record(40, duration: 600, for: id, commits: true)
        XCTAssertEqual(store.revision, 1)
        store.remove(id)
        XCTAssertEqual(store.revision, 2, "Forgetting is shown too")
        store.remove(id)
        XCTAssertEqual(store.revision, 2, "Nothing to forget, nothing to redraw")
    }

    func testTheStartAndTheEndForgetThePosition() {
        let store = PlaybackPositionStore(defaults: defaults)
        let id = UUID()
        store.record(90, duration: 600, for: id, commits: true)
        store.record(5, duration: 600, for: id, commits: true)
        XCTAssertNil(store.position(for: id), "Back near the start")
        store.record(90, duration: 600, for: id, commits: true)
        store.record(595, duration: 600, for: id, commits: true)
        XCTAssertNil(store.position(for: id), "Watched to the end")
        store.record(90, duration: 600, for: id, commits: true)
        store.record(200, duration: nil, for: id, commits: true)
        XCTAssertEqual(store.position(for: id)?.seconds, 90, "An unknown length changes nothing")
    }

    func testTheOldestPositionsGoBeyondTheCap() {
        var clock = Date(timeIntervalSince1970: 0)
        let store = PlaybackPositionStore(defaults: defaults, now: { clock })
        let ids = (0...PlaybackPositionStore.capacity).map { _ in UUID() }
        for id in ids {
            clock += 1
            store.record(60, duration: 600, for: id, commits: false)
        }
        XCTAssertEqual(store.count, PlaybackPositionStore.capacity)
        XCTAssertNil(store.position(for: ids[0]), "The oldest went")
        XCTAssertNotNil(store.position(for: ids[1]))
        XCTAssertNotNil(store.position(for: ids.last!))
        XCTAssertEqual(PlaybackPositionStore(defaults: defaults).count, PlaybackPositionStore.capacity)
    }

    func testUnreadableDataIsForgottenAndOnlyIdsAndNumbersAreKept() throws {
        defaults.set(Data("not json".utf8), forKey: PlaybackPositionStore.key)
        let store = PlaybackPositionStore(defaults: defaults)
        XCTAssertEqual(store.count, 0)
        let id = UUID()
        store.record(90, duration: 600, for: id, commits: true)
        let data = try XCTUnwrap(defaults.data(forKey: PlaybackPositionStore.key))
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        XCTAssertEqual(Array(raw.keys), [id.uuidString])
        XCTAssertEqual(Set(raw[id.uuidString]!.keys), ["seconds", "duration", "savedAt"])
    }

    func testOneUnreadableEntryDoesNotTakeTheOthers() throws {
        let good = UUID(), newer = UUID(), older = UUID()
        let json = """
        {
          "\(good.uuidString)": {"seconds": 90, "duration": 600, "savedAt": 0},
          "\(newer.uuidString)": {"seconds": 120, "duration": 600, "savedAt": 0, "someLaterField": "x"},
          "\(older.uuidString)": {"seconds": 60, "duration": 600, "savedAt": 0},
          "\(UUID().uuidString)": {"seconds": "ninety", "duration": 600, "savedAt": 0},
          "\(UUID().uuidString)": {"seconds": 90, "duration": 0, "savedAt": 0},
          "\(UUID().uuidString)": [1, 2, 3],
          "not-an-id": {"seconds": 90, "duration": 600, "savedAt": 0}
        }
        """
        defaults.set(Data(json.utf8), forKey: PlaybackPositionStore.key)
        let store = PlaybackPositionStore(defaults: defaults)
        XCTAssertEqual(store.count, 3, "Only the broken entries go")
        XCTAssertEqual(store.position(for: good)?.seconds, 90)
        XCTAssertEqual(store.position(for: newer)?.seconds, 120, "A field added later does not break reading")
        XCTAssertEqual(store.position(for: older)?.lengthWasUnknown, false, "Saved before the flag existed")

        defaults.set(Data("[1, 2]".utf8), forKey: PlaybackPositionStore.key)
        XCTAssertEqual(PlaybackPositionStore(defaults: defaults).count, 0, "Not a dictionary: nothing")
    }

    func testOnlyAPlaceThatWouldResumeIsOfferedAsResume() throws {
        let store = PlaybackPositionStore(defaults: defaults)
        let id = UUID()
        XCTAssertFalse(store.resumes(id), "Nothing remembered")
        store.record(90, duration: 600, for: id, commits: true)
        XCTAssertTrue(store.resumes(id))

        let revision = store.revision
        store.markLengthUnknown(id)
        XCTAssertFalse(store.resumes(id), "It started at the beginning last time: say Play, not Resume")
        XCTAssertEqual(store.position(for: id)?.seconds, 90, "The place is kept for a later try")
        XCTAssertEqual(store.revision, revision + 1, "The menus are told")
        XCTAssertEqual(PlaybackPositionStore(defaults: defaults).resumes(id), false, "Also after a relaunch")

        store.record(100, duration: 600, for: id, commits: true)
        XCTAssertTrue(store.resumes(id), "A later save with a known length is a fresh place")
    }
}

@MainActor
final class PlaybackResumeSessionTests: XCTestCase {
    /// The player's clock and the seeks it was asked for; a player without a
    /// file never moves by itself.
    private final class FakeClock {
        var time: Double = 0
        var now = Date(timeIntervalSince1970: 1_000)
        var seeks: [Double] = []
    }

    private var suite = ""
    private var defaults: UserDefaults!
    private var store: PlaybackPositionStore!
    private let itemID = UUID()
    private let url = URL(fileURLWithPath: "/nonexistent-resume.mp4")

    override func setUp() async throws {
        suite = "PlaybackResumeSessionTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        store = PlaybackPositionStore(defaults: defaults)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeSession() -> (PlaybackSession, FakeClock) {
        let session = PlaybackSession(defaults: defaults)
        let clock = FakeClock()
        session.playerTime = { _ in clock.time }
        session.now = { clock.now }
        session.startSeeker = { _, seconds, done in
            clock.seeks.append(seconds)
            clock.time = seconds
            done(true)
        }
        session.trackPositions(of: itemID, in: store)
        return (session, clock)
    }

    private func leftAt(_ seconds: Double, of duration: Double = 600) {
        store.record(seconds, duration: duration, for: itemID, commits: true)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    @MainActor
    private final class Website: WebsitePlayback {
        var seeks: [Double] = []
        var plays = 0
        func seek(_ value: Double) { seeks.append(value) }
        func play() { plays += 1 }
        func pause() {}
        func speed(_ value: Float) {}
    }

    func testWebResumeWaitsForMatchingMetadataAndDoesNotSaveThePreSeekClock() {
        leftAt(90)
        let (session, _) = makeSession()
        let site = Website()
        session.attachWebsite(site)
        let request = LibraryWorkspaceModel.PlaybackRequest(itemID: itemID)
        XCTAssertTrue(session.playWebsite(request))
        XCTAssertFalse(session.playWebsite(request))
        session.followWebsite(seconds: 0, total: 0, playing: false)
        session.followWebsite(seconds: 0.1, total: .infinity, playing: true)
        XCTAssertTrue(site.seeks.isEmpty)
        XCTAssertEqual(site.plays, 1)
        session.followWebsite(seconds: 0.2, total: 600, playing: true)
        session.followWebsite(seconds: 0.3, total: 600, playing: true)
        XCTAssertEqual(site.seeks, [90])
        XCTAssertEqual(store.position(for: itemID)?.seconds, 90)
        XCTAssertNil(session.resumeNotice)
        session.followWebsite(seconds: 90.1, total: 600, playing: true)
        XCTAssertEqual(session.resumeNotice?.seconds, 90)
        session.followWebsite(seconds: 91, total: 600, playing: false)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 91, "A pause commits even within the periodic save interval")
        session.followWebsite(seconds: 93, total: 600, playing: true)
        session.close()
        XCTAssertEqual(store.position(for: itemID)?.seconds, 93)
        XCTAssertFalse(session.canControlPlayback)
    }

    func testWebResumeProtectsUnknownLengthAndRejectsAnotherVideo() {
        leftAt(90)
        let (session, _) = makeSession()
        let site = Website()
        session.attachWebsite(site)
        session.followWebsite(seconds: 30, total: .nan, playing: true)
        session.close()
        XCTAssertTrue(site.seeks.isEmpty)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 90)

        session.attachWebsite(site)
        session.followWebsite(seconds: 0, total: 120, playing: false)
        XCTAssertTrue(site.seeks.isEmpty)
        XCTAssertNil(store.position(for: itemID))
    }

    func testWebPlayRequestsOverrideResumeWithoutOpeningAnotherPage() {
        leftAt(90)
        let (session, _) = makeSession()
        let site = Website()
        session.attachWebsite(site)
        XCTAssertFalse(session.playWebsite(.init(itemID: UUID(), fromBeginning: true)))
        session.playWebsite(.init(itemID: itemID, startSeconds: 42))
        session.followWebsite(seconds: 0, total: 600, playing: false)
        XCTAssertEqual(site.seeks, [42])
        session.followWebsite(seconds: 42, total: 600, playing: true)
        session.followWebsite(seconds: 43, total: 600, playing: false)
        XCTAssertNil(session.resumeNotice)

        session.playWebsite(.init(itemID: itemID))
        XCTAssertEqual(site.plays, 2, "Continue plays from the current page without a second seek")
        XCTAssertEqual(site.seeks, [42])
        let restart = LibraryWorkspaceModel.PlaybackRequest(itemID: itemID, fromBeginning: true)
        XCTAssertTrue(session.playWebsite(restart))
        XCTAssertFalse(session.playWebsite(restart))
        XCTAssertEqual(site.seeks, [42, 0])
        session.followWebsite(seconds: 43, total: 600, playing: true)
        session.close()
        XCTAssertNil(store.position(for: itemID), "A stale clock must not undo Play from Beginning")
    }

    func testPlayWaitsForTheResumePointSoNothingIsHeardFromZero() throws {
        leftAt(90)
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        let player = try XCTUnwrap(session.player)

        session.startPlayback()
        XCTAssertEqual(player.rate, 0, "Not before the player is at 1:30")
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [90])
        XCTAssertEqual(player.rate, 1, "Plays once it is there")
        XCTAssertEqual(session.resumeNotice?.seconds, 90, "Says so on the picture")
    }

    func testInterruptedStartupSeekDoesNotClaimResumeOrOverwriteTheSavedPlace() throws {
        leftAt(90)
        let (session, clock) = makeSession()
        var attempts: [@MainActor (Bool) -> Void] = []
        session.startSeeker = { _, seconds, finished in
            clock.seeks.append(seconds)
            attempts.append(finished)
        }
        session.setVideo(url, hasBurnedSubtitles: false)
        let player = try XCTUnwrap(session.player)
        session.setDocument(SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: [
            .init(start: 88, end: 96, original: "Remembered line")
        ]))
        session.startPlayback()
        session.itemBecameReady(duration: 600)

        let first = try XCTUnwrap(attempts.first)
        first(false)

        XCTAssertNil(session.resumeNotice)
        XCTAssertNil(session.currentCue, "Do not show a cue from a seek that never happened")
        XCTAssertFalse(session.togglePauses, "The interrupted startup must not leave queued autoplay")
        XCTAssertEqual(player.rate, 0)
        session.playbackPaused()
        session.close()
        XCTAssertEqual(clock.seeks, [90], "Do not retry without a new request")
        XCTAssertEqual(store.position(for: itemID)?.seconds, 90)
        XCTAssertEqual(PlaybackPositionStore(defaults: defaults).position(for: itemID)?.seconds, 90)
    }

    func testPlayRetriesInterruptedResumeAndOnlyTheCurrentSeekCanCompleteIt() throws {
        leftAt(90)
        let (session, clock) = makeSession()
        var attempts: [@MainActor (Bool) -> Void] = []
        session.startSeeker = { _, seconds, finished in
            clock.seeks.append(seconds)
            attempts.append(finished)
        }
        session.setVideo(url, hasBurnedSubtitles: false)
        let player = try XCTUnwrap(session.player)
        session.startPlayback()
        session.itemBecameReady(duration: 600)
        let first = try XCTUnwrap(attempts.first)
        first(false)

        session.startPlayback()
        session.startPlayback()
        XCTAssertEqual(clock.seeks, [90, 90], "Only one new seek may be in progress")
        first(true)
        XCTAssertNil(session.resumeNotice)
        XCTAssertEqual(player.rate, 0)
        clock.time = 90
        let second = try XCTUnwrap(attempts.last)
        second(true)
        XCTAssertEqual(session.resumeNotice?.seconds, 90)
        XCTAssertEqual(player.rate, 1)
    }

    func testClosedOrReplacedPlayerCannotPublishLateResume() throws {
        leftAt(90)
        let (session, clock) = makeSession()
        var attempts: [@MainActor (Bool) -> Void] = []
        session.startSeeker = { _, seconds, finished in
            clock.seeks.append(seconds)
            attempts.append(finished)
        }
        session.setVideo(url, hasBurnedSubtitles: false)
        session.startPlayback()
        session.itemBecameReady(duration: 600)
        let first = try XCTUnwrap(attempts.first)

        session.setVideo(URL(fileURLWithPath: "/nonexistent-later-resume.mp4"), hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        let second = try XCTUnwrap(attempts.last)
        XCTAssertEqual(clock.seeks, [90, 90])
        first(true)
        XCTAssertNil(session.resumeNotice, "A replaced player cannot acknowledge the new seek")
        session.close()
        second(true)
        XCTAssertNil(session.resumeNotice, "A closed page cannot announce a resume")
        session.savePosition(commits: true)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 90)
    }

    func testPlayFromBeginningWinsOverAnOutstandingStartupSeek() throws {
        leftAt(90)
        let (session, _) = makeSession()
        var attempt: (@MainActor (Bool) -> Void)?
        session.startSeeker = { _, _, finished in attempt = finished }
        session.setVideo(url, hasBurnedSubtitles: false)
        session.startPlayback()
        session.itemBecameReady(duration: 600)

        session.restartFromBeginning()
        let finish = try XCTUnwrap(attempt)
        finish(true)
        XCTAssertNil(session.resumeNotice)
        XCTAssertNil(store.position(for: itemID))
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 1)
    }

    func testScrubbingSupersedesResumeAndLateStartupCompletion() throws {
        leftAt(90)
        let (session, clock) = makeSession()
        var startup: (@MainActor (Bool) -> Void)?
        session.startSeeker = { _, _, done in startup = done }
        session.setVideo(url, hasBurnedSubtitles: false)
        session.startPlayback()
        session.itemBecameReady(duration: 600)
        XCTAssertNotNil(startup)
        session.scrubSeeker = { _, seconds, _, done in
            clock.time = seconds
            done(true)
        }
        session.scrub(15)
        startup?(true)
        XCTAssertNil(session.resumeNotice)
        session.endScrub(30)
        XCTAssertEqual(clock.time, 30)
        XCTAssertEqual(session.player?.rate, 1)
        session.savePosition(commits: true)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 30)
    }

    func testASkipBeforeTheResumePointIsReachedGoesFromThere() throws {
        leftAt(90)
        let (session, _) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        let cues = [0.0, 95, 200].map { SubtitleDocument.Cue(start: $0, end: $0 + 10, original: "line \($0)") }
        session.setDocument(SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: cues))

        // The player is still at 0:00, on its way to 1:30.
        session.skip(by: 10)
        XCTAssertEqual(session.currentCueIndex, 1, "1:40, not 0:10")
    }

    func testWhilePlayWaitsForTheResumePointTheMenuAlreadySaysPause() throws {
        leftAt(90)
        let (session, _) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        XCTAssertFalse(session.togglePauses)
        session.startPlayback()
        XCTAssertTrue(session.togglePauses, "Play was asked for: the item says Pause")
        session.togglePlayback()
        XCTAssertFalse(session.togglePauses)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 0, "Paused before it was there: it stays paused")
    }

    func testARestoredPageGoesBackToThePlaceWithoutPlaying() throws {
        leftAt(90)
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [90])
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 0)
        XCTAssertNotNil(session.resumeNotice)
    }

    func testAnotherFileStartsAtTheBeginningAndForgetsThePlace() throws {
        leftAt(90)
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 300)
        XCTAssertEqual(clock.seeks, [])
        XCTAssertNil(store.position(for: itemID))
        XCTAssertNil(session.resumeNotice, "Only said when it resumed")
        session.startPlayback()
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 1)
    }

    func testAnUnknownLengthStartsAtTheBeginningButKeepsThePlace() {
        leftAt(90)
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: nil)
        XCTAssertEqual(clock.seeks, [])
        XCTAssertEqual(store.position(for: itemID)?.seconds, 90)
        XCTAssertFalse(store.resumes(itemID), "The menu no longer promises to resume it")
    }

    func testPlayFromBeginningForgetsThePlaceAndPlays() throws {
        leftAt(90)
        let (session, _) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        session.restartFromBeginning()
        XCTAssertNil(store.position(for: itemID))
        XCTAssertNil(session.resumeNotice)
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 1)
    }

    func testARequestFromTheBeginningBeforeTheVideoIsReadyNeverSeeksToTheOldPlace() throws {
        leftAt(90)
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        let view = PlayerSurfaceView(frame: .zero)
        view.player = session.player
        let coordinator = NativeVideoPlayer.Coordinator()
        coordinator.session = session
        coordinator.handle(UUID(), fromBeginning: true, in: view, onHandled: { _ in })
        XCTAssertNil(store.position(for: itemID))
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 1)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [], "Stays at the beginning")
        XCTAssertNil(session.resumeNotice)
    }

    func testSubtitleMatchOverridesStoredResumeWithOneSeekAtReadiness() {
        leftAt(90)
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.startPlaybackAtSubtitleMatch(42.5, ifCurrent: { true })
        XCTAssertEqual(clock.seeks, [])
        session.itemBecameReady(duration: 600)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [42.5])
        XCTAssertNil(session.resumeNotice)
    }

    func testLeavingSavesWhereTheVideoIsButNotTheZeroItOpenedAt() {
        leftAt(90)
        let (first, _) = makeSession()
        first.setVideo(url, hasBurnedSubtitles: false)
        first.close()
        XCTAssertEqual(store.position(for: itemID)?.seconds, 90, "Left before it was ready: kept")

        let (second, clock) = makeSession()
        second.setVideo(url, hasBurnedSubtitles: false)
        second.itemBecameReady(duration: 600)
        clock.time = 120
        let revision = store.revision
        second.close()
        XCTAssertEqual(store.position(for: itemID)?.seconds, 120)
        XCTAssertEqual(store.revision, revision + 1, "The cover shows it")
    }

    func testPlayingSavesEveryFiveSecondsWithoutRedrawingTheGrid() {
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        session.startPlayback()
        let revision = store.revision

        clock.time = 30
        session.updateTime(30)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 30)
        clock.time = 31
        clock.now += 4.9
        session.updateTime(31)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 30, "Not yet")
        clock.time = 32
        clock.now += 0.1
        session.updateTime(32)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 32)
        XCTAssertEqual(store.revision, revision, "Periodic saves are not commits")
    }

    func testAnotherFileOfTheSameVideoGoesOnWhereTheFirstWas() throws {
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        session.startPlayback()
        clock.time = 200

        session.setVideo(URL(fileURLWithPath: "/nonexistent-burned.mp4"), hasBurnedSubtitles: true)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 200, "Saved before the switch")
        let player = try XCTUnwrap(session.player)
        XCTAssertEqual(player.rate, 0, "Not from zero")
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [200])
        XCTAssertEqual(player.rate, 1, "Was playing, plays on")
        XCTAssertNil(session.resumeNotice, "Nothing to say: it never stopped")
    }

    func testAFileThatIsCheckedFirstStillGoesOnWhereTheFirstWas() throws {
        // A new file is checked before it plays: for a moment there is no file.
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        session.startPlayback()
        clock.time = 200

        session.setVideo(nil, hasBurnedSubtitles: true)
        XCTAssertNil(session.player)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 200, "Saved before the switch")
        session.detachView() // The picture leaves while the spinner shows.

        session.setVideo(URL(fileURLWithPath: "/nonexistent-burned.mp4"), hasBurnedSubtitles: true)
        let player = try XCTUnwrap(session.player)
        XCTAssertEqual(player.rate, 0, "Not from zero")
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [200])
        XCTAssertEqual(player.rate, 1, "Was playing, plays on")
        XCTAssertNil(session.resumeNotice, "Nothing to say: it never stopped")
        XCTAssertEqual(store.position(for: itemID)?.seconds, 200)
    }

    func testLeavingThePageBetweenTwoFilesDoesNotPlayLater() throws {
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        session.startPlayback()
        clock.time = 200
        session.setVideo(nil, hasBurnedSubtitles: false)
        session.close()

        session.setVideo(URL(fileURLWithPath: "/nonexistent-burned.mp4"), hasBurnedSubtitles: true)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [200], "Back to the remembered place")
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 0, "Paused: the page was left")
        XCTAssertEqual(session.resumeNotice?.seconds, 200, "Says where it went")
    }

    func testAFileThatComesBackMuchLaterOpensPaused() throws {
        // The file was missing, or could not play here, for a minute: no sound by surprise.
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        session.startPlayback()
        clock.time = 200
        session.setVideo(nil, hasBurnedSubtitles: false)
        clock.now += PlaybackSession.playsOnAcrossGap + 50

        session.setVideo(URL(fileURLWithPath: "/nonexistent-burned.mp4"), hasBurnedSubtitles: true)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [200], "Still where it was")
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 0, "Paused: it came back long after")
    }

    /// The player is a window of its own (12-16): hiding the main window
    /// leaves it playing; closing the player window is what stops it.
    func testHidingTheMainWindowBetweenTwoFilesPlaysOn() throws {
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        session.startPlayback()
        clock.time = 200
        session.setVideo(nil, hasBurnedSubtitles: false)
        NotificationCenter.default.post(name: MainWindowPresenter.didHide, object: nil)

        session.setVideo(URL(fileURLWithPath: "/nonexistent-burned.mp4"), hasBurnedSubtitles: true)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [200])
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 1, "The player window is still on screen")
    }

    func testHidingTheMainWindowWhileTheStartIsSetStillStarts() throws {
        leftAt(90)
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.startPlayback()
        NotificationCenter.default.post(name: MainWindowPresenter.didHide, object: nil)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [90])
        XCTAssertEqual(try XCTUnwrap(session.player).rate, 1, "The player window is still on screen")
    }

    func testAPlacePickedBetweenTwoFilesIsWhereTheNextOneStarts() throws {
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        clock.time = 200
        session.setVideo(nil, hasBurnedSubtitles: false)
        session.seek(to: 300)

        session.setVideo(URL(fileURLWithPath: "/nonexistent-burned.mp4"), hasBurnedSubtitles: true)
        session.itemBecameReady(duration: 600)
        XCTAssertEqual(clock.seeks, [300])
    }

    func testWatchingToTheEndForgetsThePlace() async throws {
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        clock.time = 300
        session.savePosition(commits: true)
        XCTAssertNotNil(store.position(for: itemID))
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: session.player?.currentItem)
        await waitUntil { store.position(for: itemID) == nil }
    }

    /// A file the player cannot open after all is said on the page instead of a black
    /// picture; another file starts afresh.
    func testAFileThatWillNotOpenSaysSoUntilAnotherOneComes() {
        let (session, _) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        XCTAssertFalse(session.failedToOpen)
        session.itemFailedToOpen()
        XCTAssertTrue(session.failedToOpen)
        session.setVideo(url, hasBurnedSubtitles: false)
        XCTAssertTrue(session.failedToOpen, "The same file stays as it was")
        session.setVideo(URL(fileURLWithPath: "/nonexistent-other.mp4"), hasBurnedSubtitles: false)
        XCTAssertFalse(session.failedToOpen)
    }

    func testPausingAndQuittingSave() async throws {
        let (session, clock) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        session.startPlayback()
        clock.time = 150
        try XCTUnwrap(session.player).pause()
        await waitUntil { store.position(for: itemID)?.seconds == 150 }

        clock.time = 160
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(store.position(for: itemID)?.seconds, 160, "Saved before the app is gone")
    }

    func testTheNoticeGoesWhenThePersonMovesTheTime() {
        leftAt(90)
        let (session, _) = makeSession()
        session.setVideo(url, hasBurnedSubtitles: false)
        session.itemBecameReady(duration: 600)
        session.updateTime(90.04)
        XCTAssertNotNil(session.resumeNotice, "Playing on keeps it")
        session.updateTime(140)
        XCTAssertNil(session.resumeNotice, "A jump on AVKit's bar dismisses it")

        let (other, _) = makeSession()
        other.setVideo(url, hasBurnedSubtitles: false)
        other.itemBecameReady(duration: 600)
        let notice = other.resumeNotice
        other.dismissResumeNotice(UUID())
        XCTAssertEqual(other.resumeNotice, notice, "An older timer does not hide a newer notice")
        other.seek(to: 10)
        XCTAssertNil(other.resumeNotice, "A cue picked in the transcript dismisses it")
    }
}

/// Play from Beginning in the context menu and the Video menu, the cover's
/// watched line and what VoiceOver says about it.
@MainActor
final class PlaybackResumeCommandTests: XCTestCase {
    private let done = UUID()
    private let running = UUID()

    private func facts(saved: Set<UUID>) -> BrowseItemActions.Facts {
        let done = done
        return BrowseItemActions.Facts(
            primaryAction: { $0 == done ? .play : .pause },
            offersSecondaryRetry: { _ in false },
            canCancel: { $0 != done },
            hasEditableQueuedOptions: { _ in false },
            canReprocess: { $0 == done },
            hasFile: { $0 == done },
            hasSourceLink: { _ in false },
            isPinned: { _ in false },
            canTrash: { $0 == done },
            hasSavedPosition: { saved.contains($0) }
        )
    }

    func testAVideoLeftPartWayOffersResumeAndTheBeginning() {
        let localizer = Localizer(language: .zhHans)
        let result = BrowseItemActions.evaluate([done], facts: facts(saved: [done]))
        XCTAssertEqual(result.task.map(\.command), [.primary(.play), .playFromBeginning, .reprocess])
        XCTAssertEqual(result.task[0].title(localizer: localizer, componentsOutdated: { _ in false }), "继续播放")
        XCTAssertEqual(result.task[1].title(localizer: localizer, componentsOutdated: { _ in false }), "从头播放")
        XCTAssertEqual(result.task[0].calls, [.open(done)])
        XCTAssertEqual(result.task[1].calls, [.openFromBeginning(done)])
    }

    func testPlayFromBeginningNeedsOneVideoThatPlaysAndARememberedPlace() {
        let localizer = Localizer(language: .zhHans)
        let fresh = BrowseItemActions.evaluate([done], facts: facts(saved: []))
        XCTAssertNil(fresh.entry(.playFromBeginning))
        XCTAssertEqual(fresh.task[0].title(localizer: localizer, componentsOutdated: { _ in false }), "播放")
        XCTAssertNil(BrowseItemActions.evaluate([running], facts: facts(saved: [running])).entry(.playFromBeginning),
                     "Its action is not Play")
        XCTAssertNil(BrowseItemActions.evaluate([done, running], facts: facts(saved: [done])).entry(.playFromBeginning),
                     "Not for several videos")
    }

    func testTheVideoMenuActsOnTheOpenPlayerOrTheSelectedVideo() {
        let offered = BrowseItemActions.evaluate([done], facts: facts(saved: [done]))
        let fresh = BrowseItemActions.evaluate([done], facts: facts(saved: []))
        XCTAssertEqual(PlayFromBeginningTarget.resolve(page: .player, hasPlayer: true, actions: fresh), .openPlayer)
        XCTAssertNil(PlayFromBeginningTarget.resolve(page: .player, hasPlayer: false, actions: offered),
                     "Nothing plays on this page")
        XCTAssertEqual(PlayFromBeginningTarget.resolve(page: .library, hasPlayer: false, actions: offered), .item(done))
        XCTAssertNil(PlayFromBeginningTarget.resolve(page: .library, hasPlayer: false, actions: fresh))
    }

    func testTheNewTitlesDoNotReuseTheTaskWordsAndAreInOneLanguage() {
        let keys = [L.Library.playFromBeginning, L.Library.resumePlayback]
        for language in [ResolvedLanguage.zhHans, .zhHant, .en] {
            let taken = [L.Library.restart, L.Library.continueTask, L.Library.play]
                .map { LocalizedStrings.string($0, language: language) }
            for key in keys {
                let title = LocalizedStrings.string(key, language: language)
                XCTAssertFalse(taken.contains(title), "\(language) \(key): \(title)")
            }
        }
        for key in keys + [L.Library.resumedAt, L.Library.watchedProgress] {
            XCTAssertNil(LocalizedStrings.string(key, language: .zhHans).range(of: "[A-Za-z]", options: .regularExpression), key)
            XCTAssertNil(LocalizedStrings.string(key, language: .en).range(of: "\\p{Han}", options: .regularExpression), key)
        }
        XCTAssertEqual(Localizer(language: .zhHans).t(L.Library.resumedAt, "1:30"), "已从 1:30 继续")
    }

    private func card(watched: PlaybackPosition?, activity: ItemCard.Activity? = nil) -> ItemCard {
        ItemCard(
            id: UUID(), title: "A Video", coverURL: nil,
            status: LibraryStatusLine(text: "Done", symbol: "", tone: .normal),
            activity: activity, failure: nil, isPinned: false, site: "",
            addedAt: Date(timeIntervalSince1970: 0), watched: watched
        )
    }

    func testTheCoverShowsAndSaysHowFarItWasWatchedUnlessATaskRuns() {
        let localizer = Localizer(language: .en)
        let watched = PlaybackPosition(seconds: 90, duration: 600, savedAt: Date())
        let left = card(watched: watched)
        XCTAssertTrue(left.showsWatchedProgress)
        XCTAssertEqual(left.watched?.fraction ?? 0, 0.15, accuracy: 0.0001)
        XCTAssertEqual(BrowseAccessibility.coverValue(left, localizer: localizer), "Done, Watched 1:30 of 10:00")

        let working = card(watched: watched, activity: .init(progress: 0.5, isPaused: false, detail: ""))
        XCTAssertFalse(working.showsWatchedProgress, "The task's bar comes first")
        XCTAssertFalse(BrowseAccessibility.coverValue(working, localizer: localizer).contains("Watched"))
        XCTAssertFalse(card(watched: nil).showsWatchedProgress)
    }
}
