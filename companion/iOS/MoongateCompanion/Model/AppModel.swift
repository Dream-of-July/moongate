import Foundation
import IrohLib
import MoongateRemoteCore
import MoongateRemoteKit
import Observation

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

    let positions = PositionStore()
    let covers = CoverStore()
    let bridge = LoopbackBridge()

    @ObservationIgnored private var endpoint: Endpoint?
    @ObservationIgnored private(set) var client: RemoteClient?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var routeTask: Task<Void, Never>?
    @ObservationIgnored private var retryDelay: Double = 1

    init() {
        let stored = StoredPairing.load()
        pairing = stored
        library = stored == nil ? nil : LibraryCache.load()
        link = stored == nil ? .unpaired : .connecting
        covers.fetch = { [weak self] itemID, width in
            guard let client = await self?.client else { throw RemoteFailure(.hostError, "Mac 不在线") }
            return try await client.cover(itemID: itemID, maxPixelWidth: width)
        }
    }

    var items: [RemoteItem] { library?.items ?? [] }
    var isOnline: Bool { link == .online }
    func can(_ capability: HostCapability) -> Bool { isOnline && host?.capabilities.contains(capability) == true }
    func item(_ id: String) -> RemoteItem? { items.first { $0.id == id } }

    // MARK: Lifecycle

    func start() {
        Task {
            try? await bridge.start()
            if pairing != nil { connect() }
        }
    }

    /// Back in the foreground: reconnect at once instead of waiting out the
    /// backoff.
    func becameActive() {
        guard pairing != nil else { return }
        if client == nil || client?.closeReason != nil {
            retryDelay = 1
            connect()
        }
    }

    private func ensureEndpoint() async throws -> Endpoint {
        if let endpoint { return endpoint }
        let ep = try await RemoteClient.bindEndpoint(secretKey: try DeviceKey.load())
        endpoint = ep
        return ep
    }

    func connect() {
        guard let pairing else { return }
        connectTask?.cancel()
        if link != .online { link = .connecting }
        connectTask = Task {
            do {
                let ep = try await ensureEndpoint()
                let client = try await RemoteClient.connect(endpoint: ep, ticket: pairing.ticket)
                try Task.checkCancellation()
                let hello = try await client.hello(DeviceInfo.hello)
                guard hello.paired else {
                    client.close()
                    forgetLocally(becauseMacForgot: true)
                    return
                }
                if hello.protocolVersion > RemoteProtocol.version {
                    client.close()
                    link = .offline("Mac 上的月之门比这个 App 新，请更新 App")
                    return
                }
                adopt(client, hello: hello)
                try await refreshLibrary()
            } catch is CancellationError {
            } catch {
                dropConnection(reason: Self.describe(error))
            }
        }
    }

    private func adopt(_ client: RemoteClient, hello: HelloReply) {
        self.client?.close()
        self.client = client
        host = hello
        link = .online
        retryDelay = 1
        route = client.route
        bridge.update(client: client)
        if var p = pairing, p.hostName != hello.hostName {
            p.hostName = hello.hostName
            p.save()
            pairing = p
        }
        startEvents(client)
        startRouteWatch(client)
    }

    private func dropConnection(reason: String) {
        client?.close()
        client = nil
        bridge.update(client: nil)
        eventsTask?.cancel()
        routeTask?.cancel()
        route = nil
        tasks = []
        guard pairing != nil else { return }
        // A first failure retries quietly: a stale path after the app comes
        // back often fails once and then connects.
        link = retryDelay <= 1 ? .connecting : .offline(reason)
        let delay = retryDelay <= 1 ? 0.5 : retryDelay
        retryDelay = min(retryDelay * 2, 30)
        connectTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            connect()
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
                        if revision != library?.revision { try? await refreshLibrary() }
                    case let .tasks(list):
                        tasks = list
                    case let .closing(reason):
                        dropConnection(reason: reason)
                        return
                    }
                }
                if self.client === client { dropConnection(reason: "和 Mac 的连接断了") }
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
                route = client.route
                if client.closeReason != nil {
                    dropConnection(reason: "和 Mac 的连接断了")
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func refreshLibrary() async throws {
        guard let client else { return }
        let snapshot = try await client.library()
        library = snapshot
        LibraryCache.save(snapshot)
        bridge.update(files: snapshot.items.flatMap(\.files))
    }

    // MARK: Pairing

    /// From the camera, a pasted link or the system opening a moongate:// URL.
    func pair(with text: String) {
        guard let invite = PairingInvite(url: text) else {
            pairingMessage = "这不是月之门的配对二维码"
            return
        }
        guard invite.expiresAt > Date() else {
            pairingMessage = "这个二维码已过期，请在 Mac 上重新显示"
            return
        }
        isPairing = true
        pairingMessage = nil
        Task {
            defer { isPairing = false }
            do {
                let ep = try await ensureEndpoint()
                let client = try await RemoteClient.connect(endpoint: ep, ticket: invite.ticket)
                let reply = try await client.pair(PairRequest(code: invite.code, deviceName: DeviceInfo.name, deviceModel: DeviceInfo.model))
                let hello = try await client.hello(DeviceInfo.hello)
                let stored = StoredPairing(hostID: client.hostID, hostName: reply.hostName, ticket: invite.ticket, pairedAt: Date())
                stored.save()
                if pairing?.hostID != stored.hostID {
                    LibraryCache.clear()
                    library = nil
                }
                pairing = stored
                wasForgotten = false
                adopt(client, hello: hello)
                try await refreshLibrary()
            } catch {
                pairingMessage = Self.describe(error)
            }
        }
    }

    /// Removes the pairing on both ends when the Mac is reachable.
    func forgetMac() {
        let client = self.client
        Task {
            try? await client?.unpair()
            forgetLocally(becauseMacForgot: false)
        }
    }

    private func forgetLocally(becauseMacForgot: Bool) {
        connectTask?.cancel()
        eventsTask?.cancel()
        routeTask?.cancel()
        client?.close()
        client = nil
        bridge.update(client: nil)
        StoredPairing.clear()
        LibraryCache.clear()
        covers.clearAll()
        pairing = nil
        host = nil
        library = nil
        tasks = []
        route = nil
        wasForgotten = becauseMacForgot
        link = .unpaired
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
        guard let client else { throw RemoteFailure(.hostError, "Mac 未连接") }
        return try await client.addOptions()
    }

    func previewAdd(_ request: AddRequest) async throws -> AddPreview {
        guard let client else { throw RemoteFailure(.hostError, "Mac 未连接") }
        return try await client.previewAdd(request)
    }

    func add(_ request: AddRequest) async throws -> AddReply {
        guard let client else { throw RemoteFailure(.hostError, "Mac 未连接") }
        return try await client.add(request)
    }

    /// Sends one control. The task list updates from the Mac's next event.
    /// `paidStepsConfirmed` only after the person said yes to an action in
    /// `task.paidActions`.
    func control(_ task: RemoteTask, _ action: RemoteTask.Action, paidStepsConfirmed: Bool = false) async throws {
        guard let client else { throw RemoteFailure(.hostError, "Mac 未连接") }
        _ = try await client.control(ControlRequest(taskID: task.id, action: action, paidStepsConfirmed: paidStepsConfirmed))
    }

    // MARK: Helpers

    func subtitles(for item: RemoteItem) async -> RemoteSubtitles? {
        guard !item.subtitleTracks.isEmpty, let client else { return nil }
        return try? await client.subtitles(itemID: item.id)
    }

    static func describe(_ error: Error) -> String {
        if let f = error as? RemoteFailure { return f.message }
        if let t = error as? RemoteTransportError {
            switch t {
            case .timeout: return "连不上 Mac：确认 Mac 开着、月之门在运行"
            default: return t.description
            }
        }
        return "连不上 Mac：确认 Mac 开着、月之门在运行"
    }
}
