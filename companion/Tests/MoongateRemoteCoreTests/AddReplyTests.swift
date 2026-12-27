import XCTest
@testable import MoongateRemoteCore

final class AddReplyTests: XCTestCase {
    private let a = "https://example.com/A", b = "https://example.com/a"

    func testNewReplyStillDecodesThroughTheOldWireShape() throws {
        struct OldReply: Codable { let started: [String]; let rejected: [Rejection] }
        let current = AddReply(started: [a], admissions: [.init(link: a, disposition: .alreadyQueued)])
        let decoded = try RemoteJSON.decoder.decode(OldReply.self, from: RemoteJSON.encoder.encode(current))
        XCTAssertEqual(decoded.started, [a])
        XCTAssertTrue(decoded.rejected.isEmpty)
        XCTAssertEqual(RemoteProtocol.version, 1)
    }

    func testOldWireReceiptCannotBeMistakenForAnyFreshTask() throws {
        let old = Data(#"{"started":["https://example.com/A"],"rejected":[]}"#.utf8)
        let reply = try RemoteJSON.decoder.decode(AddReply.self, from: old)
        XCTAssertNil(reply.admissions)
        XCTAssertEqual(reply.outcome(for: a), .unknown)
        XCTAssertFalse(reply.confirmedWholeSubmission([a]))
    }

    func testMalformedWireAdmissionCannotReachSuccessAndTheSheetNeverUsesLegacyStarted() throws {
        let malformed = Data(#"{"started":["https://example.com/A"],"rejected":[],"admissions":[{"link":"https://example.com/A","disposition":"unrecognised"}]}"#.utf8)
        XCTAssertThrowsError(try RemoteJSON.decoder.decode(AddReply.self, from: malformed))
        let companion = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sheet = try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/Views/AddLinkSheet.swift"), encoding: .utf8)
        let feedback = try XCTUnwrap(sheet.components(separatedBy: "switch outcome {").last?
            .components(separatedBy: "case let .confirm(paid):").first)
        XCTAssertFalse(feedback.contains(".started"), "The legacy aggregate cannot drive success feedback")
        XCTAssertTrue(sheet.contains("if result.confirmedWholeSubmission(draft.key.links) {\n                        UINotificationFeedbackGenerator().notificationOccurred(.success)"))
        XCTAssertTrue(sheet.contains("case .admitted(.alreadyQueued):"))
        XCTAssertTrue(sheet.contains("result.checkedAtPreview.contains(link) ? \"检查时已在任务中\" : \"已在任务中\""))
        XCTAssertTrue(sheet.contains("case .unknown: line.note = \"Mac 未回报是否新建任务\""))
    }

    func testOnlyExactlyOneKnownAdmissionPerRequestedLinkCanClose() {
        let new = AddReply(started: [a, b], admissions: [.init(link: a, disposition: .added), .init(link: b, disposition: .retried)])
        XCTAssertTrue(new.confirmedWholeSubmission([a, b]))
        XCTAssertFalse(new.confirmedWholeSubmission([a]))
        let partial = AddReply(started: [a, b], admissions: [.init(link: a, disposition: .added)])
        XCTAssertEqual(partial.outcome(for: b), .unknown)
        XCTAssertFalse(partial.confirmedWholeSubmission([a, b]))
        let malformed = AddReply(started: [a, b], admissions: [.init(link: a, disposition: .added), .init(link: a, disposition: .alreadyQueued)])
        XCTAssertEqual(malformed.outcome(for: a), .unknown)
        XCTAssertFalse(malformed.confirmedWholeSubmission([a, b]))
        let duplicate = AddReply(started: [a], admissions: [.init(link: a, disposition: .alreadyQueued)])
        XCTAssertFalse(duplicate.confirmedWholeSubmission([a]))
        let wrongAggregate = AddReply(started: [], admissions: [.init(link: a, disposition: .added)])
        XCTAssertEqual(wrongAggregate.outcome(for: a), .unknown)
        XCTAssertFalse(wrongAggregate.confirmedWholeSubmission([a]))
    }

    func testPreviewCarriesQueuedSeparatelyWhileLegacyClientsKeepTheirAggregate() throws {
        struct OldPreview: Codable {
            let links: [String]
            let rejected: [Rejection]
            let paidSteps: [AddPreview.PaidStep]
            let paidService: String?
        }
        let preview = AddPreview(links: [a,b], paidSteps: [.translation], paidService: "Fixture", alreadyQueued: [a])
        let encoded = try RemoteJSON.encoder.encode(preview)
        let oldPhone = try RemoteJSON.decoder.decode(OldPreview.self, from: encoded)
        XCTAssertEqual(oldPhone.links, [a,b])
        XCTAssertEqual(oldPhone.paidSteps, [.translation])
        let newPhone = try RemoteJSON.decoder.decode(AddPreview.self, from: encoded)
        XCTAssertEqual(newPhone.queuedLinks, [a])
        XCTAssertEqual(newPhone.linksNeedingSubmission, [b])
        let oldMac = try RemoteJSON.encoder.encode(OldPreview(links: [a,b], rejected: [], paidSteps: [.translation], paidService: nil))
        XCTAssertEqual(try RemoteJSON.decoder.decode(AddPreview.self, from: oldMac).linksNeedingSubmission, [a,b])
    }

    func testUnresolvedPipelineKeepsNeutralPendingWithoutBreakingOldPhone() throws {
        struct OldReply: Codable { let started: [String]; let rejected: [Rejection] }
        let pending = AddReply(started: [a], admissions: [.init(link: a, disposition: .pendingResolution)])
        let encoded = try RemoteJSON.encoder.encode(pending)
        let oldPhone = try RemoteJSON.decoder.decode(OldReply.self, from: encoded)
        XCTAssertEqual(oldPhone.started, [a])
        XCTAssertEqual(try RemoteJSON.decoder.decode(AddReply.self, from: encoded).outcome(for: a), .admitted(.pendingResolution))
        XCTAssertFalse(pending.confirmedWholeSubmission([a]))
    }
}
