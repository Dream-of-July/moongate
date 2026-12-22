import Foundation
import XCTest

final class TranslationPackWiringTests: XCTestCase {
    func testSettingsUsesTicketedPreparationRatherThanMarkingAnySuccessInstalled() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/Views/PhoneSettings.swift"), encoding: .utf8)
        XCTAssertFalse(root.contains("translated = true"),
                       "prepareTranslation may return while downloading, and an old task may finish after selection changes.")
        XCTAssertEqual(root.components(separatedBy: "session.prepareTranslation()").count - 1, 1)
        XCTAssertEqual(root.components(separatedBy: "translationPack.beginInstall(source: language)").count - 1, 1)
        XCTAssertTrue(root.contains(".onDisappear { cancelTranslationPack(ticket) }"), "A vanished progress row may release only its own request.")
        XCTAssertTrue(root.contains(".id(ticket.id)"), "Same-language retry needs a new view-bound session.")
        XCTAssertTrue(root.contains("translationPack.claim(ticket"), "Stale or duplicate closures may not prepare.")
        XCTAssertTrue(root.contains("translationPack.finishInstall(ticket"), "Completion cannot update a different request.")
        XCTAssertTrue(root.contains("LanguageAvailability().status(from:"), "Installation is reported from OS availability, not prompt return.")
        XCTAssertTrue(root.contains(".task(id: translationProbe) { [probe = translationProbe] in"),
                      "A→B→A needs a fresh probe even if SwiftUI coalesces both picker updates into A.")
        XCTAssertTrue(root.contains("defer { cancelTranslationPack(ticket) }"),
                      "A current cancelled task still releases its own progress row.")
        XCTAssertTrue(root.contains("translationRefresh = UUID()"), "Waiting needs an explicit read-only recheck.")
        XCTAssertTrue(root.contains("@unknown default: return .unknown"), "An unknown OS value is not known unsupported.")
        XCTAssertTrue(root.contains("private static var translationPackHistory = TranslationPackPreparationHistory()"),
                      "The history survives reopening Settings.")
        XCTAssertFalse(root.contains("translationPackHistory.fail(ticket)"), "A thrown error after OS handoff is not proof of no-start.")
        let preparation = try XCTUnwrap(root.range(of: "private func prepareTranslationPack("))
        let body = root[preparation.lowerBound...]
        let readiness = try XCTUnwrap(body.range(of: "let readiness = await translationAvailability"))
        let replace = try XCTUnwrap(body.range(of: "Self.translationPackHistory.start(ticket)"))
        XCTAssertLessThan(readiness.lowerBound, replace.lowerBound, "Every preparation must recheck OS readiness before recording a handoff.")
        let priorBranch = try XCTUnwrap(body.range(of: "if let prior {"))
        XCTAssertLessThan(readiness.lowerBound, priorBranch.lowerBound, "First-time preparation must use the same preflight as recovery.")
        let errorBranch = try XCTUnwrap(body.range(of: "} catch {"))
        let errorEnd = try XCTUnwrap(body[errorBranch.upperBound...].range(of: "private func close()"))
        let errorPath = body[errorBranch.upperBound..<errorEnd.lowerBound]
        XCTAssertEqual(errorPath.components(separatedBy: "await translationAvailability(for: source)").count - 1, 1)
        XCTAssertTrue(errorPath.contains("guard ownsTranslationPack(ticket), observed.confirmsOutcome else { return }"))
        XCTAssertFalse(errorPath.contains("session.prepareTranslation()"))
        let handoff = try XCTUnwrap(body.range(of: "session.prepareTranslation()"))
        XCTAssertLessThan(replace.lowerBound, handoff.lowerBound, "Remember the native handoff before awaiting it.")
        XCTAssertTrue(root.contains(".confirmationDialog(\"重新准备翻译包？\""), "Known pending requests can be repeated only through an explicit recovery confirmation.")
    }
}
