import AppKit
import Foundation
import MoongateCore
import UniformTypeIdentifiers

/// The text of "Export Diagnostics…": what someone helping with a problem needs,
/// and nothing private.
///
/// - App build, macOS, the components and where each came from (file names only).
/// - The recent log lines and classified failures (both already redacted).
/// - A whitelist of settings: credentials only as set / not set, service
///   addresses only as scheme and host, local files only by name.
/// - Which sites have a sign-in cookie file, by site only. Cookie files are
///   never opened.
///
/// The whole text then goes through the redactor once more, with the
/// credentials the app holds as exact values to mask. Pure: everything comes
/// in through `Input`.
enum DiagnosticsReport {
    struct Input {
        var provenance: BuildProvenance
        var operatingSystem: String
        var architecture: String
        var freeSpaceInDownloads: Int64?
        var components: [ManagedComponentStatus]
        var ffmpeg: ComponentLocator.Location?
        var subtitleRendererAvailable: Bool
        var settings: AppSettings
        var cookieSiteKeys: [String]
        var logLines: [String]
        var failures: [MoongateCore.Failure]
        var generatedAt: Date
    }

    static let maxLogLines = 200
    static let maxFailures = RecentFailures.defaultLimit

    static func text(for input: Input, redactor: DiagnosticRedactor) -> String {
        let set = CoreL10n.t(L.Diagnostics.valueSet)
        let notSet = CoreL10n.t(L.Diagnostics.valueNotSet)
        func credential(_ value: String) -> String { value.isEmpty ? notSet : set }
        let settings = input.settings
        var lines: [String] = ["Moongate diagnostics", "Generated: \(timestamp(input.generatedAt))", ""]

        lines += ["[App]",
                  "Version: \(input.provenance.version) (build \(input.provenance.build))",
                  "Commit: \(input.provenance.commitLabel)",
                  "Built: \(input.provenance.timestamp ?? "unknown")",
                  ""]

        lines += ["[System]",
                  "macOS: \(input.operatingSystem)",
                  "Architecture: \(input.architecture)",
                  "Free space for downloads: \(input.freeSpaceInDownloads.map(byteCount) ?? "unknown")",
                  ""]

        lines.append("[Components]")
        for status in input.components {
            lines.append("\(status.component.rawValue): \(describe(status.availability))")
            if let previous = status.previousVersion { lines.append("  previous version kept: \(previous)") }
        }
        if let ffmpeg = input.ffmpeg {
            lines.append("ffmpeg: \(sourceLabel(ffmpeg.source)) (\(fileName(ffmpeg.path)))")
        } else {
            lines.append("ffmpeg: missing")
        }
        lines.append("ffmpeg able to burn subtitles: \(input.subtitleRendererAvailable ? "found" : "not found")")
        if let notice = DownloadComponentRowState.manifestNoticeKey(statuses: input.components) {
            lines.append("Components record: \(CoreL10n.t(notice))")
        }
        lines.append("")

        lines += ["[Settings]",
                  "Interface language: \(settings.appLanguage)",
                  "Translation provider: \(settings.translationProvider)",
                  "Translation engine: \(settings.translationEngine)",
                  "Translation model: \(plain(settings.translationModel))",
                  "Translation service: \(hostOnly(settings.translationBaseURL))",
                  "Translation follows default AI: \(settings.translationFollowsDefault)",
                  "AI engine: \(settings.aiEngine)",
                  "AI model: \(plain(settings.aiModel))",
                  "AI service: \(hostOnly(settings.aiBaseURL))",
                  "Summary follows default AI: \(settings.summaryFollowsDefault)",
                  "Summary engine: \(settings.summaryEngine)",
                  "Summary model: \(plain(settings.summaryModel))",
                  "Summary service: \(hostOnly(settings.summaryBaseURL))",
                  "Target language: \(plain(settings.translationTargetLanguage))",
                  "Preferred source language: \(plain(settings.preferredSourceLanguage))",
                  "Subtitle recognition: \(settings.subtitleRecognitionMode)",
                  "Local recognition quality: \(settings.localRecognitionQuality)",
                  "Local recognition enabled: \(settings.localASREnabled)",
                  "Local recognition model: \(plain(settings.localASRModelID))",
                  "Local recognition runtime file: \(fileName(settings.localASRRuntimePath))",
                  "Local recognition model file: \(fileName(settings.localASRModelPath))",
                  "Cloud recognition enabled: \(settings.cloudASREnabled)",
                  "Cloud recognition model: \(plain(settings.cloudASRModel))",
                  "Cloud recognition service: \(hostOnly(settings.cloudASRBaseURL))",
                  "Default download resolution: \(settings.defaultDownloadResolution)",
                  "Prefer playable formats: \(settings.downloadPrefersPlayableFormat)",
                  "Downloads folder: \(settings.downloadsFolderPath == nil ? "default" : "chosen")",
                  // The Mac runs with automatic values; these are what the file holds (Windows uses them).
                  "Media handling: automatic on this Mac; stored values follow",
                  "Concurrent downloads: \(settings.maxConcurrentDownloads)",
                  "Concurrent burns: \(settings.maxConcurrentBurns)",
                  "Encoder: \(settings.encodeBackend)",
                  "Burn always H.264: \(settings.burnAlwaysH264)",
                  "Burn height limit: \(settings.maxBurnHeight.map(String.init) ?? "none")",
                  "Subtitle style: \(settings.subtitleStyle)",
                  // Only whether it is on: never a song, a query or the lyrics cache.
                  "Lyrics reference: \(settings.lyricsReferenceEnabled ? "on" : "off")",
                  ""]

        lines += ["[Credentials]",
                  "Translation service credential: \(credential(settings.translationAuthToken))",
                  "AI service credential: \(credential(settings.aiAuthToken))",
                  "Summary service credential: \(credential(settings.summaryAuthToken))",
                  "Cloud recognition credential: \(credential(settings.cloudASRAuthToken))",
                  ""]

        let sites = input.cookieSiteKeys.map(siteLabel).sorted()
        lines += ["[Sign-in cookie files]", sites.isEmpty ? "(none)" : sites.joined(separator: ", "), ""]

        lines.append("[Recent failures]")
        let failures = input.failures.suffix(maxFailures)
        if failures.isEmpty { lines.append("(none)") }
        for failure in failures {
            var line = "\(timestamp(failure.occurredAt)) \(failure.stage?.rawValue ?? "-") \(failure.kind.rawValue)"
            if let site = failure.site { line += " site=\(site)" }
            if let variant = failure.loginVariant { line += " login=\(variant.rawValue)" }
            if let component = failure.component { line += " component=\(component.rawValue)" }
            if let engine = failure.recognitionEngine { line += " recognition=\(engine.rawValue)" }
            if let detail = failure.detail { line += " — \(detail)" }
            lines.append(line)
        }
        lines.append("")

        lines.append("[Recent log]")
        let log = input.logLines.suffix(maxLogLines)
        lines += log.isEmpty ? ["(none)"] : Array(log)

        // Every section passes the redactor again, so nothing it would catch survives.
        return redactor.redact(lines.joined(separator: "\n")) + "\n"
    }

