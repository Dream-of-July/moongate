import Foundation

/// Where a managed component currently comes from.
public enum ComponentAvailability: Equatable, Sendable {
    /// App-managed copy in `<components>/bin` (version nil if the manifest has no record).
    case managed(version: String?, path: String)
    /// Env var override, Homebrew, /usr/bin or PATH.
    case external(path: String, source: ComponentLocator.Source)
    case missing
}

public struct ManagedComponentStatus: Equatable, Sendable {
    public let component: ManagedComponentID
    public let availability: ComponentAvailability
    /// Kept copy available for rollback.
    public let previousVersion: String?
    public let lastCheckedAt: Date?

    public init(
        component: ManagedComponentID,
        availability: ComponentAvailability,
        previousVersion: String?,
        lastCheckedAt: Date?
    ) {
        self.component = component
        self.availability = availability
        self.previousVersion = previousVersion
        self.lastCheckedAt = lastCheckedAt
    }

    public var isAvailable: Bool { availability != .missing }
}

public enum ComponentUpdateOutcome: Equatable, Sendable {
    /// First managed copy installed.
    case installed(version: String)
    case updated(from: String, to: String)
    case alreadyCurrent(version: String)
    /// No check was due (or the component is not managed and nothing asked for it).
    case notDue
    case failed(String)
}

