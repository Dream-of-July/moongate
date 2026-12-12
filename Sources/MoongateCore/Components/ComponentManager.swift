import Foundation

/// Where a managed component currently comes from.
public enum ComponentAvailability: Equatable, Sendable {
    /// App-managed copy in `<components>/bin`. Version is nil when the manifest has no record
    /// for it or the file's SHA-256 does not match that record (it is then reinstalled).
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
    /// manifest.json exists but cannot be parsed; the next write moves it aside.
    public let manifestUnreadable: Bool
    /// Most recent unreadable manifest that was moved aside (`manifest.json.unreadable-<timestamp>`).
    public let setAsideManifestPath: String?

    public init(
        component: ManagedComponentID,
        availability: ComponentAvailability,
        previousVersion: String?,
        lastCheckedAt: Date?,
        manifestUnreadable: Bool = false,
        setAsideManifestPath: String? = nil
    ) {
        self.component = component
        self.availability = availability
        self.previousVersion = previousVersion
        self.lastCheckedAt = lastCheckedAt
        self.manifestUnreadable = manifestUnreadable
        self.setAsideManifestPath = setAsideManifestPath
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
    /// The component's env var override (e.g. `MOONGATE_YTDLP_PATH`) is in use: nothing was
    /// installed or updated.
    case overriddenByEnvironment(path: String)
    case failed(String)
}

#if os(macOS)
/// Facade the UI and the queue use for yt-dlp and deno. Operations on one component are
/// serialised: a second caller joins the running operation instead of starting another.
///
/// Rules:
/// - An env var override in use (it wins over the managed copy) is never installed over or
///   updated: every operation skips the component and reports `.overriddenByEnvironment`.
/// - `ensureReady`: a managed copy (or an explicit env var override) is used as is; otherwise the
///   latest release is installed. If that fails, an existing Homebrew/PATH copy is the fallback.
/// - `updateIfDue`: only managed components, at most once per 24 h each.
/// - `updateNow(after:)`: after an "outdated" / "missing runtime" failure, bypasses the 24 h gate.
/// - `forceUpdate`: bypasses the gate; installs a managed copy if none exists.
/// - A managed file whose SHA-256 does not match the manifest counts as an unknown version.
public actor ComponentManager {
    public typealias ProgressHandler = @Sendable (ComponentInstallProgress) -> Void

    private let store: ManagedComponentStore
    private let installer: ManagedComponentInstaller
    private let locatorProvider: @Sendable () -> ComponentLocator
    private let now: @Sendable () -> Date
    private let cpu: ComponentCPU
    private var running: [ManagedComponentID: Task<ComponentUpdateOutcome, Error>] = [:]
    /// SHA-256 of managed files, keyed by path and invalidated by inode/size/mtime changes.
    private var digestCache: [String: (fingerprint: FileFingerprint, digest: String)] = [:]

    private struct FileFingerprint: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date?
    }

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
    /// `rootDirectory` replaces `<support>/components` (the CLI uses it to try
    /// a real install without touching the app's copy).
    public static func standard(rootDirectory: URL? = nil) -> ComponentManager {
        let root = rootDirectory ?? ComponentLocator.defaultComponentsDirectory
        let store = ManagedComponentStore(rootDirectory: root)
        let installer = ManagedComponentInstaller(
            store: store,
            transport: URLSessionComponentTransport(),
            runner: FoundationComponentProcessRunner()
        )
        let bin = root.appendingPathComponent("bin", isDirectory: true).path
        return ComponentManager(installer: installer, locator: {
            ComponentLocator(
                environment: ProcessInfo.processInfo.environment,
                managedBinDirectory: bin,
                isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
            )
        })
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
                availability = .managed(version: verifiedManagedVersion(id, manifest: manifest), path: location.path)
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
            lastCheckedAt: manifest.lastChecked(id),
            manifestUnreadable: store.manifestState() == .unreadable,
            setAsideManifestPath: store.setAsideManifestURLs().last?.path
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
                _ = try await exclusive(id) { manager in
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
            if let override = environmentOverride(id) {
                outcomes[id] = .overriddenByEnvironment(path: override.path)
                continue
            }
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
            if let override = environmentOverride(id) {
                outcomes[id] = .overriddenByEnvironment(path: override.path)
                continue
            }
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
        if let override = environmentOverride(id) {
            return .overriddenByEnvironment(path: override.path)
        }
        return try await exclusive(id) { manager in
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

    /// The located executable when it comes from the component's env var override.
    private func environmentOverride(_ id: ManagedComponentID) -> ComponentLocator.Location? {
        guard let location = locatorProvider().locate(spec(for: id).tool),
              location.source == .environmentOverride else { return nil }
        return location
    }

    /// The manifest's version for the managed file, or nil when the file is missing, has no
    /// record, or its SHA-256 does not match the record (unknown binary: reinstall it).
    private func verifiedManagedVersion(_ id: ManagedComponentID, manifest: ManagedComponentsManifest) -> String? {
        let url = store.installedExecutableURL(for: spec(for: id))
        guard let record = manifest.currentRecord(id),
              let digest = managedFileDigest(url) else { return nil }
        return digest == record.sha256 ? record.version : nil
    }

    private func managedFileDigest(_ url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            digestCache[url.path] = nil
            return nil
        }
        let fingerprint = FileFingerprint(
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
            modified: attributes[.modificationDate] as? Date
        )
        if let cached = digestCache[url.path], cached.fingerprint == fingerprint {
            return cached.digest
        }
        guard let digest = try? ASRModelStore.sha256(of: url) else { return nil }
        digestCache[url.path] = (fingerprint, digest)
        return digest
    }

    private func checkAndInstall(
        _ id: ManagedComponentID,
        progress: @escaping ProgressHandler
    ) async throws -> ComponentUpdateOutcome {
        let spec = spec(for: id)
        progress(ComponentInstallProgress(component: id, phase: .checking, fraction: 0))
        let release = try await installer.resolveLatestRelease(spec)
        try? store.recordUpdateCheck(id, at: now())

        let installed = verifiedManagedVersion(id, manifest: store.loadManifest())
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
