import XCTest
import MoongateMobileCore
@testable import Moongate
@testable import MoongateCore

/// "Export Diagnostics…" must be useful and leak nothing: no credential value,
/// no cookie content, no home path, no account in a service address.
final class DiagnosticsExportTests: XCTestCase {
    private let home = NSHomeDirectory()
    private let translationToken = "fake-translation-token-Q7w3e9"
    private let cloudToken = "fake-cloud-token-Z1x2c3v4"

    private func input() -> DiagnosticsReport.Input {
        var settings = AppSettings()
        settings.translationAuthToken = translationToken
        settings.cloudASRAuthToken = cloudToken
        settings.translationBaseURL = "https://alice:hunter22@api.example.com:8443/v1/chat?key=abc123"
        settings.cloudASRBaseURL = "not a url"
        settings.aiBaseURL = ""
        settings.translationModel = "gpt-test"
        settings.localASRRuntimePath = "\(home)/Library/Application Support/x/bin/whisper-cli"
        settings.localASRModelPath = "\(home)/Models/ggml-large-v3.bin"
        settings.localASRModelID = "large-v3"
        return DiagnosticsReport.Input(
            provenance: BuildProvenance(infoDictionary: [
                "CFBundleShortVersionString": "0.8.2",
                "CFBundleVersion": "82",
                "MoongateBuildRevision": "3d57cf9aabbccdd",
                "MoongateBuildTimestamp": "2026-12-12T05:00:00Z",
            ]),
            operatingSystem: "Version 26.1 (Build 25B78)",
            architecture: "arm64",
            freeSpaceInDownloads: 12_300_000_000,
            components: [
                ManagedComponentStatus(
                    component: .ytDlp,
                    availability: .managed(version: "2026.12.06", path: "\(home)/Library/Application Support/x/components/bin/yt-dlp"),
                    previousVersion: "2026.11.20",
                    lastCheckedAt: nil
                ),
                ManagedComponentStatus(
                    component: .deno,
                    availability: .external(path: "/opt/homebrew/bin/deno", source: .homebrew),
                    previousVersion: nil,
                    lastCheckedAt: nil
                ),
            ],
            ffmpeg: ComponentLocator.Location(path: "/opt/homebrew/bin/ffmpeg", source: .homebrew),
            subtitleRendererAvailable: false,
            settings: settings,
            cookieSiteKeys: ["youtube", "site-videos.example.org", "bilibili"],
            logLines: [
                "2026-12-12T05:01:00.000Z [error] [failures] yt-dlp failed: kind=network stage=download",
                "  Cookie: SESSDATA=fake-sess-value; bili_jct=fake-jct",
                "  token in a log line \(translationToken)",
                "  --cookies \(home)/Library/Application Support/x/cookies/youtube.txt",
            ],
            failures: [
                MoongateCore.Failure(
                    kind: .loginRequired, stage: .analyze, site: "youtube.com", loginVariant: .signIn,
                    detail: "ERROR: Sign in to confirm you're not a bot",
                    occurredAt: Date(timeIntervalSince1970: 1_800_000_000)
                ),
                MoongateCore.Failure(
                    kind: .componentMissing, stage: .download, component: .ffmpeg,
                    detail: "ffmpeg is not installed",
                    occurredAt: Date(timeIntervalSince1970: 1_800_000_100)
                ),
            ],
            generatedAt: Date(timeIntervalSince1970: 1_800_000_200)
        )
    }

    private func report(_ input: DiagnosticsReport.Input, language: ResolvedLanguage = .zhHans) -> String {
        let saved = CoreL10n.language
        defer { CoreL10n.setLanguage(saved) }
        CoreL10n.setLanguage(language)
        let secrets = input.settings.credentialValues
        return DiagnosticsReport.text(
            for: input,
            redactor: DiagnosticRedactor(homeDirectory: home, knownSecrets: secrets)
        )
    }

    func testNoSecretValueHomePathOrAccountSurvives() {
        let text = report(input())
        for secret in [
            translationToken, cloudToken, "hunter22", "alice", "abc123", "fake-sess-value", "fake-jct", home,
            "/Users/",
        ] {
            XCTAssertFalse(text.contains(secret), "\(secret) leaked:\n\(text)")
        }
    }

