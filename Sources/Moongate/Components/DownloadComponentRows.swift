import Foundation
import MoongateCore
import SwiftUI

// MARK: Row state

/// One row of the 「下载组件」 list in Settings > 存储 and in the component sheet. Built from
/// the service's statuses without touching the disk, so it can be checked on its own.
struct DownloadComponentRowState: Equatable, Identifiable {
    enum Source: Equatable {
        /// `<components>/bin`, kept fresh by the app.
        case managed
        case homebrew
        case environment
        /// /usr/bin or PATH.
        case other
        case missing
    }

    /// Executable name: "yt-dlp", "deno" or "ffmpeg".
    let id: String
    /// nil for ffmpeg, which stays from Homebrew.
    let managedID: ManagedComponentID?
    let source: Source
    /// Shown version; nil when the app does not know it (external copies).
    let version: String?
    /// A managed copy whose file does not match its record.
    let versionUnknown: Bool
    let lastCheckedAt: Date?
    /// Kept copy for 「回到上一版」.
    let previousVersion: String?

    /// 「立即检查更新」 does something: everything the app manages, except a copy an
    /// environment variable points at (the manager never replaces it).
    var canCheckNow: Bool { managedID != nil && source != .environment }
    var canRollBack: Bool { managedID != nil && source == .managed && previousVersion != nil }

    var sourceKey: String {
        switch source {
        case .managed: L.Components.sourceManaged
        case .homebrew: L.Components.sourceHomebrew
        case .environment: L.Components.sourceEnvironment
        case .other: L.Components.sourceOther
        case .missing: L.Components.notInstalled
        }
    }

    var purposeKey: String {
        switch id {
        case "yt-dlp": L.Dependency.purposeYtDlp
        case "deno": L.Dependency.purposeDeno
        default: L.Dependency.purposeFfmpeg
        }
    }

    static func rows(
        statuses: [ManagedComponentStatus],
        ffmpeg: ComponentLocator.Location?
    ) -> [DownloadComponentRowState] {
        var rows = ManagedComponentID.allCases.map { id -> DownloadComponentRowState in
            guard let status = statuses.first(where: { $0.component == id }) else {
                return DownloadComponentRowState(
                    id: id.rawValue, managedID: id, source: .missing, version: nil,
                    versionUnknown: false, lastCheckedAt: nil, previousVersion: nil
                )
            }
            let source: Source
            var version: String?
            var unknown = false
            switch status.availability {
            case .managed(let managedVersion, _):
                source = .managed
                version = managedVersion
                unknown = managedVersion == nil
            case .external(_, let locatorSource):
                source = Self.source(locatorSource)
            case .missing:
                source = .missing
            }
            return DownloadComponentRowState(
                id: id.rawValue,
                managedID: id,
                source: source,
                version: version,
                versionUnknown: unknown,
                lastCheckedAt: status.lastCheckedAt,
                previousVersion: status.previousVersion
            )
        }
        rows.append(DownloadComponentRowState(
            id: "ffmpeg",
            managedID: nil,
            source: ffmpeg.map { Self.source($0.source) } ?? .missing,
            version: nil,
            versionUnknown: false,
            lastCheckedAt: nil,
            previousVersion: nil
        ))
        return rows
    }

    private static func source(_ source: ComponentLocator.Source) -> Source {
        switch source {
        case .appManaged: .managed
        case .environmentOverride: .environment
        case .homebrew: .homebrew
        case .system, .path: .other
        }
    }

    /// The one line under 「下载组件」 in Settings > 存储与组件: 「自动更新 · 上次检查：今天 18:00」
    /// when the app keeps both, otherwise where they come from. The oldest check is the one
    /// shown, so the line never says more than is true for both.
    static func summary(
        rows: [DownloadComponentRowState],
        t: (String) -> String,
        formatDate: (Date) -> String
    ) -> String {
        let managed = rows.filter { $0.managedID != nil }
        guard !managed.isEmpty else { return t(L.Components.notInstalled) }
        if managed.contains(where: { $0.source == .missing }) { return t(L.Components.notInstalledYet) }
        if managed.allSatisfy({ $0.source == .managed }) {
            let dates = managed.map(\.lastCheckedAt)
            guard !dates.contains(nil), let oldest = dates.compactMap({ $0 }).min() else {
                return t(L.Components.sourceManaged) + " · " + t(L.Components.neverChecked)
            }
            return t(L.Components.sourceManaged) + " · " + String(format: t(L.Components.lastCheckedShort), formatDate(oldest))
        }
        var sources: [String] = []
        for key in managed.map(\.sourceKey) where !sources.contains(key) {
            sources.append(key)
        }
        return sources.map(t).joined(separator: " · ")
    }

