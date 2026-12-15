import Foundation

/// A file the host will stream: where it is and how long it is. The source
/// resolves opaque ids to these; a path never comes from the phone.
public struct ServedFile: Sendable, Equatable {
    public var url: URL
    public var size: Int64
    public init(url: URL, size: Int64) {
        self.url = url
        self.size = size
    }
}

/// What the host serves. The development host implements it over a folder;
/// the Moongate app will implement it over its library and queue.
public protocol RemoteHostSource: AnyObject, Sendable {
    var hostName: String { get }
    var hostVersion: String { get }
    var capabilities: Set<HostCapability> { get }

    func librarySnapshot() async throws -> LibrarySnapshot
    func subtitles(itemID: String) async throws -> RemoteSubtitles
    func cover(itemID: String, maxPixelWidth: Int) async throws -> Data
    func file(id: String) async throws -> ServedFile
    /// Events for one subscriber; ends when the subscriber goes away.
    func events() -> AsyncStream<RemoteEvent>
    func addOptions(device: PairedDevice) async throws -> AddOptions
    func previewAdd(_ request: AddRequest, device: PairedDevice) async throws -> AddPreview
    func add(_ request: AddRequest, device: PairedDevice) async throws -> AddReply
    func control(_ request: ControlRequest, device: PairedDevice) async throws
    /// The current state of one task, for the checks the handler makes
    /// before passing a control on.
    func task(id: String) async -> RemoteTask?
}

extension RemoteHostSource {
    public func addOptions(device: PairedDevice) async throws -> AddOptions {
        throw RemoteFailure(.unsupported, "这台 Mac 上的月之门还不能从手机添加")
    }

    public func previewAdd(_ request: AddRequest, device: PairedDevice) async throws -> AddPreview {
        throw RemoteFailure(.unsupported, "这台 Mac 上的月之门还不能从手机添加")
    }

    public func add(_ request: AddRequest, device: PairedDevice) async throws -> AddReply {
        throw RemoteFailure(.unsupported, "这台 Mac 上的月之门还不能从手机添加")
    }

    public func control(_ request: ControlRequest, device: PairedDevice) async throws {
        throw RemoteFailure(.unsupported, "这台 Mac 上的月之门还不能从手机操作任务")
    }

    public func task(id: String) async -> RemoteTask? { nil }
}

/// How to answer one request. The transport turns it into bytes.
public enum RemoteReply: Sendable {
    case json(Data)
    case bytes(Data, contentType: String)
    case file(ServedFile, offset: Int64, length: Int64)
    case events(AsyncStream<RemoteEvent>)
    case failure(RemoteFailure)
}

/// Checks who is asking and what they ask for, then asks the source. Has no
/// network code, so authorisation and range rules are unit-tested.
public final class RemoteRequestHandler: Sendable {
    public let source: RemoteHostSource
    public let gate: PairingGate

    public init(source: RemoteHostSource, gate: PairingGate) {
        self.source = source
        self.gate = gate
    }

    public func handle(_ request: RemoteRequest, from deviceID: String) async -> RemoteReply {
        do {
            return try await answer(request, from: deviceID)
        } catch let failure as RemoteFailure {
            return .failure(failure)
        } catch {
            return .failure(RemoteFailure(.hostError, "Mac 端出错：\(error.localizedDescription)"))
        }
    }

