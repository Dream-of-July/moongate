import XCTest
@testable import MoongateCore

/// Every test writes into its own temporary folder; the real support folder is never touched.
final class DiagnosticLogTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiagnosticLogTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    private func makeLog(maxBytes: Int = DiagnosticLog.defaultMaxBytes, keptFiles: Int = DiagnosticLog.defaultKeptFiles) -> DiagnosticLog {
        DiagnosticLog(
            directory: directory,
            maxBytes: maxBytes,
            keptFiles: keptFiles,
            redactor: DiagnosticRedactor(homeDirectory: "/Users/tester"),
            now: { Date(timeIntervalSince1970: 1_765_000_000) }
        )
    }

    private func contents(_ name: String = DiagnosticLog.fileName) throws -> String {
        try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testWritesRedactedLinesWithLevelAndCategory() throws {
        let log = makeLog()
        log.error(
            "yt-dlp exited 1\nCookie: SESSDATA=abc\nERROR: cannot write /Users/tester/Movies/a.mp4",
            category: "download"
        )
        log.info("done", category: "queue")
        log.flush()
        XCTAssertEqual(try contents(), """
        2025-12-06T05:46:40.000Z [error] [download] yt-dlp exited 1
          Cookie: [redacted]
          ERROR: cannot write a.mp4
        2025-12-06T05:46:40.000Z [info] [queue] done

        """)
    }

    func testFileIsPrivateToTheUser() throws {
        let log = makeLog()
        log.info("hello", category: "test")
        log.flush()
        XCTAssertEqual(try permissions(directory.appendingPathComponent(DiagnosticLog.fileName)), 0o600)
        XCTAssertEqual(try permissions(directory), 0o700)
    }

    func testExistingWiderFileIsNarrowed() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(DiagnosticLog.fileName)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data("old\n".utf8),
                                                     attributes: [.posixPermissions: 0o644]))
        let log = makeLog()
        log.info("new", category: "test")
        log.flush()
        XCTAssertEqual(try permissions(url), 0o600)
        XCTAssertTrue(try contents().hasPrefix("old\n"), "appends, never truncates")
    }

    func testRotatesAtTheLimitAndKeepsThreeFiles() throws {
        let log = makeLog(maxBytes: 200, keptFiles: 3)
        let line = String(repeating: "x", count: 60) // about 110 bytes with the prefix
        for index in 0..<8 {
            log.info("\(index) \(line)", category: "t")
        }
        log.flush()
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(names, ["moongate.1.log", "moongate.2.log", "moongate.log"])
        for name in names {
            let size = try XCTUnwrap(
                FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)[.size] as? NSNumber
            ).intValue
            XCTAssertLessThanOrEqual(size, 200, name)
            XCTAssertEqual(try permissions(directory.appendingPathComponent(name)), 0o600, name)
        }
        XCTAssertTrue(try contents().contains("] 7 "))
        XCTAssertTrue(try contents("moongate.1.log").contains("] 5 "))
        XCTAssertTrue(try contents("moongate.2.log").contains("] 3 "))
        XCTAssertFalse(try [contents(), contents("moongate.1.log"), contents("moongate.2.log")]
            .joined().contains("] 0 "), "the oldest file is dropped")
    }

    func testWithoutADirectoryNothingIsWrittenUntilEnabled() throws {
        let log = DiagnosticLog(redactor: DiagnosticRedactor(homeDirectory: "/Users/tester"))
        log.info("system log only", category: "test")
        log.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        log.enableFileLogging(in: directory)
        log.info("now in the file", category: "test")
        log.flush()
        let text = try contents()
        XCTAssertTrue(text.contains("now in the file"))
        XCTAssertFalse(text.contains("system log only"))
    }
}
