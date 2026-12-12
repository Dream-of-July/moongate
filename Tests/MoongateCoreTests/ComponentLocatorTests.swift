import XCTest
@testable import MoongateCore

#if os(macOS)
final class ComponentLocatorTests: XCTestCase {
    private let managed = "/Support/月之门/components/bin"

    private func locator(
        _ env: [String: String] = [:],
        managed: String? = "/Support/月之门/components/bin",
        executables: Set<String>
    ) -> ComponentLocator {
        ComponentLocator(environment: env, managedBinDirectory: managed, isExecutable: { executables.contains($0) })
    }

    // MARK: Order

    func testEnvOverrideWinsOverManagedCopyHomebrewAndPath() {
        // Lead's decision, same as the Windows BinaryLocator: an explicit override always wins.
        let loc = locator(
            ["MOONGATE_YTDLP_PATH": "/custom/yt-dlp", "PATH": "/somewhere/bin"],
            executables: ["\(managed)/yt-dlp", "/custom/yt-dlp", "/opt/homebrew/bin/yt-dlp", "/somewhere/bin/yt-dlp"]
        )
        XCTAssertEqual(loc.locate(.ytDlp), .init(path: "/custom/yt-dlp", source: .environmentOverride))
        XCTAssertEqual(Array(loc.candidates(for: .ytDlp).prefix(2)), [
            .init(path: "/custom/yt-dlp", source: .environmentOverride),
            .init(path: "\(managed)/yt-dlp", source: .appManaged),
        ])
    }

    func testEnvOverrideComesBeforeManagedCopyForEveryTool() {
        let env = [
            "MOONGATE_YTDLP_PATH": "/o/yt-dlp", "MOONGATE_DENO_PATH": "/o/deno",
            "MOONGATE_FFMPEG_PATH": "/o/ffmpeg", "MOONGATE_FFPROBE_PATH": "/o/ffprobe",
            "MOONGATE_BURN_FFMPEG_PATH": "/o/burn-ffmpeg",
        ]
        let loc = locator(env, executables: [])
        for tool in [ComponentLocator.Tool.ytDlp, .deno, .ffmpeg, .ffprobe, .ffmpegPreferringFull, .subtitleRendererFFmpeg] {
            let sources = loc.candidates(for: tool).prefix(2).map(\.source)
            XCTAssertEqual(sources, [.environmentOverride, .appManaged], tool.name)
        }
    }

    func testManagedCopyWinsOverHomebrewAndPathWithoutOverride() {
        let found = locator(
            ["PATH": "/somewhere/bin"],
            executables: ["\(managed)/yt-dlp", "/opt/homebrew/bin/yt-dlp", "/somewhere/bin/yt-dlp"]
        ).locate(.ytDlp)
        XCTAssertEqual(found, .init(path: "\(managed)/yt-dlp", source: .appManaged))
    }

    func testNonExecutableEnvOverrideFallsThroughToManagedCopy() {
        let found = locator(
            ["MOONGATE_YTDLP_PATH": "/custom/missing"],
            executables: ["\(managed)/yt-dlp", "/opt/homebrew/bin/yt-dlp"]
        ).locate(.ytDlp)
        XCTAssertEqual(found, .init(path: "\(managed)/yt-dlp", source: .appManaged))
    }

    func testEnvOverrideBeatsHomebrewWhenNoManagedCopy() {
        let found = locator(
            ["MOONGATE_YTDLP_PATH": "/custom/yt-dlp"],
            executables: ["/custom/yt-dlp", "/opt/homebrew/bin/yt-dlp"]
        ).locate(.ytDlp)
        XCTAssertEqual(found, .init(path: "/custom/yt-dlp", source: .environmentOverride))
    }

    func testNonExecutableEnvOverrideFallsThroughToHomebrew() {
        let found = locator(
            ["MOONGATE_YTDLP_PATH": "/custom/missing"],
            executables: ["/usr/local/bin/yt-dlp"]
        ).locate(.ytDlp)
        XCTAssertEqual(found, .init(path: "/usr/local/bin/yt-dlp", source: .homebrew))
    }

