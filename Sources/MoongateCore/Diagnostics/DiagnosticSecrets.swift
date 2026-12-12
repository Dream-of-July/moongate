import Foundation

/// The credential values the app holds right now (the saved API tokens), so
/// that redaction can mask them exactly wherever they turn up.
///
/// In memory only: the values are never written to a file, a log or a
/// diagnostics export. The app replaces them whenever its settings change.
public final class DiagnosticSecrets: @unchecked Sendable {
    public static let shared = DiagnosticSecrets()

    private let lock = NSLock()
    private var values: [String] = []

    public init() {}

    public func update(_ values: [String]) {
        let kept = values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        lock.withLock { self.values = kept }
    }

    public var current: [String] {
        lock.withLock { values }
    }
}

/// The most recent classified failures of this session, newest last, for the
/// diagnostics export. A `Failure` holds no raw tool output: its detail is
/// already one redacted line.
public final class RecentFailures: @unchecked Sendable {
    public static let shared = RecentFailures()
    public static let defaultLimit = 20

    private let lock = NSLock()
    private let limit: Int
    private var stored: [Failure] = []

    public init(limit: Int = RecentFailures.defaultLimit) {
        self.limit = max(1, limit)
    }

    public func record(_ failure: Failure) {
        lock.withLock {
            stored.append(failure)
            if stored.count > limit { stored.removeFirst(stored.count - limit) }
        }
    }

    public var entries: [Failure] {
        lock.withLock { stored }
    }
}
