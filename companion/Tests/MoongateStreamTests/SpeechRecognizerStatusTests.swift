import MoongateStream
import XCTest

final class SpeechRecognizerStatusTests: XCTestCase {
    func testSystemAvailabilityIsSeparateFromTheOptionalWhisperAction() {
        typealias Status = SpeechRecognizerStatus
        XCTAssertEqual(Status.unavailable.systemTitle, "系统不可用")
        XCTAssertEqual(Status.unavailable.systemAlternative, "可手动切换到 Whisper")
        XCTAssertNil(Status.ready.systemAlternative)
        XCTAssertEqual(Status.ready.systemTitle, "系统识别")
        XCTAssertEqual(Status.system(observed: .checking, installing: false, failed: false), .checking)
        XCTAssertEqual(Status.system(observed: .needsDownload, installing: false, failed: false), .needsDownload)
        XCTAssertEqual(Status.system(observed: .needsDownload, installing: true, failed: false), .downloading)
        XCTAssertEqual(Status.system(observed: .downloading, installing: false, failed: false), .downloading)
        XCTAssertEqual(Status.system(observed: .unavailable, installing: false, failed: false), .unavailable)
        XCTAssertEqual(Status.system(observed: .needsDownload, installing: false, failed: true), .failed)
        XCTAssertEqual(Status.system(observed: .ready, installing: false, failed: true), .ready)
    }

    func testFutureUnknownNeverSuggestsFallbackOrInheritsAFailure() {
        typealias Status = SpeechRecognizerStatus
        XCTAssertEqual(Status.unknown.systemTitle, "系统识别")
        XCTAssertNil(Status.unknown.systemAlternative)
        XCTAssertEqual(Status.system(observed: .unknown, installing: false, failed: true), .unknown)
        XCTAssertEqual(Status.system(observed: .checking, installing: false, failed: true), .checking)
        XCTAssertEqual(Status.system(observed: .unavailable, installing: false, failed: true), .unavailable)
    }

    func testLanguageRoundTripCannotResurrectFailureOrOldProbeResults() {
        var probe = SpeechSystemProbe()
        let firstEnglish = probe.begin("en-US")
        probe.record(.needsDownload, from: firstEnglish)
        probe.willInstall(for: "en-US")
        XCTAssertFalse(probe.owns(firstEnglish))
        probe.recordInstallation(.needsDownload, failed: true, for: "en-US")
        XCTAssertEqual(probe.readiness(for: "en-US"), .failed)

        probe.select("ja-JP")
        XCTAssertEqual(probe.readiness(for: "ja-JP"), .checking)
        let japanese = probe.begin("ja-JP")
        probe.record(.ready, from: japanese)
        XCTAssertEqual(probe.readiness(for: "ja-JP"), .ready)
        probe.select("en-US")
        probe.record(.unavailable, from: firstEnglish)
        probe.record(.ready, from: japanese)
        XCTAssertEqual(probe.readiness(for: "en-US"), .checking)
        let secondEnglish = probe.begin("en-US")
        XCTAssertNotEqual(secondEnglish, firstEnglish)
        probe.record(.unknown, from: secondEnglish)
        XCTAssertEqual(probe.readiness(for: "en-US"), .unknown)
        XCTAssertNil(probe.readiness(for: "en-US").systemAlternative)
        probe.record(.needsDownload, from: secondEnglish)
        XCTAssertEqual(probe.readiness(for: "en-US"), .needsDownload, "Don't replay the old English failure")
    }

    func testSameLanguageRetryRequiresFreshKnownCompatibleEvidence() {
        var probe = SpeechSystemProbe()
        let first = probe.begin("en-US")
        probe.record(.needsDownload, from: first)
        probe.willInstall(for: "en-US")
        probe.recordInstallation(.needsDownload, failed: true, for: "en-US")
        XCTAssertEqual(probe.readiness(for: "en-US"), .failed)
        let latest = probe.begin("en-US")
        XCTAssertEqual(probe.readiness(for: "en-US"), .checking)
        probe.record(.needsDownload, from: first)
        XCTAssertEqual(probe.readiness(for: "en-US"), .checking)
        probe.record(.unknown, from: latest)
        XCTAssertEqual(probe.readiness(for: "en-US"), .unknown)
        probe.record(.needsDownload, from: latest)
        XCTAssertEqual(probe.readiness(for: "en-US"), .failed)
        probe.record(.ready, from: latest)
        XCTAssertEqual(probe.readiness(for: "en-US"), .ready)
        probe.record(.needsDownload, from: latest)
        XCTAssertEqual(probe.readiness(for: "en-US"), .needsDownload, "Successful observation retires the previous error")
    }

