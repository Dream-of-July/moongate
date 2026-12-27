import Foundation
import MoongateRemoteCore
import XCTest

final class PaidAddAvailabilityTests: XCTestCase {
    func testConnectionMessagesAndActions() {
        let cases: [(PaidAddAvailability.Link, PaidAddAvailability, String?)] = [
            (.online(supportsAdd: true), .ready, nil),
            (.connecting, .connecting, "正在连接 Mac"),
            (.offline(paired: true, retrying: false, needsPhoneUpdate: false), .offline, "Mac 未连接"),
            (.offline(paired: true, retrying: true, needsPhoneUpdate: false), .retrying, "正在重新连接 Mac"),
            (.online(supportsAdd: false), .updateMac, "请更新 Mac 上的月之门，再添加视频"),
            (.offline(paired: true, retrying: true, needsPhoneUpdate: true), .updatePhone, "请更新手机上的月之门"),
            (.unpaired, .unpaired, "请先配对 Mac"),
            (.offline(paired: false, retrying: true, needsPhoneUpdate: false), .unpaired, "请先配对 Mac")
        ]
        for (link, expected, message) in cases {
            let state = PaidAddAvailability(link: link)
            XCTAssertEqual(state, expected)
            XCTAssertEqual(state.message, message)
            for sending in [false, true] {
                for current in [false, true] {
                    let tapAllowed = !sending && current
                    XCTAssertEqual(state.allows(.confirm, sending: sending, currentDraft: current), tapAllowed && state == .ready)
                    XCTAssertEqual(state.allows(.videoOnly, sending: sending, currentDraft: current), tapAllowed && state == .ready)
                    XCTAssertEqual(state.allows(.reconnect, sending: sending, currentDraft: current), tapAllowed && state == .offline)
                }
            }
        }
    }

    func testVoiceOverGetsConnectionChangesWithoutQuietRetryChatter() {
        XCTAssertEqual(PaidAddAvailability.connecting.announcement(after: .ready), "正在连接 Mac")
        XCTAssertEqual(PaidAddAvailability.offline.announcement(after: .connecting), "Mac 未连接")
        XCTAssertEqual(PaidAddAvailability.updateMac.announcement(after: .connecting), "请更新 Mac 上的月之门，再添加视频")
        XCTAssertEqual(PaidAddAvailability.updatePhone.announcement(after: .retrying), "请更新手机上的月之门")
        XCTAssertNil(PaidAddAvailability.retrying.announcement(after: .offline))
        XCTAssertNil(PaidAddAvailability.offline.announcement(after: .retrying))
        XCTAssertNil(PaidAddAvailability.offline.announcement(after: .offline))
        XCTAssertNil(PaidAddAvailability.ready.announcement(after: .connecting))
    }

    func testConnectionChangeRechecksTheOpenPageWithoutSubmitting() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/Views/AddLinkSheet.swift"), encoding: .utf8)
        XCTAssertFalse(source.contains(".onChange(of: model.addConnection) {\n            clearReceipts()"))
        XCTAssertTrue(source.contains(".onChange(of: paidContext) { connectionChanged() }"))
        XCTAssertTrue(source.contains(".task(id: paidContext)"))
        let check = try XCTUnwrap(source.range(of: "private func recheckPaid() async"))
        let end = try XCTUnwrap(source[check.upperBound...].range(of: "private enum Origin"))
        let recheck = source[check.upperBound..<end.lowerBound]
        XCTAssertTrue(recheck.contains("model.previewAdd(check.request, connection: check.connection)"))
        XCTAssertTrue(recheck.contains("paidSession?.complete(check, in: paidContext, preview: fresh)"))
        XCTAssertFalse(recheck.contains("model.add("))
        XCTAssertFalse(recheck.contains("submit("))
        XCTAssertFalse(recheck.contains("start("))
    }

    func testRealPaidViewRoutesOnlyExplicitCurrentDraftTaps() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = companion.appendingPathComponent("iOS/MoongateCompanion/Views/AddLinkSheet.swift")
        let source = try String(contentsOf: path, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func confirmStep("))
        let stop = try XCTUnwrap(source[start.upperBound...].range(of: "// MARK: Sending"))
        let surface = String(source[start.lowerBound..<stop.lowerBound])

        for action in ["confirm", "videoOnly", "reconnect"] {
            XCTAssertTrue(surface.contains("performPaidAction(.\(action), draftID: paid.id)"))
            XCTAssertTrue(surface.contains("availability.allows(.\(action)"))
        }
        XCTAssertTrue(surface.contains("guard paidAddAvailability.allows(action"))
        XCTAssertTrue(surface.contains("currentDraft: confirmation?.id == draftID"))
        XCTAssertTrue(surface.contains("case .reconnect: model.connect()"))
        XCTAssertTrue(surface.contains("case .confirm: start(.confirmPaid)"))
        XCTAssertTrue(surface.contains("case .videoOnly: start(.videoOnly)"))
        XCTAssertTrue(surface.contains(".accessibilityIdentifier(\"add.paid.connectionStatus\")"))
        XCTAssertTrue(surface.contains("UIAccessibility.post(notification: .announcement"))
        XCTAssertFalse(surface.contains("confirmation ="), "Changing connection must not replace the open preview.")
        XCTAssertFalse(surface.contains("omitted ="), "Changing connection must not reset step selection.")
        XCTAssertFalse(surface.contains(".task"), "The confirmation is not a task that submits on reconnect.")
        XCTAssertFalse(surface.contains("previewAdd("))
        XCTAssertFalse(surface.contains("submit("))
    }
}
