import Foundation
@testable import MoongateRemoteHost
import XCTest

/// The probe cache keeps only the files the library still has.
final class MediaProbeTests: XCTestCase {
    func testSavingWithTheLibrarysFilesDropsTheRest() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = folder.appendingPathComponent("kept.mp4")
        let gone = folder.appendingPathComponent("gone.mp4")
        let probe = MediaProbe(directory: folder)
        _ = await probe.probe(kept, stamp: "1-1")
        _ = await probe.probe(gone, stamp: "1-1")
        await probe.save(keeping: [kept.path])
        let known = await probe.knownPaths
        XCTAssertEqual(known, [kept.path])

        // A fresh launch reads back only what was kept.
        let reopened = MediaProbe(directory: folder)
        await reopened.save(keeping: [kept.path, gone.path])
        let reread = await reopened.knownPaths
        XCTAssertEqual(reread, [kept.path])
    }
}

/// What the diagnostic log says a phone did.
final class RemoteAuditTests: XCTestCase {
    func testLinesNameThePhoneTheActionAndWhatWasPaid() {
        XCTAssertEqual(RemoteAudit.added(2, by: "abcdef0123456789", paid: [.translation, .glosses], service: "DeepSeek"),
                       "phone abcdef0123 added 2 links, paid: translation+glosses via DeepSeek")
        XCTAssertEqual(RemoteAudit.added(1, by: "abc", paid: [], service: nil), "phone abc added 1 link")
        XCTAssertEqual(RemoteAudit.control(.confirmPaid, task: "q-1", by: "abcdef0123456789", paid: [.cloudRecognition], service: "Groq"),
                       "phone abcdef0123 confirmPaid task q-1, paid: cloudRecognition via Groq")
    }
}
