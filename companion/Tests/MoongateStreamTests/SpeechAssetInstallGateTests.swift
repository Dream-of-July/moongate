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
        XCTAssertTrue(settings.contains("NavigationLink { SpeechModelPicker(systemSpeech: systemSpeech) }"))
        XCTAssertTrue(settings.contains("systemSpeech.readiness(for: language, installing: speechInstall.ticket?.language == language)"))
        XCTAssertTrue(settings.contains("@unknown default: .unknown"))
        let languageWrite = try XCTUnwrap(settings.range(of: "Binding(get: { language }, set: { next in"))
        let selectionUpdate = try XCTUnwrap(settings.range(of: "systemSpeech.select(next)",
                                                          range: languageWrite.upperBound..<settings.endIndex))
        let persisted = try XCTUnwrap(settings.range(of: "language = next",
                                                     range: selectionUpdate.upperBound..<settings.endIndex))
        XCTAssertTrue(settings[selectionUpdate.upperBound..<persisted.lowerBound].contains("speechInstall.revoke()"))
        XCTAssertTrue(settings.contains(".task(id: scheduledProbe)"))
        XCTAssertTrue(settings.contains("speechProbeTask == scheduledProbe else { return }"))
        XCTAssertTrue(settings.contains("systemSpeech.owns(ticket)"))
        XCTAssertTrue(settings.contains("if usesSystemSpeech, systemReadiness == .failed"))
        XCTAssertTrue(picker.contains("systemSpeech?.readiness(for: language)"))
        XCTAssertFalse(settings.contains("选择 Whisper"), "The root's value reports state, not the optional action")
        XCTAssertTrue(settings.contains("未切换到"))
        XCTAssertTrue(settings.contains("jobs.downloading"))
        XCTAssertTrue(settings.contains("jobs.modelError(for: selectedWhisper)"))
        XCTAssertTrue(picker.contains("let issue = jobs.modelError(for: model)"))
        XCTAssertTrue(settings.contains("jobs.readiness(of: selectedWhisper, language: language)"))
        XCTAssertTrue(picker.contains("jobs.readiness(of: model, language: language)"))
        XCTAssertTrue(picker.contains("[readiness.text, loading ? progress : nil, issue]"))
        XCTAssertTrue(picker.contains(".accessibilityValue(voiceStatus)"))
        let statusOnly = try XCTUnwrap(picker.range(of: ".disabled((jobs.busy && !loading) || unsupported || (loading && !forVideo))"))
        let cancel = try XCTUnwrap(picker.range(of: "StopTransfer(fraction: jobs.fraction", range: statusOnly.upperBound..<picker.endIndex))
        XCTAssertTrue(picker[statusOnly.upperBound..<cancel.lowerBound].contains(".overlay(alignment: .trailing)"))
        XCTAssertTrue(picker.contains("$0.rawValue == engine"), "A selected but missing model remains visible")
        let probe = try XCTUnwrap(settings.range(of: "private func checkSpeechStatus("))
        let install = try XCTUnwrap(settings.range(of: "private func ownsSpeechInstall(", range: probe.upperBound..<settings.endIndex))
        let readOnly = settings[probe.lowerBound..<install.lowerBound]
        XCTAssertTrue(readOnly.contains("SpeechTranscriber.isAvailable"))
        XCTAssertTrue(readOnly.contains("AssetInventory.status"))
        for forbidden in ["engine =", "UserDefaults", "downloadAndInstall", "assetInstallationRequest", "requestAuthorization"] {
            XCTAssertFalse(readOnly.contains(forbidden), forbidden)
        }
        XCTAssertTrue(jobs.contains("modelIssue?.model == model ? modelIssue?.message : nil"))
        let transfer = try XCTUnwrap(jobs.range(of: "try await ModelTransfer.fetch"))
        let success = try XCTUnwrap(jobs.range(of: "UserDefaults.standard.set(model.rawValue, forKey: Self.preference)",
                                               range: transfer.upperBound..<jobs.endIndex))
        let beforeSelection = jobs[transfer.upperBound..<success.lowerBound]
        XCTAssertTrue(beforeSelection.contains("guard self.job == token else { return }"))
        XCTAssertTrue(beforeSelection.contains("installed.insert(model)"))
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