    // MARK: Values

    static func describe(_ availability: ComponentAvailability) -> String {
        switch availability {
        case .managed(let version, let path):
            return "app-managed, version \(version ?? "unknown") (\(fileName(path)))"
        case .external(let path, let source):
            return "\(sourceLabel(source)) (\(fileName(path)))"
        case .missing:
            return "missing"
        }
    }

    static func sourceLabel(_ source: ComponentLocator.Source) -> String {
        switch source {
        case .appManaged: "app-managed"
        case .environmentOverride: "environment override"
        case .homebrew: "Homebrew"
        case .system: "system"
        case .path: "PATH"
        }
    }

    /// The last path component only, never the folders around it.
    static func fileName(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "(none)" }
        return (trimmed as NSString).lastPathComponent
    }

    /// A service address as scheme and host: no path, query, port or account.
    static func hostOnly(_ address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "(default)" }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme, let host = components.host, !host.isEmpty else {
            return "(custom)"
        }
        return "\(scheme)://\(host)"
    }

    /// Cookie files are named by site key; dynamic ones are `site-<host>`.
    static func siteLabel(_ key: String) -> String {
        key.hasPrefix("site-") ? String(key.dropFirst(5)) : key
    }

    private static func plain(_ value: String) -> String {
        value.isEmpty ? "(default)" : value
    }

    private static func byteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

/// Collects the report's inputs from the running app and saves the file
/// where the person chooses.
@MainActor
enum DiagnosticsExporter {
    static func run(model: ViewModel) {
        Task { @MainActor in
            // The credential status needs the saved tokens, as starting a task does.
            model.hydrateCredentials()
            await model.components.refreshStatuses()
            await model.components.refreshFFmpeg()
            let input = gather(model: model)
            let secrets = model.settings.credentialValues + DiagnosticSecrets.shared.current
            let text = DiagnosticsReport.text(for: input, redactor: DiagnosticRedactor(knownSecrets: secrets))
            save(text)
        }
    }

    static func gather(model: ViewModel) -> DiagnosticsReport.Input {
        let downloads = model.downloadsDirectory
        return DiagnosticsReport.Input(
            provenance: .current,
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: currentArchitecture,
            freeSpaceInDownloads: BurnSpaceCheck.availableCapacity(downloads),
            components: model.components.statuses,
            ffmpeg: model.components.ffmpegLocation,
            subtitleRendererAvailable: model.components.subtitleRendererFFmpegPath != nil,
            settings: model.settings,
            cookieSiteKeys: cookieSiteKeys(in: AppSettings.cookieDirectory),
            logLines: DiagnosticLog.shared.recentLines(limit: DiagnosticsReport.maxLogLines),
            failures: RecentFailures.shared.entries,
            generatedAt: Date()
        )
    }

    /// The sites that have a cookie file, from the file names alone. Never reads a file.
    nonisolated static func cookieSiteKeys(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names
            .filter { $0.hasSuffix(".txt") && !$0.hasPrefix(".") }
            .map { String($0.dropLast(4)) }
            .sorted()
    }

    private static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private static func defaultFileName(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "Moongate-diagnostics-\(formatter.string(from: date)).txt"
    }

    private static func save(_ text: String) {
        let panel = NSSavePanel()
        panel.title = CoreL10n.t(L.Diagnostics.exportMenu)
        panel.message = CoreL10n.t(L.Diagnostics.savePanelMessage)
        panel.nameFieldStringValue = defaultFileName(Date())
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        let write: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try Data(text.utf8).write(to: url, options: .atomic)
            } catch {
                // The system's wording goes to the log, not into the alert.
                DiagnosticLog.shared.error("diagnostics file could not be saved: \(error.localizedDescription)", category: "diagnostics")
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = CoreL10n.t(L.Diagnostics.saveFailed)
                alert.informativeText = CoreL10n.t(L.Diagnostics.saveFailedDetail)
                alert.runModal()
            }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: write)
        } else {
            write(panel.runModal())
        }
    }
}
