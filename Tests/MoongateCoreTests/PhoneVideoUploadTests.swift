import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore
import MoongateRemoteCore
import MoongateRemoteHost

/// As in PhoneReprocessIntegrationTests, use a fresh CFFIXED_USER_HOME.
/// Never read the user's settings or move anything to the real Trash.
@MainActor
final class PhoneVideoUploadTests: XCTestCase {
    func testPairedAdmissionAndTrashThroughAppBridge() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["MOONGATE_TEST_HOME"], env["CFFIXED_USER_HOME"] == home else {
            throw XCTSkip("Needs isolated Mac test home")
        }
        let fm = FileManager.default
        guard AppSettings.supportDirectory.standardizedFileURL.path.hasPrefix(home + "/Library/"),
              !fm.fileExists(atPath: AppSettings.settingsFileURL.path) else { return XCTFail("Needs a fresh test home") }
        let base = URL(fileURLWithPath: home).appendingPathComponent("fixtures")
        let root = base.appendingPathComponent("videos", isDirectory: true)
        let trash = base.appendingPathComponent("test-trash", isDirectory: true)
        for dir in [root, trash] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let video = base.appendingPathComponent("fixture.mp4")
        guard let tool = ComponentLocator.standard.locate(.ffmpeg) else { throw XCTSkip("Needs ffmpeg for the synthetic video") }
        let generated = try await ProcessRunner().run(
            ProcessSpec(executable: URL(fileURLWithPath: tool.path), arguments: [
                "-v", "error", "-f", "lavfi", "-i", "color=c=blue:s=48x48:d=1", "-c:v", "mpeg4", video.path
            ]), options: ProcessRunOptions(timeout: 10, stopPolicy: .killTree)
        )
        XCTAssertEqual(generated.status, 0)
        let bytes = try Data(contentsOf: video)
        XCTAssertLessThan(bytes.count, RemoteProtocol.chunkSize)
        let saved = AppSettings.credentialStore
        AppSettings.credentialStore = InMemoryCredentialStore()
        defer { AppSettings.credentialStore = saved }
        UserDefaults.standard.register(defaults: ["v0.9.libraryRecoveryScanV1": true])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        AddOptions(targetLanguage: nil, resolution: .best).save(to: defaults)
        var settings = AppSettings(completionNotificationsEnabled: false, completionSoundEnabled: false)
        settings.downloadsFolderPath = root.path
        try settings.saveExcludingCredentials(supportDirectory: AppSettings.supportDirectory, settingsFileURL: AppSettings.settingsFileURL)
        let store = LibraryStore(directory: base)
        // Simulate termination between the same-volume rename and the
        // durable insert. The next owner must not leave a recoverable copy.
        let orphan = base.appendingPathComponent("orphan.part")
        try bytes.write(to: orphan)
        let pending = try PendingPhoneUpload(file: orphan, id: UUID(), root: root, ext: "mp4", byteCount: Int64(bytes.count))
        try pending.promote(orphan, store: store)
        XCTAssertTrue(fm.fileExists(atPath: pending.destination.path))
        let queue = QueueManager(cloudASRGenerator: UploadASR())
        let model = ViewModel(queue: queue, updater: UpdateService(startsUpdater: false))
        let workspace = LibraryWorkspaceModel(model: model, store: store)
        let bridge = AppRemoteBridge(model: model, workspace: workspace, adds: workspace.adds, defaults: defaults) { url in
            guard url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") else {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString))
        }
        workspace.adds.restorePending(ownsFile: await workspace.jobStore.claimOwnership())
        for _ in 0..<200 where !workspace.isLoaded || !workspace.adds.isRestored {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard workspace.isLoaded, workspace.adds.isRestored, await bridge.waitUntilReady() else { return XCTFail("not ready") }
        XCTAssertFalse(fm.fileExists(atPath: pending.destination.path))
        let source = AppLibrarySource(bridge: bridge, hostName: "M", fileIDSalt: Data(repeating: 0, count: 32),
                                      probe: MediaProbe(directory: nil))
        let gate = PairingGate(store: MemoryDeviceStore([.init(id: "P", name: "P", model: "P", pairedAt: Date())]))
        let handler = RemoteRequestHandler(source: source, gate: gate)
        func upload(_ request: UploadRequest, _ bytes: Data) async -> RemoteReply {
            let body = UploadBody(bytes)
            return await handler.handleUpload(request, from: "P", ready: {}, read: { _ in await body.read() })
        }
        func remove(_ request: RemoveItemRequest) async throws -> RemoveItemReply {
            let result = await handler.handle(.removeItem(request), from: "P")
            guard case .json(let data) = result else { throw RemoteFailure(.hostError, "unexpected reply") }
            return try RemoteJSON.decoder.decode(RemoveItemReply.self, from: data)
        }
        for (name, content) in [("fake.mp4", Data("not media".utf8)), ("wrong.avi", bytes), ("doc.pdf", bytes)] {
            let invalid = await upload(.init(fileName: name, byteCount: Int64(content.count)), content)
            guard case .failure(let error) = invalid else { return XCTFail("invalid container admitted") }
            XCTAssertEqual(error.code, .badRequest)
        }
        XCTAssertTrue(workspace.envelope.items.isEmpty)
        let request = UploadRequest(fileName: "/tmp/../Clip.mp4", byteCount: Int64(bytes.count))
        let result = await upload(request, bytes)
        if case .failure(let error) = result { return XCTFail(error.message) }
        guard case .json(let data) = result else { return XCTFail() }
        let receipt = try RemoteJSON.decoder.decode(UploadReply.self, from: data)
        XCTAssertNil(receipt.taskID)
        let items = try await store.load().items
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(receipt.itemID, item.id.uuidString)
        XCTAssertEqual(item.title, "Clip")
        let file = try XCTUnwrap(item.latestVersion?.artifacts.first.flatMap(workspace.absoluteURL(for:)))
        XCTAssertTrue(file.path.hasPrefix(root.path + "/"))
        XCTAssertFalse(file.path.contains("Clip"))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.appendingPathComponent(".moongate-uploads").path), [])
        let afterRestart = RemoteRequestHandler(source: source, gate: gate)
        let replay = await afterRestart.handleUpload(request, from: "P", ready: { XCTFail("reimport") }, read: { _ in Data() })
        guard case .json(let replayData) = replay else { return XCTFail("no replay") }
        XCTAssertEqual(try RemoteJSON.decoder.decode(UploadReply.self, from: replayData), receipt)

        workspace.retimingSubtitleItemIDs.insert(item.id)
        let busy = try await remove(.init(itemID: receipt.itemID))
        XCTAssertEqual(busy, .busy)
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        workspace.retimingSubtitleItemIDs.remove(item.id)
        let blocked = AppRemoteBridge(model: model, workspace: workspace, adds: workspace.adds, defaults: defaults) { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        let failed = try await blocked.removeVideo(id: item.id, check: {})
        guard case .partialFailure(let reason) = failed else { return XCTFail("failed Trash did not return partial failure") }
        XCTAssertEqual(reason.code, .hostError)
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        XCTAssertEqual(workspace.envelope.items.map(\.id), [item.id])
        let deletion = RemoveItemRequest(itemID: receipt.itemID)
        let removed = try await remove(deletion)
        let repeated = try await remove(deletion)
        XCTAssertEqual(removed, .completed)
        XCTAssertEqual(repeated, removed)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: trash.path).count, 2)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertTrue(workspace.envelope.items.isEmpty)

        var processing = UploadRequest(fileName: "speech.mp4", byteCount: Int64(bytes.count), transcribe: true)
        let challenge = await upload(processing, bytes)
        guard case .failure(let failure) = challenge else { return XCTFail("no paid challenge") }
        XCTAssertEqual(failure.code, .needsPaidConfirmation)
        XCTAssertEqual(failure.paidSteps, [.cloudRecognition])
        XCTAssertTrue(queue.items.isEmpty)
        XCTAssertTrue(workspace.envelope.items.isEmpty)
        processing.paidStepsConfirmed = true
        processing.confirmedPaidSteps = [.cloudRecognition]
        processing.confirmedPaidService = failure.paidService
        let confirmed = await upload(processing, bytes)
        guard case .json(let confirmedData) = confirmed else { return XCTFail("paid plan refused") }
        let admitted = try RemoteJSON.decoder.decode(UploadReply.self, from: confirmedData)
        let task = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(admitted.taskID, HostTaskRef.queue(task.id).id)
        XCTAssertEqual(admitted.itemID, task.libraryItemID.uuidString)
        XCTAssertEqual(task.request.subtitleSourcePolicy, .cloudASR)
        XCTAssertEqual(task.chineseMode, .off)
    }
}

private actor UploadBody {
    var data: Data
    init(_ data: Data) { self.data = data }
    func read() -> Data { defer { data = Data() }; return data }
}

private struct UploadASR: CloudASRSubtitleGenerator {
    func generateSourceSubtitle(videoFile: URL, languageCode: String, promptMetadata: ASRPromptMetadata?,
                                control: TaskControlToken?) async throws -> GeneratedCloudASRSource {
        let output = videoFile.deletingPathExtension().appendingPathExtension("cloud-asr.en.srt")
        try "1\n00:00:00,000 --> 00:00:00,500\nTest\n".write(to: output, atomically: true, encoding: .utf8)
        return GeneratedCloudASRSource(url: output)
    }
}
