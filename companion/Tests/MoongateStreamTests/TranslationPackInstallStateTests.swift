import XCTest
import MoongateStream

final class TranslationPackInstallStateTests: XCTestCase {
    func testLateEnglishSuccessCannotReplaceJapaneseAvailabilityOrClearItsRequest() throws {
        var state = TranslationPackInstallState()
        let english = try XCTUnwrap(state.select(source: "en-US"))
        state.recordAvailability(.supported, for: english)
        let old = try XCTUnwrap(state.beginInstall(source: "en-US"))
        XCTAssertTrue(state.claim(old))

        let japanese = try XCTUnwrap(state.select(source: "ja-JP"))
        state.recordAvailability(.supported, for: japanese)
        state.finishInstall(old, with: .availability(.installed))
        XCTAssertEqual(state.phase(for: "ja-JP"), .downloadable)
        let current = try XCTUnwrap(state.beginInstall(source: "ja-JP"))
        XCTAssertTrue(state.claim(current))
        state.finishInstall(old, with: .availability(.installed))
        XCTAssertTrue(state.owns(current))
        XCTAssertEqual(state.phase(for: "ja-JP"), .preparing)

        let back = try XCTUnwrap(state.select(source: "en-US"))
        XCTAssertNotEqual(back, english)
        XCTAssertEqual(state.phase(for: "en-US"), .checking)
        state.recordAvailability(.installed, for: back)
        XCTAssertEqual(state.phase(for: "en-US"), .installed)
    }

    func testLateEnglishFailureBeforeAndAfterJapaneseProbeIsNeverShownInJapanese() throws {
        for japaneseReturnedFirst in [false, true] {
            var state = TranslationPackInstallState()
            let english = try XCTUnwrap(state.select(source: "en-US"))
            state.recordAvailability(.supported, for: english)
            let old = try XCTUnwrap(state.beginInstall(source: "en-US"))
            XCTAssertTrue(state.claim(old))
            let japanese = try XCTUnwrap(state.select(source: "ja-JP"))
            if japaneseReturnedFirst { state.recordAvailability(.supported, for: japanese) }
            state.finishInstall(old, with: .failed)
            XCTAssertEqual(state.phase(for: "ja-JP"), japaneseReturnedFirst ? .downloadable : .checking)
            state.recordAvailability(.supported, for: japanese)
            XCTAssertEqual(state.phase(for: "ja-JP"), .downloadable)
        }
    }

    func testRapidReturnToSameLanguageRejectsOldProbeAndOldAttempt() throws {
        var state = TranslationPackInstallState()
        let oldScope = try XCTUnwrap(state.select(source: "en-US"))
        state.recordAvailability(.supported, for: oldScope)
        let old = try XCTUnwrap(state.beginInstall(source: "en-US"))
        XCTAssertTrue(state.claim(old))
        _ = state.select(source: "ja-JP")
        let next = try XCTUnwrap(state.select(source: "en-US"))
        state.recordAvailability(.installed, for: oldScope)
        XCTAssertEqual(state.phase(for: "en-US"), .checking)
        state.recordAvailability(.supported, for: next)
        let current = try XCTUnwrap(state.beginInstall(source: "en-US"))
        XCTAssertTrue(state.claim(current))
        state.finishInstall(old, with: .failed)
        state.finishInstall(old, with: .availability(.installed))
        XCTAssertEqual(state.request, current)
        XCTAssertEqual(state.phase(for: "en-US"), .preparing)
        state.finishInstall(current, with: .availability(.installed))
        XCTAssertEqual(state.phase(for: "en-US"), .installed)
    }

    func testPromptReturnWhileStillDownloadableNeedsReadOnlyRefreshNotAnotherInstall() throws {
        var state = TranslationPackInstallState()
        let scope = try XCTUnwrap(state.select(source: "en-US"))
        state.recordAvailability(.supported, for: scope)
        let first = try XCTUnwrap(state.beginInstall(source: "en-US"))
        XCTAssertTrue(state.claim(first))
        XCTAssertFalse(state.claim(first))
        XCTAssertNil(state.beginInstall(source: "en-US"))
        state.finishInstall(first, with: .availability(.supported))
        XCTAssertEqual(state.phase(for: "en-US"), .waiting)
        XCTAssertFalse(state.phase(for: "en-US").canInstall)
        XCTAssertNil(state.beginInstall(source: "en-US"))
        state.recordAvailability(.supported, for: scope, pending: true)
        XCTAssertEqual(state.phase(for: "en-US"), .waiting)
        state.recordAvailability(.installed, for: scope, pending: false)
        XCTAssertEqual(state.phase(for: "en-US"), .installed)
        XCTAssertNil(state.beginInstall(source: "en-US"))
    }

