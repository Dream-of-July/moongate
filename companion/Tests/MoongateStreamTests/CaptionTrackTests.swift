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