    func testHomebrewOrderThenSystemThenPath() {
        let loc = locator(
            ["HOMEBREW_PREFIX": "/Users/x/brew", "PATH": "/a/bin:/b/bin"],
            managed: nil,
            executables: []
        )
        XCTAssertEqual(loc.candidates(for: .ytDlp).map(\.path), [
            "/Users/x/brew/bin/yt-dlp",
            "/opt/homebrew/bin/yt-dlp",
            "/usr/local/bin/yt-dlp",
            "/usr/bin/yt-dlp",
            "/a/bin/yt-dlp",
            "/b/bin/yt-dlp",
        ])
        XCTAssertEqual(loc.candidates(for: .ytDlp).map(\.source), [.homebrew, .homebrew, .homebrew, .system, .path, .path])
    }

    func testPathEntryInsideHomebrewIsNotDuplicated() {
        let paths = locator(["PATH": "/opt/homebrew/bin:/x"], managed: nil, executables: [])
            .candidates(for: .deno).map(\.path)
        XCTAssertEqual(paths.filter { $0 == "/opt/homebrew/bin/deno" }.count, 1)
    }

    func testFindsYtDlpOnlyOnPath() {
        let found = locator(["PATH": "/Users/x/.local/bin"], executables: ["/Users/x/.local/bin/yt-dlp"]).locate(.ytDlp)
        XCTAssertEqual(found?.source, .path)
    }

    // MARK: ffmpeg-full

    func testFFmpegForDownloadsFindsAnFFmpegFullOnlyInstall() {
        let found = locator(executables: ["/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg"]).locate(.ffmpeg)
        XCTAssertEqual(found?.path, "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg")
        XCTAssertEqual(found?.directory, "/opt/homebrew/opt/ffmpeg-full/bin")
        XCTAssertEqual(found?.source, .homebrew)
    }

    func testFFmpegForDownloadsStillPrefersPlainHomebrewFFmpeg() {
        // Existing Homebrew-only Macs keep the binary they used before.
        let found = locator(executables: [
            "/opt/homebrew/bin/ffmpeg", "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg",
        ]).locate(.ffmpeg)
        XCTAssertEqual(found?.path, "/opt/homebrew/bin/ffmpeg")
    }

    func testSubtitleFFmpegPrefersFFmpegFull() {
        let found = locator(executables: [
            "/opt/homebrew/bin/ffmpeg", "/usr/local/opt/ffmpeg-full/bin/ffmpeg",
        ]).locate(.ffmpegPreferringFull)
        XCTAssertEqual(found?.path, "/usr/local/opt/ffmpeg-full/bin/ffmpeg")
    }

    func testFFprobeFindsFFmpegFullKeg() {
        let found = locator(
            ["HOMEBREW_PREFIX": "/Users/x/brew"],
            executables: ["/Users/x/brew/opt/ffmpeg-full/bin/ffprobe"]
        ).locate(.ffprobe)
        XCTAssertEqual(found?.path, "/Users/x/brew/opt/ffmpeg-full/bin/ffprobe")
    }

    func testAcceptFilterSkipsCandidates() {
        // Burner keeps its libass requirement by filtering candidates.
        let found = locator(executables: [
            "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg",
        ]).locate(.subtitleRendererFFmpeg, where: { !$0.contains("ffmpeg-full") })
        XCTAssertEqual(found?.path, "/opt/homebrew/bin/ffmpeg")
    }

    // MARK: Env overrides

    func testEachToolKeepsItsEnvVar() {
        XCTAssertEqual(ComponentLocator.Tool.ytDlp.environmentVariable, "MOONGATE_YTDLP_PATH")
        XCTAssertEqual(ComponentLocator.Tool.deno.environmentVariable, "MOONGATE_DENO_PATH")
        XCTAssertEqual(ComponentLocator.Tool.ffmpeg.environmentVariable, "MOONGATE_FFMPEG_PATH")
        XCTAssertEqual(ComponentLocator.Tool.ffprobe.environmentVariable, "MOONGATE_FFPROBE_PATH")
        XCTAssertEqual(ComponentLocator.Tool.ffmpegPreferringFull.environmentVariable, "MOONGATE_FFMPEG_PATH")
        XCTAssertEqual(ComponentLocator.Tool.subtitleRendererFFmpeg.environmentVariable, "MOONGATE_BURN_FFMPEG_PATH")
    }

