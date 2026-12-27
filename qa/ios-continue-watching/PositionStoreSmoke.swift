import Foundation
import MoongateRemoteCore
import Observation
import Synchronization

// View-independent adapter; the script appends the real Home shelves and resume rule.
@MainActor
private struct AppModel {
    let items: [RemoteItem]
    let positions: PositionStore
    let online: PositionStore

    func history(for item: RemoteItem) -> PositionStore {
        item.id.hasPrefix("stream:") ? online : positions
    }
}

private extension RemoteItem {
    var canPlayOnPhone: Bool { state == .ready || state == .processing }
}

@main
private enum Smoke {
    struct Legacy: Codable {
        let positions: [String: ResumePosition]
        let watched: Set<String>
    }

    @MainActor
    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 3 && args[1].hasPrefix("org.moongate.qa.continue."))
        let domain = args[1]
        guard let defaults = UserDefaults(suiteName: domain) else { fatalError("No isolated defaults") }
        if args[2] == "clean" {
            defaults.removePersistentDomain(forName: domain)
            return
        }

        let clip = RemoteItem(id: "sentinel", title: "Fixture", addedAt: .distantPast, updatedAt: .distantPast,
                              isPinned: true, tags: ["Fixture"], duration: 90, coverRevision: "fixture-cover")
        let second = RemoteItem(id: "stream:other", title: "Other", addedAt: .distantFuture, updatedAt: .distantFuture,
                                duration: 90, coverRevision: "other-cover")
        let processing = RemoteItem(id: "working", title: "Working", addedAt: .distantPast, updatedAt: .distantPast,
                                    duration: 90, state: .processing)
        let saved = ResumePosition(seconds: 30, duration: 90, savedAt: Date(timeIntervalSince1970: 1))
        func check(_ holds: @autoclosure () -> Bool, _ what: String) {
            guard holds() else { fatalError(what) }
            print("PASS \(what)")
        }
        func makeModel() -> AppModel {
            .init(items: [clip, second, processing], positions: PositionStore(defaults: defaults),
                  online: PositionStore(key: "online.positions.v1", defaults: defaults))
        }
        func shelf(_ model: AppModel, _ kind: ShelfKind) -> Set<String> {
            Set(HomeShelves(model: model).all(kind).map(\.id))
        }
        func visible(_ model: AppModel, _ id: String) -> Bool {
            HomeShelves(model: model).rows.contains { $0.kind == .continueWatching && $0.items.contains { $0.id == id } }
        }

        switch args[2] {
        case "dismiss":
            defaults.set(try JSONEncoder().encode(Legacy(positions: [clip.id: saved], watched: ["already-watched"])),
                         forKey: "positions.v1")
            let model = makeModel()
            check(visible(model, clip.id) && model.resumePoint(for: clip) == 30, "legacy 90 s item resumes at 00:30")
            model.online.record(itemID: second.id, seconds: 14, duration: 90)
            model.positions.record(itemID: processing.id, seconds: 42, duration: 90)
            check(visible(model, processing.id), "playable item stays in the shelf while processing")
            let observations = Mutex(0)
            _ = withObservationTracking { visible(model, clip.id) } onChange: { observations.withLock { $0 += 1 } }
            model.positions.dismissFromContinueWatching(clip.id)
            model.positions.dismissFromContinueWatching(clip.id)
            check(observations.withLock { $0 } == 1, "dismissal invalidates Home observation")
            check(!visible(model, clip.id) && !shelf(model, .continueWatching).contains(clip.id),
                  "Home shelf model and All hide only the dismissed card")
            check(model.positions.position(for: clip.id) == saved && model.resumePoint(for: clip) == 30,
                  "Library resume and exact stored timestamp unchanged")
            guard let record = defaults.data(forKey: "positions.v1") else { fatalError("No stored fixture") }
            let oldReader = try JSONDecoder().decode(Legacy.self, from: record)
            check(oldReader.positions[clip.id] == saved,
                  "older reader can still decode the position")
            check(model.positions.fraction(for: clip.id) == 1.0 / 3 && !model.positions.isWatched(clip.id),
                  "progress and unwatched state preserved")
            check([ShelfKind.recent, .pinned, .tag("Fixture")].allSatisfy { shelf(model, $0).contains(clip.id) },
                  "Recent/Pinned/tag still contain the item")
            check(model.positions.isWatched("already-watched") && model.resumePoint(for: second) == 14,
                  "other watched history and online position unaffected")
            model.positions.dismissFromContinueWatching(processing.id)
            check(!visible(model, processing.id) && shelf(model, .processing).contains(processing.id),
                  "processing collection is unaffected by shelf-only dismissal")
        case "relaunch":
            let model = makeModel()
            check(!visible(model, clip.id) && model.resumePoint(for: clip) == 30,
                  "fresh process: card still hidden and Library resumes at 00:30")
            for seconds in [30.0, 30.1, 34, 39.9] {
                model.positions.record(itemID: clip.id, seconds: seconds, duration: 90)
            }
            check(!visible(model, clip.id) && model.resumePoint(for: clip) == 39.9,
                  "repeated and small saves preserve hiding without disabling progress")
            model.positions.record(itemID: clip.id, seconds: 40, duration: 90)
            check(visible(model, clip.id) && model.resumePoint(for: clip) == 40,
                  "10 s displacement from dismissal brings back the real updated card")
        case "moved":
            let model = makeModel()
            let id = clip.id
            check(visible(model, id) && model.resumePoint(for: clip) == 40, "fresh process retains returned card and new position")
            model.positions.dismissFromContinueWatching(id)
            model.positions.record(itemID: id, seconds: 20, duration: 90)
            check(visible(model, id), "substantive backward seek with a valid saved point also returns the card")
            model.positions.dismissFromContinueWatching(id)
            model.positions.record(itemID: id, seconds: 20, duration: 120)
            check(!model.positions.isDismissedFromContinueWatching(id), "duration mismatch retires the previous file dismissal")
            model.positions.dismissFromContinueWatching(id)
            model.positions.record(itemID: id, seconds: 119, duration: 120)
            check(model.positions.position(for: id) == nil && model.positions.isWatched(id)
                    && !model.positions.isDismissedFromContinueWatching(id), "finish keeps ordinary watched/reset behavior")
            model.positions.record(itemID: id, seconds: 25, duration: 90)
            model.positions.dismissFromContinueWatching(id)
            model.positions.markWatched(id)
            check(model.positions.isWatched(id) && !model.positions.isDismissedFromContinueWatching(id),
                  "explicit mark-watched retires resume and shelf dismissal")
            model.positions.clear(id)
            check(model.positions.position(for: id) == nil && !model.positions.isWatched(id), "mark-unwatched still deliberately resets")
            model.positions.clearAll()
            check(!model.positions.isDismissedFromContinueWatching(processing.id) && model.resumePoint(for: second) == 14,
                  "clearing paired history retires dismissals but preserves phone-link history")
        default: fatalError("Invalid synthetic phase")
        }
        precondition(defaults.synchronize(), "Synthetic receipt wasn't flushed before process exit")
    }
}
