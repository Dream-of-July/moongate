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
        XCTAssertTrue(picker.contains(#"let progress = issue ?? (loading ? (jobs.fraction ?? 0).formatted(.percent) : installed ? "已下载" : "未下载")"#),
                      "Keep each row's own failure, fraction, and installed state in its accessibility value.")
        XCTAssertTrue(picker.contains(".accessibilityValue(spokenStatus)"))
        XCTAssertTrue(jobs.contains("modelIssue?.model == model ? modelIssue?.message : nil"))
        let done = try XCTUnwrap(jobs.range(of: "retryModel = model"))
        let guarded = jobs[jobs.startIndex..<done.lowerBound]
        XCTAssertTrue(guarded.hasSuffix("guard job == token else { return }\n                "))
        XCTAssertTrue(jobs[done.upperBound...].contains("modelIssue = ModelIssue(model: model, message: message)"))
    }

    func testWhisperLanguageAndBusyStateGateTheRowHintButNotTheSeparateCancel() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let picker = try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/Views/SpeechModelPicker.swift"), encoding: .utf8)
        let rowStart = try XCTUnwrap(picker.range(of: "private func row(_ model: SpeechModel)"))
        let row = String(picker[rowStart.lowerBound...])

        XCTAssertTrue(row.contains("let englishOnly = model == .english"))
        XCTAssertTrue(row.contains(#"let unsupported = englishOnly && !language.hasPrefix("en")"#))
        XCTAssertTrue(row.contains(#"let spokenName = englishOnly ? "\(model.name)，仅支持英语" : model.name"#))
        XCTAssertTrue(row.contains(#"let spokenStatus = unsupported ? "当前所选语言不是英语，不能选用。\(progress)" : progress"#))
        XCTAssertTrue(row.contains("let rowDisabled = (jobs.busy && !loading) || unsupported"))
        XCTAssertTrue(row.contains(".disabled(rowDisabled)"))
        XCTAssertTrue(row.contains(".accessibilityHint(actionHint, isEnabled: !rowDisabled)"))
        XCTAssertEqual(row.components(separatedBy: ".accessibilityHint(").count - 1, 1,
                       "A disabled row must have no other action hint.")
        XCTAssertTrue(row.contains(#"loading ? "正在下载" : forVideo ? (installed ? "开始转写" : "下载后转写") : (installed ? "选择模型" : "下载并选用")"#),
                      "Usable rows must retain the hint for their actual action.")
        XCTAssertTrue(row.contains(".allowsHitTesting(!loading)"))
        XCTAssertTrue(row.contains("""
                .overlay(alignment: .trailing) {
                    if loading {
                        StopTransfer(fraction: jobs.fraction, label: "取消下载", size: 22) { jobs.cancel() }
        """))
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
