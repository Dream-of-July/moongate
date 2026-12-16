import Foundation
import IrohLib
import MoongateRemoteCore
import MoongateRemoteKit
import Observation
import UIKit

/// Everything the screens show: the pairing, the connection, the Mac's
/// library and its tasks. One per app.
@MainActor
@Observable
final class AppModel {
    enum Link: Equatable {
        /// Never paired, or the pairing was removed.
        case unpaired
        case connecting
        case online
        /// Paired, but the Mac cannot be reached now. Shows the cached library.
        case offline(String)
    }

    private(set) var link: Link
    /// A background attempt to reach the Mac is running. `link` stays
    /// `.offline` meanwhile, so the screens do not blink on every retry.
    private(set) var isRetrying = false
    private(set) var pairing: StoredPairing?
    private(set) var host: HelloReply?
    private(set) var library: LibrarySnapshot?
    private(set) var tasks: [RemoteTask] = []
    private(set) var route: RemoteRoute?
    /// One sentence about the last pairing attempt.
    private(set) var pairingMessage: String?
    private(set) var isPairing = false
    /// Set when the Mac said it no longer knows this phone.
    private(set) var wasForgotten = false
    /// "解除配对" is telling the Mac; the sheet shows a spinner meanwhile.
    private(set) var isForgetting = false
    /// A pairing link opened while already paired, waiting for the person
    /// to say yes: pairing again replaces this Mac.
    private(set) var pendingInvite: PairingInvite?

    let positions = PositionStore()
    let covers = CoverStore()
    let bridge = LoopbackBridge()

    @ObservationIgnored private var endpoint: Endpoint?
    @ObservationIgnored private var binding: Task<Endpoint, Error>?
    @ObservationIgnored private(set) var client: RemoteClient?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var routeTask: Task<Void, Never>?
    @ObservationIgnored private var libraryTask: Task<Void, Never>?
    /// A refetch after the Mac said the library changed. It runs beside the
    /// events loop so task progress keeps arriving meanwhile.
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var retryDelay = AppModel.firstRetry
    /// The attempt now talking to the network, if any (not one waiting to retry).
    @ObservationIgnored private var attemptInFlight: Int?
    @ObservationIgnored private var attemptCount = 0
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var started = false

    private static let firstRetry: Double = 2
    private static let longestRetry: Double = 30

    /// The few sentences about the link that may reach the screen.
    private enum Words {
        static let unreachable = "连不上 Mac，请确认 Mac 开着、月之门在运行"
        static let lost = "和 Mac 的连接断了"
        static let pairAgain = "配对没完成，请再扫一次 Mac 上的二维码"
        static let codeExpired = "二维码过期了，请在 Mac 上重新生成"
        static let updatePhone = "请更新手机上的月之门"
        static let updateMac = "请更新 Mac 上的月之门"
    }

    /// A request made while no Mac is connected.
    private struct NotConnected: Error {}

    init() {
        let stored = StoredPairing.load()
        pairing = stored
        library = stored == nil ? nil : LibraryCache.load()
        link = stored == nil ? .unpaired : .connecting
        // The bridge must know the files before the first play, which can
        // come before the fresh library does.
        if let library { bridge.update(files: library.items.flatMap(\.files)) }
        covers.fetch = { [weak self] itemID, width in
            guard let client = await self?.client else { throw NotConnected() }
            return try await client.cover(itemID: itemID, maxPixelWidth: width)
        }
    }

    var items: [RemoteItem] { library?.items ?? [] }
    var isOnline: Bool { link == .online }
    func can(_ capability: HostCapability) -> Bool { isOnline && host?.capabilities.contains(capability) == true }
    func item(_ id: String) -> RemoteItem? { items.first { $0.id == id } }

    /// The Mac's app is older than this one: some things are hidden until
    /// it is updated.
    var macNeedsUpdate: Bool {
        guard isOnline, let host else { return false }
        return host.protocolVersion < RemoteProtocol.version
            || !HostCapability.allCases.allSatisfy(host.capabilities.contains)
    }

    /// The Mac's app is newer than this one: retrying will not help.
    var phoneNeedsUpdate: Bool { link == .offline(Words.updatePhone) }

