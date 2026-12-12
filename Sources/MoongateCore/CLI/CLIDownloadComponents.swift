import Foundation

#if !os(Windows)
/// yt-dlp and deno for `moongate-cli run`, kept under the state directory's `components/`
/// so a CLI run never installs into, or updates, the app's own copy.
///
/// The engine finds its executables through `ComponentLocator.standard`, whose first choice
/// is an explicit `MOONGATE_*_PATH`. A state-directory copy is handed to it that way, for
/// this process only. An override the person set themselves is left alone, and the manager
/// then skips that component, as it always does.
@MainActor
public final class CLIDownloadComponents: DownloadComponentPreparing {
    private let manager: ComponentManager
    private let progress: @Sendable (String) -> Void
    /// The `MOONGATE_*_PATH` variables this object set (and may set again after a repair).
    private var ownOverrides: Set<String> = []
    public private(set) var versionStamp: [ManagedComponentID: String] = [:]
    private var isPrepared = false

    public init(rootDirectory: URL, progress: @escaping @Sendable (String) -> Void) {
        self.manager = ComponentManager.standard(rootDirectory: rootDirectory)
        self.progress = progress
    }

    public func isMergingFFmpegMissing() -> Bool {
        ComponentLocator.standard.locate(.ffmpeg) == nil
    }

    public func prepareForDownload(onActivity: (@MainActor (ComponentActivity) -> Void)?) async throws {
        // Once ready, later downloads reuse it (a repair prepares again itself).
        guard !isPrepared else { return }
        do {
            try await ensureReady()
        } catch {
            throw ComponentPreparationFailed(reason: error.localizedDescription)
        }
    }

    public func repairOutcome(
        _ repair: DownloadComponentRepair,
        onActivity: (@MainActor (ComponentActivity) -> Void)?
    ) async -> ComponentRepairOutcome {
        switch repair {
        case .homebrewSheet:
            // ffmpeg comes from Homebrew; the CLI cannot install it.
            return .failed
        case .install:
            clearOwnOverrides()
            do {
                try await ensureReady()
                return .changed
            } catch {
                return .failed
            }
        case .update(let kind):
            clearOwnOverrides()
            let outcomes = await manager.updateNow(after: kind, progress: relay)
            let outcome = ComponentRepairOutcome.of(Array(outcomes.values))
            try? await ensureReady()
            return outcome
        }
    }

    private var relay: ComponentManager.ProgressHandler {
        let progress = self.progress
        return { update in
            progress("components  \(update.component.rawValue)  \(update.phase)  \(Int((update.fraction * 100).rounded()))%")
        }
    }

    private func ensureReady() async throws {
        let ready = try await manager.ensureReady(progress: relay)
        // Read before the overrides are set, so a state-directory copy still counts as the
        // managed copy (with its version) it is.
        var stamp: [ManagedComponentID: String] = [:]
        for status in await manager.statuses() {
            switch status.availability {
            case .managed(let version, let path): stamp[status.component] = "managed:\(version ?? "?"):\(path)"
            case .external(let path, _): stamp[status.component] = "external:\(path)"
            case .missing: stamp[status.component] = "missing"
            }
        }
        for (id, location) in ready where location.source == .appManaged {
            guard let variable = Self.environmentVariable(for: id) else { continue }
            setenv(variable, location.path, 1)
            ownOverrides.insert(variable)
        }
        versionStamp = stamp
        isPrepared = true
    }

    /// Lets the manager see (and update) its own copy again instead of an override.
    private func clearOwnOverrides() {
        for variable in ownOverrides { unsetenv(variable) }
        ownOverrides.removeAll()
        isPrepared = false
    }

    nonisolated static func environmentVariable(for id: ManagedComponentID) -> String? {
        switch id {
        case .ytDlp: return ComponentLocator.Tool.ytDlp.environmentVariable
        case .deno: return ComponentLocator.Tool.deno.environmentVariable
        }
    }
}
#endif
