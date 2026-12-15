import Foundation
import XCTest

/// Where a phone can reach into the app. Reads the source text only.
///
/// The host module never starts a run or enqueues a task itself; everything
/// the phone changes goes through one adapter in the app, which hands links
/// to the add queue (as the add popover does) and controls to the task queue,
/// and is the only caller of the paid confirmation.
final class RemoteBoundaryTests: XCTestCase {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private func sources(in relativeFolder: String) throws -> [(name: String, text: String)] {
        let folder = Self.repository.appendingPathComponent(relativeFolder, isDirectory: true)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        var found: [(String, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let name = String(url.path.dropFirst(folder.path.count + 1))
            found.append((name, try String(contentsOf: url, encoding: .utf8)))
        }
        XCTAssertFalse(found.isEmpty, relativeFolder)
        return found.sorted { $0.0 < $1.0 }
    }

    private func callers(of call: String, in files: [(name: String, text: String)]) -> [String] {
        files.filter { $0.text.contains(call) }.map(\.name)
    }

    func testTheHostModuleNeverStartsOrEnqueuesWorkItself() throws {
        let host = try sources(in: "Sources/MoongateRemoteHost")
        for forbidden in [
            "startNewDownloads", "enqueue(", "adds.add(", "continueAfterConfirmation",
            "startQueuedTask", "beginRun", "runner.", ".queue.", "QueueManager", "confirmPaid(", "choosePlatformTargetSubtitle",
        ] {
            XCTAssertEqual(callers(of: forbidden, in: host), [], forbidden)
        }
    }

    func testOnlyTheAdapterHandsThePhonesAddsAndConfirmationsToTheApp() throws {
        let app = try sources(in: "Sources/Moongate")
        // The Mac's own add popover, and the phone's adapter.
        XCTAssertEqual(callers(of: "adds.add(", in: app), ["Add/AddPopover.swift", "Remote/AppRemoteBridge.swift"])
        XCTAssertEqual(callers(of: "confirmPaid(", in: app), ["QueueManager.swift", "Remote/AppRemoteBridge.swift"])
        XCTAssertEqual(callers(of: "continueAfterConfirmation(", in: app), ["QueueManager.swift"])
        XCTAssertEqual(callers(of: "AppRemoteBridge(", in: app), ["Shell/BrowseShell.swift"], "One main window attaches it")
        XCTAssertEqual(callers(of: "import MoongateRemoteCore", in: app), [], "The app sees the phone through the host module only")
        XCTAssertEqual(callers(of: "import MoongateRemoteKit", in: app), [])
    }

    func testTheAdapterChecksThePaidRulesAgain() throws {
        let bridge = try XCTUnwrap(try sources(in: "Sources/Moongate/Remote").first { $0.name == "AppRemoteBridge.swift" }?.text)
        XCTAssertTrue(bridge.contains("return awaitsPaidYes && queue.confirmPaid(id)"))
        XCTAssertTrue(bridge.contains("case .resume, .retry, .retryRepairingComponents, .usePlatformSubtitles, .useGeneratedSubtitles:\n            guard !awaitsPaidYes else { return false }"))
        XCTAssertTrue(bridge.contains("guard adds.isRestored"), "No add before the links from the last run are back")
        for forbidden in ["startNewDownloads", "enqueue(", "continueAfterConfirmation", "runner."] {
            XCTAssertFalse(bridge.contains(forbidden), forbidden)
        }
        // The app's own checks: no settings or credentials are written from here.
        for forbidden in ["persistLaunchSettings", "AppSettings.load", "settings.save", "credentialStore"] {
            XCTAssertFalse(bridge.contains(forbidden), forbidden)
        }
    }

    func testTheConfirmationSitsWithTheOtherQueueControls() throws {
        let queue = try XCTUnwrap(try sources(in: "Sources/Moongate").first { $0.name == "QueueManager.swift" }?.text)
        let controls = try XCTUnwrap(queue.range(of: "// MARK: - Controls"))
        let confirm = try XCTUnwrap(queue.range(of: "func confirmPaid(_ id: UUID) -> Bool"))
        let policies = try XCTUnwrap(queue.range(of: "// MARK: - Policies"))
        XCTAssertTrue(controls.upperBound < confirm.lowerBound && confirm.upperBound < policies.lowerBound)
    }

    func testTheSecretsStayInTheKeychainAndOutOfTheLog() throws {
        let host = try sources(in: "Sources/MoongateRemoteHost")
        for file in host {
            for line in file.text.components(separatedBy: "\n") where line.contains("DiagnosticLog") {
                for secret in ["hostKey", "key)", "salt", "code", "ticket", "invite"] {
                    XCTAssertFalse(line.contains(secret), "\(file.name): \(line)")
                }
            }
            XCTAssertFalse(file.text.contains("print("), file.name)
        }
        let store = try XCTUnwrap(host.first { $0.name == "KeychainHostStore.swift" }?.text)
        XCTAssertTrue(store.contains("keychainService = \"moongate.remote\""))
        let controller = try XCTUnwrap(host.first { $0.name == "RemoteHostController.swift" }?.text)
        XCTAssertTrue(controller.contains("pairedFlagKey = \"remote.hasPairedDevices\""))
    }
}
