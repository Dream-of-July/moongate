import Foundation
import XCTest
@testable import MoongateRemoteCore

final class PaidAddSessionTests: XCTestCase {
    private let mac = PaidAddSession.Pairing(hostID: "fixture-mac", pairedAt: Date(timeIntervalSince1970: 1))
    private let first = UUID(), second = UUID(), third = UUID()
    private let request = AddRequest(links: ["https://example.com/video"], output: .subtitleFile,
                                     targetLanguage: "zh-Hans", resolution: "720p", screenText: true, glosses: true)

    private func context(_ connection: UUID?) -> PaidAddSession.Context {
        .init(pairing: mac, connection: connection)
    }

    private func quote(_ steps: [AddPreview.PaidStep] = [.translation, .screenText, .glosses],
                       service: String? = "Fixture") -> AddPreview {
        .init(links: request.links, paidSteps: steps, paidService: service)
    }

    private func session() -> PaidAddSession {
        let draft = PaidAddDraft(key: request, revision: UUID(), connection: first)
        var session = PaidAddSession(
            quote: PaidAddQuote(request: request, draft: draft, steps: quote().paidSteps,
                                service: "Fixture", previewRequest: request),
            context: context(first)
        )
        session.toggle(.screenText)
        return session
    }

    func testOfflineKeepsQuoteDraftAndSelectionsButBlocksBothAddActions() {
        var state = session()
        let original = state.quote
        XCTAssertTrue(state.canSubmit(in: context(first)))
        XCTAssertFalse(state.canSubmit(in: context(nil)))
        XCTAssertTrue(state.synchronize(context(nil)))
        XCTAssertEqual(state.quote, original)
        XCTAssertEqual(state.omitted, [.screenText])
        XCTAssertFalse(state.canSubmit(in: context(nil)))
        XCTAssertNil(state.beginCheck(in: context(nil)))
        XCTAssertNil(state.beginSubmission(.confirm, in: context(nil)))
        XCTAssertNil(state.beginSubmission(.videoOnly, in: context(nil)))
    }

    func testReconnectSamePriceRebindsOnlyAfterReadOnlyCheck() throws {
        var state = session()
        let original = state.quote
        let pageID = state.id
        XCTAssertTrue(state.synchronize(context(nil)))
        XCTAssertTrue(state.synchronize(context(second)))
        XCTAssertFalse(state.canSubmit(in: context(second)))
        let check = try XCTUnwrap(state.beginCheck(in: context(second)))
        XCTAssertEqual(check.request, request)
        XCTAssertFalse(check.request.paidStepsConfirmed)
        XCTAssertFalse(state.canSubmit(in: context(second)))
        XCTAssertNil(state.beginSubmission(.confirm, in: context(second)))
        XCTAssertNil(state.beginSubmission(.videoOnly, in: context(second)))
        XCTAssertEqual(state.complete(check, in: context(second), preview: quote()), .paid(changed: false))
        XCTAssertEqual(state.quote.draft.connection, second)
        XCTAssertEqual(state.quote.draft.revision, original.draft.revision)
        XCTAssertEqual(state.quote.request, request)
        XCTAssertNotEqual(state.quote.id, original.id)
        XCTAssertEqual(state.omitted, [.screenText])
        XCTAssertEqual(state.id, pageID)
        XCTAssertTrue(state.canSubmit(in: context(second)))
        XCTAssertFalse(state.canSubmit(in: context(first)))
    }

    func testChangedStepsOrServiceRequireFreshQuoteAndKeepOnlyRemainingOmissions() throws {
        var state = session()
        let original = state.quote.id
        state.toggle(.glosses)
        XCTAssertTrue(state.synchronize(context(second)))
        let check = try XCTUnwrap(state.beginCheck(in: context(second)))
        let updated = quote([.translation, .glosses, .cloudRecognition], service: "Other")
        XCTAssertEqual(state.complete(check, in: context(second), preview: updated), .paid(changed: true))
        XCTAssertEqual(state.quote.steps, updated.paidSteps)
        XCTAssertEqual(state.quote.service, "Other")
        XCTAssertEqual(state.omitted, [.glosses])
        XCTAssertNotEqual(state.quote.id, original)
        XCTAssertFalse(state.quote.request.paidStepsConfirmed)
        XCTAssertTrue(state.canSubmit(in: context(second)))
    }

