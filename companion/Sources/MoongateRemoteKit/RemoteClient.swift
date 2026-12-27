import Foundation
import IrohLib
import MoongateRemoteCore

/// The phone's side of one connection to a Mac. Bind one `Endpoint` for the
/// app's lifetime and make a new client whenever the connection drops.
public final class RemoteClient: @unchecked Sendable {
    public let connection: Connection
    public let hostID: String
    private let lan = LanState()
    private let capabilityLock = NSLock()
    private var negotiated = Set<HostCapability>()

    init(connection: Connection, hostID: String) {
        self.connection = connection
        self.hostID = hostID
    }

    public static func bindEndpoint(secretKey: Data) async throws -> Endpoint {
        try await Endpoint.bind(options: EndpointOptions(secretKey: secretKey, alpns: [RemoteProtocol.alpn]))
    }

    /// Tries the stored ticket (it knows the Mac's last addresses and relay)
    /// and the bare id through discovery (in case those changed) at the same
    /// time, and takes whichever connects first. Gives up after `timeout`
    /// in total, so a Mac that is off is known quickly.
    public static func connect(endpoint: Endpoint, ticket: String, timeout: Double = 8) async throws -> RemoteClient {
        let addr = try EndpointTicket.fromString(str: ticket).endpointAddr()
        let id = addr.id()
        let bare = EndpointAddr(id: id, relayUrl: nil, addresses: [])
        let conn = try await FirstResult<Connection>.of(
            [addr, bare].map { target in { try await endpoint.connect(addr: target, alpn: RemoteProtocol.alpn) } },
            within: timeout,
            what: "连接 Mac",
            discard: { try? $0.close(errorCode: 0, reason: Data("bye".utf8)) }
        )
        return RemoteClient(connection: conn, hostID: id.description)
    }

    public var route: RemoteRoute { RemoteRoute.of(connection) }

    /// Non-nil once the connection is gone.
    public var closeReason: String? {
        connection.closeReason().map { "\($0)" }
    }

    public func close() {
        try? connection.close(errorCode: 0, reason: Data("bye".utf8))
    }

    // MARK: Requests

    private func open(_ request: RemoteRequest) async throws -> FrameReader {
        let bi = try await connection.openBi()
        let send = bi.send()
        try await send.writeAll(buf: try RemoteJSON.encoder.encode(request))
        try await send.finish()
        return FrameReader(bi.recv())
    }

    /// A request answered with one JSON value.
    public func call<T: Decodable>(_ request: RemoteRequest, as type: T.Type = T.self, timeout: Double = 20) async throws -> T {
        // Hard: an iroh call stuck on a half-dead link ignores cancellation,
        // and the caller's spinner must still end at the deadline.
        try await withHardDeadline(timeout, "等待 Mac 回复") {
            let reader = try await self.open(request)
            _ = try await reader.header()
            guard let frame = try await reader.nextFrame() else { throw RemoteTransportError.closedEarly }
            do {
                return try RemoteJSON.decoder.decode(T.self, from: frame)
            } catch {
                throw RemoteTransportError.badReply
            }
        }
    }

    public func hello(_ hello: Hello) async throws -> HelloReply {
        let reply: HelloReply = try await call(.hello(hello))
        capabilityLock.withLock { negotiated = hello.understood(reply.capabilities) }
        return reply
    }

    /// A hello that answers or fails within `seconds`, to check that a
    /// connection that looks open still reaches the Mac.
    public func hello(_ hello: Hello, within seconds: Double) async throws -> HelloReply {
        try await withHardDeadline(seconds, "等待 Mac 回复") { try await self.hello(hello) }
    }

    public func pair(_ request: PairRequest) async throws -> PairReply {
        try await call(.pair(request))
    }

    public func library() async throws -> LibrarySnapshot {
        try await call(.library, timeout: 30)
    }

    public func subtitles(itemID: String) async throws -> RemoteSubtitles {
        try await call(.subtitles(itemID: itemID))
    }