#if os(macOS)
/// Facade the UI and the queue use for yt-dlp and deno. Operations on one component are
/// serialised: a second caller joins the running operation instead of starting another.
///
/// Rules:
/// - `ensureReady`: a managed copy (or an explicit env var override) is used as is; otherwise the
///   latest release is installed. If that fails, an existing Homebrew/PATH copy is the fallback.
/// - `updateIfDue`: only managed components, at most once per 24 h each.
/// - `updateNow(after:)`: after an "outdated" / "missing runtime" failure, bypasses the 24 h gate.
/// - `forceUpdate`: bypasses the gate; installs a managed copy if none exists.
public actor ComponentManager {
    public typealias ProgressHandler = @Sendable (ComponentInstallProgress) -> Void

    private let store: ManagedComponentStore
    private let installer: ManagedComponentInstaller
    private let locatorProvider: @Sendable () -> ComponentLocator
    private let now: @Sendable () -> Date
    private let cpu: ComponentCPU
    private var running: [ManagedComponentID: Task<ComponentUpdateOutcome, Error>] = [:]

    public init(
        installer: ManagedComponentInstaller,
        locator: @escaping @Sendable () -> ComponentLocator,
        now: @escaping @Sendable () -> Date = { Date() },
        cpu: ComponentCPU = .current
    ) {
        self.store = installer.store
        self.installer = installer
        self.locatorProvider = locator
        self.now = now
        self.cpu = cpu
    }

    /// Real machine: `<support>/components`, URLSession, Foundation processes.
    public static func standard() -> ComponentManager {
        let store = ManagedComponentStore(rootDirectory: ComponentLocator.defaultComponentsDirectory)
        let installer = ManagedComponentInstaller(
            store: store,
            transport: URLSessionComponentTransport(),
            runner: FoundationComponentProcessRunner()
        )
        return ComponentManager(installer: installer, locator: { .standard })
    }

    public func spec(for id: ManagedComponentID) -> ManagedComponentSpec {
        ManagedComponentSpec.spec(for: id, cpu: cpu)
    }

    // MARK: Status

    public func status(of id: ManagedComponentID) -> ManagedComponentStatus {
        let manifest = store.loadManifest()
        let locator = locatorProvider()
        let availability: ComponentAvailability
        if let location = locator.locate(spec(for: id).tool) {
            if location.source == .appManaged {
                availability = .managed(version: manifest.currentRecord(id)?.version, path: location.path)
            } else {
                availability = .external(path: location.path, source: location.source)
            }
        } else {
            availability = .missing
        }
        let previousExists = ManagedComponentStore.itemExists(store.previousExecutableURL(for: spec(for: id)))
        return ManagedComponentStatus(
            component: id,
            availability: availability,
            previousVersion: previousExists ? manifest.previousRecord(id)?.version : nil,
            lastCheckedAt: manifest.lastChecked(id)
        )
    }

    public func statuses() -> [ManagedComponentStatus] {
        ManagedComponentID.allCases.map { status(of: $0) }
    }

    public func isBusy(_ id: ManagedComponentID) -> Bool { running[id] != nil }

    // MARK: Operations

    /// Makes each component usable for a first download. Returns where each one will be run from.
    @discardableResult
    public func ensureReady(
        components: [ManagedComponentID] = ManagedComponentID.allCases,
        progress: @escaping ProgressHandler = { _ in }
    ) async throws -> [ManagedComponentID: ComponentLocator.Location] {
        var result: [ManagedComponentID: ComponentLocator.Location] = [:]
        for id in components {
            let tool = spec(for: id).tool
            if let location = locatorProvider().locate(tool),
               location.source == .appManaged || location.source == .environmentOverride {
                result[id] = location
                continue
            }
            do {
                try await exclusive(id) { manager in
                    try await manager.checkAndInstall(id, progress: progress)
                }
            } catch {
                // Homebrew (or PATH) is the fallback when the managed install cannot happen.
                if let fallback = locatorProvider().locateExternal(tool) {
                    result[id] = fallback
                    continue
                }
                throw error
            }
            if let location = locatorProvider().locate(tool) {
                result[id] = location
            } else {
                throw ManagedComponentError.unavailable(id, "not found after installing")
            }
        }
        return result
    }

    /// Scheduled freshness check for managed components (at most once per 24 h each).
    /// Never throws; failures are reported per component.
    @discardableResult
    public func updateIfDue(
        progress: @escaping ProgressHandler = { _ in }
    ) async -> [ManagedComponentID: ComponentUpdateOutcome] {
        var outcomes: [ManagedComponentID: ComponentUpdateOutcome] = [:]
        for id in ManagedComponentID.allCases {
            let manifest = store.loadManifest()
            let isManaged = ManagedComponentStore.itemExists(store.installedExecutableURL(for: spec(for: id)))
            let decision = ComponentUpdatePolicy.decision(
                isManaged: isManaged,
                lastCheckedAt: manifest.lastChecked(id),
                now: now(),
                urgent: false
            )
            guard decision == .check else {
                outcomes[id] = .notDue
                continue
            }
            outcomes[id] = await outcomeCatchingErrors(id) { manager in
                try await manager.checkAndInstall(id, progress: progress)
            }
        }
        return outcomes
    }

    /// After a failure that an update can fix: check and install right away, ignoring the gate.
    @discardableResult
    public func updateNow(
        after kind: ComponentFailureKind,
        progress: @escaping ProgressHandler = { _ in }
    ) async -> [ManagedComponentID: ComponentUpdateOutcome] {
        var outcomes: [ManagedComponentID: ComponentUpdateOutcome] = [:]
        for id in ComponentUpdatePolicy.componentsToUpdateNow(for: kind) {
            outcomes[id] = await outcomeCatchingErrors(id) { manager in
                try await manager.checkAndInstall(id, progress: progress)
            }
        }
        return outcomes
    }

    /// User-requested update of one component, ignoring the gate.
    @discardableResult
    public func forceUpdate(
        _ id: ManagedComponentID,
        progress: @escaping ProgressHandler = { _ in }
    ) async throws -> ComponentUpdateOutcome {
        try await exclusive(id) { manager in
            try await manager.checkAndInstall(id, progress: progress)
        }
    }

    /// Restores the kept previous version.
    @discardableResult
    public func rollback(_ id: ManagedComponentID) throws -> ManagedComponentRecord {
        guard running[id] == nil else { throw ManagedComponentError.operationInProgress(id) }
        return try store.rollback(spec: spec(for: id))
    }

    // MARK: Internals

    private func checkAndInstall(
        _ id: ManagedComponentID,
        progress: @escaping ProgressHandler
    ) async throws -> ComponentUpdateOutcome {
        let spec = spec(for: id)
        progress(ComponentInstallProgress(component: id, phase: .checking, fraction: 0))
        let release = try await installer.resolveLatestRelease(spec)
        try? store.recordUpdateCheck(id, at: now())

        let manifest = store.loadManifest()
        let hasManagedFile = ManagedComponentStore.itemExists(store.installedExecutableURL(for: spec))
        let installed = hasManagedFile ? manifest.currentRecord(id)?.version : nil
        guard ComponentUpdatePolicy.needsUpdate(
            installedVersion: installed,
            latestVersion: release.version,
            scheme: spec.versionScheme
        ) else {
            progress(ComponentInstallProgress(component: id, phase: .finished, fraction: 1))
            return .alreadyCurrent(version: installed ?? release.version)
        }
        let record = try await installer.install(spec, release: release, progress: progress)
        if let installed {
            return .updated(from: installed, to: record.version)
        }
        return .installed(version: record.version)
    }

    private func outcomeCatchingErrors(
        _ id: ManagedComponentID,
        _ operation: @escaping @Sendable (ComponentManager) async throws -> ComponentUpdateOutcome
    ) async -> ComponentUpdateOutcome {
        do {
            return try await exclusive(id, operation)
        } catch {
            return .failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }

    /// Runs `operation` unless one is already running for `id`, in which case it joins that one.
    private func exclusive(
        _ id: ManagedComponentID,
        _ operation: @escaping @Sendable (ComponentManager) async throws -> ComponentUpdateOutcome
    ) async throws -> ComponentUpdateOutcome {
        if let task = running[id] {
            return try await task.value
        }
        let task = Task { try await operation(self) }
        running[id] = task
        defer { running[id] = nil }
        return try await task.value
    }
}
#endif
