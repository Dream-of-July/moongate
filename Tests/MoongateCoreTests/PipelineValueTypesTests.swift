import Foundation
import XCTest
@testable import MoongateCore

/// The pipeline value types moved from the app into MoongateCore (M4b S1). None of the runtime
/// ones is persisted; the one Codable type keeps exactly the encoding it had in the app.
final class PipelineValueTypesTests: XCTestCase {
    func testSubtitleModeEncodesAsItsBareRawValueAsBefore() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let all: [ChineseSubtitleMode] = [.off, .srtOnly, .burnIn, .burnOriginal]
        let data = try encoder.encode(all)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"["off","srtOnly","burnIn","burnOriginal"]"#)
        XCTAssertEqual(try JSONDecoder().decode([ChineseSubtitleMode].self, from: data), all)
        XCTAssertEqual(ChineseSubtitleMode.allCases, all)
        // Settings and library.json store the raw string; the raw values are the contract.
        XCTAssertEqual(all.map(\.rawValue), ["off", "srtOnly", "burnIn", "burnOriginal"])
    }

    func testRuntimeOnlyPipelineValuesAreNeverEncodable() {
        // ProcessingSnapshot may hold a credential-bearing AppSettings snapshot; it and the
        // other moved runtime values must stay in memory only.
        let snapshot = ProcessingSnapshot(
            request: DownloadRequest(
                url: "https://example.com/v", videoID: "v", formatID: "best",
                subtitleLangs: [], autoSubtitleLangs: [],
                destinationDirectory: URL(fileURLWithPath: "/tmp")
            ),
            mode: .off,
            settings: AppSettings(),
            skipDownload: false,
            initialFiles: []
        )
        let values: [Any] = [
            snapshot,
            QueueCompletionNotification(
                completedCount: 1, partialFailureCount: 0, failedCount: 0, cancelledCount: 0,
                titles: ["t"], libraryItemIDs: [UUID()]
            ),
            DownloadComponentRepair.install,
            ComponentProblem.preparation,
            ComponentPreparationFailed(reason: "x"),
            ComponentActivity(purpose: .preparing, component: nil, fraction: nil),
        ]
        for value in values {
            XCTAssertFalse(value is any Encodable, "\(type(of: value)) must not be persisted")
        }
    }

    func testComponentActivityLineKeepsItsPercentFormat() {
        let base = CoreL10n.t(L.Components.updating)
        XCTAssertEqual(ComponentActivity(purpose: .updating, component: nil, fraction: nil).line(), base)
        XCTAssertEqual(ComponentActivity(purpose: .updating, component: .ytDlp, fraction: 0.426).line(), base + " 43%")
    }
}