    func testServiceChangeAloneRequiresFreshQuoteAndLaterQueuedLinksReturnToForm() throws {
        var state = session()
        XCTAssertTrue(state.synchronize(context(second)))
        let serviceCheck = try XCTUnwrap(state.beginCheck(in: context(second)))
        XCTAssertEqual(state.complete(serviceCheck, in: context(second), preview: quote(service: "Other")),
                       .paid(changed: true))
        XCTAssertEqual(state.quote.service, "Other")
        XCTAssertEqual(state.omitted, [.screenText])
        XCTAssertTrue(state.synchronize(context(third)))
        let linkCheck = try XCTUnwrap(state.beginCheck(in: context(third)))
        let queued = AddPreview(links: request.links, alreadyQueued: request.links)
        XCTAssertEqual(state.complete(linkCheck, in: context(third), preview: queued), .reviewed)
        XCTAssertNil(state.beginSubmission(.confirm, in: context(third)))
    }

    func testRepeatedDisconnectRejectsEarlierCheckEvenIfItCompletesLast() throws {
        var state = session()
        XCTAssertTrue(state.synchronize(context(second)))
        let old = try XCTUnwrap(state.beginCheck(in: context(second)))
        XCTAssertTrue(state.synchronize(context(nil)))
        XCTAssertTrue(state.synchronize(context(third)))
        let latest = try XCTUnwrap(state.beginCheck(in: context(third)))
        XCTAssertEqual(state.complete(old, in: context(third), preview: quote()), .ignored)
        XCTAssertFalse(state.canSubmit(in: context(third)))
        XCTAssertEqual(state.complete(latest, in: context(third), preview: quote()), .paid(changed: false))
        XCTAssertEqual(state.complete(old, in: context(third), preview: quote([.cloudRecognition])), .ignored)
        XCTAssertEqual(state.quote.draft.connection, third)
        XCTAssertEqual(state.quote.steps, quote().paidSteps)
    }

    func testEditingInvalidatesPendingCheckEvenWhenRequestReturnsToSameValue() throws {
        var state = session()
        XCTAssertTrue(state.synchronize(context(second)))
        let check = try XCTUnwrap(state.beginCheck(in: context(second)))
        state.invalidate()
        XCTAssertEqual(state.complete(check, in: context(second), preview: quote()), .ignored)
        XCTAssertFalse(state.canSubmit(in: context(second)))
        XCTAssertNil(state.beginCheck(in: context(second)))
    }

    func testSubmissionDisconnectHasUnknownOutcomeAndNeverRestoresOldConsent() throws {
        var state = session()
        let submission = try XCTUnwrap(state.beginSubmission(.confirm, in: context(first)))
        XCTAssertTrue(submission.request.paidStepsConfirmed)
        XCTAssertEqual(submission.request.confirmedPaidSteps, [.translation, .glosses])
        XCTAssertTrue(state.accepts(submission, in: context(first)))
        XCTAssertFalse(state.accepts(submission, in: context(nil)))
        XCTAssertFalse(state.canSubmit(in: context(first)))
        XCTAssertTrue(state.synchronize(context(nil)))
        XCTAssertTrue(state.interruptedSubmission)
        XCTAssertFalse(state.finishSubmission(submission, in: context(first)))
        XCTAssertTrue(state.synchronize(context(second)))
        let check = try XCTUnwrap(state.beginCheck(in: context(second)))
        XCTAssertEqual(state.complete(check, in: context(second), preview: quote()), .paid(changed: false))
        XCTAssertTrue(state.interruptedSubmission)
        XCTAssertTrue(state.canSubmit(in: context(second)))
        XCTAssertFalse(state.quote.request.paidStepsConfirmed)
        XCTAssertFalse(state.accepts(submission, in: context(second)))
        XCTAssertFalse(state.finishSubmission(submission, in: context(first)))
    }