    /// The one line for a Mac that cannot be used now. Every offline place
    /// shows it, and offers 重试 only when `canRetry`.
    var offlineTitle: String { phoneNeedsUpdate ? Words.updatePhone : "Mac 未连接" }
    var canRetry: Bool { !phoneNeedsUpdate }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.backgroundedAt = Date() }
        }
        // Connecting does not wait for the local bridge: only playback needs it.
        Task { try? await bridge.start() }
        connect()
    }

    /// Back in the foreground: the system may have taken the bridge's socket
    /// and the connection while the app slept.
    func becameActive() {
        guard pairing != nil else { return }
        bridge.restartIfNeeded()
        let away = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
        backgroundedAt = nil

        guard let client else {
            // Reconnect now instead of waiting out the backoff.
            if attemptInFlight == nil {
                retryDelay = Self.firstRetry
                attempt(quietly: link != .connecting)
            }
            return
        }
        if client.closeReason != nil {
            dropConnection(reason: Words.lost)
        } else if away > 30 {
            // After a long sleep a dead connection can still look open.
            checkTask?.cancel()
            checkTask = Task {
                do {
                    let reply = try await client.hello(DeviceInfo.hello, within: 3)
                    if self.client === client, !reply.paired { forgetLocally(becauseMacForgot: true) }
                } catch is CancellationError {
                } catch let failure as RemoteFailure {
                    // The Mac answered, so the link is alive.
                    if self.client === client, failure.code == .notPaired { forgetLocally(becauseMacForgot: true) }
                } catch {
                    if self.client === client { dropConnection(reason: Words.lost) }
                }
            }
        }
    }

    private func ensureEndpoint() async throws -> Endpoint {
        if let endpoint { return endpoint }
        // Pairing and connecting can ask at the same moment: bind once.
        if let binding { return try await binding.value }
        let task = Task { try await RemoteClient.bindEndpoint(secretKey: try DeviceKey.load()) }
        binding = task
        defer { binding = nil }
        let ep = try await task.value
        endpoint = ep
        return ep
    }

    /// The first attempt, or one the person asked for: shows "connecting".
    func connect() {
        attempt(quietly: false)
    }

    /// `quietly` for automatic retries: the screens keep saying offline
    /// until the Mac answers.
    private func attempt(quietly: Bool) {
        guard let pairing else { return }
        connectTask?.cancel()
        if link != .online {
            isRetrying = quietly
            if !quietly { link = .connecting }
        }
        attemptCount += 1
        let id = attemptCount
        attemptInFlight = id
        connectTask = Task {
            defer { if attemptInFlight == id { attemptInFlight = nil } }
            do {
                let ep = try await ensureEndpoint()
                let client = try await RemoteClient.connect(endpoint: ep, ticket: pairing.ticket)
                let hello: HelloReply
                do {
                    try Task.checkCancellation()
                    hello = try await client.hello(DeviceInfo.hello, within: 8)
                    // A newer attempt, or "解除配对", may have taken over meanwhile.
                    try Task.checkCancellation()
                } catch {
                    client.close()
                    throw error
                }
                guard hello.paired else {
                    client.close()
                    forgetLocally(becauseMacForgot: true)
                    return
                }
                guard hello.protocolVersion <= RemoteProtocol.version else {
                    client.close()
                    // Retrying cannot help until the app is updated.
                    dropConnection(reason: Words.updatePhone, retry: false)
                    return
                }
                adopt(client, hello: hello)
            } catch is CancellationError {
            } catch let failure as RemoteFailure where failure.code == .notPaired {
                forgetLocally(becauseMacForgot: true)
            } catch {
                dropConnection(reason: Self.describe(error))
            }
        }
    }

    private func adopt(_ client: RemoteClient, hello: HelloReply) {
        if self.client !== client { self.client?.close() }
        self.client = client
        host = hello
        link = .online
        isRetrying = false
        retryDelay = Self.firstRetry
        noteRoute(client.route)
        bridge.update(client: client)
        if var p = pairing, p.hostName != hello.hostName {
            p.hostName = hello.hostName
            p.save()
            pairing = p
        }
        startEvents(client)
        startRouteWatch(client)
        startLibraryLoad(client)
    }

    /// `retry: false` when trying again cannot help (the app needs an update).
    private func dropConnection(reason: String, retry: Bool = true) {
        let wasOnline = link == .online
        client?.close()
        client = nil
        bridge.update(client: nil)
        connectTask?.cancel()
        eventsTask?.cancel()
        routeTask?.cancel()
        libraryTask?.cancel()
        cancelRefresh()
        checkTask?.cancel()
        noteRoute(nil)
        tasks = []
        isRetrying = false
        guard pairing != nil else { return }
        guard retry else {
            link = .offline(reason)
            return
        }
        // Straight after a live link, try once more before saying offline:
        // a stale path after the app comes back often fails once and then
        // connects. Every later retry is quiet, under `.offline`.
        link = wasOnline ? .connecting : .offline(reason)
        let delay = wasOnline ? 0.5 : retryDelay
        if !wasOnline { retryDelay = min(retryDelay * 2, Self.longestRetry) }
        connectTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            attempt(quietly: !wasOnline)
        }
    }

    private func startEvents(_ client: RemoteClient) {
        eventsTask?.cancel()
        guard host?.capabilities.contains(.events) == true else { return }
        eventsTask = Task {
            do {
                for try await event in client.events() {
                    switch event {
                    case let .library(revision):
                        if revision != library?.revision { refreshSoon() }
                    case let .tasks(list):
                        tasks = list
                    case .closing:
                        // The Mac's own wording stays off the screen.
                        if self.client === client { dropConnection(reason: Words.lost) }
                        return
                    }
                }
                if self.client === client { dropConnection(reason: Words.lost) }
            } catch is CancellationError {
            } catch {
                if self.client === client { dropConnection(reason: Self.describe(error)) }
            }
        }
    }

    private func startRouteWatch(_ client: RemoteClient) {
        routeTask?.cancel()
        routeTask = Task {
            while !Task.isCancelled, self.client === client {
                if client.closeReason != nil {
                    dropConnection(reason: Words.lost)
                    return
                }
                noteRoute(client.route)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// The screens only care whether the path is direct or not. The round
    /// trip time changes every poll, and each assignment redraws observers.
    private func noteRoute(_ new: RemoteRoute?) {
        if new?.kind != route?.kind { route = new }
    }

    /// Fetches the library for a fresh link. A failure here keeps the link
    /// (playback and tasks still work) and only the fetch is tried again.
    private func startLibraryLoad(_ client: RemoteClient) {
        libraryTask?.cancel()
        libraryTask = Task {
            var wait = Self.firstRetry
            while !Task.isCancelled, self.client === client {
                if (try? await refreshLibrary()) != nil { return }
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                wait = min(wait * 2, Self.longestRetry)
            }
        }
    }

    /// One refetch at a time; a change announced while one runs gets one
    /// more after it.
    private func refreshSoon() {
        guard refreshTask == nil else {
            refreshAgain = true
            return
        }
        refreshGeneration += 1
        let generation = refreshGeneration
        refreshTask = Task {
            repeat {
                refreshAgain = false
                try? await refreshLibrary()
            } while refreshAgain && !Task.isCancelled
            if refreshGeneration == generation { refreshTask = nil }
        }
    }

    private func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshAgain = false
        refreshGeneration += 1
    }

    func refreshLibrary() async throws {
        guard let client else { return }
        let snapshot = try await client.library()
        // The Mac may have been forgotten or swapped while this was in flight.
        guard self.client === client else { return }
        bridge.update(files: snapshot.items.flatMap(\.files))
        guard snapshot != library else { return }
        library = snapshot
        LibraryCache.save(snapshot)
    }

    // MARK: Pairing

    /// The system opened a moongate:// link. While paired, pairing again
    /// replaces this Mac, so it waits for the person's yes
    /// (`pendingInvite`); a link that cannot work says so (`linkMessage`).
    func open(link text: String) {
        guard pairing != nil else { return pair(with: text) }
        guard !isPairing else { return }
        guard let invite = PairingInvite(url: text) else {
            pairingMessage = "这不是月之门的配对二维码"
            return
        }
        guard invite.expiresAt > Date() else {
            pairingMessage = Words.codeExpired
            return
        }
        pendingInvite = invite
    }

    /// The person's answer to `pendingInvite`.
    func answerPendingInvite(pair yes: Bool) {
        guard let invite = pendingInvite else { return }
        pendingInvite = nil
        if yes { pair(with: invite.url) }
    }

    /// A pairing failure to show while the main screens are up, where the
    /// pairing screen's own line is not on screen.
    var linkMessage: String? { pairing == nil ? nil : pairingMessage }

    func dismissLinkMessage() { pairingMessage = nil }

    /// From the camera, a pasted link or the system opening a moongate:// URL.
    func pair(with text: String) {
        guard !isPairing else { return }
        guard let invite = PairingInvite(url: text) else {
            pairingMessage = "这不是月之门的配对二维码"
            return
        }
        guard invite.expiresAt > Date() else {
            pairingMessage = Words.codeExpired
            return
        }
        isPairing = true
        pairingMessage = nil
        Task {
            defer { isPairing = false }
            do {
                let ep = try await ensureEndpoint()
                let client = try await RemoteClient.connect(endpoint: ep, ticket: invite.ticket)
                let reply: PairReply
                let hello: HelloReply
                do {
                    let request = PairRequest(code: invite.code, deviceName: DeviceInfo.name, deviceModel: DeviceInfo.model)
                    reply = try await withHardDeadline(15, "配对") { try await client.pair(request) }
                    hello = try await client.hello(DeviceInfo.hello, within: 8)
                } catch {
                    client.close()
                    throw error
                }
                let stored = StoredPairing(hostID: client.hostID, hostName: reply.hostName, ticket: invite.ticket, pairedAt: Date())
                stored.save()
                // After the Mac dropped this phone `pairing` is gone, but the
                // history kept for that Mac is still here.
                if (pairing?.hostID ?? StoredPairing.previousHostID) != stored.hostID {
                    // Another Mac: nothing kept from the old one applies.
                    clearMacData()
                }
                StoredPairing.previousHostID = nil
                pairing = stored
                wasForgotten = false
                connectTask?.cancel()
                guard hello.protocolVersion <= RemoteProtocol.version else {
                    client.close()
                    dropConnection(reason: Words.updatePhone, retry: false)
                    return
                }
                adopt(client, hello: hello)
            } catch {
                pairingMessage = Self.describePairing(error)
            }
        }
    }

    /// Removes the pairing on both ends when the Mac is reachable.
    func forgetMac() {
        guard !isForgetting else { return }
        isForgetting = true
        let client = self.client
        Task {
            // Tell the Mac when it is there, but never keep the person
            // waiting on a Mac that does not answer.
            if let client, client.closeReason == nil {
                try? await withHardDeadline(3, "解除配对") { try await client.unpair() }
            }
            forgetLocally(becauseMacForgot: false)
            isForgetting = false
        }
    }

    private func forgetLocally(becauseMacForgot: Bool) {
        connectTask?.cancel()
        eventsTask?.cancel()
        routeTask?.cancel()
        libraryTask?.cancel()
        cancelRefresh()
        checkTask?.cancel()
        client?.close()
        client = nil
        bridge.update(client: nil)
        if becauseMacForgot {
            // The Mac dropped this phone (removed in its settings, or a new
            // phone restored from a backup without the old key). Pairing
            // that Mac again should find the watch history still here;
            // `pair` clears it if a different Mac is paired instead. A
            // second "not paired" from a call still in flight finds
            // `pairing` already gone and keeps what the first one kept.
            if let pairing { StoredPairing.previousHostID = pairing.hostID }
            library = nil
            bridge.update(files: [])
        } else {
            // The person's own 解除配对: nothing about that Mac stays.
            StoredPairing.previousHostID = nil
            clearMacData()
        }
        StoredPairing.clear()
        pairing = nil
        host = nil
        tasks = []
        route = nil
        isRetrying = false
        pairingMessage = nil
        wasForgotten = becauseMacForgot
        link = .unpaired
    }

    /// Everything kept about one Mac's videos: the library, covers and
    /// where each video was left.
    private func clearMacData() {
        LibraryCache.clear()
        library = nil
        covers.clearAll()
        positions.clearAll()
        bridge.update(files: [])
    }

    // MARK: Adding and tasks

    /// Tasks still worth showing: running, waiting or failed.
    var openTasks: [RemoteTask] {
        tasks.filter { $0.state != .done && $0.state != .cancelled }
    }

    /// The task to show in the bottom bar: one that needs the person first,
    /// then the one furthest along.
    var leadTask: RemoteTask? {
        let open = openTasks
        return open.first { $0.attention != nil || $0.state == .failed }
            ?? open.filter { $0.state == .running }.max { ($0.progress ?? 0) < ($1.progress ?? 0) }
            ?? open.first
    }

    func task(forItem id: String) -> RemoteTask? {
        openTasks.first { $0.itemID == id }
    }

    func addOptions() async throws -> AddOptions {
        guard let client else { throw NotConnected() }
        return try await client.addOptions()
    }

    func previewAdd(_ request: AddRequest) async throws -> AddPreview {
        guard let client else { throw NotConnected() }
        return try await client.previewAdd(request)
    }

    func add(_ request: AddRequest) async throws -> AddReply {
        guard let client else { throw NotConnected() }
        return try await client.add(request)
    }

    /// Sends one control. The task list updates from the Mac's next event.
    /// `paidStepsConfirmed` only after the person said yes to an action in
    /// `task.paidActions`.
    /// `confirming` is the paid plan the person just said yes to; it goes
    /// to the Mac as is, so the Mac can refuse a plan that changed since.
    /// `confirmPaid` is itself the yes and is always sent as one.
    func control(_ task: RemoteTask, _ action: RemoteTask.Action, confirming plan: RemoteTask.PaidPlan? = nil) async throws {
        guard let client else { throw NotConnected() }
        let request: ControlRequest
        if let plan, plan.action == action {
            request = ControlRequest(taskID: task.id, confirming: plan)
        } else {
            request = ControlRequest(taskID: task.id, action: action, paidStepsConfirmed: action == .confirmPaid)
        }
        _ = try await client.control(request)
    }

    // MARK: Helpers

    /// The video's subtitles from the Mac. Right after the app comes back the
    /// link may still be coming up, so a failed fetch is tried twice more
    /// (after 1 s, then 3 s) before the player says they did not load.
    func subtitles(for item: RemoteItem) async -> RemoteSubtitles? {
        guard !item.subtitleTracks.isEmpty else { return nil }
        for wait in [0, 1, 3] {
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                if Task.isCancelled { return nil }
            }
            // Read each time: the client is replaced when the link comes back.
            if let client, let loaded = try? await client.subtitles(itemID: item.id) { return loaded }
        }
        return nil
    }

    /// One plain sentence for any failure. Only the sentences written here
    /// reach the screen: never system text, a path, or the Mac's own wording.
    static func describe(_ error: Error) -> String {
        switch error {
        case let failure as RemoteFailure:
            switch failure.code {
            case .notPaired: return "这部手机还没和 Mac 配对"
            case .pairingClosed: return Words.codeExpired
            case .pairingCodeWrong: return Words.pairAgain
            case .notFound: return "Mac 上找不到了，可能已被移走或删除"
            case .unsupported, .versionTooNew: return Words.updateMac
            case .needsPaidConfirmation: return "这一步要付费，需要单独确认"
            case .refused: return "现在不能这样操作"
            case .outOfRange, .badRequest: return "这次没成功，请再试一次"
            case .hostError: return "Mac 那边出了点问题，请稍后再试"
            }
        case let transport as RemoteTransportError:
            switch transport {
            case .badReply: return "请把手机和 Mac 上的月之门都更新到最新"
            case .timeout, .closedEarly: return Words.unreachable
            }
        case is DeviceKeyError:
            return "手机没准备好，请重新打开月之门再试"
        default:
            return Words.unreachable
        }
    }

    /// While pairing, anything that is not clearly the network means the
    /// scan did not take: scanning again is the one thing to do.
    private static func describePairing(_ error: Error) -> String {
        switch error {
        case is RemoteFailure, is RemoteTransportError, is DeviceKeyError: return describe(error)
        default: return Words.pairAgain
        }
    }
}
