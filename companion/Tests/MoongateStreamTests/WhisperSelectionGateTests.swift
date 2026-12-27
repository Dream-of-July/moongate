import Foundation
import MoongateStream
import XCTest

final class WhisperSelectionGateTests: XCTestCase {
    func testLanguageRoundTripCannotReauthorizeAnEarlierTransfer() {
        var gate = WhisperSelectionGate()
        let original = gate.ticket(language: "en-US", preference: "")
        XCTAssertTrue(gate.owns(original, language: "en-US", preference: ""))
        gate.selectionChanged()
        XCTAssertFalse(gate.owns(original, language: "ja-JP", preference: ""))
        gate.selectionChanged()
        XCTAssertFalse(gate.owns(original, language: "en-US", preference: ""))
        let new = gate.ticket(language: "en-US", preference: "")
        XCTAssertTrue(gate.owns(new, language: "en-US", preference: ""))
    }

    func testAnExplicitNewChoiceOrDifferentSnapshotDoesNotBelongToOldDownload() {
        var gate = WhisperSelectionGate()
        let old = gate.ticket(language: "en-US", preference: "system")
        XCTAssertFalse(gate.owns(old, language: "en-US", preference: "multilingual"))
        XCTAssertFalse(gate.owns(old, language: "fr-FR", preference: "system"))
        gate.selectionChanged() // Reselecting the same model is still a newer intention.
        XCTAssertFalse(gate.owns(old, language: "en-US", preference: "system"))
    }

    func testCommitCarriesTheSameRevisionIntoDeferredWork() throws {
        var gate = WhisperSelectionGate()
        let atTap = gate.ticket(language: "en-US", preference: "")
        let after = try XCTUnwrap(gate.committing(atTap, language: "en-US", preference: "", selecting: "english"))
        XCTAssertTrue(gate.owns(after, language: "en-US", preference: "english"))
        XCTAssertFalse(gate.owns(after, language: "en-US", preference: "other"))
        XCTAssertFalse(gate.owns(atTap, language: "en-US", preference: "english"))
        gate.selectionChanged()
        XCTAssertFalse(gate.owns(after, language: "en-US", preference: "english"))
        XCTAssertNil(gate.committing(atTap, language: "en-US", preference: "", selecting: "english"))
    }

    func testActualTransferSeparatesAssetFromSelectionFeedbackAndDeferredTranscription() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ relative: String) throws -> String {
            try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/\(relative)"), encoding: .utf8)
        }
        let settings = try source("Views/PhoneSettings.swift")
        let picker = try source("Views/SpeechModelPicker.swift")
        let jobs = try source("Model/SpeechJobs.swift")

        XCTAssertTrue(settings.contains("SpeechJobs.shared.noteSpeechSelectionChange()\n            language = next"),
                      "Record language intent at the shared Settings/video picker write, not in a delayed observation.")
        XCTAssertTrue(picker.contains("jobs.noteSpeechSelectionChange()\n        engine = value"))
        XCTAssertTrue(picker.contains("Button { chooseEngine(\"\") }"))
        XCTAssertTrue(picker.contains("chooseEngine(model.rawValue)"))

        XCTAssertTrue(jobs.contains("import MoongateStream"))
        XCTAssertTrue(settings.contains(#"private var jobs: SpeechJobs { .shared }"#))
        XCTAssertTrue(settings.contains(#"Button("下载 \(selectedWhisper.name)") { jobs.downloadAsset(selectedWhisper) }"#))
        XCTAssertTrue(jobs.contains("install(.init(model: model, selection: nil, video: nil), in: nil)"))
        let retry = try XCTUnwrap(jobs.range(of: "func retry(in store: DownloadStore)"))
        let ready = try XCTUnwrap(jobs.range(of: "var ready: Bool", range: retry.upperBound..<jobs.endIndex))
        let retryBody = jobs[retry.upperBound..<ready.lowerBound]
        XCTAssertTrue(retryBody.contains("install(retryDownload, in: store)"))
        XCTAssertFalse(retryBody.contains("selectionTicket()"))
        XCTAssertTrue(retryBody.contains("isCurrent(pendingVideo, in: store)"))
        XCTAssertTrue(jobs.contains("retryDownload = request"))

        let transfer = try XCTUnwrap(jobs.range(of: "try await ModelTransfer.fetch"))
        let retained = try XCTUnwrap(jobs.range(of: "installed.insert(model)", range: transfer.upperBound..<jobs.endIndex))
        let selection = try XCTUnwrap(jobs.range(of: "UserDefaults.standard.set(model.rawValue, forKey: Self.preference)",
                                                range: retained.upperBound..<jobs.endIndex))
        let followUp = try XCTUnwrap(jobs.range(of: "transcribe(.init(request: video, selection: selected), in: store)",
                                               range: selection.upperBound..<jobs.endIndex))
        XCTAssertTrue(jobs[transfer.upperBound..<retained.lowerBound].contains("guard self.job == token else { return }"))
        let fence = jobs[retained.upperBound..<selection.lowerBound]
        XCTAssertTrue(fence.contains("whisperSelection.committing(selection, language: language,"))
        XCTAssertTrue(fence.contains("model != .english || language.hasPrefix(\"en\")"))
        XCTAssertTrue(fence.contains("video.language == language && store.flatMap { video.current(in: $0) } != nil"))
        XCTAssertTrue(fence.contains("已下载，未切换模型"))
        XCTAssertTrue(fence.contains("已下载，未转写"))
        XCTAssertFalse(fence.contains("已下载并选用"))
        XCTAssertTrue(jobs[selection.upperBound..<followUp.lowerBound].contains("已下载并选用"))
    }
}
