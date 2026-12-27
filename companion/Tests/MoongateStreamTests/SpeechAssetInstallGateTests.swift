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
        let selectionBinding = try XCTUnwrap(settings.range(of: "private var speechLanguage: Binding<String>"))
        let languageWrite = try XCTUnwrap(settings.range(of: "Binding(get: { language }, set: { next in",
                                                         range: selectionBinding.upperBound..<settings.endIndex))
        let selectionUpdate = try XCTUnwrap(settings.range(of: "systemSpeech.select(next)",
                                                          range: languageWrite.upperBound..<settings.endIndex))
        let persisted = try XCTUnwrap(settings.range(of: "language = next",
                                                     range: selectionUpdate.upperBound..<settings.endIndex))
        XCTAssertTrue(settings[selectionUpdate.upperBound..<persisted.lowerBound].contains("speechInstall.revoke()"))
        XCTAssertTrue(settings[selectionUpdate.upperBound..<persisted.lowerBound].contains("selectTranslationSource(next)"))
        XCTAssertTrue(settings.contains("SpeechLanguagePicker(language: speechLanguage)"))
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
        XCTAssertTrue(picker.contains("let progress = (jobs.fraction ?? 0).formatted(.percent)"))
        XCTAssertTrue(picker.contains(#"let downloadStatus = installed ? "已下载" : "未下载""#))
        XCTAssertTrue(picker.contains("let voiceStatus = forVideo ? (issue ?? (loading ? progress : downloadStatus))"))
        XCTAssertTrue(picker.contains("[readiness.text, loading ? progress : nil, issue, unsupported && !loading ? downloadStatus : nil]"))
        XCTAssertTrue(picker.contains(".accessibilityValue(spokenStatus)"))
        XCTAssertTrue(picker.contains("let rowDisabled = (jobs.busy && !loading) || unsupported || (loading && !forVideo)"))
        let statusOnly = try XCTUnwrap(picker.range(of: ".disabled(rowDisabled)"))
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
        let done = try XCTUnwrap(jobs.range(of: "retryDownload = request"))
        let guarded = jobs[jobs.startIndex..<done.lowerBound]
        XCTAssertTrue(guarded.hasSuffix("guard job == token else { return }\n                "))
        XCTAssertTrue(jobs[done.upperBound...].contains("modelIssue = ModelIssue(model: model, message: message)"))
    }

    func testWhisperLanguageAndBusyStateGateTheRowHintButNotTheSeparateCancel() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let picker = try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/Views/SpeechModelPicker.swift"), encoding: .utf8)
        let jobs = try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/Model/SpeechJobs.swift"), encoding: .utf8)
        let rowStart = try XCTUnwrap(picker.range(of: "private func row(_ model: SpeechModel)"))
        let row = String(picker[rowStart.lowerBound...])

        XCTAssertTrue(row.contains("let englishOnly = model == .english"))
        XCTAssertTrue(row.contains("let readiness = jobs.readiness(of: model, language: language)"))
        XCTAssertTrue(row.contains("let unsupported = readiness == .unsupportedLanguage"))
        XCTAssertTrue(jobs.contains(#"supportsLanguage: model != .english || language.hasPrefix("en")"#))
        XCTAssertTrue(row.contains(#"let spokenName = englishOnly ? "\(model.name)，仅支持英语" : model.name"#))
        XCTAssertTrue(row.contains(#".accessibilityLabel("\(spokenName)，速度 \(model.speed) 级，\(size)")"#))
        XCTAssertTrue(row.contains(#"let spokenStatus = unsupported ? "当前所选语言不是英语，不能选用。\(voiceStatus)" : voiceStatus"#))
        XCTAssertTrue(row.contains("let rowDisabled = (jobs.busy && !loading) || unsupported || (loading && !forVideo)"))
        XCTAssertTrue(row.contains(".disabled(rowDisabled)"))
        XCTAssertTrue(row.contains(".accessibilityHint(actionHint, isEnabled: !rowDisabled)"))
        XCTAssertEqual(row.components(separatedBy: ".accessibilityHint(").count - 1, 1,
                       "A disabled row must have no other action hint.")
        XCTAssertTrue(row.contains("""
                let actionHint = loading ? "正在下载" : forVideo ? (installed ? "开始转写" : "下载后转写")
                    : (installed ? "选择模型" : "下载成功后选用")
        """), "Usable rows must retain the hint for their actual action.")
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