    public func cover(itemID: String, maxPixelWidth: Int) async throws -> Data {
        try await withHardDeadline(30, "下载封面") {
            let reader = try await self.open(.cover(itemID: itemID, maxPixelWidth: maxPixelWidth))
            let header = try await reader.header()
            var data = Data()
            let expected = Int(header.byteCount ?? 0)
            while true {
                let chunk = try await reader.nextRaw()
                if chunk.isEmpty { break }
                data.append(chunk)
                if data.count > 32 << 20 { throw RemoteTransportError.badReply }
            }
            if expected > 0, data.count != expected { throw RemoteTransportError.closedEarly }
            return data
        }
    }

    // MARK: Local network

    /// Asks the Mac for its local channel and knocks on it. True when file
    /// reads now go over the local network. A Mac without the channel, or
    /// one on another network, leaves reads on iroh.
    @discardableResult
    public func joinLan() async -> Bool {
        guard let ticket = try? await call(.lan, as: LanTicket.self, timeout: 5),
              let link = await LanLink.reach(ticket) else {
            lan.set(nil)
            return false
        }
        lan.set(link)
        return true
    }

    /// File reads go over the local network now.
    public var readsOverLan: Bool { lan.usable != nil }

    /// Streams a byte range, stopping promptly if the sink moves on.
    /// A transient LAN failure falls back to iroh. After delivering bytes,
    /// only a range confirmed by both transports can be continued.
    @discardableResult
    public func read(fileID: String, offset: Int64, length: Int64, sink: (Data) async -> Bool) async throws -> Int64 {
        try Task.checkCancellation()
        if let link = lan.usable {
            do {
                return try await link.read(fileID: fileID, offset: offset, length: length, sink: sink)
            } catch let interruption as LanReadInterruption {
                try Task.checkCancellation()
                lan.markDown()
                if let progress = interruption.progress, progress.delivered > 0 {
                    guard let suffix = progress.suffix else { throw interruption.cause }
                    return try await readOverIroh(fileID: fileID, offset: suffix.offset, length: suffix.length,
                                                  continuingTotal: suffix.totalSize, sink: sink)
                }
            }
        }
        return try await readOverIroh(fileID: fileID, offset: offset, length: length, sink: sink)
    }

    private func readOverIroh(fileID: String, offset: Int64, length: Int64, continuingTotal: Int64? = nil,
                              sink: (Data) async -> Bool) async throws -> Int64 {
        let (reader, header) = try await withHardDeadline(20, "开始读取视频", discard: { late in
            // The header came after the deadline: stop the stream nobody reads.
            Task { await late.0.stop() }
        }) {
            let reader = try await self.open(.read(fileID: fileID, offset: offset, length: length))
            do {
                return (reader, try await reader.header())
            } catch {
                await reader.stop()
                throw error
            }
        }
        do {
            try Task.checkCancellation()
            guard var read = try? RemoteReadProgress(fileID: fileID, offset: offset, length: length,
                                                     header: header, continuingTotal: continuingTotal) else {
                throw RemoteTransportError.badReply
            }
            while read.remaining > 0 {
                try Task.checkCancellation()
                let chunk = try await reader.nextRaw()
                try Task.checkCancellation()
                guard !chunk.isEmpty else { throw RemoteTransportError.closedEarly }
                do { try read.accept(chunk.count) } catch { throw RemoteTransportError.badReply }
                if !(await sink(chunk)) {
                    await reader.stop()
                    return read.totalSize
                }
            }
            return read.totalSize
        } catch {
            await reader.stop()
            throw error
        }
    }

    /// A file's size, without reading any of it.
    public func fileSize(fileID: String) async throws -> Int64 {
        try await readOverIroh(fileID: fileID, offset: 0, length: 0) { _ in false }
    }

    public func addOptions() async throws -> AddOptions {
        try await call(.addOptions)
    }

    public func previewAdd(_ request: AddRequest) async throws -> AddPreview {
        try await call(.previewAdd(request), timeout: 60)
    }

    public func add(_ request: AddRequest) async throws -> AddReply {
        try await call(.add(request), timeout: 60)
    }

    public func control(_ request: ControlRequest) async throws -> RemoteTask {
        try await call(.control(request))
    }

