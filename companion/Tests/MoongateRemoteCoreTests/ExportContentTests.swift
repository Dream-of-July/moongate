import XCTest
import MoongateRemoteCore

final class ExportContentTests: XCTestCase {
    func testScreenOnlyExportNeedsAVisibleLabelDuringVideo() {
        func sample(_ start: Double, _ end: Double, _ text: String) -> RemoteSubtitles {
            RemoteSubtitles(originalLanguage: nil, targetLanguage: "zh-Hans", cues: [], screenLabels: [
                .init(start: start, end: end, x: 0.2, y: 0.2, width: 0.5, height: 0.2, text: text)
            ])
        }
        XCTAssertTrue(sample(2, 5, "显示器").hasExportContent(duration: 3))
        XCTAssertFalse(sample(3, 5, "显示器").hasExportContent(duration: 3))
        XCTAssertFalse(sample(-2, 0, "显示器").hasExportContent(duration: 3))
        XCTAssertFalse(sample(2, 5, " ").hasExportContent(duration: 3))
    }
}
