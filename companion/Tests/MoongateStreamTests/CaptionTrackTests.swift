import JavaScriptCore
import XCTest
@testable import MoongateStream

final class CaptionTrackTests: XCTestCase {
    @MainActor func testAdClockCannotConsumeResumeOrReplaceProgramVideo() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("""
            var ad = true;
            var location = {hostname: 'example.org'};
            var program = {currentSrc:'movie', currentTime:83, duration:500, textTracks:[], isConnected:true};
            var document = {
                querySelector: selector => selector.includes('.ad-showing') && ad ? {} : null,
                querySelectorAll: () => ad ? [{currentTime:3,duration:15,currentSrc:'spot',textTracks:[]}] : [program]
            };
            """)
        for showing in [true, false, true, false] {
            js.evaluateScript("ad = " + (showing ? "true" : "false"))
            let result = try XCTUnwrap(js.evaluateScript(StreamSession.readCaptions)?.toDictionary())
            if showing {
                XCTAssertEqual(result["advertisement"] as? Bool, true)
                XCTAssertNil(result["time"])
                XCTAssertNil(result["text"])
            } else {
                XCTAssertEqual(result["time"] as? Double, 83)
                XCTAssertEqual(result["switched"] as? Bool, false)
            }
            XCTAssertNil(js.exception)
        }
    }

    func testReplacementFailureLeavesTheVisibleCaptionsAndNeverSendsTheirOldContext() throws {
        let prior = [
            LiveCue(start: 0, end: 1, original: "one", translation: "old local one"),
            LiveCue(start: 1, end: 2, original: "two", translation: "old local two"),
            LiveCue(start: 2, end: 3, original: "three")
        ]
        let source = UUID()
        var staged = try XCTUnwrap(CaptionTrack.replacementRows(prior, prefix: ["new service one"]))
        XCTAssertEqual(staged[0].translation, "new service one")
        XCTAssertNil(staged[1].translation)
        let prompt = try CaptionTrack.prompt(staged, range: 1..<2)
        XCTAssertTrue(prompt.contains("new service one"))
        XCTAssertFalse(prompt.contains("old local"))

        // One accepted batch, then a malformed provider response. Nothing
        // partial may replace the different, previously visible translations.
        let first = try CaptionTrack.decode("[{\"id\":\"1\",\"text\":\"new service two\"}]", range: 1..<2)
        staged[1].translation = first[0]
        XCTAssertThrowsError(try CaptionTrack.decode("invalid", range: 2..<3))
        XCTAssertNil(CaptionTrack.completeReplacement(staged, visible: prior, issuedFor: source, current: source))
        XCTAssertEqual(prior.map(\.translation), ["old local one", "old local two", nil])
    }

    func testInitialTranslationStillDisplaysProgressively() {
        let source = [LiveCue(start: 0, end: 1, original: "one")]
        let visible = [LiveCue(start: 0, end: 1, original: "one", translation: "prior")]
        XCTAssertFalse(CaptionTrack.shouldKeepVisible(source, reloading: true, alreadyStaged: false))
        XCTAssertFalse(CaptionTrack.shouldKeepVisible(visible, reloading: false, alreadyStaged: false))
        XCTAssertTrue(CaptionTrack.shouldKeepVisible(visible, reloading: true, alreadyStaged: false))
        XCTAssertTrue(CaptionTrack.shouldKeepVisible(visible, reloading: false, alreadyStaged: true))
    }

    func testOnlyACompleteCurrentExactEditionCanReplaceTheDisplay() throws {
        let visible = [
            LiveCue(start: 0, end: 1, original: "one", translation: "old"),
            LiveCue(start: 1, end: 2, original: "two")
        ]
        let replacement = try XCTUnwrap(CaptionTrack.replacementRows(visible, prefix: ["first", "second"]))
        let source = UUID()
        XCTAssertNil(CaptionTrack.completeReplacement(replacement, visible: visible, issuedFor: source, current: UUID()))
        let otherEdition = [visible[0], LiveCue(start: 1, end: 2, original: "different line")]
        XCTAssertNil(CaptionTrack.completeReplacement(replacement, visible: otherEdition, issuedFor: source, current: source))
        let movedClock = [visible[0], LiveCue(start: 1, end: 2.01, original: "two")]
        XCTAssertNil(CaptionTrack.completeReplacement(replacement, visible: movedClock, issuedFor: source, current: source))
        XCTAssertNil(CaptionTrack.completeReplacement(replacement, visible: [], issuedFor: source, current: source))
        XCTAssertNil(CaptionTrack.replacementRows(visible, prefix: ["one", "two", "extra"]))
        let approved = try XCTUnwrap(CaptionTrack.completeReplacement(replacement, visible: visible, issuedFor: source, current: source))
        XCTAssertEqual(approved.map(\.translation), ["first", "second"])
        XCTAssertEqual(approved.map(\.original), ["one", "two"])
    }

    func testTimelineAndContext() throws {
        let rows = CaptionTrack.parse(#"{"events":[{"tStartMs":120,"dDurationMs":1100,"segs":[{"utf8":"A"}]},{"tStartMs":1000,"dDurationMs":550,"segs":[{"utf8":"B"}]},{"tStartMs":1750,"dDurationMs":400,"segs":[{"utf8":"C"}]}]}"#)
        XCTAssertEqual(rows.map(\.end),[1,1.55,2.15])
        let body = try CaptionTrack.prompt(rows,range:1..<2)
        XCTAssertTrue(body.contains("before") && body.contains("after"))
        XCTAssertEqual(try CaptionTrack.decode(#"[{"id":"1","text":"你好"}]"#,range:1..<2),["你好"])
        XCTAssertThrowsError(try CaptionTrack.decode(#"[{"id":"2","text":"错位"}]"#,range:1..<2))
        XCTAssertThrowsError(try CaptionTrack.decode("[]",range:1..<2))
    }
}