    func testCoalescedSameLanguageTransitionsUseDistinctProbeScopeAndIgnoreOldWaitingRefresh() throws {
        var state = TranslationPackInstallState()
        let first = try XCTUnwrap(state.select(source: "en-US"))
        state.recordAvailability(.supported, for: first)
        let request = try XCTUnwrap(state.beginInstall(source: "en-US"))
        XCTAssertTrue(state.claim(request))
        state.finishInstall(request, with: .availability(.supported))
        _ = state.select(source: "ja-JP")
        let current = try XCTUnwrap(state.select(source: "en-US"))
        XCTAssertNotEqual(first, current)
        state.recordAvailability(.installed, for: first)
        XCTAssertEqual(state.phase(for: "en-US"), .checking)
        state.recordAvailability(.supported, for: current)
        XCTAssertEqual(state.phase(for: "en-US"), .downloadable)
    }

    func testCurrentFailureEnablesRetryAndCancellationIsNotAPackFailure() throws {
        var state = TranslationPackInstallState()
        let scope = try XCTUnwrap(state.select(source: "ja-JP"))
        state.recordAvailability(.supported, for: scope)
        let failed = try XCTUnwrap(state.beginInstall(source: "ja-JP"))
        XCTAssertTrue(state.claim(failed))
        state.finishInstall(failed, with: .failed)
        XCTAssertEqual(state.phase(for: "ja-JP"), .failed)
        let retry = try XCTUnwrap(state.beginInstall(source: "ja-JP"))
        XCTAssertTrue(state.claim(retry))
        XCTAssertEqual(state.phase(for: "ja-JP"), .preparing)
        state.finishInstall(retry, with: .cancelled)
        XCTAssertEqual(state.phase(for: "ja-JP"), .downloadable)
    }

    func testUnknownFreshPreflightDoesNotPretendAnOsPreparationWasMade() throws {
        var state = TranslationPackInstallState()
        let scope = try XCTUnwrap(state.select(source: "en-US"))
        state.recordAvailability(.supported, for: scope)
        let intent = try XCTUnwrap(state.beginInstall(source: "en-US"))
        XCTAssertTrue(state.claim(intent))
        state.finishInstall(intent, with: .unverifiedBeforeHandoff)
        XCTAssertNil(state.request)
        XCTAssertEqual(state.phase(for: "en-US"), .unknown)
        XCTAssertNil(state.beginInstall(source: "en-US"))
        state.recordAvailability(.supported, for: scope)
        XCTAssertEqual(state.phase(for: "en-US"), .downloadable)
    }

    func testOnlyExplicitSupportedCurrentLanguageCanBegin() throws {
        var state = TranslationPackInstallState()
        let scope = try XCTUnwrap(state.select(source: "en-US"))
        XCTAssertNil(state.beginInstall(source: "en-US"))
        state.recordAvailability(.unsupported, for: scope)
        XCTAssertEqual(state.phase(for: "en-US"), .unsupported)
        XCTAssertNil(state.beginInstall(source: "en-US"))
        XCTAssertNil(state.beginInstall(source: "ja-JP"))
        XCTAssertNil(state.select(source: "zh-CN"))
        XCTAssertNil(state.request)
        XCTAssertNil(state.beginInstall(source: "zh-CN"))
    }

    func testAProgressRowDisappearingBeforePreparingReleasesOnlyItsOwnTicket() throws {
        var state = TranslationPackInstallState()
        let scope = try XCTUnwrap(state.select(source: "en-US"))
        state.recordAvailability(.supported, for: scope)
        let disappearing = try XCTUnwrap(state.beginInstall(source: "en-US"))
        state.cancel(disappearing)
        XCTAssertFalse(state.claim(disappearing))
        XCTAssertEqual(state.phase(for: "en-US"), .downloadable)

        let retry = try XCTUnwrap(state.beginInstall(source: "en-US"))
        XCTAssertTrue(state.claim(retry))
        state.cancel(disappearing)
        XCTAssertTrue(state.owns(retry))
        state.cancel(retry)
        XCTAssertFalse(state.owns(retry))
        XCTAssertTrue(state.phase(for: "en-US").canInstall)
    }

    func testDismissalRevokesTheSameLanguageAndCannotClearNewWork() throws {
        var state = TranslationPackInstallState()
        let scope = try XCTUnwrap(state.select(source: "en-US"))
        state.recordAvailability(.supported, for: scope)
        let closing = try XCTUnwrap(state.beginInstall(source: "en-US"))
        XCTAssertTrue(state.claim(closing))
        state.reset()
        let reopened = try XCTUnwrap(state.select(source: "en-US"))
        XCTAssertNotEqual(reopened, scope)
        state.recordAvailability(.supported, for: reopened)
        let current = try XCTUnwrap(state.beginInstall(source: "en-US"))
        XCTAssertTrue(state.claim(current))
        state.finishInstall(closing, with: .failed)
        XCTAssertTrue(state.owns(current))
    }
}
