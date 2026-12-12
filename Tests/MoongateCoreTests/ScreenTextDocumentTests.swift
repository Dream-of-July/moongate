import AppKit
import XCTest
@testable import Moongate
@testable import MoongateCore
import MoongateMobileCore

final class ScreenTextDocumentTests: XCTestCase {
    private typealias Object = [String: Any]

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-screen-text-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: Codable

    func testRoundTripKeepsEverything() throws {
        let document = sample()
        let decoded = try XCTUnwrap(ScreenTextDocument.decode(try document.encodedData()))
        XCTAssertEqual(decoded, document)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.items.map(\.id), ["s1", "s2"])
        XCTAssertEqual(decoded.items[0].placement, .right)
        XCTAssertEqual(decoded.items[1].reason, .watermark)
        XCTAssertEqual(decoded.glosses[0].cueKey, SubtitleDocument.CueKey(index: 4, start: 12.345))
        XCTAssertEqual(decoded.glosses[0].cueKey.startMilliseconds, 12345)
        XCTAssertTrue(decoded.stages.recognised.isComplete)
        XCTAssertFalse(decoded.stages.glossed.isComplete)
    }

    func testEncodingIsPrettySortedAndStable() throws {
        let document = sample()
        let text = try XCTUnwrap(String(data: try document.encodedData(), encoding: .utf8))
        XCTAssertTrue(text.contains("\n  \"glosses\" : ["), "pretty-printed")
        let keys = ["\"glosses\"", "\"items\"", "\"schemaVersion\"", "\"stages\"", "\"targetLanguage\""]
        let positions = try keys.map { try XCTUnwrap(text.range(of: "\n  \($0)")?.lowerBound) }
        XCTAssertEqual(positions, positions.sorted(), "keys are sorted")
        XCTAssertTrue(text.contains("https://example.com/sam"), "slashes are not escaped")
        XCTAssertEqual(try document.encodedData(), try document.encodedData())

        // Reading and writing an untouched file changes nothing.
        let first = try document.encodedData()
        XCTAssertEqual(try XCTUnwrap(ScreenTextDocument.decode(first)).encodedData(), first)
    }

    func testStoredShape() throws {
        let object = try json(sample().encodedData())
        let item = try XCTUnwrap((object["items"] as? [Object])?.first)
        XCTAssertEqual(item["decision"] as? String, "shown")
        XCTAssertEqual(item["reason"] as? String, "important")
        XCTAssertEqual(item["placement"] as? String, "right")
        XCTAssertEqual(item["importance"] as? Int, 3)
        XCTAssertEqual(item["userEdited"] as? Bool, false)
        XCTAssertEqual(item["vertical"] as? Bool, false)
        XCTAssertEqual(item["box"] as? [String: Double], ["x": 0.1, "y": 0.2, "width": 0.3, "height": 0.05])
        let hidden = try XCTUnwrap((object["items"] as? [Object])?.last)
        XCTAssertNil(hidden["translation"])
        XCTAssertNil(hidden["placement"])
        let gloss = try XCTUnwrap((object["glosses"] as? [Object])?.first)
        XCTAssertEqual(gloss["cueKey"] as? [String: Int], ["index": 4, "startMilliseconds": 12345])
        XCTAssertEqual(gloss["sources"] as? [String], ["https://example.com/sam"])
        let stages = try XCTUnwrap(object["stages"] as? Object)
        XCTAssertNotNil((stages["recognised"] as? Object)?["completedAt"])
        XCTAssertEqual((stages["glossed"] as? Object)?.isEmpty, true)
    }

    func testBrokenOrNewerFilesAreNotRead() throws {
        XCTAssertNil(ScreenTextDocument.decode(Data("{ not json".utf8)))
        XCTAssertNil(ScreenTextDocument.decode(Data("[]".utf8)))
        XCTAssertNil(ScreenTextDocument.decode(Data("{}".utf8)), "no schema version")

        var newer = try json(sample().encodedData())
        newer["schemaVersion"] = 2
        XCTAssertNil(ScreenTextDocument.decode(try JSONSerialization.data(withJSONObject: newer)))
        newer["schemaVersion"] = 0
        XCTAssertNil(ScreenTextDocument.decode(try JSONSerialization.data(withJSONObject: newer)))

        var broken = try json(sample().encodedData())
        var items = try XCTUnwrap(broken["items"] as? [Object])
        items[0]["box"] = "nowhere"
        broken["items"] = items
        XCTAssertNil(ScreenTextDocument.decode(try JSONSerialization.data(withJSONObject: broken)))
    }

    func testMissingOptionalPartsHaveDefaults() throws {
        let minimal: Object = [
            "schemaVersion": 1,
            "items": [[
                "id": "a", "start": 1, "end": 3, "original": "OPEN",
                "box": ["x": 0, "y": 0, "width": 0.2, "height": 0.1],
                "decision": "hidden", "reason": "tooShort",
            ] as Object],
            "glosses": [[
                "id": "g", "term": "X", "gloss": "Y", "cueKey": ["index": 0, "startMilliseconds": 0],
            ] as Object],
        ]
        let document = try XCTUnwrap(ScreenTextDocument.decode(try JSONSerialization.data(withJSONObject: minimal)))
        XCTAssertNil(document.targetLanguage)
        XCTAssertFalse(document.items[0].userEdited)
        XCTAssertFalse(document.items[0].vertical)
        XCTAssertNil(document.items[0].importance)
        XCTAssertEqual(document.glosses[0].sources, [])
        XCTAssertFalse(document.glosses[0].verified)
        XCTAssertFalse(document.glosses[0].isInjectable)
        XCTAssertEqual(document.stages, ScreenTextDocument.Stages())

        let empty = try XCTUnwrap(ScreenTextDocument.decode(Data(#"{"schemaVersion":1}"#.utf8)))
        XCTAssertTrue(empty.items.isEmpty && empty.glosses.isEmpty, "a video without text still has a document")
    }

    // MARK: Forward compatibility

    func testUnknownFieldsSurviveARewriteAtEveryLevel() throws {
        let stored = try futureFile()
        var document = try XCTUnwrap(ScreenTextDocument.decode(stored))

        // Nothing changed: the file comes back as it was.
        XCTAssertEqual(try differingPaths(json(stored), json(document.encodedData())), [])

        document.items[0].translation = "新的译文"
        document.items[0].userEdited = true
        document.glosses[0].userRemoved = true
        document.stages.glossed.completedAt = Date(timeIntervalSinceReferenceDate: 99)
        let rewritten = try json(document.encodedData())

        XCTAssertEqual(try differingPaths(json(stored), rewritten), [
            "items[0].translation",
            "items[0].userEdited",
            "glosses[0].userRemoved",
            "stages.glossed.completedAt",
        ])
        XCTAssertEqual(rewritten["trackingModel"] as? String, "vision-9")
        XCTAssertEqual((rewritten["review"] as? Object)?["by"] as? String, "someone")
        let item = try XCTUnwrap((rewritten["items"] as? [Object])?.first)
        XCTAssertEqual(item["rotation"] as? Double, 12.5)
        XCTAssertEqual((item["box"] as? Object)?["skew"] as? Double, 0.25)
        XCTAssertEqual(((rewritten["glosses"] as? [Object])?.first)?["confidence"] as? Double, 0.875)
        let stages = try XCTUnwrap(rewritten["stages"] as? Object)
        XCTAssertEqual((stages["recognised"] as? Object)?["frames"] as? Int, 480)
        XCTAssertEqual((stages["dubbed"] as? Object)?["completedAt"] as? Double, 5)
    }

    func testUnknownEnumValuesAreReadSafelyAndWrittenBackUnchanged() throws {
        var document = try XCTUnwrap(ScreenTextDocument.decode(try futureFile()))
        let pinned = document.items[1]
        XCTAssertEqual(pinned.decision, .hidden, "a decision this build does not know is not shown")
        XCTAssertEqual(pinned.reason, ScreenTextDocument.Reason(rawValue: "sponsorSegment"))
        XCTAssertFalse(pinned.reason.isKnown)
        XCTAssertNil(pinned.placement)

        // Changing a neighbouring field leaves them alone.
        document.items[1].importance = 2
        var stored = try XCTUnwrap((try json(document.encodedData())["items"] as? [Object])?[1])
        XCTAssertEqual(stored["decision"] as? String, "pinned")
        XCTAssertEqual(stored["reason"] as? String, "sponsorSegment")
        XCTAssertEqual(stored["placement"] as? String, "overlay")
        XCTAssertEqual(stored["importance"] as? Int, 2)

        // Deciding again replaces them.
        document.items[1].decision = .shown
        document.items[1].reason = .userShown
        document.items[1].placement = .left
        stored = try XCTUnwrap((try json(document.encodedData())["items"] as? [Object])?[1])
        XCTAssertEqual(stored["decision"] as? String, "shown")
        XCTAssertEqual(stored["reason"] as? String, "userShown")
        XCTAssertEqual(stored["placement"] as? String, "left")
    }

    func testClearedFieldsAndRemovedRecordsDoNotComeBack() throws {
        var document = try XCTUnwrap(ScreenTextDocument.decode(try futureFile()))
        document.items[0].translation = nil
        document.items[0].importance = nil
        document.targetLanguage = nil
        document.items.remove(at: 1)
        document.glosses.removeAll()
        document.items.append(.init(
            id: "new", start: 9, end: 12, box: .init(x: 0.5, y: 0.5, width: 0.1, height: 0.05),
            original: "EXIT", decision: .hidden, reason: .tooSmall
        ))
        let rewritten = try json(document.encodedData())
        let items = try XCTUnwrap(rewritten["items"] as? [Object])
        XCTAssertEqual(items.map { $0["id"] as? String }, ["s1", "new"])
        XCTAssertNil(items[0]["translation"])
        XCTAssertNil(items[0]["importance"])
        XCTAssertEqual(items[0]["rotation"] as? Double, 12.5, "what this build does not know stays")
        XCTAssertNil(rewritten["targetLanguage"])
        XCTAssertEqual((rewritten["glosses"] as? [Any])?.count, 0)
        XCTAssertEqual(ScreenTextDocument.decode(try document.encodedData()), document)
    }

    func testWhereADocumentCameFromIsNotPartOfItsValue() throws {
        let document = sample()
        XCTAssertEqual(ScreenTextDocument.decode(try document.encodedData()), document)
    }

    // MARK: Lookup

    func testShownItemsAtATime() {
        let document = sample()
        XCTAssertEqual(document.shownItems(at: 2).map(\.id), ["s1"])
        XCTAssertEqual(document.shownItems(at: 1).map(\.id), ["s1"], "the start is included")
        XCTAssertEqual(document.shownItems(at: 4.5).map(\.id), [], "the end is not")
        XCTAssertEqual(document.shownItems(at: .nan).map(\.id), [])
    }

    // MARK: Files

    func testSidecarNaming() {
        let srt = URL(fileURLWithPath: "/d/Talk [abc].en.zh-Hans.srt")
        XCTAssertEqual(ScreenTextDocument.sidecarURL(forTranslatedSubtitle: srt).path, "/d/Talk [abc].en.zh-Hans.screen.json")
        XCTAssertEqual(
            ScreenTextDocument.sidecarURL(forTranslatedSubtitle: URL(fileURLWithPath: "/d/Talk.zh-Hans.VTT")).lastPathComponent,
            "Talk.zh-Hans.screen.json"
        )
        XCTAssertTrue(ScreenTextDocument.isSidecarFileName("Talk.zh-Hans.screen.json"))
        XCTAssertTrue(ScreenTextDocument.isSidecarFileName("Talk.zh-Hans.SCREEN.JSON"))
        XCTAssertFalse(ScreenTextDocument.isSidecarFileName("Talk.zh-Hans.subtitles.json"))
        XCTAssertFalse(ScreenTextDocument.isSidecarFileName("screen.json.bak"))
        XCTAssertFalse(SubtitleDocument.isSidecarFileName("Talk.zh-Hans.screen.json"))
    }

    func testWriteAndLoad() throws {
        let url = ScreenTextDocument.sidecarURL(forTranslatedSubtitle: tempDir.appendingPathComponent("Clip.en.zh-Hans.srt"))
        XCTAssertNil(ScreenTextDocument.load(from: url))
        try sample().write(to: url)
        XCTAssertEqual(ScreenTextDocument.load(from: url), sample())
        try Data("garbage".utf8).write(to: url)
        XCTAssertNil(ScreenTextDocument.load(from: url))
    }

    // MARK: Library role

    func testSidecarIsRecordedAsScreenText() {
        let role = { LibraryArtifactRole.recorded(forFinishedFile: URL(fileURLWithPath: $0), renderedVideo: nil) }
        XCTAssertEqual(role("/d/Talk.en.zh-Hans.screen.json"), .screenText)
        XCTAssertEqual(role("/d/Talk.en.zh-Hans.SCREEN.JSON"), .screenText)
        XCTAssertEqual(role("/d/Talk.en.zh-Hans.subtitles.json"), .subtitleDocument)
        XCTAssertEqual(role("/d/Talk.info.json"), .other)
        XCTAssertEqual(role("/d/Talk.en.zh-Hans.srt"), .translatedSubtitle)
    }

    func testRoleRoundTripsAndUnknownRolesKeepTheirRawValue() throws {
        XCTAssertEqual(LibraryArtifactRole.screenText.rawValue, "screenText")
        let artifact = try LibraryArtifact(role: .screenText, relativePath: "v1/Clip.en.zh-Hans.screen.json")
        let data = try JSONEncoder().encode(artifact)
        let object = try json(data)
        XCTAssertEqual(object["role"] as? String, "screenText")
        XCTAssertEqual(try JSONDecoder().decode(LibraryArtifact.self, from: data).role, .screenText)

        // A build that does not know the role reads it with this same tolerant
        // decoder: `.other`, with the raw value written back. Proven here with
        // a role newer than this build.
        var future = object
        future["role"] = "screenTextV2"
        let decoded = try JSONDecoder().decode(LibraryArtifact.self, from: JSONSerialization.data(withJSONObject: future))
        XCTAssertEqual(decoded.role, .other)
        XCTAssertEqual(try json(JSONEncoder().encode(decoded))["role"] as? String, "screenTextV2")
    }

    func testAFinishedTaskOfTheVersionKeepsTheSidecarMadeAfterwards() throws {
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "A/A.en.zh-Hans.srt")
        let screen = try LibraryArtifact(role: .screenText, relativePath: "A/A.en.zh-Hans.screen.json")
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1, configuration: LibraryProcessingConfiguration()),
            artifacts: [srt, screen]
        )
        let merged = LibraryWorkspaceModel.keepingExports(of: version, in: [srt])
        XCTAssertEqual(merged.map(\.relativePath), [srt.relativePath, screen.relativePath])
        // Already in the task's list: not twice.
        XCTAssertEqual(LibraryWorkspaceModel.keepingExports(of: version, in: [srt, screen]).count, 2)
    }

    func testReprocessingCopiesTheSidecarWithTheSubtitles() throws {
        let video = try LibraryArtifact(role: .video, relativePath: "A/A.mp4")
        let srt = try LibraryArtifact(role: .translatedSubtitle, relativePath: "A/A.en.zh-Hans.srt")
        let screen = try LibraryArtifact(role: .screenText, relativePath: "A/A.en.zh-Hans.screen.json")
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1, configuration: LibraryProcessingConfiguration()),
            artifacts: [video, srt, screen]
        )
        let copied = ReprocessWorkspace.localReprocessArtifacts(from: version, requiresCleanVideo: false)
        XCTAssertTrue(copied.contains { $0.role == .screenText })
    }

    func testSourceRefreshKeepsTheCopiedSidecar() {
        let keep = { QueueManager.isRetainedAcrossSourceRefresh(URL(fileURLWithPath: $0)) }
        XCTAssertTrue(keep("/v2/Talk [abc].en.zh-Hans.screen.json"))
        XCTAssertTrue(keep("/v2/Talk [abc].en.zh-Hans.subtitles.json"))
        XCTAssertTrue(keep("/v2/Talk [abc].en.zh-Hans.srt"))
        XCTAssertFalse(keep("/v2/Talk [abc].info.json"))
        XCTAssertFalse(keep("/v2/Talk [abc].mp4"))
    }

    func testDownloadFolderScanIgnoresALeftoverSidecar() throws {
        let names = [
            "Talk [abc123].en.zh-Hans.screen.json",
            "Talk [abc123].en.zh-Hans.subtitles.json",
            "Talk [abc123].mp4",
            "Talk [abc123].en.srt",
        ]
        for name in names { try Data().write(to: tempDir.appendingPathComponent(name)) }
        let files = YtDlpEngine.collectOutputFiles(in: tempDir, videoID: "abc123")
        XCTAssertEqual(files.map(\.lastPathComponent), ["Talk [abc123].mp4", "Talk [abc123].en.srt"],
                       "the video must come first; a sidecar is never a download output")
    }

    @MainActor
    func testTheFileListNamesAndDrawsTheRole() {
        XCTAssertEqual(LibraryDisplay.artifactLabel(.screenText, localizer: Localizer(language: .zhHans)), "画面翻译")
        XCTAssertEqual(LibraryDisplay.artifactLabel(.screenText, localizer: Localizer(language: .zhHant)), "畫面翻譯")
        XCTAssertEqual(LibraryDisplay.artifactLabel(.screenText, localizer: Localizer(language: .en)), "On-Screen Translation")
        let symbol = LibraryDisplay.artifactSymbol(.screenText)
        XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "\(symbol) is not a system symbol")
        XCTAssertNotEqual(symbol, LibraryDisplay.artifactSymbol(.other))
    }

    // MARK: Helpers

    private func sample() -> ScreenTextDocument {
        ScreenTextDocument(
            targetLanguage: "zh-Hans",
            items: [
                .init(
                    id: "s1", start: 1, end: 4.5, box: .init(x: 0.1, y: 0.2, width: 0.3, height: 0.05),
                    original: "GRAND OPENING", translation: "盛大开业", decision: .shown, reason: .important,
                    importance: 3, placement: .right
                ),
                .init(
                    id: "s2", start: 0, end: 60, box: .init(x: 0.85, y: 0.02, width: 0.1, height: 0.03),
                    original: "MOON TV", decision: .hidden, reason: .watermark
                ),
            ],
            glosses: [
                .init(
                    id: "g1", term: "山姆·奥特曼", gloss: "OpenAI CEO", sources: ["https://example.com/sam"],
                    cueKey: .init(index: 4, start: 12.345), verified: true
                ),
            ],
            stages: .init(
                recognised: .init(completedAt: Date(timeIntervalSinceReferenceDate: 10)),
                selected: .init(completedAt: Date(timeIntervalSinceReferenceDate: 20))
            )
        )
    }

    /// The sample as a later version might have written it: more fields at
    /// every level and enum values this build has never heard of.
    private func futureFile() throws -> Data {
        var object = try json(sample().encodedData())
        object["trackingModel"] = "vision-9"
        object["review"] = ["by": "someone"]
        var items = try XCTUnwrap(object["items"] as? [Object])
        items[0]["rotation"] = 12.5
        var box = try XCTUnwrap(items[0]["box"] as? Object)
        box["skew"] = 0.25
        items[0]["box"] = box
        items[1]["decision"] = "pinned"
        items[1]["reason"] = "sponsorSegment"
        items[1]["placement"] = "overlay"
        object["items"] = items
        var glosses = try XCTUnwrap(object["glosses"] as? [Object])
        glosses[0]["confidence"] = 0.875
        object["glosses"] = glosses
        var stages = try XCTUnwrap(object["stages"] as? Object)
        var recognised = try XCTUnwrap(stages["recognised"] as? Object)
        recognised["frames"] = 480
        stages["recognised"] = recognised
        stages["dubbed"] = ["completedAt": 5]
        object["stages"] = stages
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func json(_ data: Data) throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    /// Key paths whose values differ or that exist on one side only.
    private func differingPaths(_ lhs: Any, _ rhs: Any, at path: String = "") -> Set<String> {
        if let lhs = lhs as? Object, let rhs = rhs as? Object {
            var result = Set<String>()
            for key in Set(lhs.keys).union(rhs.keys) {
                let keyPath = path.isEmpty ? key : "\(path).\(key)"
                if let left = lhs[key], let right = rhs[key] {
                    result.formUnion(differingPaths(left, right, at: keyPath))
                } else {
                    result.insert(keyPath)
                }
            }
            return result
        }
        if let lhs = lhs as? [Any], let rhs = rhs as? [Any] {
            guard lhs.count == rhs.count else { return [path] }
            return zip(lhs, rhs).enumerated().reduce(into: Set<String>()) { result, pair in
                result.formUnion(differingPaths(pair.element.0, pair.element.1, at: "\(path)[\(pair.offset)]"))
            }
        }
        return (lhs as? NSObject)?.isEqual(rhs) == true ? [] : [path]
    }
}