    func testCoalescedLanguageRoundTripChangesViewTaskIdentityAndSettles() {
        var probe = SpeechSystemProbe()
        let firstKey = probe.taskKey(language: "en-US", installing: false)
        let first = probe.begin(firstKey.language)
        // Both picker writes can precede the next body evaluation. No B task need run.
        probe.select("ja-JP")
        probe.select("en-US")
        let finalKey = probe.taskKey(language: "en-US", installing: false)
        XCTAssertNotEqual(firstKey, finalKey)
        XCTAssertEqual(firstKey.language, finalKey.language)
        XCTAssertFalse(probe.owns(first))
        probe.record(.unavailable, from: first)
        XCTAssertEqual(probe.readiness(for: finalKey.language), .checking)

        let fresh = probe.begin(finalKey.language)
        probe.record(.ready, from: fresh)
        XCTAssertEqual(probe.readiness(for: finalKey.language), .ready)
        XCTAssertEqual(probe.taskKey(language: "en-US", installing: false), finalKey)
    }

    func testTaskKeyOnlyChangesForSelectionOrInstallationState() {
        var probe = SpeechSystemProbe()
        let english = probe.taskKey(language: "en-US", installing: false)
        let first = probe.begin(english.language)
        probe.record(.ready, from: first)
        XCTAssertEqual(probe.taskKey(language: "en-US", installing: false), english)
        probe.select("en-US") // Reselecting the same language is not a transition.
        XCTAssertTrue(probe.owns(first))
        XCTAssertEqual(probe.taskKey(language: "en-US", installing: false), english)

        let refreshed = probe.begin(english.language)
        probe.record(.unavailable, from: first)
        XCTAssertEqual(probe.readiness(for: english.language), .checking)
        probe.record(.needsDownload, from: refreshed)
        probe.willInstall(for: english.language)
        let duringInstall = probe.taskKey(language: english.language, installing: true)
        XCTAssertNotEqual(duringInstall, english)
        XCTAssertTrue(duringInstall.installing)
        probe.recordInstallation(.ready, failed: false, for: english.language)
        XCTAssertEqual(probe.taskKey(language: "en-US", installing: false), english)
        XCTAssertEqual(probe.readiness(for: english.language), .ready)

        probe.select("ja-JP")
        let japanese = probe.taskKey(language: "ja-JP", installing: false)
        XCTAssertNotEqual(japanese, english)
        let latest = probe.begin(japanese.language)
        probe.record(.needsDownload, from: latest)
        XCTAssertEqual(probe.taskKey(language: "ja-JP", installing: false), japanese)
        XCTAssertEqual(probe.readiness(for: japanese.language), .needsDownload)
    }

    func testWhisperReadinessNeverClaimsASelectionOrAnUnfinishedDownloadSucceeded() {
        typealias Status = SpeechRecognizerStatus
        XCTAssertEqual(Status.whisper(installed: false, downloading: false, failed: false, supportsLanguage: true), .needsDownload)
        XCTAssertEqual(Status.whisper(installed: false, downloading: true, failed: false, supportsLanguage: true), .downloading)
        XCTAssertEqual(Status.whisper(installed: false, downloading: true, failed: true, supportsLanguage: true), .downloading)
        XCTAssertEqual(Status.whisper(installed: false, downloading: false, failed: true, supportsLanguage: true), .failed)
        XCTAssertEqual(Status.whisper(installed: true, downloading: false, failed: false, supportsLanguage: true), .ready)
        XCTAssertEqual(Status.whisper(installed: true, downloading: false, failed: true, supportsLanguage: true), .ready)
        XCTAssertEqual(Status.whisper(installed: true, downloading: false, failed: false, supportsLanguage: false), .unsupportedLanguage)
    }
}
