import XCTest
@testable import MoongateStream

final class AppleCaptionBatchTests: XCTestCase {
    func testReversedAppleEchoesStayWithSpeakerAndTimestamp() throws {
        let prior = [
            LiveCue(start: 1.25, end: 2.5, original: "A: Ready?", translation: "旧一"),
            LiveCue(start: 3.75, end: 4.5, original: "B: Not yet.", translation: "旧二")
        ]
        let source = UUID()
        var staged = try XCTUnwrap(CaptionTrack.replacementRows(prior, prefix: []))
        let values = try CaptionTrack.appleBatch(range: staged.indices, responses: [
            (id: "1", text: "还没有。"), (id: "0", text: "准备好了吗？")
        ])
        for (index, text) in zip(staged.indices, values) { staged[index].translation = text }
        let result = try XCTUnwrap(CaptionTrack.completeReplacement(staged, visible: prior,
                                                                   issuedFor: source, current: source))
        var expected = prior
        expected[0].translation = "准备好了吗？"
        expected[1].translation = "还没有。"
        XCTAssertEqual(result, expected)
    }

    func testAppleBatchRejectsMissingDuplicateForeignOrBlankEchoBeforeReplacement() throws {
        let inputs: [[(id: String?, text: String)]] = [
            [("7", "one")],
            [("7", "one"), ("7", "two")],
            [("7", "one"), ("9", "other")],
            [("7", "one"), (nil, "unknown")],
            [("07", "one"), ("8", "two")],
            [("7", "one"), ("8", " \n\t")],
            [("7", "one"), ("8", "two"), ("7", "duplicate")],
            [("7", "one"), ("8", "two"), ("9", "extra")]
        ]
        for input in inputs {
            var visible = ["previous one", "previous two"]
            XCTAssertThrowsError(visible = try CaptionTrack.appleBatch(range: 7..<9, responses: input))
            XCTAssertEqual(visible, ["previous one", "previous two"])
        }
    }

    func testNonzeroAppleBatchKeepsOriginalOutputAndAllowsIdenticalTranslations() throws {
        let values = try CaptionTrack.appleBatch(range: 7..<9, responses: [
            (id: "8", text: " 同意。 "), (id: "7", text: " 同意。 ")
        ])
        XCTAssertEqual(values, [" 同意。 ", " 同意。 "])
    }
}
