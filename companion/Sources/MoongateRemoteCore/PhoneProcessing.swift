import Foundation

/// Confirms which library cards the phone can call "currently processing".
/// The wire supplies a library stage and a separate complete task list, but
/// does not identify which job supplied a library card's stage.
public enum PhoneProcessing {
    public static let evidenceWindow: Duration = .seconds(45)

    public static func isRecent(_ receipt: ContinuousClock.Instant?, at now: ContinuousClock.Instant = .now) -> Bool {
        guard let receipt else { return false }
        let age = receipt.duration(to: now)
        return age >= .zero && age < evidenceWindow
    }

    public struct Projection: Sendable {
        public let active: [RemoteItem]
        public let unconfirmed: Set<String>
        /// Running-looking items that need a library read issued under their
        /// current task cohort, regardless of the host's revision string.
        public let checkItemIDs: Set<String>
    }

    /// Stable across progress ticks and array order. Reconciliation is
    /// tied to a changed cohort, not periodic polling.
    public struct TaskShape: Hashable, Sendable {
        let task: String
        let item: String
        let state: String
        let stage: RemoteStage
        let needsAttention: Bool
    }

    public static func shape(of tasks: [RemoteTask]) -> Set<TaskShape> {
        Set(tasks.compactMap { task in
            guard let item = task.itemID else { return nil }
            return TaskShape(task: task.id, item: item, state: task.state.rawValue,
                             stage: task.stage, needsAttention: task.attention != nil)
        })
    }

    /// A whole task frame has no revision or canonical task ID on the wire.
    /// Keep a local generation per item's set of task identities and phases.
    /// Merely seeing the same shape again after A→B→A is not the same proof.
    public struct Cohorts: Sendable {
        private struct Entry: Sendable {
            let shape: Set<TaskShape>
            let id: UUID
        }
        private var entries: [String: Entry] = [:]

        public init() {}

        public mutating func record(_ tasks: [RemoteTask]) {
            let grouped = Dictionary(grouping: PhoneProcessing.shape(of: tasks), by: \.item)
            let previous = entries
            entries = grouped.mapValues { group in
                let shape = Set(group)
                if let item = group.first?.item, let existing = previous[item], existing.shape == shape {
                    return existing
                }
                return Entry(shape: shape, id: UUID())
            }
        }

        public var snapshot: [String: UUID] { entries.mapValues(\.id) }

        public func confirmedItems(by libraryRequest: [String: UUID]) -> Set<String> {
            Set(libraryRequest.compactMap { item, id in entries[item]?.id == id ? item : nil })
        }
    }

    /// One coalesced reconciliation per changed task cohort. A short-lived
    /// transport failure permits one more read only after a newer task frame.
    /// Library callbacks and elapsed time alone cannot create another read.
    public struct Checks: Sendable {
        private enum Phase: Sendable {
            case pending(retry: Bool)
            case reading(order: UInt64, retry: Bool)
            case waitingForNewReceipt(ContinuousClock.Instant)
            case finished
        }
        private var phases: [UUID: Phase] = [:]

        public init() {}
        public var hasPending: Bool {
            phases.values.contains { if case .pending = $0 { return true }; return false }
        }

        public mutating func retain(_ live: Set<UUID>) {
            phases = phases.filter { live.contains($0.key) }
        }

        @discardableResult
        public mutating func enqueue(_ cohort: UUID, receipt: ContinuousClock.Instant?) -> Bool {
            switch phases[cohort] {
            case nil:
                phases[cohort] = .pending(retry: false)
            case let .waitingForNewReceipt(previous):
                guard let receipt, receipt > previous else { return false }
                phases[cohort] = .pending(retry: true)
            case .pending, .reading, .finished: return false
            }
            return true
        }

        public mutating func begin(_ order: UInt64, including cohorts: [String: UUID]) {
            for cohort in cohorts.values {
                if case let .pending(retry) = phases[cohort] {
                    phases[cohort] = .reading(order: order, retry: retry)
                }
            }
        }

        public mutating func finish(_ order: UInt64, including cohorts: [String: UUID],
                                    retryAfter receipt: ContinuousClock.Instant?) {
            for cohort in cohorts.values {
                guard case let .reading(owner, retry) = phases[cohort], owner == order else { continue }
                if !retry, let receipt { phases[cohort] = .waitingForNewReceipt(receipt) }
                else { phases[cohort] = .finished }
            }
        }
    }