    private func answer(_ request: RemoteRequest, from deviceID: String) async throws -> RemoteReply {
        switch request {
        case let .hello(hello):
            if hello.protocolVersion > RemoteProtocol.version {
                // Still answer: the phone shows "update Moongate on the Mac".
                return try json(HelloReply(hostName: source.hostName, hostVersion: source.hostVersion, capabilities: [], paired: gate.isPaired(deviceID)))
            }
            let paired = gate.isPaired(deviceID)
            if paired { gate.noteSeen(deviceID) }
            return try json(HelloReply(hostName: source.hostName, hostVersion: source.hostVersion, capabilities: source.capabilities, paired: paired))

        case let .pair(pair):
            switch gate.pair(code: pair.code, deviceID: deviceID, name: pair.deviceName, model: pair.deviceModel) {
            case .success: return try json(PairReply(hostName: source.hostName))
            case let .failure(failure): return .failure(failure)
            }

        default:
            break
        }

        guard let device = gate.pairedDevices.first(where: { $0.id == deviceID }) else {
            throw RemoteFailure(.notPaired, "这台手机还没和 Mac 配对")
        }

        switch request {
        case .hello, .pair:
            // Answered before the pairing check.
            throw RemoteFailure(.badRequest, "请求格式不对")

        case .library:
            try require(.library)
            return try json(try await source.librarySnapshot())

        case let .subtitles(itemID):
            try require(.subtitles)
            return try json(try await source.subtitles(itemID: itemID))

        case let .cover(itemID, maxPixelWidth):
            try require(.covers)
            let width = min(max(maxPixelWidth, 64), 3840)
            return .bytes(try await source.cover(itemID: itemID, maxPixelWidth: width), contentType: "image/jpeg")

        case let .read(fileID, offset, length):
            try require(.library)
            let file = try await source.file(id: fileID)
            guard offset >= 0, length >= 0 else { throw RemoteFailure(.badRequest, "读取范围不对") }
            guard offset <= file.size else { throw RemoteFailure(.outOfRange, "超出文件长度") }
            return .file(file, offset: offset, length: min(length, file.size - offset))

        case .subscribe:
            try require(.events)
            return .events(whilePaired(source.events(), deviceID: deviceID))

        case .addOptions:
            try require(.add)
            return try json(try await source.addOptions(device: device))

        case let .previewAdd(add):
            try require(.add)
            return try json(try await source.previewAdd(try validated(add), device: device))

        case let .add(add):
            try require(.add)
            let add = try validated(add)
            // Never trust the phone's flag alone: ask what would be paid now,
            // with the Mac's settings at this moment.
            let preview = try await source.previewAdd(add, device: device)
            if !preview.paidSteps.isEmpty, add.paidStepsConfirmed, add.confirmedPaidSteps.isEmpty {
                throw Self.phoneTooOld
            }
            if !add.covers(preview) {
                throw RemoteFailure(.needsPaidConfirmation, "这次会用到付费服务，需要在手机上单独确认")
            }
            return try json(try await source.add(add, device: device))

        case let .control(control):
            try require(.control)
            guard let task = await source.task(id: control.taskID) else {
                throw RemoteFailure(.notFound, "找不到这个任务")
            }
            // Resume and retry approve a paid step in the app; from the phone
            // only the explicit confirmation does.
            if task.attention == .paidConfirmation, control.action == .resume || control.action == .retry {
                throw RemoteFailure(.needsPaidConfirmation, "这一步要付费，请用“确认付费”继续")
            }
            if control.action == .confirmPaid, task.attention != .paidConfirmation {
                throw RemoteFailure(.refused, "这个任务现在不需要确认付费")
            }
            guard task.actions.contains(control.action) else {
                throw RemoteFailure(.refused, "这个任务现在不能这样操作")
            }
            if control.paidStepsConfirmed, control.confirmedPaidSteps.isEmpty,
               task.paidPlan(for: control.action) != nil {
                throw Self.phoneTooOld
            }
            // A retry or a subtitle choice that would start paid work needs
            // the same explicit yes as adding a paid link.
            if task.paidActions.contains(control.action), control.action != .confirmPaid,
               !control.paidStepsConfirmed || task.paidPlan(for: control.action).map(control.covers) == false {
                throw RemoteFailure(.needsPaidConfirmation, "这一步要付费，需要在手机上单独确认")
            }
            // The yes to a waiting paid step is for the plan the phone showed;
            // if the Mac would now pay for more or someone else, ask again.
            if control.action == .confirmPaid, let plan = task.paidPlan(for: .confirmPaid), !control.covers(plan) {
                throw RemoteFailure(.needsPaidConfirmation, "要付费的步骤变了，请在手机上重新确认")
            }
            try await source.control(control, device: device)
            return try json(task)

        case .unpair:
            gate.forget(deviceID)
            return try json(PairReply(hostName: source.hostName))
        }
    }

    /// Ends the stream at the first event after the phone was removed, so a
    /// subscribe that passed the pairing check just before the removal does
    /// not keep sending.
    private func whilePaired(_ events: AsyncStream<RemoteEvent>, deviceID: String) -> AsyncStream<RemoteEvent> {
        let gate = self.gate
        let (stream, continuation) = AsyncStream<RemoteEvent>.makeStream(bufferingPolicy: .bufferingNewest(8))
        let relay = Task {
            for await event in events {
                guard gate.isPaired(deviceID) else { break }
                continuation.yield(event)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in relay.cancel() }
        return stream
    }

    /// A phone app built before a paid yes named its steps says yes without
    /// saying to what. Asking again would loop on that phone forever, so it
    /// is told to update instead (`refused`, whose message every version shows).
    public static let phoneTooOld = RemoteFailure(.refused, "没能确认付费：手机上的月之门可能太旧，请重新安装后再试")

    private func require(_ capability: HostCapability) throws {
        guard source.capabilities.contains(capability) else {
            throw RemoteFailure(.unsupported, "这台 Mac 上的月之门还不支持这个操作")
        }
    }

    /// http(s) links only, at most 50, trimmed and de-duplicated in order.
    func validated(_ request: AddRequest) throws -> AddRequest {
        var seen = Set<String>(), links: [String] = []
        for raw in request.links {
            let link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: link), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", url.host?.isEmpty == false else { continue }
            if seen.insert(link).inserted { links.append(link) }
        }
        guard !links.isEmpty else { throw RemoteFailure(.badRequest, "没有可以添加的链接") }
        guard links.count <= 50 else { throw RemoteFailure(.badRequest, "一次最多添加 50 个链接") }
        var out = request
        out.links = links
        return out
    }

    private func json<T: Encodable>(_ value: T) throws -> RemoteReply {
        .json(try RemoteJSON.encoder.encode(value))
    }
}