    public func reprocessOptions(itemID: String) async throws -> RemoteReprocessOptions {
        try await call(.reprocessOptions(itemID: itemID))
    }

    public func reprocess(_ request: RemoteReprocessRequest) async throws -> ReprocessReply {
        try await call(.reprocess(request), timeout: 60)
    }

    public func remove(_ request: RemoveItemRequest) async throws -> RemoveItemReply {
        try Task.checkCancellation()
        guard capabilityLock.withLock({ negotiated.contains(.removeItem) }) else {
            throw RemoteFailure(.unsupported, "这台 Mac 还不支持移除视频")
        }
        return try await call(.removeItem(request), timeout: 60)
    }

    /// Progress reports bytes sent and declared length. Only the final
    /// receipt means the Mac admitted the video, even after reaching 100%.
    public func upload(
        fileURL: URL, requestID: UUID = UUID(), transcribe: Bool = false,
        paidStepsConfirmed: Bool = false, confirmedPaidSteps: [AddPreview.PaidStep] = [],
        confirmedPaidService: String? = nil,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws -> UploadReply {
        try Task.checkCancellation()
        guard capabilityLock.withLock({ negotiated.contains(.upload) }) else {
            throw RemoteFailure(.unsupported, "这台 Mac 还不支持接收视频")
        }
        guard fileURL.isFileURL, try fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw RemoteFailure(.badRequest, "请选择本地视频文件")
        }
        let file = try FileHandle(forReadingFrom: fileURL)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        guard length > 0, length <= UploadRequest.maximumBytes else {
            throw RemoteFailure(.outOfRange, "视频不能为空或超过 20 GB")
        }
        try file.seek(toOffset: 0)
        let request = UploadRequest(fileName: fileURL.lastPathComponent, byteCount: Int64(length), requestID: requestID,
                                    transcribe: transcribe, paidStepsConfirmed: paidStepsConfirmed,
                                    confirmedPaidSteps: confirmedPaidSteps, confirmedPaidService: confirmedPaidService)
        let bi = try await withHardDeadline(20, "连接 Mac") { try await self.connection.openBi() }
        let send = bi.send()
        let reader = FrameReader(bi.recv())
        do {
            let header = try await withHardDeadline(30, "等待 Mac 接收") {
                try Task.checkCancellation()
                try await send.writeAll(buf: Frame.encode(RemoteRequest.upload(request)))
                return try await reader.header()
            }
            if let count = header.byteCount {
                guard count == request.byteCount else { throw RemoteTransportError.badReply }
                var sent: Int64 = 0
                while true {
                    try Task.checkCancellation()
                    guard let chunk = try file.read(upToCount: RemoteProtocol.chunkSize), !chunk.isEmpty else { break }
                    guard chunk.count <= count - sent else { throw RemoteTransportError.badReply }
                    do {
                        try await withHardDeadline(VideoUpload.idleSeconds, "发送视频") {
                            try await send.writeAll(buf: chunk)
                        }
                    } catch {
                        try Task.checkCancellation()
                        // The host may have stopped reading after a disk or
                        // pairing failure. Prefer its actionable explanation.
                        do { _ = try await withHardDeadline(2, "等待错误说明") { try await reader.header() } }
                        catch let failure as RemoteFailure { throw failure }
                        catch {}
                        throw error
                    }
                    sent += Int64(chunk.count)
                    progress(sent, count)
                }
                guard sent == count else { throw RemoteTransportError.closedEarly }
                try Task.checkCancellation()
                try await send.finish()
            } else {
                // Previously admitted request, no bytes needed.
                try? await send.finish()
            }
            return try await withHardDeadline(60, "等待 Mac 导入") {
                if header.byteCount != nil { _ = try await reader.header() }
                guard let data = try await reader.nextFrame(),
                      let receipt = try? RemoteJSON.decoder.decode(UploadReply.self, from: data),
                      !receipt.itemID.isEmpty else { throw RemoteTransportError.badReply }
                return receipt
            }
        } catch {
            // Reset, never FIN: even cancellation just after the last chunk
            // must not tell the host that a complete file was delivered.
            Task { try? await send.reset(errorCode: 1) }
            Task { await reader.stop() }
            try Task.checkCancellation()
            throw error
        }
    }

