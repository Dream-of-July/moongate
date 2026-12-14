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
        let stripRange = try XCTUnwrap(
            script.range(of: "/usr/bin/strip -S \"$TMP_APP/Contents/MacOS/Moongate\""),
            "The shipped binary must not carry the build machine's source paths"
        )
        XCTAssertLessThan(stripRange.lowerBound, signingRange.lowerBound, "Stripping after signing breaks the signature")
        XCTAssertTrue(script.contains("APP_VERSION=\"${MOONGATE_VERSION:-$(<\"$PROJ_DIR/VERSION\")}\""))
        XCTAssertTrue(script.contains("APP_BUILD_NUMBER=\"${MOONGATE_BUILD_NUMBER:-$(<\"$PROJ_DIR/BUILD_NUMBER\")}\""))
    }

    /// The release scripts, run as zsh, resolve their version and build number to what the
    /// VERSION and BUILD_NUMBER files say, and an environment override still wins.
    func testReleaseScriptsResolveVersionFromTheVersionFiles() throws {
        let root = packageRoot()
        let version = try String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = try String(contentsOf: root.appendingPathComponent("BUILD_NUMBER"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertNotNil(version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9]+)*$"#, options: .regularExpression))
        XCTAssertNotNil(build.range(of: #"^[0-9]+$"#, options: .regularExpression))

        let expectations: [(script: String, variables: [String: String])] = [
            ("build.sh", ["APP_VERSION": version, "APP_BUILD_NUMBER": build]),
            ("make-sparkle-zip.sh", ["VERSION": version, "BUILD_NUMBER": build]),
            ("make-appcast.sh", ["VERSION": version, "BUILD_NUMBER": build]),
            ("make-dmg.sh", ["VERSION": version]),
            ("build-windows.sh", ["VERSION": version]),
            ("tools/release_candidate/run-preflight.sh", ["RC_VERSION": version]),
        ]
        for (scriptPath, variables) in expectations {
            let text = try String(contentsOf: root.appendingPathComponent(scriptPath), encoding: .utf8)
            let assignments = text.split(separator: "\n").filter { line in
                variables.keys.contains { line.hasPrefix("\($0)=") }
            }
            XCTAssertEqual(assignments.count, variables.count, "\(scriptPath) should assign each version variable once")
            let printed = variables.keys.sorted().map { "print -r -- \"\($0)=$\($0)\"" }
            let program = (["PROJ_DIR=\"$1\""] + assignments.map(String.init) + printed).joined(separator: "\n")

            let resolved = try runZsh(program, root: root, environment: [:])
            for (name, expected) in variables {
                XCTAssertTrue(resolved.contains("\(name)=\(expected)\n"), "\(scriptPath): \(name) resolved to\n\(resolved)")
            }
            let overridden = try runZsh(
                program,
                root: root,
                environment: ["MOONGATE_VERSION": "9.9.9", "MOONGATE_RC_VERSION": "9.9.9", "MOONGATE_BUILD_NUMBER": "99999"]
            )
            for name in variables.keys {
                let expected = name.hasSuffix("BUILD_NUMBER") ? "99999" : "9.9.9"
                XCTAssertTrue(overridden.contains("\(name)=\(expected)\n"), "\(scriptPath): \(name) ignored the override")
            }
        }
    }

    /// No release script, installer or workflow may carry its own copy of the version again.
    func testNoReleaseFileHardCodesASecondVersionCopy() throws {
        let root = packageRoot()
        let version = try String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = try String(contentsOf: root.appendingPathComponent("BUILD_NUMBER"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let files = [
            "build.sh", "build-windows.sh", "make-dmg.sh", "make-sparkle-zip.sh", "make-appcast.sh",
            "tools/release_candidate/run-preflight.sh", "windows/installer/installer.nsi",
            ".github/workflows/windows-release.yml", "scripts/stamp-build-provenance.sh",
        ]
        for file in files {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            XCTAssertNil(
                text.range(of: #"MOONGATE_[A-Z_]*(VERSION|BUILD_NUMBER):-[0-9]"#, options: .regularExpression),
                "\(file) hard-codes a version default"
            )
            XCTAssertFalse(text.contains(version), "\(file) contains a literal copy of \(version)")
            XCTAssertNil(
                text.range(of: "(?<![0-9])\(build)(?![0-9])", options: .regularExpression),
                "\(file) contains a literal copy of build \(build)"
            )
        }
        let workflow = try String(
            contentsOf: root.appendingPathComponent(".github/workflows/windows-release.yml"),
            encoding: .utf8
        )
        XCTAssertFalse(workflow.contains("default:"), "The release workflow must not default to a version")
        XCTAssertTrue(workflow.contains("(Get-Content -Raw VERSION).Trim()"))
    }

    private func runZsh(_ program: String, root: URL, environment: [String: String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", program, "zsh", root.path]
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("MOONGATE_") }
        env.merge(environment) { _, new in new }
        process.environment = env
        let stdout = Pipe()
        process.standardOutput = stdout
        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(data: data, encoding: .utf8) ?? ""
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