    func testDenoEnvOverride() {
        let found = locator(
            ["MOONGATE_DENO_PATH": "/tools/deno"],
            executables: ["/tools/deno", "/opt/homebrew/bin/deno"]
        ).locate(.deno)
        XCTAssertEqual(found, .init(path: "/tools/deno", source: .environmentOverride))
    }

    func testDenoOverrideWithAnotherFileNameIsIgnored() {
        // yt-dlp looks deno up by name, so /tools/deno-2.1 could never reach it.
        let found = locator(
            ["MOONGATE_DENO_PATH": "/tools/deno-2.1"],
            executables: ["/tools/deno-2.1", "/opt/homebrew/bin/deno"]
        ).locate(.deno)
        XCTAssertEqual(found, .init(path: "/opt/homebrew/bin/deno", source: .homebrew))
    }

    func testFFmpegEnvOverrideBeatsFFmpegFull() {
        let found = locator(
            ["MOONGATE_FFMPEG_PATH": "/tools/ffmpeg"],
            executables: ["/tools/ffmpeg", "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg"]
        ).locate(.ffmpegPreferringFull)
        XCTAssertEqual(found?.path, "/tools/ffmpeg")
    }

    // MARK: Ignore Homebrew

    func testIgnoreHomebrewSkipsHomebrewUsrLocalAndHomebrewPathEntries() {
        let loc = locator(
            [
                "MOONGATE_IGNORE_HOMEBREW": "1",
                "HOMEBREW_PREFIX": "/Users/x/brew",
                "PATH": "/opt/homebrew/bin:/usr/local/bin:/Users/x/brew/bin:/usr/bin:/bin",
            ],
            executables: ["/opt/homebrew/bin/deno", "/usr/local/bin/deno", "/Users/x/brew/bin/deno"]
        )
        XCTAssertTrue(loc.ignoresHomebrew)
        XCTAssertNil(loc.locate(.deno))
        let paths = loc.candidates(for: .ffmpeg).map(\.path)
        XCTAssertFalse(paths.contains { $0.hasPrefix("/opt/homebrew") || $0.hasPrefix("/usr/local") || $0.hasPrefix("/Users/x/brew") })
        XCTAssertEqual(paths, ["\(managed)/ffmpeg", "/usr/bin/ffmpeg", "/bin/ffmpeg"])
    }

    func testIgnoreHomebrewStillFindsManagedCopy() {
        let found = locator(
            ["MOONGATE_IGNORE_HOMEBREW": "1"],
            executables: ["\(managed)/deno", "/opt/homebrew/bin/deno"]
        ).locate(.deno)
        XCTAssertEqual(found?.source, .appManaged)
    }

    func testIgnoreSwitchNeedsATruthyValue() {
        XCTAssertFalse(locator(["MOONGATE_IGNORE_HOMEBREW": "0"], executables: []).ignoresHomebrew)
        XCTAssertFalse(locator(["MOONGATE_IGNORE_HOMEBREW": ""], executables: []).ignoresHomebrew)
        XCTAssertTrue(locator(["MOONGATE_IGNORE_HOMEBREW": "true"], executables: []).ignoresHomebrew)
    }

    func testLocateExternalSkipsManagedCopy() {
        let found = locator(executables: ["\(managed)/yt-dlp", "/opt/homebrew/bin/yt-dlp"]).locateExternal(.ytDlp)
        XCTAssertEqual(found?.path, "/opt/homebrew/bin/yt-dlp")
    }

    // MARK: Subprocess PATH

