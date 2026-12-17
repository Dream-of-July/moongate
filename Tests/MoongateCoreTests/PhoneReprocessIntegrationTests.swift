import Foundation
import MoongateCore
import MoongateRemoteCore
import MoongateRemoteHost
@testable import Moongate
import XCTest

/// Run only with a disposable CFFIXED_USER_HOME and a generated MKV fixture.
/// This exercises the shipping request handler, workspace and media pipeline.
@MainActor
final class PhoneReprocessIntegrationTests: XCTestCase {
    func testPhoneRequestCreatesSeparateH264Version() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let file = env["MOONGATE_TEST_MKV"], let home = env["MOONGATE_TEST_HOME"],
              env["CFFIXED_USER_HOME"] == home else { throw XCTSkip("Needs isolated Mac reprocess fixtures") }
        guard AppSettings.supportDirectory.standardizedFileURL.path.hasPrefix(home + "/Library/"),
              !FileManager.default.fileExists(atPath: AppSettings.settingsFileURL.path) else {
            return XCTFail("Not an empty isolated test home")
        }
        let root = URL(fileURLWithPath: home).appendingPathComponent("test-library")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("v1"), withIntermediateDirectories: true)
        let local = root.appendingPathComponent("v1/Source.mkv")
        try fm.copyItem(at: URL(fileURLWithPath: file), to: local)
        let original = try Data(contentsOf: local)
        let saved = AppSettings.credentialStore
        AppSettings.credentialStore = InMemoryCredentialStore()
        defer { AppSettings.credentialStore = saved }
        UserDefaults.standard.register(defaults: ["v0.9.libraryRecoveryScanV1": true])
        let settings = AppSettings(completionNotificationsEnabled: false, completionSoundEnabled: false)
        try fm.createDirectory(at: AppSettings.supportDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(settings).write(to: AppSettings.settingsFileURL, options: .withoutOverwriting)
        let store = LibraryStore(directory: root)
        let artifact = try LibraryArtifact(role: .video, relativePath: "v1/Source.mkv")
        let item = MoongateCore.LibraryItem(title: "Local test", versions: [
            LibraryVersion(number: 1, processing: .init(state: .completed, stage: .complete, progress: 1,
                configuration: .init(outputFormat: "original", subtitleMode: "off")),
                artifacts: [artifact], rootPath: root.path)
        ])
        try await store.upsert(item)
        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        let workspace = LibraryWorkspaceModel(model: model, store: store)
        let bridge = AppRemoteBridge(model: model, workspace: workspace, adds: workspace.adds)
        workspace.adds.restorePending(ownsFile: await workspace.jobStore.claimOwnership())
        let deadline = Date().addingTimeInterval(40)
        while (!workspace.isLoaded || !workspace.adds.isRestored) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard workspace.isLoaded, workspace.adds.isRestored, await bridge.waitUntilReady() else {
            return XCTFail("Test workspace did not start")
        }
        let source = AppLibrarySource(bridge: bridge, hostName: "Fixture", fileIDSalt: Data(repeating: 7, count: 32),
                                      probe: MediaProbe(directory: nil))
        let gate = PairingGate(store: MemoryDeviceStore())
        let handler = RemoteRequestHandler(source: source, gate: gate)
        let pair = PairRequest(code: gate.openWindow().code, deviceName: "Test", deviceModel: "iPhone")
        _ = await handler.handle(.pair(pair), from: "fixture")
        let request = RemoteReprocessRequest(itemID: item.id.uuidString, output: .videoOnly, targetLanguage: nil, format: .mp4H264)
        let reply = await handler.handle(.reprocess(request), from: "fixture")
        if case let .failure(failure) = reply { return XCTFail("Host refused request: \(failure.code) \(failure.message)") }
        guard case .json = reply else { return XCTFail("Wrong response type") }
        let finish = Date().addingTimeInterval(90)
        while Date() < finish {
            if let version = try await store.load().items.first(where: { $0.id == item.id })?.latestVersion,
               version.number == 2, !version.processing.state.isActive {
                XCTAssertEqual(version.processing.state, .completed)
                let output = try XCTUnwrap(version.artifacts.first { $0.relativePath.lowercased().hasSuffix(".mp4") })
                let url = version.root(default: root).appendingPathComponent(output.relativePath)
                XCTAssertEqual(try Data(contentsOf: local), original)
                let input = try await probe(local)
                let converted = try await probe(url)
                let sourceFrames = try XCTUnwrap(input.video?.frameCount)
                XCTAssertGreaterThan(sourceFrames, 0)
                XCTAssertEqual(converted.video?.codec_name, "h264")
                XCTAssertEqual(converted.video?.frameCount, sourceFrames)
                let duration = try XCTUnwrap(Double(input.format.duration))
                XCTAssertGreaterThan(duration, 0)
                XCTAssertEqual(try XCTUnwrap(Double(converted.format.duration)), duration, accuracy: 0.1)
                if input.audio != nil {
                    XCTAssertEqual(converted.audio?.codec_name, "aac")
                    XCTAssertGreaterThan(try XCTUnwrap(converted.audio?.frameCount), 0)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("Timed out waiting for the Mac to persist v2")
    }

    private struct Probe: Decodable {
        struct Stream: Decodable {
            let codec_type: String
            let codec_name: String?
            let nb_read_frames: String?
            var frameCount: Int? { nb_read_frames.flatMap(Int.init) }
        }
        struct Format: Decodable { let duration: String }
        let streams: [Stream]
        let format: Format
        var video: Stream? { streams.first { $0.codec_type == "video" } }
        var audio: Stream? { streams.first { $0.codec_type == "audio" } }
    }

    /// Decode the short fixture, including its audio if present. A valid
    /// extension or a frame count copied from container metadata is not enough.
    private func probe(_ file: URL) async throws -> Probe {
        let tool = try XCTUnwrap(ComponentLocator.standard.locate(.ffprobe))
        let outcome = try await ProcessRunner().run(
            ProcessSpec(executable: URL(fileURLWithPath: tool.path), arguments: [
                "-v", "error", "-protocol_whitelist", "file,pipe", "-count_frames",
                "-show_entries", "stream=codec_type,codec_name,nb_read_frames:format=duration",
                "-of", "json", file.path
            ]),
            options: ProcessRunOptions(lineStreams: [], collectStdout: true, timeout: 30, stopPolicy: .killTree)
        )
        XCTAssertEqual(outcome.endReason, .exited)
        XCTAssertEqual(outcome.status, 0)
        XCTAssertTrue(outcome.stderrTail.isEmpty, "Failed to decode the test media")
        return try JSONDecoder().decode(Probe.self, from: XCTUnwrap(outcome.stdout))
    }
}
