import XCTest
@testable import Moongate

final class BuildProvenanceTests: XCTestCase {
    func testParsesVersionBuildRevisionDirtyStateAndTimestamp() {
        let provenance = BuildProvenance(infoDictionary: [
            "CFBundleShortVersionString": "0.9.3",
            "CFBundleVersion": "9031",
            "MoongateBuildRevision": "385e14fecaa6ead9457e896e8ad52fb3c0cdc5c2",
            "MoongateBuildDirty": true,
            "MoongateBuildTimestamp": "2026-07-13T15:40:00Z",
        ])

        XCTAssertEqual(provenance.version, "0.9.3")
        XCTAssertEqual(provenance.build, "9031")
        XCTAssertEqual(provenance.shortRevision, "385e14feca")
        XCTAssertEqual(provenance.commitLabel, "385e14feca-dirty")
        XCTAssertEqual(provenance.displayLabel, "385e14feca-dirty")
        XCTAssertEqual(provenance.timestamp, "2026-07-13T15:40:00Z")
    }

    func testMissingBuildMetadataUsesExplicitUnknownValues() {
        let provenance = BuildProvenance(infoDictionary: [:])

        XCTAssertEqual(provenance.version, "0.0.0")
        XCTAssertEqual(provenance.build, "0")
        XCTAssertEqual(provenance.shortRevision, "unknown")
        XCTAssertEqual(provenance.commitLabel, "unknown")
        XCTAssertNil(provenance.displayLabel, "A build without a stamp shows nothing extra")
        XCTAssertNil(provenance.timestamp)
    }

    func testBuildScriptUsesStructuredProvenanceStamping() throws {
        let script = try String(contentsOf: packageRoot().appendingPathComponent("build.sh"))

        XCTAssertTrue(script.contains("stamp-build-provenance.sh"))
        XCTAssertTrue(script.contains("source-manifest.json"))
        XCTAssertTrue(script.contains("git -C \"$PROJ_DIR\" rev-parse --verify HEAD"))
        XCTAssertTrue(script.contains("git -C \"$PROJ_DIR\" status --porcelain"))
        XCTAssertTrue(script.contains("date -u"))
        XCTAssertFalse(script.contains("cat > \"$TMP_APP/Contents/Resources/source-manifest.json\""))
        let stampRange = try XCTUnwrap(script.range(of: "scripts/stamp-build-provenance.sh"))
        let signingRange = try XCTUnwrap(
            script.range(of: "codesign --force --sign \"$MOONGATE_SIGN_IDENTITY\" \"$TMP_APP\"")
        )
        XCTAssertLessThan(stampRange.lowerBound, signingRange.lowerBound, "The signature must cover the stamp")
        XCTAssertTrue(script.contains("APP_VERSION=\"${MOONGATE_VERSION:-0.8.2}\""))
        XCTAssertTrue(script.contains("APP_BUILD_NUMBER=\"${MOONGATE_BUILD_NUMBER:-8201}\""))
    }

    func testStampScriptWritesParseablePathFreeMetadataAndRejectsMalformedVersion() throws {
        let root = packageRoot()
        let script = root.appendingPathComponent("scripts/stamp-build-provenance.sh")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-build-provenance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let infoPlist = directory.appendingPathComponent("Info.plist")
        let manifest = directory.appendingPathComponent("source-manifest.json")
        let initialInfo: [String: Any] = [
            "CFBundleShortVersionString": "0.0.0",
            "CFBundleVersion": "0",
            "MoongateBuildRevision": "unknown",
            "MoongateBuildDirty": false,
            "MoongateBuildTimestamp": "1970-01-01T00:00:00Z",
        ]
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: initialInfo,
            format: .xml,
            options: 0
        )
        try plistData.write(to: infoPlist)

        let valid = try runStamp(
            script: script,
            infoPlist: infoPlist,
            manifest: manifest,
            version: "0.9.3",
            build: "9301"
        )
        XCTAssertEqual(valid.terminationStatus, 0, valid.stderr)

        let stampedInfo = try XCTUnwrap(
            try PropertyListSerialization.propertyList(
                from: Data(contentsOf: infoPlist),
                options: [],
                format: nil
            ) as? [String: Any]
        )
        XCTAssertEqual(stampedInfo["CFBundleShortVersionString"] as? String, "0.9.3")
        XCTAssertEqual(stampedInfo["CFBundleVersion"] as? String, "9301")
        XCTAssertEqual(stampedInfo["MoongateBuildDirty"] as? Bool, true)

        let manifestObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        )
        XCTAssertEqual(manifestObject["version"] as? String, "0.9.3")
        XCTAssertEqual(manifestObject["build"] as? String, "9301")
        let serialized = try XCTUnwrap(String(data: Data(contentsOf: manifest), encoding: .utf8))
        XCTAssertFalse(serialized.contains(root.path))
        XCTAssertFalse(serialized.contains(NSHomeDirectory()))

        let invalid = try runStamp(
            script: script,
            infoPlist: infoPlist,
            manifest: manifest,
            version: "0.9.3\"\nleak",
            build: "9301"
        )
        XCTAssertNotEqual(invalid.terminationStatus, 0)
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func runStamp(
        script: URL,
        infoPlist: URL,
        manifest: URL,
        version: String,
        build: String
    ) throws -> (terminationStatus: Int32, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [script.path, infoPlist.path, manifest.path]
        var environment = ProcessInfo.processInfo.environment
        environment["MOONGATE_VERSION"] = version
        environment["MOONGATE_BUILD_NUMBER"] = build
        environment["MOONGATE_BUILD_REVISION"] = "385e14fecaa6ead9457e896e8ad52fb3c0cdc5c2"
        environment["MOONGATE_BUILD_DIRTY"] = "true"
        environment["MOONGATE_BUILD_TIMESTAMP"] = "2026-07-13T15:40:00Z"
        process.environment = environment
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let stderrText = String(
            data: stderr.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        return (process.terminationStatus, stderrText)
    }
}