    public func unpair() async throws {
        _ = try await call(.unpair, as: PairReply.self)
    }

    /// Live events until the connection drops or the task is cancelled.
    public func events() -> AsyncThrowingStream<RemoteEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let reader = try await self.open(.subscribe)
                    try await withTaskCancellationHandler {
                        try Task.checkCancellation()
                        _ = try await reader.header()
                        while let frame = try await reader.nextFrame() {
                            try Task.checkCancellation()
                            if let event = try? RemoteJSON.decoder.decode(RemoteEvent.self, from: frame) {
                                continuation.yield(event)
                            }
                        }
                    } onCancel: {
                        // Release only this subscription's stream. A stalled
                        // event read must not keep the previous feed alive.
                        Task { await reader.stop() }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Like `withDeadline`, but returns at the deadline even when `body` does
/// not stop on cancellation. iroh's calls do not, and `withDeadline` waits
/// for its body to end before it can return.
/// A result that arrives after the deadline goes to `discard`.
public func withHardDeadline<T: Sendable>(
    _ seconds: Double,
    _ what: String,
    discard: @escaping @Sendable (T) -> Void = { _ in },
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await FirstResult<T>.of([body], within: seconds, what: what, discard: discard)
}

/// Runs several attempts at once and returns the first success. Fails when
/// all have failed, the deadline passes or the caller is cancelled, without
/// waiting for attempts still running. A success that comes too late goes
/// to `discard`.
private final class FirstResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    /// The outcome, kept when it is known before anyone waits for it.
    private var outcome: Result<T, Error>?
    private var failures = 0
    private var tasks: [Task<Void, Never>] = []

    static func of(
        _ attempts: [@Sendable () async throws -> T],
        within seconds: Double,
        what: String,
        discard: @escaping @Sendable (T) -> Void = { _ in }
    ) async throws -> T {
        let race = FirstResult()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.begin(continuation, attempts: attempts, seconds: seconds, what: what, discard: discard)
            }
        } onCancel: {
            race.settle(.failure(CancellationError()))
        }
    }

    private func begin(
        _ continuation: CheckedContinuation<T, Error>,
        attempts: [@Sendable () async throws -> T],
        seconds: Double,
        what: String,
        discard: @escaping @Sendable (T) -> Void
    ) {
        lock.lock()
        // Cancelled before it began.
        if let outcome {
            lock.unlock()
            continuation.resume(with: outcome)
            return
        }
        self.continuation = continuation
        for attempt in attempts {
            tasks.append(Task {
                do {
                    let value = try await attempt()
                    if !self.settle(.success(value)) { discard(value) }
                } catch {
                    if self.failed() == attempts.count { self.settle(.failure(error)) }
                }
            })
        }
        tasks.append(Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { self.settle(.failure(RemoteTransportError.timeout(what))) }
        })
        lock.unlock()
    }

    private func failed() -> Int {
        lock.withLock {
            failures += 1
            return failures
        }
    }

    /// True when this result is the one the caller gets.
    @discardableResult
    private func settle(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return false
        }
        outcome = result
        let waiting = continuation
        continuation = nil
        let running = tasks
        tasks = []
        lock.unlock()
        running.forEach { $0.cancel() }
        waiting?.resume(with: result)
        return true
    }
}

/// The local channel one client found, and whether it is resting after a
/// failure (another network now, or the Mac's address changed).
private final class LanState: @unchecked Sendable {
    private let lock = NSLock()
    private var link: LanLink?
    private var downUntil: Date?
    static let rest: TimeInterval = 60

    func set(_ link: LanLink?) {
        lock.withLock {
            self.link = link
            downUntil = nil
        }
    }

    var usable: LanLink? {
        lock.withLock {
            if let downUntil, Date() < downUntil { return nil }
            return link
        }
    }

    func markDown() {
        lock.withLock { downUntil = Date().addingTimeInterval(Self.rest) }
    }
}