    /// Library announcements and task frames are separate streams of facts.
    /// A fresh List must prove the last announced inventory before the shelf
    /// can call missing cards absent. An older request cannot close A→B→A.
    public struct Inventory: Sendable {
        public struct Announcement: Equatable, Sendable {
            fileprivate let id: UUID
            fileprivate let revision: String
        }
        public private(set) var target: Announcement?
        private var checks = Checks()

        public init() {}
        public var hasPendingRead: Bool { checks.hasPending }

        @discardableResult
        public mutating func announce(_ revision: String, verifiedRevision: String?) -> Bool {
            // Returning to the cached revision after another announcement is
            // still a new observation; only identical consecutive notices dedup.
            guard revision != (target?.revision ?? verifiedRevision) else { return false }
            let next = Announcement(id: UUID(), revision: revision)
            target = next
            checks = .init()
            checks.enqueue(next.id, receipt: nil)
            return true
        }

        public mutating func retryFromTaskReceipt(_ receipt: ContinuousClock.Instant) {
            if let target { checks.enqueue(target.id, receipt: receipt) }
        }

        public mutating func begin(_ order: UInt64) -> Announcement? {
            if let target { checks.begin(order, including: ["inventory": target.id]) }
            return target
        }

        public mutating func finish(_ order: UInt64, for request: Announcement?,
                                    retryAfter receipt: ContinuousClock.Instant?) {
            guard let request, request == target else { return }
            checks.finish(order, including: ["inventory": request.id], retryAfter: receipt)
        }

        public mutating func accept(_ revision: String, through request: Announcement?) -> Bool {
            if let target {
                guard request == target, revision == target.revision else { return false }
                self.target = nil
                checks = .init()
            } else if let request, revision != request.revision {
                // Another overlapping read already settled the same
                // announcement. This callback cannot replace it with a
                // different inventory before its own announcement arrives.
                return false
            }
            return true
        }
    }

    /// A fresh, complete task frame can justify one inventory retry even
    /// when its moving videos were already listed (a different card changed).
    /// Missing IDs and contradictory rows cannot supply that evidence.
    public static func hasMovingTaskProof(in tasks: [RemoteTask]) -> Bool {
        Dictionary(grouping: tasks, by: \.id).values.contains { rows in
            guard let first = rows.first, isMoving(first) else { return false }
            return rows.allSatisfy { $0 == first }
        }
    }

    private static func isMoving(_ task: RemoteTask) -> Bool {
        guard let item = task.itemID, !item.isEmpty else { return false }
        return task.state == .running && task.attention == nil && RemoteWording.isMoving(task.stage)
    }

    public static func project(_ items: [RemoteItem], liveTasks: [RemoteTask],
                               confirmedItems: Set<String>) -> Projection {
        var unique: [String: RemoteTask] = [:]
        var conflicting: Set<String> = []
        var uncertainIDs: Set<String> = []
        for task in liveTasks {
            if let previous = unique[task.id], previous != task {
                conflicting.insert(task.id)
                if let previousID = previous.itemID { uncertainIDs.insert(previousID) }
                if let currentID = task.itemID { uncertainIDs.insert(currentID) }
            }
            unique[task.id] = task
        }
        var tasksByItem: [String: [RemoteTask]] = [:]
        for (id, task) in unique where !conflicting.contains(id) {
            if let item = task.itemID { tasksByItem[item, default: []].append(task) }
        }
        var active: [RemoteItem] = []
        var unconfirmed: Set<String> = []
        var checkItemIDs: Set<String> = []
        for item in items {
            if uncertainIDs.contains(item.id) {
                if item.state == .processing { unconfirmed.insert(item.id) }
                continue
            }
            let tasks = tasksByItem[item.id] ?? []
            let running = tasks.filter(isMoving)
            guard !running.isEmpty else { continue }
            guard confirmedItems.contains(item.id) else {
                unconfirmed.insert(item.id)
                checkItemIDs.insert(item.id)
                continue
            }
            // A fresh terminal inventory still wins. An older inventory
            // may instead be the pre-retry state and was checked above.
            guard item.state == .processing else { continue }
            guard let stage = item.stage, RemoteWording.isMoving(stage) else {
                unconfirmed.insert(item.id)
                continue
            }
            let matching = running.filter { $0.stage == stage }
            guard matching.count == 1, let confirmed = matching.first else {
                unconfirmed.insert(item.id)
                // Two matching running jobs cannot be disambiguated by
                // progress or queue order on the existing protocol.
                continue
            }
            var current = item
            current.progress = confirmed.progress
            active.append(current)
        }
        return Projection(active: active, unconfirmed: unconfirmed, checkItemIDs: checkItemIDs)
    }
}