    /// One line about the components record, or nil when it is fine. Not shown in Settings
    /// any more (the app repairs the record itself); the diagnostics export says it.
    static func manifestNoticeKey(statuses: [ManagedComponentStatus]) -> String? {
        if statuses.contains(where: \.manifestUnreadable) { return L.Components.manifestUnreadable }
        if statuses.contains(where: { $0.setAsideManifestPath != nil }) { return L.Components.manifestSetAside }
        return nil
    }

    /// 「今天 18:00」这样的写法，跟着界面语言（不是系统语言）：存储页的摘要和详细信息里的每一行同一种写法。
    static func checkDateText(_ date: Date, language: ResolvedLanguage) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language.rawValue)
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }
}

/// The ffmpeg row in Settings > 存储, from the service's two ffmpeg lookups only: any ffmpeg
/// (merging) and one able to burn subtitles (the same lookup as `DependencySetup`). One check,
/// so the row never says 「来自 Homebrew」 and 「未安装」 for the same Mac.
struct FFmpegRowState: Equatable {
    /// Where the ffmpeg in use is from, 「未安装」, or 「正在检查…」 before the first lookup.
    let sourceKey: String
    /// An ffmpeg is there but cannot burn subtitles: the row says burning needs ffmpeg-full.
    let needsFullForBurning: Bool
    /// The Homebrew sheet helps: no ffmpeg at all, or none that can burn subtitles.
    let offersInstall: Bool

    static let checking = FFmpegRowState(sourceKey: L.Dependency.summaryChecking, needsFullForBurning: false, offersInstall: false)

    static func make(
        probed: Bool,
        merging: ComponentLocator.Location?,
        subtitleRendererPath: String?
    ) -> FFmpegRowState {
        guard probed else { return .checking }
        if let subtitleRendererPath {
            return FFmpegRowState(
                sourceKey: sourceKey(rendererPath: subtitleRendererPath, merging: merging),
                needsFullForBurning: false,
                offersInstall: false
            )
        }
        guard let merging else {
            return FFmpegRowState(sourceKey: L.Components.notInstalled, needsFullForBurning: false, offersInstall: true)
        }
        return FFmpegRowState(
            sourceKey: DownloadComponentRowState.rows(statuses: [], ffmpeg: merging).last?.sourceKey ?? L.Components.sourceOther,
            needsFullForBurning: true,
            offersInstall: true
        )
    }

    private static func sourceKey(rendererPath: String, merging: ComponentLocator.Location?) -> String {
        let homebrewPrefixes = ["/opt/homebrew/", "/usr/local/"]
        if homebrewPrefixes.contains(where: rendererPath.hasPrefix) { return L.Components.sourceHomebrew }
        if rendererPath.isEmpty, let merging {
            return DownloadComponentRowState.rows(statuses: [], ffmpeg: merging).last?.sourceKey ?? L.Components.sourceOther
        }
        return L.Components.sourceOther
    }
}

extension ComponentService {
    var ffmpegRowState: FFmpegRowState {
        FFmpegRowState.make(probed: hasProbedFFmpeg, merging: ffmpegLocation, subtitleRendererPath: subtitleRendererFFmpegPath)
    }
}

extension ComponentService.ManualResult {
    @MainActor
    func line(_ localizer: Localizer) -> String {
        switch self {
        case .installed(let version): localizer.t(L.Components.resultInstalled, version)
        case .updated(let from, let to): localizer.t(L.Components.resultUpdated, from, to)
        case .alreadyCurrent(let version): localizer.t(L.Components.resultCurrent, version)
        case .overridden: localizer.t(L.Components.resultOverridden)
        case .rolledBack(let version): localizer.t(L.Components.resultRolledBack, version)
        // What went wrong in the tool's own words is in the hover text and the diagnostics.
        case .failed: localizer.t(L.Components.resultFailedPlain)
        }
    }