    func testTheReportSaysWhatHelps() {
        let text = report(input())
        let expected = [
            "Version: 0.8.2 (build 82)",
            "Commit: 3d57cf9aab",
            "macOS: Version 26.1 (Build 25B78)",
            "Architecture: arm64",
            "yt-dlp: app-managed, version 2026.12.06 (yt-dlp)",
            "previous version kept: 2026.11.20",
            "deno: Homebrew (deno)",
            "ffmpeg: Homebrew (ffmpeg)",
            "ffmpeg able to burn subtitles: not found",
            "Translation model: gpt-test",
            "Translation service: https://api.example.com",
            "Cloud recognition service: (custom)",
            "AI service: (default)",
            "Local recognition model: large-v3",
            "Local recognition runtime file: whisper-cli",
            "Local recognition model file: ggml-large-v3.bin",
            "Lyrics reference: on",
            "Translation service credential: 已设置",
            "AI service credential: 未设置",
            "Cloud recognition credential: 已设置",
            "bilibili, videos.example.org, youtube",
            "analyze loginRequired site=youtube.com login=signIn — Sign in to confirm you're not a bot",
            "download componentMissing component=ffmpeg — ffmpeg is not installed",
            "yt-dlp failed: kind=network stage=download",
            "Cookie: [redacted]",
        ]
        for line in expected {
            XCTAssertTrue(text.contains(line), "missing \(line):\n\(text)")
        }
    }

    /// The app repairs a damaged components record itself, so Settings says nothing about
    /// it; the diagnostics do, and only when there is something to say.
    func testADamagedComponentsRecordIsInTheReport() {
        let line = "Components record: "
        XCTAssertFalse(report(input()).contains(line))
        var damaged = input()
        damaged.components = [ManagedComponentStatus(
            component: .ytDlp, availability: .missing, previousVersion: nil, lastCheckedAt: nil,
            manifestUnreadable: true
        )]
        XCTAssertTrue(report(damaged, language: .en).contains(
            line + LocalizedStrings.string(L.Components.manifestUnreadable, language: .en)
        ))
    }

    func testCredentialStatusIsLocalized() {
        let english = report(input(), language: .en)
        XCTAssertTrue(english.contains("Translation service credential: set"))
        XCTAssertTrue(english.contains("AI service credential: not set"))
        let traditional = report(input(), language: .zhHant)
        XCTAssertTrue(traditional.contains("Translation service credential: 已設定"))
        XCTAssertTrue(traditional.contains("AI service credential: 未設定"))
    }

    func testAHeldSecretIsMaskedWhereverItAppears() {
        var leaking = input()
        // A token pasted into a field that the report prints.
        leaking.settings.translationModel = translationToken
        leaking.settings.localASRModelID = cloudToken
        let text = report(leaking)
        XCTAssertFalse(text.contains(translationToken))
        XCTAssertFalse(text.contains(cloudToken))
        XCTAssertTrue(text.contains("Translation model: [redacted]"))
    }

    func testEmptyInputsSayNone() {
        var empty = input()
        empty.components = []
        empty.ffmpeg = nil
        empty.cookieSiteKeys = []
        empty.logLines = []
        empty.failures = []
        empty.freeSpaceInDownloads = nil
        let text = report(empty)
        XCTAssertTrue(text.contains("ffmpeg: missing"))
        XCTAssertTrue(text.contains("[Sign-in cookie files]\n(none)"))
        XCTAssertTrue(text.contains("[Recent failures]\n(none)"))
        XCTAssertTrue(text.contains("[Recent log]\n(none)"))
        XCTAssertTrue(text.contains("Free space for downloads: unknown"))
    }

    func testCookieSitesComeFromFileNamesWithoutOpeningTheFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateDiagnosticsCookies-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        for name in ["youtube.txt", "site-videos.example.org.txt", ".DS_Store", "notes.md"] {
            let file = directory.appendingPathComponent(name)
            try Data("# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tSID\tfake\n".utf8).write(to: file)
            // Unreadable: listing must still work, which shows nothing is opened.
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        }
        XCTAssertEqual(
            DiagnosticsExporter.cookieSiteKeys(in: directory),
            ["site-videos.example.org", "youtube"]
        )
        for name in ["youtube.txt", "site-videos.example.org.txt", ".DS_Store", "notes.md"] {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: directory.appendingPathComponent(name).path
            )
        }
        XCTAssertEqual(DiagnosticsExporter.cookieSiteKeys(in: directory.appendingPathComponent("missing")), [])
    }

    func testTheHelpMenuHasAWorkingExportItem() throws {
        let app = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/Moongate/App.swift"),
            encoding: .utf8
        )
        // The whole Help group is replaced: there is no help book behind the system item.
        XCTAssertTrue(app.contains("CommandGroup(replacing: .help)"))
        XCTAssertTrue(app.contains("localizer.t(L.Diagnostics.exportMenu)"))
        XCTAssertTrue(app.contains("DiagnosticsExporter.run(model: model)"))
        for language in ResolvedLanguage.allCases {
            for key in [
                L.Diagnostics.exportMenu, L.Diagnostics.savePanelMessage, L.Diagnostics.valueSet,
                L.Diagnostics.valueNotSet, L.Diagnostics.saveFailed,
            ] {
                XCTAssertNotEqual(LocalizedStrings.string(key, language: language), key, "\(key) \(language)")
            }
        }
        XCTAssertEqual(LocalizedStrings.string(L.Diagnostics.exportMenu, language: .zhHans), "导出诊断…")
    }
}