    func testVideoOnlyDisconnectNeverAcceptsAnOldReceiptOrPaidConsent() throws {
        var state = session()
        let submission = try XCTUnwrap(state.beginSubmission(.videoOnly, in: context(first)))
        XCTAssertEqual(submission.request.links, request.links)
        XCTAssertEqual(submission.request.output, .videoOnly)
        XCTAssertNil(submission.request.targetLanguage)
        XCTAssertEqual(submission.request.resolution, request.resolution)
        XCTAssertFalse(submission.request.screenText)
        XCTAssertFalse(submission.request.glosses)
        XCTAssertFalse(submission.request.paidStepsConfirmed)
        XCTAssertTrue(submission.request.confirmedPaidSteps.isEmpty)
        XCTAssertTrue(state.synchronize(context(nil)))
        XCTAssertFalse(state.accepts(submission, in: context(nil)))
        XCTAssertTrue(state.interruptedSubmission)
        XCTAssertTrue(state.synchronize(context(second)))
        let check = try XCTUnwrap(state.beginCheck(in: context(second)))
        XCTAssertEqual(check.request, request)
        XCTAssertEqual(state.complete(check, in: context(second), preview: quote()), .paid(changed: false))
        XCTAssertFalse(state.accepts(submission, in: context(second)))
        XCTAssertTrue(state.canSubmit(in: context(second)))
        let retry = try XCTUnwrap(state.beginSubmission(.videoOnly, in: context(second)))
        XCTAssertFalse(state.finishSubmission(submission, in: context(second)))
        XCTAssertTrue(state.accepts(retry, in: context(second)))
    }

    func testDifferentMacUnpairAndRepairInvalidateQuote() throws {
        for pairing in [nil, .init(hostID: "other-mac", pairedAt: mac.pairedAt),
                        .init(hostID: mac.hostID, pairedAt: mac.pairedAt.addingTimeInterval(1))] as [PaidAddSession.Pairing?] {
            var state = session()
            XCTAssertTrue(state.synchronize(context(second)))
            let check = try XCTUnwrap(state.beginCheck(in: context(second)))
            let changed = PaidAddSession.Context(pairing: pairing, connection: third)
            XCTAssertFalse(state.synchronize(changed))
            XCTAssertEqual(state.complete(check, in: changed, preview: quote()), .ignored)
            XCTAssertFalse(state.canSubmit(in: changed))
            XCTAssertNil(state.beginCheck(in: changed))
        }
    }

    func testFreeQueuedAndRejectedPreviewsOnlyReturnToForm() throws {
        for preview in [
            quote([], service: nil),
            AddPreview(links: request.links, alreadyQueued: request.links),
            AddPreview(links: [], rejected: [.init(link: request.links[0], reason: "Fixture rejection")])
        ] {
            var state = session()
            XCTAssertTrue(state.synchronize(context(second)))
            let check = try XCTUnwrap(state.beginCheck(in: context(second)))
            XCTAssertEqual(state.complete(check, in: context(second), preview: preview), .reviewed)
            XCTAssertFalse(state.canSubmit(in: context(second)))
        }
    }

    func testFailedCheckAllowsRetryAndIgnoresSupersededResult() throws {
        var state = session()
        XCTAssertTrue(state.synchronize(context(second)))
        let old = try XCTUnwrap(state.beginCheck(in: context(second)))
        XCTAssertTrue(state.fail(old, in: context(second), reason: "Fixture failure"))
        XCTAssertEqual(state.phase, .failed("Fixture failure"))
        XCTAssertFalse(state.canSubmit(in: context(second)))
        let retry = try XCTUnwrap(state.beginCheck(in: context(second)))
        XCTAssertEqual(state.complete(old, in: context(second), preview: quote()), .ignored)
        XCTAssertEqual(state.complete(retry, in: context(second), preview: quote()), .paid(changed: false))
    }
}
