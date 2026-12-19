import Foundation
import XCTest
import MoongateStream

final class SpeechAssetInstallGateTests: XCTestCase {
    // Check the real Settings/Picker wiring without downloading any model.
    func testFirstUseAndDownloadFailureStayOnTheRequestedWhisperModel() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/" + path), encoding: .utf8)
        }
        let settings = try source("Views/PhoneSettings.swift")
        let picker = try source("Views/SpeechModelPicker.swift")
        let jobs = try source("Model/SpeechJobs.swift")
        XCTAssertTrue(settings.contains("status == .unsupported ? \"选择 Whisper\" : \"系统识别\""))
        XCTAssertTrue(settings.contains("NavigationLink { SpeechModelPicker() }"))
        XCTAssertTrue(settings.contains("SpeechJobs.shared.downloading == model"))
        XCTAssertTrue(settings.contains("SpeechJobs.shared.modelError(for: selected)"))
        XCTAssertTrue(picker.contains("let issue = jobs.modelError(for: model)"))
        XCTAssertTrue(picker.contains(".accessibilityValue(issue ??"))
        XCTAssertTrue(jobs.contains("modelIssue?.model == model ? modelIssue?.message : nil"))
        let done = try XCTUnwrap(jobs.range(of: "retryModel = model"))
        let guarded = jobs[jobs.startIndex..<done.lowerBound]
        XCTAssertTrue(guarded.hasSuffix("guard job == token else { return }\n                "))
        XCTAssertTrue(jobs[done.upperBound...].contains("modelIssue = ModelIssue(model: model, message: message)"))
    }

    func testAbsentAndCancelledBeforeClaimNeverOwnWorkAndAllowRetry() throws {
        var gate = SpeechAssetInstallGate()
        XCTAssertNil(gate.ticket)
        XCTAssertNil(gate.begin(language: ""))

        let original = try XCTUnwrap(gate.begin(language: "en-US"))
        XCTAssertNil(gate.begin(language: "en-US"))
        XCTAssertFalse(gate.claim(original, language: "en-US", cancelled: true))
        XCTAssertNil(gate.ticket)
        XCTAssertFalse(gate.owns(original, language: "en-US", cancelled: false))

        let retry = try XCTUnwrap(gate.begin(language: "en-US"))
        XCTAssertNotEqual(retry.id, original.id)
        XCTAssertTrue(gate.claim(retry, language: "en-US", cancelled: false))
    }

    func testClearOrLanguageSwitchMakesOldCallbacksUnableToAffectNewOwner() throws {
        var gate = SpeechAssetInstallGate()
        let first = try XCTUnwrap(gate.begin(language: "en-US"))
        XCTAssertTrue(gate.claim(first, language: "en-US", cancelled: false))
        XCTAssertFalse(gate.owns(first, language: "ja-JP", cancelled: false))
        XCTAssertFalse(gate.owns(first, language: "en-US", cancelled: true))
        gate.revoke()

        let other = try XCTUnwrap(gate.begin(language: "ja-JP"))
        XCTAssertFalse(gate.claim(first, language: "ja-JP", cancelled: true))
        XCTAssertTrue(gate.claim(other, language: "ja-JP", cancelled: false))
        gate.revoke()

        let latest = try XCTUnwrap(gate.begin(language: "en-US"))
        gate.finish(first)
        XCTAssertEqual(gate.ticket, latest)
        XCTAssertTrue(gate.claim(latest, language: "en-US", cancelled: false))
        XCTAssertFalse(gate.claim(latest, language: "en-US", cancelled: true))
        XCTAssertTrue(gate.owns(latest, language: "en-US", cancelled: false))
        gate.finish(latest)
        XCTAssertNil(gate.ticket)
    }
}
