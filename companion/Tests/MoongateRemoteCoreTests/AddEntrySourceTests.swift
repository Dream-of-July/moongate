import Foundation
import XCTest

/// Fast wiring checks; the dismissal animation still needs an iPhone run.
final class AddEntrySourceTests: XCTestCase {
    func testPhoneWebVideoDisablesPictureInPictureBeforeCreatingTheView() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let session = try String(contentsOf: companion.appendingPathComponent(
            "Sources/MoongateStream/StreamSession.swift"), encoding: .utf8)
        let config = try XCTUnwrap(session.range(of: "let config = WKWebViewConfiguration()"))
        let afterConfig = session[config.upperBound...]
        let creation = try XCTUnwrap(afterConfig.range(of: "WKWebView(frame: .zero, configuration: config)"))
        let setup = afterConfig[..<creation.lowerBound]
        let ios = try XCTUnwrap(setup.range(of: "#if os(iOS)"))
        let afterIOS = setup[ios.upperBound...]
        let endIOS = try XCTUnwrap(afterIOS.range(of: "#endif"))
        let iosSetup = afterIOS[..<endIOS.lowerBound]
        XCTAssertTrue(iosSetup.contains("config.allowsInlineMediaPlayback = true"))
        XCTAssertTrue(iosSetup.contains("config.allowsPictureInPictureMediaPlayback = false"))
    }

    func testBrowseAndTasksShareOneAddSheetWithoutLosingTheirActions() throws {
        let tabs = try viewSource("MainTabs")
        let activity = try viewSource("Activity")
        XCTAssertEqual(tabs.components(separatedBy: "AddLinkSheet()").count - 1, 1)
        XCTAssertFalse(activity.contains("AddLinkSheet"))
        XCTAssertTrue(tabs.contains(".sheet(isPresented: $showingAdd) { AddLinkSheet() }"))
        XCTAssertTrue(tabs.contains("Button(\"添加视频\", systemImage: \"plus\") { showingAdd = true }"))
        XCTAssertEqual(tabs.components(separatedBy: "LibraryPlaceholder { showingAdd = true }").count - 1, 2)
        XCTAssertTrue(activity.contains("if model.can(.add)"))
        XCTAssertTrue(activity.contains(".itemActionSheet($copyShown)"))
        XCTAssertTrue(activity.contains("ForEach(tasks) { TaskRow(task: $0) }"))
    }

    func testTasksQueuesAddBeforeDismissAndOnlyOpensItAfterDismissal() throws {
        let tabs = try viewSource("MainTabs")
        let activity = try viewSource("Activity")

        let action = try XCTUnwrap(activity.range(of: "Button(\"添加视频\", systemImage: \"plus\") {"))
        let actionTail = activity[action.upperBound...]
        let actionEnd = try XCTUnwrap(actionTail.firstIndex(of: "}"))
        let calls = actionTail[..<actionEnd].split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        XCTAssertEqual(calls, ["onAdd()", "dismiss()"])

        XCTAssertTrue(tabs.contains(".sheet(isPresented: $showingActivity, onDismiss: openAddAfterActivity)"))
        XCTAssertTrue(tabs.contains("ActivityView(onAdd: { addAfterActivity = true })"))
        let handoff = try XCTUnwrap(tabs.range(of: "private func openAddAfterActivity() {"))
        let afterHandoff = tabs[handoff.upperBound...]
        let open = try XCTUnwrap(afterHandoff.range(of: "showingAdd = true"))
        XCTAssertTrue(afterHandoff[..<open.lowerBound].contains("guard addAfterActivity else { return }"))
        XCTAssertTrue(afterHandoff[..<open.lowerBound].contains("addAfterActivity = false"))
    }

    func testPhoneOnlyPlaybackDoesNotInspectPairedCaptions() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let launcher = try String(contentsOf: companion.appendingPathComponent(
            "iOS/MoongateCompanion/Player/PlaybackLauncher.swift"), encoding: .utf8)
        let stream = try XCTUnwrap(launcher.range(of: "if let entry = model.streams.entries.first"))
        let afterStream = launcher[stream.upperBound...]
        let kept = try XCTUnwrap(afterStream.range(of: "\n        if let kept ="))
        let branch = afterStream[..<kept.lowerBound]
        let pairedGate = try XCTUnwrap(branch.range(of: "if entry.translation.isCloud,"))
        let pairedLookup = try XCTUnwrap(branch.range(of: "await model.subtitles(for: source)"))
        let immediate = try XCTUnwrap(branch.range(of:
            "            } else {\n                openStream(entry, item: item, model: model, from: start, prepared: nil)"))
        XCTAssertLessThan(pairedGate.lowerBound, pairedLookup.lowerBound)
        XCTAssertLessThan(pairedLookup.lowerBound, immediate.lowerBound)
        XCTAssertEqual(branch.components(separatedBy: "model.subtitles(for:").count - 1, 1)
    }

    func testPhoneVideoSurfaceCannotCreateOrAutoStartNativePictureInPicture() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = companion.appendingPathComponent("iOS/MoongateCompanion/Player")
        let controller = try String(contentsOf: root.appendingPathComponent("PlayerController.swift"), encoding: .utf8)
        let screen = try String(contentsOf: root.appendingPathComponent("PlayerScreen.swift"), encoding: .utf8)
        XCTAssertTrue(screen.contains("controller.attach(view.playerLayer)"))
        XCTAssertTrue(controller.contains("static let offersPictureInPicture = false"))
        XCTAssertFalse(controller.contains("static let offersPictureInPicture = true"))

        let attachment = try XCTUnwrap(controller.range(of: "func attach(_ layer: AVPlayerLayer)"))
        let tail = controller[attachment.upperBound...]
        let attachmentEnd = try XCTUnwrap(tail.range(of: "func togglePictureInPicture()"))
        let body = tail[..<attachmentEnd.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let creates = "AVPictureInPictureController(contentSource:"
        XCTAssertTrue(body.hasPrefix("{\n        guard !ended, Self.offersPictureInPicture else { return }"))
        XCTAssertEqual(controller.components(separatedBy: creates).count - 1, 1)
        let creation = try XCTUnwrap(body.range(of: creates))
        let automatic = try XCTUnwrap(body.range(of: "canStartPictureInPictureAutomaticallyFromInline = true"))
        XCTAssertLessThan(creation.lowerBound, automatic.lowerBound)
    }

    private func viewSource(_ name: String) throws -> String {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/Views/\(name).swift"), encoding: .utf8)
    }
}
