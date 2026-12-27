import Foundation
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

/// Settings, fakes and waits shared by the host tests. Nothing here reads the
/// real Keychain, settings.json, library.json or the network.
enum Fixture {
    /// Translation with DeepSeek's own service (paid; can make glosses).
    static func deepSeek() -> AppSettings {
        var settings = AppSettings()
        settings.translationFollowsDefault = false
        settings.translationEngine = .openAICompatible
        settings.translationBaseURL = "https://api.deepseek.com"
        settings.smartTranslationPromptsEnabled = false
        return settings
    }

    /// Apple Translation on this Mac (free).
    static func apple() -> AppSettings {
        var settings = AppSettings()
        settings.translationFollowsDefault = false
        settings.translationEngine = .appleTranslationLowLatency
        settings.smartTranslationPromptsEnabled = false
        return settings
    }

    static let device = PairedDevice(id: "phone-1", name: "七月的 iPhone", model: "iPhone", pairedAt: Date(timeIntervalSince1970: 1_000))
}

/// The app as the host sees it, with every answer set by the test.
@MainActor
final class FakeBridge: RemoteAppBridge {
    var hostVersion = "0.9-test"
    var attachmentID: ObjectIdentifier { ObjectIdentifier(self) }
    var ownsJobFile = true
    var records: [HostLibraryRecord] = []
    var facts: [TaskFacts] = []
    var pending: [HostPendingAdd] = []
    var plan: HostAddPlan?
    var defaults = HostAddDefaults(
        choice: HostAddChoice(output: .subtitleFile, targetLanguage: "zh-Hans"),
        languages: [.init(code: "zh-Hans", name: "简体中文")],
        canTranslate: true,
        settings: Fixture.apple()
    )
    var acceptsAdds = true
    var addAdmissions: [HostAddAdmission]?
    var activeAddLinks: Set<String> = []
    var performResult = true
    var onPerform: (@MainActor (HostQueueAction, HostTaskRef) -> Void)?
    private(set) var submitted: [[String]] = []
    private(set) var submittedChoices: [HostAddChoice] = []
    private(set) var performed: [(HostQueueAction, HostTaskRef)] = []
    private(set) var handler: (@MainActor (HostChange) -> Void)?

    func waitUntilReady() async -> Bool { ownsJobFile }
    func observeChanges(_ handler: @escaping @MainActor (HostChange) -> Void) { self.handler = handler }
    func libraryRecords(resolvingFiles: Bool) -> [HostLibraryRecord] { records }
    func libraryRecord(id: UUID) -> HostLibraryRecord? { records.first { $0.item.id == id } }
    func taskFacts() -> [TaskFacts] { facts }
    func pendingAdds() -> [HostPendingAdd] { pending }
    func addDefaults() -> HostAddDefaults { defaults }
    func addPlan(for choice: HostAddChoice) -> HostAddPlan? { plan }
    func cachedCover(itemID: UUID) async -> Data? { nil }

    /// Runs before subtitles are read for the phone; counts the calls.
    var subtitleCheck: @MainActor (UUID) async -> Void = { _ in }
    private(set) var subtitleChecks = 0
    func prepareSubtitlesForPhone(itemID: UUID) async {
        subtitleChecks += 1
        await subtitleCheck(itemID)
    }

    func queuedAddLinks(in links: [String]) -> Set<String> {
        activeAddLinks.intersection(links)
    }

    func submitAdd(links: [String], choice: HostAddChoice) -> [HostAddAdmission]? {
        guard acceptsAdds else { return nil }
        submitted.append(links)
        submittedChoices.append(choice)
        return addAdmissions ?? links.map { .init(link: $0, disposition: .added) }
    }

    func perform(_ action: HostQueueAction, on task: HostTaskRef) -> Bool {
        performed.append((action, task))
        if performResult { onPerform?(action, task) }
        return performResult
    }

    // Processing again: `reprocessCost` is what the pass would pay for when
    // it starts, `reprocessRefusal` a refusal before that.
    var reprocessDefaultsByItem: [UUID: HostReprocessDefaults] = [:]
    var reprocessRefusal: HostReprocessRefusal?
    var reprocessCost = PaidStepPlanner.Plan.free
    private(set) var reprocessed: [(UUID, HostReprocessChoice)] = []
    var onReprocess: (@MainActor (UUID, HostReprocessChoice) -> Void)?

    func reprocessDefaults(itemID: UUID) -> HostReprocessDefaults? { reprocessDefaultsByItem[itemID] }

    func submitReprocess(
        itemID: UUID, choice: HostReprocessChoice, approve: @Sendable (PaidStepPlanner.Plan) throws -> Void
    ) async throws -> HostReprocessOutcome {
        if let reprocessRefusal { return .refused(reprocessRefusal) }
        try approve(reprocessCost)
        reprocessed.append((itemID, choice))
        onReprocess?(itemID, choice)
        return .started(reprocessCost)
    }
}

/// A server that opens nothing.
final class FakeServer: RemoteServing, @unchecked Sendable {
    private let lock = NSLock()
    private var counts = (started: 0, stopped: 0, invites: 0)
    var failsToStart = false
    /// When set, invites open the real pairing window, as `RemoteServer` does.
    var handler: RemoteRequestHandler?

    var started: Int { lock.withLock { counts.started } }
    var stopped: Int { lock.withLock { counts.stopped } }
    var invites: Int { lock.withLock { counts.invites } }

    func start(onlineTimeout: Double) async throws -> String {
        lock.withLock { counts.started += 1 }
        if failsToStart { throw URLError(.notConnectedToInternet) }
        return "ticket"
    }

    func stop() async {
        lock.withLock { counts.stopped += 1 }
    }

    func invite(hostName: String) throws -> PairingInvite {
        lock.withLock { counts.invites += 1 }
        if let handler {
            let window = handler.gate.openWindow()
            return PairingInvite(ticket: "ticket", code: window.code, hostName: hostName, expiresAt: window.expiresAt)
        }
        return PairingInvite(ticket: "ticket", code: "123456", hostName: hostName, expiresAt: Date().addingTimeInterval(600))
    }
}

/// Waits on the main actor until `condition` holds, or fails after `timeout`.
@MainActor
func waitUntil(
    timeout: TimeInterval = 3,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @MainActor () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline {
            XCTFail("timed out", file: file, line: line)
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// Lets pending main-actor work run.
@MainActor
func settle(_ milliseconds: Int = 100) async {
    try? await Task.sleep(for: .milliseconds(milliseconds))
}

/// A folder of its own under the system's temporary folder.
func makeTemporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("mg-remote-host-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
