import Foundation
import IrohLib
import MoongateStream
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

    enum TaskFeed: Equatable {
        case unavailable, syncing, current, needsReconnect
    }

    private(set) var link: Link
    private(set) var taskFeed: TaskFeed = .unavailable
    /// A background attempt to reach the Mac is running. `link` stays
    /// `.offline` meanwhile, so the screens do not blink on every retry.
    private(set) var isRetrying = false
    private(set) var pairing: StoredPairing?
    @ObservationIgnored private var savePairingEpoch = UUID()
    private(set) var host: HelloReply?
    private(set) var library: LibrarySnapshot?
    private var libraryLoad = LibraryLoadState()
    var libraryPhase: LibraryLoadState.Phase { libraryLoad.phase }
    var libraryUnavailable: Bool { isOnline && libraryPhase == .failed }
    var libraryNeedsRetry: Bool { libraryUnavailable || (isOnline && libraryPhase == .stale) }
    var libraryIsReading: Bool { libraryLoad.isReading }
    /// Cached library cards are useful offline but don't prove active work.
    private var hasCurrentLibrarySnapshot = false
    private var processingReceipt: ContinuousClock.Instant?
    @ObservationIgnored private var processingExpiry: Task<Void, Never>?
    @ObservationIgnored private var processingCohorts = PhoneProcessing.Cohorts()
    @ObservationIgnored private var processingCheckAfterGreeting = false
    private var processingLibraryCohorts: [String: UUID] = [:]
    private var processingInventory = PhoneProcessing.Inventory()
    @ObservationIgnored private var processingReadsInFlight: [UInt64: [String: UUID]] = [:]
    @ObservationIgnored private var processingChecks = PhoneProcessing.Checks()
    @ObservationIgnored private var libraryReadOrder: UInt64 = 0
    @ObservationIgnored private var appliedLibraryRead: UInt64 = 0
    private let downloadActivity = DownloadActivity()
    private(set) var tasks: [RemoteTask] = [] {
        didSet { downloadActivity.sync(tasks) }
    }
    @ObservationIgnored private var controlFlights = RemoteControlFlights()
    /// A visible task snapshot can outlive the connection that sent it.
    @ObservationIgnored private weak var taskSnapshotClient: RemoteClient?
    private(set) var route: RemoteRoute?
    /// Video bytes go straight over the local network (`RemoteClient.joinLan`).
    private(set) var isOnLan = false
    /// One sentence about the last pairing attempt.
    private var latestPairingMessage: String?
    private(set) var externalFirstPairingFeedback = ExternalFirstPairingFeedback()
    private(set) var pairingMessage: String? {
        get { externalFirstPairingFeedback.inlineMessage ?? latestPairingMessage }
        set { latestPairingMessage = newValue }
    }
    private(set) var isPairing = false
    /// Set when the Mac said it no longer knows this phone.
    private(set) var wasForgotten = false
    /// "解除配对" is telling the Mac; the sheet shows a spinner meanwhile.
    private(set) var isForgetting = false
    /// A pairing link opened while already paired, waiting for the person
    /// to say yes: pairing again replaces this Mac.
    private(set) var pendingInvite: PairingInvite?

    let positions = PositionStore()
    let onlinePositions = PositionStore(key: "online.positions.v1")

    func history(for item: RemoteItem) -> PositionStore {
        item.isStream ? onlinePositions : positions
    }

    let streams = StreamShelf()
    var openedLibrary = UUID()
    let covers = CoverStore()
    /// 存到手机: one copy at a time, kept going when its sheet closes.
    let saver = PhoneSaver()
    /// The videos 存到手机 kept here, which play with the Mac away.
    let downloads = DownloadStore()
    @ObservationIgnored private(set) lazy var videoImport = PhoneVideoImport(host: self)
    let macRemoval = PhoneMacRemoval()
    @ObservationIgnored private var uploads: [String: Task<Void, Never>] = [:]
    let bridge = LoopbackBridge()

    @ObservationIgnored private var endpoint: Endpoint?
    @ObservationIgnored private var binding: Task<Endpoint, Error>?
    @ObservationIgnored private(set) var client: RemoteClient?
    private var addConnectionEpoch = UUID()
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var taskGreetingDeadline: Task<Void, Never>?
    @ObservationIgnored private var routeTask: Task<Void, Never>?
    @ObservationIgnored private var libraryTask: Task<Void, Never>?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var retryDelay = AppModel.firstRetry
    /// The attempt now talking to the network, if any (not one waiting to retry).
    @ObservationIgnored private var attemptInFlight: Int?
    @ObservationIgnored private var attemptCount = 0
    @ObservationIgnored private var backgroundedAt: Date?
    @ObservationIgnored private var started = false

    private static let firstRetry: Double = 2
    private static let longestRetry: Double = 30
    private static let taskGreetingWait: Duration = .seconds(8)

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
        libraryLoad.reset(cachedRevision: library?.revision)
        // The bridge must know the files before the first play, which can
        // come before the fresh library does.
        if let library { bridge.update(files: library.items.flatMap(\.files)) }
        downloadActivity.model = self
        covers.fetch = { [weak self] itemID, width in
            // A video imported here has no Mac to ask.
            if let self, self.downloads.download(itemID)?.item.coverRevision == PhoneVideoCopy.coverRevision,
               let url = self.downloads.videoURL(itemID) {
                return try await PhoneVideoCopy.cover(url, width: width)
            }
            guard let client = try await self?.connectedClient(for: itemID) else { throw NotConnected() }
            return try await client.cover(itemID: itemID, maxPixelWidth: width)
        }
    }

    /// The Mac's videos, then any kept on this phone that the Mac no longer
    /// lists: they are still here and still play.
    var items: [RemoteItem] {
        let online = streams.entries.map { entry in
            RemoteItem(id: entry.id, title: entry.title, site: entry.site + " · 在线", addedAt: entry.added,
                       updatedAt: entry.added, duration: onlinePositions.position(for: entry.id)?.duration,
                       sourceURL: entry.url, canReprocess: false)
        }
        let listed = online + (library?.items ?? []).filter { !$0.isStream }
        guard !downloads.downloads.isEmpty else { return listed }
        let ids = Set(listed.map(\.id))
        let kept = downloads.downloads.values
            .filter { !ids.contains($0.item.id) }
            .sorted { $0.savedAt > $1.savedAt }
            .map(\.item)
        return listed + kept
    }

    /// The Mac still has it: a copy kept here can be made again.
    func isListedOnMac(_ item: RemoteItem) -> Bool { library?.items.contains { $0.id == item.id } ?? false }

    /// Plays now: the Mac is there, or the video is kept on this phone.
    func canPlay(_ item: RemoteItem) -> Bool { item.isStream || isOnline || downloads.has(item.id) }
    var isOnline: Bool { link == .online }

    private var processingProjection: PhoneProcessing.Projection? {
        // A connected older Mac can still supply the library, but without
        // live task updates there is no honest active shelf. All keeps its cards.
        guard isOnline, hasCurrentLibrarySnapshot, taskFeed == .current, processingInventory.target == nil,
              libraryPhase == .loaded,
              let client, taskSnapshotClient === client, let library,
              PhoneProcessing.isRecent(processingReceipt) else {
            return nil
        }
        let confirmed = processingCohorts.confirmedItems(by: processingLibraryCohorts)
        return PhoneProcessing.project(library.items, liveTasks: tasks, confirmedItems: confirmed)
    }

    var processingItems: [RemoteItem] { processingProjection?.active ?? [] }

    var processingUnconfirmed: Bool {
        if let processingProjection { return !processingProjection.unconfirmed.isEmpty }
        return true
    }

    var canCheckProcessing: Bool {
        isOnline && !isForgetting && taskFeed != .syncing && host?.capabilities.contains(.events) == true
    }

    func checkProcessing() {
        guard canCheckProcessing, let client else { return }
        // The usual subscription starts with a complete current task list.
        // A healthy Hello or a library reply alone cannot replace it.
        startEvents(client)
        processingCheckAfterGreeting = true
    }

    // A paused feature must neither start work on reconnect nor prompt an
    // update when a Mac on the same beta also omits that capability.
    private static let enabledCapabilities = BetaFeatures.summaryRequests

    func can(_ capability: HostCapability) -> Bool {
        if capability == .control, taskFeed != .current { return false }
        return isOnline && Self.enabledCapabilities.contains(capability) && host?.capabilities.contains(capability) == true
    }

    func item(_ id: String) -> RemoteItem? { items.first { $0.id == id } }

    /// The Mac's app is older than this one: some things are hidden until
    /// it is updated.
    var macNeedsUpdate: Bool {
        guard isOnline, let host else { return false }
        return host.protocolVersion < RemoteProtocol.version
            || !BetaFeatures.expectedCapabilities.isSubset(of: host.capabilities)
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
        SpeechJobs.shared.changed = { [weak self] in
            guard let self else { return }
            self.downloadActivity.sync(self.tasks)
        }
        downloadActivity.sync(tasks)
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.backgroundedAt = Date() }
        }
        // Connecting does not wait for the local bridge: only playback needs it.
        guard pairing != nil else { return }
        Task { try? await bridge.start() }
        connect()
    }

    /// Back in the foreground: the system may have taken the bridge's socket
    /// and the connection while the app slept.
    func becameActive() {
        downloadActivity.sync(tasks)
        guard pairing != nil else { return }
        bridge.restartIfNeeded()
        syncMinutes()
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
            processingReceipt = nil
            // After a long sleep a dead connection can still look open.
            checkTask?.cancel()
            checkTask = Task {
                do {
                    let reply = try await client.hello(DeviceInfo.hello, within: 3)
                    guard self.client === client, !Task.isCancelled else { return }
                    if !reply.paired { forgetLocally(becauseMacForgot: true) }
                    else { checkProcessing() }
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
                guard attemptInFlight == id, !Task.isCancelled else {
                    client.close()
                    return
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
            } catch {
                guard attemptInFlight == id, !Task.isCancelled else { return }
                if let failure = error as? RemoteFailure, failure.code == .notPaired {
                    forgetLocally(becauseMacForgot: true)
                } else {
                    dropConnection(reason: Self.describe(error))
                }
            }
        }
    }

    private func adopt(_ client: RemoteClient, hello: HelloReply) {
        cancelLibraryRead()
        if self.client !== client {
            addConnectionEpoch = UUID()
            let changedHost = self.client.map { $0.hostID != client.hostID } ?? false
            self.client?.close()
            taskSnapshotClient = nil
            if changedHost { tasks = [] }
        }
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
        isOnLan = false
        startEvents(client)
        startRouteWatch(client)
        startLibraryRead(.connected)
        joinLan(client)
    }

    /// On the same network, videos skip iroh. Tried at each connection and
    /// again now and then, for a phone that joined the Wi-Fi later.
    private func joinLan(_ client: RemoteClient) {
        Task {
            let joined = await client.joinLan()
            guard self.client === client else { return }
            if joined != isOnLan || !joined && lanTries == 0 {
                PlaybackLog.note(joined ? "局域网直连：可用" : "局域网直连：不可用，走 \(client.route.logDescription)")
            }
            lanTries += 1
            isOnLan = joined
        }
    }
    @ObservationIgnored private var lanTries = 0

    /// `retry: false` when trying again cannot help (the app needs an update).
    private func dropConnection(reason: String, retry: Bool = true) {
        let wasOnline = link == .online
        client?.close()
        client = nil
        isOnLan = false
        bridge.update(client: nil)
        connectTask?.cancel()
        stopEvents()
        routeTask?.cancel()
        cancelLibraryRead()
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

    private func stopEvents() {
        eventsTask?.cancel()
        eventsTask = nil
        taskGreetingDeadline?.cancel()
        taskGreetingDeadline = nil
        taskSnapshotClient = nil
        taskFeed = .unavailable
        processingExpiry?.cancel()
        processingExpiry = nil
        processingReceipt = nil
        processingCohorts = .init()
        processingCheckAfterGreeting = false
        processingLibraryCohorts = [:]
        processingInventory = .init()
        processingReadsInFlight.removeAll()
        processingChecks = .init()
    }

    private func startEvents(_ client: RemoteClient, retryingGreeting: Bool = false) {
        let checking = retryingGreeting && processingCheckAfterGreeting
        stopEvents()
        guard host?.capabilities.contains(.events) == true else { return }
        processingCheckAfterGreeting = checking
        taskFeed = .syncing
        eventsTask = Task {
            do {
                for try await event in client.events() {
                    // An event can already have resumed this loop when a
                    // reconnect cancels it. Only the active link owns UI state.
                    guard !Task.isCancelled, self.client === client else { return }
                    switch event {
                    case let .library(revision):
                        let verified = hasCurrentLibrarySnapshot ? library?.revision : nil
                        let changed = processingInventory.announce(revision, verifiedRevision: verified)
                        // Even a return to the cached revision matters to an
                        // outstanding read. A repeated idle notice is no retry.
                        if changed || (libraryIsReading && processingInventory.target == nil) {
                            startLibraryRead(.revision(revision))
                            // The List may have reached this revision before
                            // the notice. It still cannot prove that notice.
                            if changed && !libraryIsReading { reconcileProcessingIfNeeded() }
                        }
                    case let .tasks(list):
                        taskSnapshotClient = client
                        taskFeed = .current
                        taskGreetingDeadline?.cancel()
                        taskGreetingDeadline = nil
                        tasks = list
                        noteProcessingReceipt(client)
                    case .closing:
                        // The Mac's own wording stays off the screen.
                        dropConnection(reason: Words.lost)
                        return
                    }
                }
                if !Task.isCancelled, self.client === client { dropConnection(reason: Words.lost) }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled, self.client === client { dropConnection(reason: Self.describe(error)) }
            }
        }
        taskGreetingDeadline = Task {
            try? await Task.sleep(for: Self.taskGreetingWait)
            guard !Task.isCancelled, self.client === client, taskFeed == .syncing else { return }
            taskGreetingDeadline = nil
            if retryingGreeting {
                // Other requests (especially playback) may still be healthy.
                // Do not restart the entire route or replay any task action.
                stopEvents()
                taskFeed = .needsReconnect
            } else {
                // The Mac greets each read-only subscription with a full list,
                // including an empty one. Retry the subscription exactly once.
                startEvents(client, retryingGreeting: true)
            }
        }
    }

    private func noteProcessingReceipt(_ client: RemoteClient) {
        let receipt = ContinuousClock.now
        // A quiet interval can have hidden an intervening change. Even the
        // same task shape needs a new proof when the live receipt has expired.
        if !PhoneProcessing.isRecent(processingReceipt, at: receipt) { processingCohorts = .init() }
        processingCohorts.record(tasks)
        processingChecks.retain(Set(processingCohorts.snapshot.values))
        processingReceipt = receipt
        processingExpiry?.cancel()
        processingExpiry = Task { [weak self] in
            do { try await Task.sleep(until: receipt + PhoneProcessing.evidenceWindow, clock: .continuous) }
            catch { return }
            guard let self, self.taskSnapshotClient === client, self.processingReceipt == receipt else { return }
            self.processingReceipt = nil
            self.processingChecks = .init()
        }
        let explicitCheck = processingCheckAfterGreeting
        processingCheckAfterGreeting = false
        reconcileProcessingIfNeeded(explicit: explicitCheck, receipt: receipt)
    }

    private func reconcileProcessingIfNeeded(explicit: Bool = false, receipt: ContinuousClock.Instant? = nil) {
        let movingReceipt = receipt.flatMap { PhoneProcessing.hasMovingTaskProof(in: tasks) ? $0 : nil }
        if let movingReceipt, processingInventory.target != nil {
            processingInventory.retryFromTaskReceipt(movingReceipt)
        }
        let live = processingCohorts.snapshot
        for item in processingProjection?.checkItemIDs ?? [] {
            guard let cohort = live[item],
                  !processingReadsInFlight.values.contains(where: { $0[item] == cohort })
            else { continue }
            processingChecks.enqueue(cohort, receipt: receipt)
        }
        // Rechecking after a long foreground gap or explicit tap waits for
        // the complete new greeting before requesting the library.
        if explicit {
            startLibraryRead(.user)
        } else if processingChecks.hasPending || processingInventory.hasPendingRead ||
                    (libraryNeedsRetry && movingReceipt != nil) {
            // The first read can fail before either a card or an inventory
            // notice exists. The lane also bounds that recovery to one frame.
            startLibraryRead(.processing(receipt: movingReceipt, revision: processingInventory.target?.revision))
        }
    }

    func reconnectTaskFeed() {
        guard taskFeed == .needsReconnect else { return }
        taskFeed = .syncing
        connect()
    }

    private func startRouteWatch(_ client: RemoteClient) {
        routeTask?.cancel()
        lanTries = 0
        routeTask = Task {
            var ticks = 0
            while !Task.isCancelled, self.client === client {
                if client.closeReason != nil {
                    dropConnection(reason: Words.lost)
                    return
                }
                noteRoute(client.route)
                if isOnLan != client.readsOverLan { isOnLan = client.readsOverLan }
                ticks += 1
                if ticks % 15 == 0, !client.readsOverLan { joinLan(client) }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// The screens only care whether the path is direct or not. The round
    /// trip time changes every poll, and each assignment redraws observers.
    private func noteRoute(_ new: RemoteRoute?) {
        if new?.kind != route?.kind { route = new }
    }

    /// All entry points share one bounded RPC, separate from connection and playback.
    @discardableResult
    private func startLibraryRead(_ trigger: LibraryLoadState.Trigger) -> Task<Void, Never>? {
        guard isOnline, !isForgetting, let client, let flight = libraryLoad.begin(trigger) else { return nil }
        let epoch = savePairingEpoch
        libraryReadOrder &+= 1
        let order = libraryReadOrder
        let requestCohorts = PhoneProcessing.isRecent(processingReceipt) ? processingCohorts.snapshot : [:]
        processingReadsInFlight[order] = requestCohorts
        let inventory = processingInventory.begin(order)
        processingChecks.begin(order, including: requestCohorts)
        let task = Task {
            let snapshot: LibrarySnapshot?
            var retryable = false
            do { snapshot = try await client.library() }
            catch {
                snapshot = nil
                if let transport = error as? RemoteTransportError {
                    switch transport {
                    case .timeout, .closedEarly: retryable = true
                    case .badReply: break
                    }
                }
            }
            guard self.client === client, !Task.isCancelled, order > appliedLibraryRead,
                  self.savePairingEpoch == epoch,
                  let completion = libraryLoad.complete(flight, revision: snapshot?.revision,
                                                        retryAfter: retryable ? .now : nil) else { return }
            libraryTask = nil
            // Restarting the subscription retires its proof, without
            // discarding a valid library response from this connection.
            let tracked = processingReadsInFlight.removeValue(forKey: order) != nil
            if let snapshot {
                appliedLibraryRead = order
                let provesInventory = tracked && processingInventory.accept(snapshot.revision, through: inventory)
                let liveCohorts = provesInventory && PhoneProcessing.isRecent(processingReceipt) ? processingCohorts.snapshot : [:]
                processingLibraryCohorts = requestCohorts.filter { liveCohorts[$0.key] == $0.value }
                hasCurrentLibrarySnapshot = true
                applyLibrary(snapshot, from: client)
            }
            if tracked {
                processingChecks.finish(order, including: requestCohorts, retryAfter: retryable ? processingReceipt : nil)
                processingInventory.finish(order, for: inventory, retryAfter: retryable ? .now : nil)
            }
            if let revision = completion.nextRevision {
                // An in-flight notice equal to the old cache only becomes
                // outstanding if the response came back with another revision.
                processingInventory.announce(revision, verifiedRevision: library?.revision)
                startLibraryRead(snapshot == nil ? .followingFailure(revision) : .revision(revision))
            } else if snapshot != nil {
                // Only successful reads can drain checks queued in flight.
                reconcileProcessingIfNeeded()
            }
        }
        libraryTask = task
        return task
    }

    private func cancelLibraryRead() {
        libraryTask?.cancel()
        libraryTask = nil
        hasCurrentLibrarySnapshot = false
        processingReadsInFlight.removeAll()
        libraryLoad.reset(cachedRevision: library?.revision)
    }

    func retryLibrary() {
        guard libraryNeedsRetry else { return }
        startLibraryRead(.user)
    }

    func refreshLibrary() async {
        let task = startLibraryRead(.user) ?? libraryTask
        await task?.value
    }

    /// Called after the removal alert. A retry can still ask about an item
    /// that disappeared from the latest snapshot before its receipt arrived.
    func removeFromMac(_ item: RemoteItem) async {
        guard isListedOnMac(item) || macRemoval.hasPendingRequest(for: item.id) else { return }
        await macRemoval.remove(itemID: item.id, current: {
            guard let id = pairing?.hostID, !isPairing else { return nil }
            return savePairingGeneration(for: id)
        }, send: { request in
            guard let client, isOnline, client.closeReason == nil, client.hostID == pairing?.hostID else { throw NotConnected() }
            guard can(.removeItem) else { throw RemoteFailure(.unsupported, "这台 Mac 不支持移除视频。") }
            return try await client.remove(request)
        }, refresh: {
            // A read started before the receipt might still list the video.
            await libraryTask?.value
            await refreshLibrary()
        })
    }

    private func applyLibrary(_ snapshot: LibrarySnapshot, from client: RemoteClient) {
        bridge.update(files: snapshot.items.flatMap(\.files))
        defer { syncMinutes() }
        guard snapshot != library else { return }
        library = snapshot
        LibraryCache.save(snapshot)
        downloads.refresh(from: snapshot.items, hostID: client.hostID)
    }

    // MARK: Pairing

    /// The system opened a moongate:// link. While paired, pairing again
    /// replaces this Mac, so it waits for the person's yes
    /// (`pendingInvite`); a link that cannot work says so (`linkMessage`).
    func open(link text: String) {
        guard pairing != nil else { return pair(with: text, fromExternalFirstPair: true) }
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

    func setWelcomePairingNoticeVisible(_ visible: Bool) {
        externalFirstPairingFeedback.setWelcomeVisible(visible)
    }

    func setInlinePairingVisible(_ visible: Bool) {
        externalFirstPairingFeedback.setInlineVisible(visible)
    }

    func claimExternalFirstPairingFocus(id: UInt64, onWelcome: Bool) -> Bool {
        externalFirstPairingFeedback.claimOutsideFocus(id: id, onWelcome: onWelcome)
    }

    func dismissExternalFirstPairingNotice(id: UInt64) {
        externalFirstPairingFeedback.dismissOutside(id: id)
    }

    private func pairingFailed(_ message: String, fromExternalFirstPair: Bool) {
        guard fromExternalFirstPair else { pairingMessage = message; return }
        guard pairing == nil else { return }
        pairingMessage = nil
        externalFirstPairingFeedback.show(classified: message)
    }

    /// From the camera, a pasted link or a confirmed replacement invite.
    func pair(with text: String) { pair(with: text, fromExternalFirstPair: false) }

    private func pair(with text: String, fromExternalFirstPair: Bool) {
        guard !isPairing else { return }
        externalFirstPairingFeedback.clear()
        guard let invite = PairingInvite(url: text) else {
            pairingFailed("这不是月之门的配对二维码", fromExternalFirstPair: fromExternalFirstPair)
            return
        }
        guard invite.expiresAt > Date() else {
            pairingFailed(Words.codeExpired, fromExternalFirstPair: fromExternalFirstPair)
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
                savePairingEpoch = UUID()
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
                if fromExternalFirstPair {
                    pairingFailed(Self.describePairing(error), fromExternalFirstPair: true)
                } else {
                    pairingMessage = Self.describePairing(error)
                }
            }
        }
    }

    /// Removes the pairing on both ends when the Mac is reachable.
    func forgetMac() {
        guard !isForgetting else { return }
        isForgetting = true
        cancelLibraryRead()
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
        stopEvents()
        routeTask?.cancel()
        cancelLibraryRead()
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
            libraryLoad.reset(cachedRevision: nil)
            bridge.update(files: [])
        } else {
            // The person's own 解除配对: nothing about that Mac stays.
            StoredPairing.previousHostID = nil
            clearMacData()
        }
        StoredPairing.clear()
        savePairingEpoch = UUID()
        pairing = nil
        host = nil
        tasks = []
        route = nil
        isRetrying = false
        pairingMessage = nil
        externalFirstPairingFeedback.clear()
        wasForgotten = becauseMacForgot
        link = .unpaired
    }

    /// Everything kept about one Mac's videos: the library, covers and
    /// where each video was left.
    private func clearMacData() {
        LibraryCache.clear()
        library = nil
        cancelLibraryRead()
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

    var addConnection: UUID? {
        guard client != nil, !isPairing, !isForgetting, can(.add) else { return nil }
        return addConnectionEpoch
    }

    private func addClient(for connection: UUID) throws -> RemoteClient {
        guard addConnection == connection, let client, client.closeReason == nil else { throw CancellationError() }
        return client
    }

    func addOptions(connection: UUID) async throws -> AddOptions {
        try await addClient(for: connection).addOptions()
    }

    func previewAdd(_ request: AddRequest, connection: UUID) async throws -> AddPreview {
        try await addClient(for: connection).previewAdd(request)
    }

    func add(_ request: AddRequest, connection: UUID) async throws -> AddReply {
        try await addClient(for: connection).add(request)
    }

    func reprocessOptions(itemID: String) async throws -> RemoteReprocessOptions {
        try await connectedClient(for: itemID).reprocessOptions(itemID: itemID)
    }

    /// Starts a new pass. `paidStepsConfirmed` only after the person said yes
    /// on the page that showed the steps the Mac named.
    func reprocess(_ request: RemoteReprocessRequest) async throws -> ReprocessReply {
        try await connectedClient(for: request.itemID).reprocess(request)
    }

    /// A saved copy may have come from another Mac. Never send its ID
    /// to the active client until that Mac lists the item itself.
    func connectedClient(for itemID: String) throws -> RemoteClient {
        guard library?.items.contains(where: { $0.id == itemID }) == true, let client else { throw NotConnected() }
        return client
    }

    /// A reconnect or LAN/relay move does not replace the person's pairing.
    /// Explicit re-pair or local forgetting does, even to the same Mac.
    func savePairingGeneration(for hostID: String) -> SaveToPhone.PairingGeneration? {
        guard !isForgetting, pairing?.hostID == hostID else { return nil }
        return .init(savePairingEpoch)
    }

    /// Sends one control. The task list updates from the Mac's next event.
    /// `paidStepsConfirmed` only after the person said yes to an action in
    /// `task.paidActions`.
    /// `confirming` is the paid plan the person just said yes to; it goes
    /// to the Mac as is, so the Mac can refuse a plan that changed since.
    /// `confirmPaid` is itself the yes and is always sent as one.
    func control(_ task: RemoteTask, _ action: RemoteTask.Action, confirming plan: RemoteTask.PaidPlan? = nil) async throws {
        guard let client, pairing?.hostID == client.hostID else { throw NotConnected() }
        guard taskSnapshotClient === client else {
            let message = taskFeed == .needsReconnect ? "任务同步中断，请重新连接 Mac" : "任务正在同步，请稍后再试"
            throw RemoteFailure(.refused, message)
        }
        guard let latest = tasks.first(where: { $0.id == task.id }),
              latest.itemID == task.itemID, latest.actions.contains(action) else {
            throw RemoteFailure(.refused, "任务状态已变，请刷新后再试")
        }
        guard controlFlights.begin(host: client.hostID, task: task.id) else {
            throw RemoteFailure(.refused, "正在处理上一个操作")
        }
        defer { controlFlights.end(host: client.hostID, task: task.id) }
        let request: ControlRequest
        if let plan, plan.action == action {
            request = ControlRequest(taskID: task.id, confirming: plan)
        } else {
            request = ControlRequest(taskID: task.id, action: action, paidStepsConfirmed: action == .confirmPaid)
        }
        _ = try await client.control(request)
    }

    // MARK: Helpers

    /// Recheck the current listing after every suspension. The same item ID
    /// alone does not identify a saved file or the Mac that sent it.
    func canFetchSubtitles(_ id: String, from host: String, copying file: RemoteFile? = nil) -> Bool {
        guard pairing?.hostID == host, let listed = library?.items.first(where: { $0.id == id }) else { return false }
        if let file { return SaveToPhone.matches(file, sourceHost: nil, host: host, listing: listed) }
        guard let saved = downloads.download(id) else { return true }
        return SaveToPhone.matches(saved.file, sourceHost: saved.sourceHost, host: host, listing: listed)
    }

    /// The video's subtitles from the Mac. Right after the app comes back the
    /// link may still be coming up, so a failed fetch is tried twice more
    /// (after 1 s, then 3 s) before the player says they did not load.
    func subtitles(for item: RemoteItem, copying file: RemoteFile? = nil) async -> RemoteSubtitles? {
        let saved = downloads.download(item.id)
        let kept = saved?.subtitles
        guard item.hasScreenText || !item.subtitleTracks.isEmpty, let host = pairing?.hostID else { return kept }
        if !isOnline, let kept { return kept }
        for wait in [0, 1, 3] {
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                if Task.isCancelled { return nil }
            }
            // Read each time: the client is replaced when the link comes back.
            guard canFetchSubtitles(item.id, from: host, copying: file) else { return kept }
            guard let client, client.hostID == host, let loaded = try? await client.subtitles(itemID: item.id),
                  self.client === client else { continue }
            let current = downloads.download(item.id)
            guard !Task.isCancelled, current?.savedAt == saved?.savedAt,
                  canFetchSubtitles(item.id, from: host, copying: file) else { return kept }
            guard let current, file == nil else { return loaded }
            let local = current.localTranscript == true
            let merged = SaveToPhone.merging(loaded, into: current.subtitles, localTranscript: local)
            downloads.refreshSubtitles(merged, for: item.id, local: local)
            return merged
        }
        return kept
    }

    /// One plain sentence for any failure. Only the sentences written here
    /// reach the screen: never system text, a path, or the Mac's own wording.
    static func describe(_ error: Error) -> String {
        switch error {
        case let failure as RemoteFailure:
            switch failure.code {
            case .notPaired: return "本机还没和 Mac 配对"
            case .pairingClosed: return Words.codeExpired
            case .pairingCodeWrong: return Words.pairAgain
            case .notFound: return "Mac 上找不到了，可能已被移走或删除"
            case .unsupported, .versionTooNew: return Words.updateMac
            case .needsPaidConfirmation: return "这一步可能产生费用，需要单独确认"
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

extension AppModel {
    // Retain only a non-secret in-flight flag. Inspect on reconnect; never
    // replay a paid command after an ambiguous network failure.
    func markMacGeneration(_ id: String, host: String, started: Bool) {
        let key = "pending.summary." + host + "." + id
        if started { UserDefaults.standard.set(true, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// The same flag for one request, with the Mac's job when it named one.
    func macSummaryMemory(_ id: String, host: String) -> MacSummaryRequest.Memory {
        let flag = "pending.summary." + host + "." + id, job = "pending.summaryJob." + host + "." + id
        return .init {
            guard UserDefaults.standard.bool(forKey: flag) else { return nil }
            return UserDefaults.standard.string(forKey: job).flatMap(UUID.init(uuidString:)).map { .job($0) } ?? .sent
        } write: { [weak self] pending in
            self?.markMacGeneration(id, host: host, started: pending != nil)
            if case .job(let value)? = pending { UserDefaults.standard.set(value.uuidString, forKey: job) }
            else { UserDefaults.standard.removeObject(forKey: job) }
        }
    }

    func waitingForMacSummary(_ id: String) -> Bool {
        guard let host = pairing?.hostID else { return false }
        return UserDefaults.standard.bool(forKey: "pending.summary." + host + "." + id)
    }

    func summaryRoute(_ item: RemoteItem) -> SummaryRoute {
        let saved = downloads.download(item.id)
        let listed = isListedOnMac(item) && (saved?.sourceHost == nil || saved?.sourceHost == pairing?.hostID)
        let local = saved?.localTranscript == true ||
            (item.subtitleTracks.isEmpty && saved?.subtitles?.cues.isEmpty == false)
        return .resolve(stream: item.isStream, listed: listed, online: isOnline, saved: saved != nil,
                        phoneTranscript: local)
    }

    /// A legacy download has no host in its manifest. Only bind it if the
    /// paired host listed exactly the same opaque, host-salted file ID.
    func summaryOwner(_ item: RemoteItem) -> String? {
        guard !item.isStream, let host = pairing?.hostID, let saved = downloads.download(item.id) else { return nil }
        if let source = saved.sourceHost { return source == host ? host : nil }
        guard let listed = library?.items.first(where: { $0.id == item.id }),
              listed.files.contains(where: { $0.id == saved.file.id }) else { return nil }
        return host
    }

    func summaryState(_ id: String, action: SummaryAction, hostID: String) async throws -> SummaryState {
        guard can(.minutes), hostID == pairing?.hostID else { throw NotConnected() }
        let remote = try connectedClient(for: id)
        guard remote.hostID == hostID else { throw NotConnected() }
        let request = RemoteRequest.minutes(itemID: id, action: action)
        if case .receive = action, try RemoteJSON.encoder.encode(request).count > RemoteProtocol.maxRequestBytes {
            return .failed(.tooLarge)
        }
        let state: SummaryState = try await remote.call(request, timeout: 45)
        try Task.checkCancellation()
        guard remote === client, pairing?.hostID == hostID else { throw NotConnected() }
        return state
    }

    /// The library may be unchanged after a reconnect. Start the drain even
    /// then, and again when a local generation finishes during reconnection.
    func syncMinutes() {
        // `.minutes` is also how the Mac is asked to generate; uploads stay off.
        guard BetaFeatures.videoSummary else { return }
        guard let hostID = pairing?.hostID, can(.minutes), let remote = client else { return }
        for id in downloads.pendingMinutes(for: hostID) where uploads[id] == nil {
            guard let item = library?.items.first(where: { $0.id == id }),
                  summaryOwner(item) == hostID else { continue }
            uploads[id] = Task {
                defer {
                    uploads[id] = nil
                    if let client, remote !== client { syncMinutes() }
                }
                for delay in [0, 5, 30] {
                    do {
                        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                        guard !Task.isCancelled, remote === client, let saved = downloads.minutes(id),
                              saved.hostID == hostID, summaryOwner(item) == hostID else { return }
                        let action = SummaryAction.receive(revision: saved.revision, text: saved.result.textOnly)
                        var state = try await summaryState(id, action: action, hostID: hostID)
                        while case .working(let job) = state {
                            try await Task.sleep(for: .seconds(2))
                            state = try await summaryState(id, action: .progress(job: job), hostID: hostID)
                        }
                        guard let same = downloads.minutes(id), same.revision == saved.revision,
                              same.hostID == hostID, remote === client else { return }
                        let status: DownloadStore.MinutesStatus
                        switch state {
                        case .ready: status = .synced
                        case .failed(.conflict): status = .conflict
                        case .failed(.changed): status = .changed
                        case .failed(.tooLarge): status = .tooLarge
                        case .failed(.format): status = .invalid
                        default: continue
                        }
                        try downloads.setMinutesStatus(status, for: id)
                        return
                    } catch {
                        if Task.isCancelled || remote !== client { return }
                    }
                }
                if remote === client, summaryOwner(item) == hostID {
                    try? downloads.setMinutesStatus(.failed, for: id)
                }
            }
        }
    }
}