    /// The tool's own reason for a failure, cleaned of paths and keys, for the hover text.
    var failureDetail: String? {
        if case .failed(let reason) = self { return LinkFailureClassifier.sanitizedReason(reason) }
        return nil
    }

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: Views

/// The managed rows (yt-dlp, deno) with their actions. Placed inside a `Section`.
struct ManagedComponentRows: View {
    let service: ComponentService
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        ForEach(rows.filter { $0.managedID != nil }) { row in
            ManagedComponentRow(row: row, service: service)
        }
    }

    private var rows: [DownloadComponentRowState] {
        DownloadComponentRowState.rows(statuses: service.statuses, ffmpeg: service.ffmpegLocation)
    }
}

private struct ManagedComponentRow: View {
    let row: DownloadComponentRowState
    let service: ComponentService
    @EnvironmentObject private var localizer: Localizer

    private var operation: ComponentService.ManualOperation? {
        guard let operation = service.manualOperation, operation.component == row.managedID else { return nil }
        return operation
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            LabeledContent {
                HStack(spacing: Spacing.md) {
                    if row.canRollBack, let previous = row.previousVersion {
                        Button(localizer.t(L.Components.rollBack)) {
                            guard let id = row.managedID else { return }
                            Task { await service.rollBack(id) }
                        }
                        .disabled(service.manualOperation != nil)
                        .help(localizer.t(L.Components.rollBackHelp, previous))
                        .accessibilityHint(localizer.t(L.Components.rollBackHelp, previous))
                    }
                    if row.canCheckNow {
                        Button(localizer.t(L.Components.checkNow)) {
                            guard let id = row.managedID else { return }
                            Task { await service.checkNow(id) }
                        }
                        .disabled(service.manualOperation != nil)
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(localizer.t(row.purposeKey))
                        .help(row.id)
                    Text(detailLine)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if let operation {
                HStack(spacing: Spacing.md) {
                    ProgressView(value: operation.fraction ?? 0)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 220)
                    Text(localizer.t(operation.kind == .checking ? L.Components.checking : L.Components.rollingBack))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else if let id = row.managedID, let result = service.manualResults[id] {
                SettingsStatusLabel(text: result.line(localizer), tone: result.isFailure ? .warning : .positive)
                    .help(result.failureDetail ?? "")
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// yt-dlp · 2026.12.06 · App 自动更新 · 上次检查更新：…
    private var detailLine: String {
        var parts = [row.id]
        if let version = row.version {
            parts.append(version)
        } else if row.versionUnknown {
            parts.append(localizer.t(L.Components.versionUnknown))
        }
        parts.append(localizer.t(row.sourceKey))
        if row.source == .missing {
            parts.append(localizer.t(L.Components.notInstalledYet))
        } else if row.source == .managed {
            if let checked = row.lastCheckedAt {
                parts.append(localizer.t(
                    L.Components.lastChecked,
                    DownloadComponentRowState.checkDateText(checked, language: localizer.resolved)
                ))
            } else {
                parts.append(localizer.t(L.Components.neverChecked))
            }
        }
        return parts.joined(separator: " · ")
    }
}

/// 「详细信息…」: the two components the app keeps, with version, source, last check,
/// 「立即检查」 and 「回到上一版」. A sheet on the Settings window.
struct ComponentDetailsSheet: View {
    let service: ComponentService
    let onDone: () -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        VStack(spacing: 0) {
            Text(localizer.t(L.Components.sectionTitle))
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.xxl)
                .padding(.top, Spacing.xxl)
                .padding(.bottom, Spacing.md)
            Form {
                Section {
                    ManagedComponentRows(service: service)
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 180)
            Divider()
            HStack {
                Spacer(minLength: 0)
                Button(localizer.t(L.Common.done), action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, Spacing.xxl)
            .padding(.vertical, Spacing.lg)
        }
        .frame(width: 520)
        // Only Done is shown, so Esc closes it too.
        .onExitCommand(perform: onDone)
        .task {
            await service.refreshStatuses()
        }
    }
}