    func testSubprocessPathPutsManagedBinFirstThenHomebrew() {
        let loc = locator(["PATH": "/usr/bin:/bin"], executables: [])
        XCTAssertEqual(loc.subprocessPath(), "\(managed):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    }

    func testSubprocessPathKeepsExistingHomebrewPositions() {
        // Historical behaviour: Homebrew dirs already in PATH stay where they are.
        let loc = locator(["PATH": "/usr/bin:/opt/homebrew/bin:/usr/local/bin"], managed: nil, executables: [])
        XCTAssertEqual(loc.subprocessPath(), "/usr/bin:/opt/homebrew/bin:/usr/local/bin")
    }

    func testSubprocessPathDropsHomebrewWhenIgnored() {
        let loc = locator(
            ["PATH": "/opt/homebrew/bin:/usr/bin:/bin", "MOONGATE_IGNORE_HOMEBREW": "1"],
            executables: []
        )
        XCTAssertEqual(loc.subprocessPath(), "\(managed):/usr/bin:/bin")
    }

    func testEngineSubprocessEnvironmentUsesLocatorPath() {
        let loc = locator(["PATH": "/usr/bin", "OTHER": "kept"], executables: [])
        let env = YtDlpEngine.subprocessEnvironment(locator: loc)
        XCTAssertEqual(env["PATH"], "\(managed):/opt/homebrew/bin:/usr/local/bin:/usr/bin")
        XCTAssertEqual(env["OTHER"], "kept")
    }

    func testSubprocessPathPutsOverriddenDenoDirectoryFirst() {
        let loc = locator(
            ["PATH": "/usr/bin:/bin", "MOONGATE_DENO_PATH": "/tools/deno-2/deno"],
            executables: ["/tools/deno-2/deno", "\(managed)/deno", "\(managed)/yt-dlp"]
        )
        XCTAssertEqual(loc.subprocessPath(), "/tools/deno-2:\(managed):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    }

    func testSubprocessPathPutsHomebrewDenoDirectoryFirst() {
        // deno only in /usr/local/bin: it must beat anything named deno in the other dirs.
        let loc = locator(["PATH": "/usr/bin:/bin"], executables: ["/usr/local/bin/deno"])
        XCTAssertEqual(loc.subprocessPath(), "/usr/local/bin:\(managed):/opt/homebrew/bin:/usr/bin:/bin")
    }

    func testSubprocessPathPutsPathDenoDirectoryFirst() {
        let loc = locator(
            ["PATH": "/usr/bin:/Users/x/.deno/bin", "MOONGATE_IGNORE_HOMEBREW": "1"],
            executables: ["/Users/x/.deno/bin/deno"]
        )
        XCTAssertEqual(loc.subprocessPath(), "/Users/x/.deno/bin:\(managed):/usr/bin")
    }

    func testSubprocessPathWithManagedDenoKeepsManagedBinFirst() {
        let loc = locator(["PATH": "/usr/bin:/bin"], executables: ["\(managed)/deno", "/opt/homebrew/bin/deno"])
        XCTAssertEqual(loc.subprocessPath(), "\(managed):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    }

    func testSubprocessPathIgnoringHomebrewNeverAddsHomebrewDeno() {
        let loc = locator(
            ["PATH": "/opt/homebrew/bin:/usr/bin", "MOONGATE_IGNORE_HOMEBREW": "1"],
            executables: ["/opt/homebrew/bin/deno"]
        )
        XCTAssertEqual(loc.subprocessPath(), "\(managed):/usr/bin")
    }

    // MARK: Setup check agrees with the engine

    func testDenoOverrideReachesYtDlpThroughEngineEnvironment() {
        let loc = locator(
            ["PATH": "/usr/bin", "MOONGATE_DENO_PATH": "/tools/deno"],
            executables: ["/tools/deno", "\(managed)/deno"]
        )
        let env = YtDlpEngine.subprocessEnvironment(locator: loc)
        let firstDir = env["PATH"]?.split(separator: ":").first.map(String.init)
        XCTAssertEqual(firstDir, "/tools")
        // The setup check reports the same deno that yt-dlp will find first on PATH.
        XCTAssertEqual(DependencySetup.find("deno", locator: loc), "/tools/deno")
        XCTAssertEqual(firstDir.map { $0 + "/deno" }, DependencySetup.find("deno", locator: loc))
    }


    func testSetupCheckUsesTheSameLocator() {
        let loc = locator(
            ["PATH": "/Users/x/.local/bin"],
            executables: ["/Users/x/.local/bin/yt-dlp", "\(managed)/deno"]
        )
        XCTAssertEqual(DependencySetup.find("yt-dlp", locator: loc), "/Users/x/.local/bin/yt-dlp")
        XCTAssertEqual(DependencySetup.find("deno", locator: loc), "\(managed)/deno")
        XCTAssertEqual(DependencySetup.find("yt-dlp", locator: loc), loc.locate(.ytDlp)?.path)
    }

    // MARK: Local recognition runtime

    func testLocalRecognitionRuntimePlacesKeepTheirOrder() {
        let loc = locator(["PATH": "/somewhere/bin"], executables: [])
        let urls = loc.localRecognitionRuntimeSearchURLs(
            runtimeDirectory: URL(fileURLWithPath: "/Support/asr/runtime", isDirectory: true),
            configuredPath: "  /chosen/whisper-cli\n",
            bundledRuntimeDirectory: URL(fileURLWithPath: "/App/Resources/asr/runtime", isDirectory: true)
        )
        XCTAssertEqual(urls.map(\.path), [
            "/Support/asr/runtime",
            "/Support/asr/runtime/bin",
            "/chosen/whisper-cli",
            "/App/Resources/asr/runtime",
            "/App/Resources/asr/runtime/bin",
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
        ])
        // Folders are searched for the executable; the rest are the executable itself.
        XCTAssertEqual(urls.map(\.hasDirectoryPath), [true, true, false, true, true, false, false])
    }

    func testLocalRecognitionRuntimePlacesWithoutSavedPathOrBundle() {
        // An app opened from Finder: no PATH worth the name, yet Homebrew is still looked at.
        let loc = locator([:], executables: [])
        let urls = loc.localRecognitionRuntimeSearchURLs(
            runtimeDirectory: URL(fileURLWithPath: "/Support/asr/runtime", isDirectory: true),
            configuredPath: " ",
            bundledRuntimeDirectory: nil
        )
        XCTAssertEqual(urls.map(\.path), [
            "/Support/asr/runtime",
            "/Support/asr/runtime/bin",
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
        ])
    }

    func testLocalRecognitionRuntimeIsFoundInTheFirstPlaceThatHasIt() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("moongate-runtime-places-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let runtimeDirectory = root.appendingPathComponent("runtime", isDirectory: true)
        let bundled = root.appendingPathComponent("bundle", isDirectory: true)
        let onPath = root.appendingPathComponent("path", isDirectory: true)
        func install(in directory: URL) throws -> URL {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("whisper-cli")
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let chosen = try install(in: root.appendingPathComponent("chosen", isDirectory: true))
        let inBundle = try install(in: bundled.appendingPathComponent("bin", isDirectory: true))
        let inPath = try install(in: onPath)
        let loc = ComponentLocator(
            environment: ["PATH": onPath.path],
            managedBinDirectory: nil,
            isExecutable: { fm.isExecutableFile(atPath: $0) }
        )
        func located(configuredPath: String, bundle: URL?) -> String? {
            loc.locateLocalRecognitionRuntime(
                runtimeDirectory: runtimeDirectory,
                configuredPath: configuredPath,
                bundledRuntimeDirectory: bundle
            )?.executableURL.standardizedFileURL.path
        }

        // The saved path comes before the bundle, the bundle before PATH.
        XCTAssertEqual(located(configuredPath: chosen.path, bundle: bundled), chosen.standardizedFileURL.path)
        XCTAssertEqual(located(configuredPath: "", bundle: bundled), inBundle.standardizedFileURL.path)
        // Skipped when a real Homebrew whisper-cli on this Mac would come before PATH.
        if !ComponentLocator.standardHomebrewPrefixes.contains(where: {
            fm.isExecutableFile(atPath: "\($0)/bin/whisper-cli")
        }) {
            XCTAssertEqual(located(configuredPath: "", bundle: nil), inPath.standardizedFileURL.path)
        }
        // The app's own folder wins over everything else.
        let own = try install(in: runtimeDirectory)
        XCTAssertEqual(located(configuredPath: chosen.path, bundle: bundled), own.standardizedFileURL.path)
    }
}
#endif
