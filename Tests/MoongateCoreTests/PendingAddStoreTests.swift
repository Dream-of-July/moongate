import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// Links that are still being added survive a quit (`pending-adds.json`).
@MainActor
final class PendingAddStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendingAddStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        super.tearDown()
    }

    private var store: PendingAddStore { PendingAddStore(directory: directory) }

    private var fileExists: Bool { FileManager.default.fileExists(atPath: store.fileURL.path) }

    private let burnIn = QueuedProcessingConfiguration(
        quality: "1080p", outputFormat: .mp4H264, subtitleMode: .burnIn, subtitleSourcePolicy: .forceLocalASR,
        targetLanguage: "zh-Hant", transcriptionModel: "large-v3", translationModel: "model-a",
        subtitleStyle: .chineseOnly, keepsSourceSubtitle: false
    )

    /// A queue that reads every link successfully and notes what it was asked to read.
    private func readingQueue(
        _ submitted: @escaping (String, QueuedProcessingConfiguration) -> Void = { _, _ in }
    ) -> AddQueue {
        AddQueue(
            submit: { link, configuration in
                submitted(link, configuration)
                return NewDownloadResult(startedCount: 1)
            },
            isBusy: { false },
            cancelCurrent: {},
            pending: store
        )
    }

    /// A queue whose reads never start, as when the app quits right after the links were added.
    private func stalledQueue(until released: @escaping () -> Bool) -> AddQueue {
        AddQueue(
            submit: { _, _ in NewDownloadResult(startedCount: 1) },
            isBusy: { !released() },
            cancelCurrent: {},
            pending: store
        )
    }

    func testLinksStillBeingAddedSurviveARelaunchWithTheirChoice() async throws {
        var released = false
        let first = stalledQueue { released }
        let links = ["https://example.com/a", "https://example.com/b"]
        first.add(links, configuration: burnIn)
        XCTAssertTrue(fileExists, "Written as soon as the links are added, not at quit")

        var submitted: [(String, QueuedProcessingConfiguration)] = []
        let relaunched = readingQueue { submitted.append(($0, $1)) }
        XCTAssertTrue(relaunched.entries.isEmpty, "Creating a queue reads nothing and starts nothing")
        relaunched.restorePending()
        XCTAssertEqual(relaunched.entries.map(\.link), first.entries.map(\.link))
        XCTAssertEqual(relaunched.entries.map(\.id), first.entries.map(\.id))
        XCTAssertTrue(relaunched.entries.allSatisfy { $0.state == .waiting || $0.state == .resolving })
        await relaunched.waitUntilIdle()

        XCTAssertEqual(submitted.map(\.0), links, "Read in the order they were added")
        XCTAssertEqual(submitted.map(\.1), [burnIn, burnIn], "With the choice made in the popover")

        released = true
        await first.waitUntilIdle()
    }

    func testALinkLeavesTheFileOnceItBecameALibraryItem() async {
        let adds = readingQueue()
        adds.add(["https://example.com/a"], configuration: burnIn)
        XCTAssertEqual(store.load().requests.map(\.link), ["https://example.com/a"])
        await adds.waitUntilIdle()

        XCTAssertTrue(adds.entries.isEmpty)
        XCTAssertFalse(fileExists, "Nothing is left to add, so nothing is left on disk")
        let relaunched = readingQueue { _, _ in XCTFail("An added link is not added again") }
        relaunched.restorePending()
        await relaunched.waitUntilIdle()
        XCTAssertTrue(relaunched.entries.isEmpty)
    }

    func testARemovedLinkLeavesTheFile() async throws {
        var released = false
        let adds = stalledQueue { released }
        adds.add(["https://example.com/a", "https://example.com/b"], configuration: burnIn)
        let removed = try XCTUnwrap(adds.entries.first { $0.link.hasSuffix("/a") }?.id)
        adds.remove(removed)
        XCTAssertEqual(store.load().requests.map(\.link), ["https://example.com/b"])

        adds.remove(try XCTUnwrap(adds.entries.first?.id))
        XCTAssertFalse(fileExists)
        released = true
        await adds.waitUntilIdle()
    }

    func testAFailedLinkIsKeptAndTriedAgainAfterARelaunch() async {
        let failing = AddQueue(
            submit: { link, _ in
                NewDownloadResult(issues: [
                    NewDownloadIssue(url: link, host: "", reason: "Offline", kind: .network, recovery: .retry, keepsLink: true),
                ])
            },
            isBusy: { false },
            cancelCurrent: {},
            pending: store
        )
        failing.add(["https://example.com/a"], configuration: burnIn)
        await failing.waitUntilIdle()
        XCTAssertNotNil(failing.entries.first?.failure)
        XCTAssertEqual(store.load().requests.map(\.link), ["https://example.com/a"], "The link is not lost with its failure")

        var submitted: [String] = []
        let relaunched = readingQueue { link, _ in submitted.append(link) }
        relaunched.restorePending()
        await relaunched.waitUntilIdle()
        XCTAssertEqual(submitted, ["https://example.com/a"])
        XCTAssertFalse(fileExists)
    }

    func testRestoringHappensOnceAndAddingNeverWritesOverTheLastRun() async {
        var released = false
        let first = stalledQueue { released }
        first.add(["https://example.com/old"], configuration: burnIn)

        // The person adds a link before the window asked for the old ones.
        var submitted: [String] = []
        let relaunched = readingQueue { link, _ in submitted.append(link) }
        relaunched.add(["https://example.com/new"], configuration: QueuedProcessingConfiguration())
        XCTAssertEqual(Set(store.load().requests.map(\.link)), ["https://example.com/old", "https://example.com/new"])
        relaunched.restorePending()
        relaunched.restorePending()
        await relaunched.waitUntilIdle()
        XCTAssertEqual(submitted.sorted(), ["https://example.com/new", "https://example.com/old"], "Each link once")

        released = true
        await first.waitUntilIdle()
    }

    func testACorruptFileIsIgnoredAndReplaced() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{\"schemaVersion\": 1, \"requests\": [".utf8).write(to: store.fileURL)

        XCTAssertEqual(store.load(), PendingAddStore.Contents())
        var released = false
        let adds = stalledQueue { released }
        adds.restorePending()
        XCTAssertTrue(adds.entries.isEmpty)

        adds.add(["https://example.com/a"], configuration: burnIn)
        XCTAssertEqual(store.load().requests.map(\.link), ["https://example.com/a"], "The next save replaces it")
        released = true
        await adds.waitUntilIdle()
    }

    func testARequestThisVersionCannotReadIsSkipped() throws {
        try store.save([
            PendingAddStore.Request(
                id: UUID(), link: "https://example.com/a", addedAt: Date(timeIntervalSince1970: 1_700_000_000),
                configuration: PendingAddStore.Configuration(burnIn)
            ),
        ])
        var top = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any]
        )
        var requests = try XCTUnwrap(top["requests"] as? [[String: Any]])
        var unknown = requests[0]
        var configuration = try XCTUnwrap(unknown["configuration"] as? [String: Any])
        configuration["subtitleMode"] = "a mode from the future"
        unknown["configuration"] = configuration
        unknown["link"] = "https://example.com/future"
        requests.append(unknown)
        requests.append(["link": 42])
        top["requests"] = requests
        try JSONSerialization.data(withJSONObject: top).write(to: store.fileURL)

        let contents = store.load()
        XCTAssertEqual(contents.requests.map(\.link), ["https://example.com/a"])
        XCTAssertFalse(contents.isReadOnly)
    }

    func testAFileFromANewerVersionIsLeftAlone() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let newer = Data(#"{"schemaVersion": 99, "requests": [{"link": "https://example.com/future"}]}"#.utf8)
        try newer.write(to: store.fileURL)

        XCTAssertEqual(store.load(), PendingAddStore.Contents(requests: [], isReadOnly: true))
        let adds = readingQueue()
        adds.restorePending()
        XCTAssertTrue(adds.entries.isEmpty)
        adds.add(["https://example.com/a"], configuration: burnIn)
        await adds.waitUntilIdle()
        XCTAssertEqual(try Data(contentsOf: store.fileURL), newer, "Neither written over nor removed")
    }

    func testACopyThatDoesNotOwnTheFileNeitherReadsNorWritesIt() async throws {
        var released = false
        let owner = stalledQueue { released }
        owner.add(["https://example.com/a"], configuration: burnIn)
        let before = try Data(contentsOf: store.fileURL)

        let second = readingQueue { _, _ in XCTFail("Only the owning copy reads the links again") }
        second.restorePending(ownsFile: false)
        XCTAssertTrue(second.entries.isEmpty)
        await second.waitUntilIdle()
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)

        released = true
        await owner.waitUntilIdle()
    }

    func testTheFileKeepsOnlyTheLinkAndTheChoice() async throws {
        // Settings with a credential: none of it may reach the file.
        let settings = AppSettings(
            translationEngine: .anthropicCompatible,
            translationBaseURL: "https://translate.example.com",
            translationModel: "model",
            translationAuthToken: "sk-secret-123",
            translationFollowsDefault: false
        )
        let options = AddOptions(targetLanguage: "en", resolution: settings.defaultDownloadResolution)
        let configuration = try XCTUnwrap(options.configuration(for: .burnIn, settings: settings))
        var released = false
        let adds = stalledQueue { released }
        adds.add(["https://example.com/a"], configuration: configuration)

        let data = try Data(contentsOf: store.fileURL)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(text.contains("sk-secret-123"))
        XCTAssertFalse(text.contains("translate.example.com"))
        let top = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(top["schemaVersion"] as? Int, PendingAddStore.currentSchemaVersion)
        let request = try XCTUnwrap((top["requests"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(request.keys), ["id", "link", "addedAt", "configuration"])
        let stored = try XCTUnwrap(request["configuration"] as? [String: Any])
        XCTAssertTrue(Set(stored.keys).isSubset(of: [
            "quality", "outputFormat", "subtitleMode", "subtitleSourcePolicy", "targetLanguage",
            "transcriptionModel", "translationModel", "subtitleStyle", "keepsSourceSubtitle",
        ]))
        XCTAssertEqual(store.load().requests.first?.configuration.queued, configuration)

        let permissions = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions]
        XCTAssertEqual((permissions as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(store.fileURL.deletingLastPathComponent(), directory, "Next to jobs.json")
        XCTAssertEqual(store.fileURL.lastPathComponent, "pending-adds.json")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(leftovers, ["pending-adds.json"], "No temporary file stays behind")

        released = true
        await adds.waitUntilIdle()
    }

    func testAQueueWithoutAStoreKeepsNothing() async {
        let adds = AddQueue(
            submit: { _, _ in NewDownloadResult(startedCount: 1) }, isBusy: { false }, cancelCurrent: {}
        )
        adds.restorePending()
        adds.add(["https://example.com/a"], configuration: burnIn)
        await adds.waitUntilIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}
