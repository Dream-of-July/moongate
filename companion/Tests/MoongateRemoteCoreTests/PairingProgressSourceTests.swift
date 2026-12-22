import Foundation
import XCTest

final class PairingProgressSourceTests: XCTestCase {
    func testFallbackUsesTheSameAccessibleProgressWithoutChangingCameraOrPairingOwnership() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ios = companion.appendingPathComponent("iOS/MoongateCompanion")
        let view = try String(contentsOf: ios.appendingPathComponent("Views/PairingView.swift"), encoding: .utf8)
        let settings = try String(contentsOf: ios.appendingPathComponent("Views/PhoneSettings.swift"), encoding: .utf8)
        let model = try String(contentsOf: ios.appendingPathComponent("Model/AppModel.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("switch (camera, model.isPairing)"))
        XCTAssertTrue(view.contains("case (_, true):\n            placeholder { pairingProgress }"),
                      "Denied, unavailable and still-asking camera states must not hide the connecting progress.")
        XCTAssertTrue(view.contains("case (.ready, _):"))
        XCTAssertTrue(view.contains("QRScanner(isPaused: model.isPairing)"))
        XCTAssertTrue(view.contains(".accessibilityHidden(model.isPairing)\n                .overlay"),
                      "Hide the scanner's VoiceOver node, not its connecting progress.")
        XCTAssertTrue(view.contains(".accessibilityIdentifier(\"pairing.connecting\")"))
        XCTAssertEqual(view.components(separatedBy: "Text(\"正在连接 Mac\")").count - 1, 1)
        XCTAssertTrue(view.contains("PasteButton(payloadType: String.self)"))
        XCTAssertFalse(view.contains("UIPasteboard"))
        XCTAssertTrue(view.contains(".disabled(model.isPairing)"))
        XCTAssertTrue(view.contains("if !model.isPairing, let message = pasteMessage ?? model.pairingMessage"))
        XCTAssertTrue(view.contains("case .denied:\n            camera = .denied"))
        XCTAssertTrue(view.contains("case .restricted:\n            camera = .unavailable"))
        XCTAssertTrue(view.contains("guard !model.isPairing else { return }"))
        XCTAssertTrue(view.contains("PairingInvite.firstPastedURL(in: strings)"))
        XCTAssertFalse(view.contains("@Environment(\\.dismiss)"))
        XCTAssertTrue(settings.contains(".onChange(of: model.pairing != nil) { _, paired in if paired { close() } }"))
        let pairingCall = try XCTUnwrap(model.range(of: "func pair(with text: String)"))
        XCTAssertTrue(model[pairingCall.lowerBound...].contains("defer { isPairing = false }"))
        XCTAssertTrue(model[pairingCall.lowerBound...].contains("pairingMessage = Self.describePairing(error)"))
    }
}
