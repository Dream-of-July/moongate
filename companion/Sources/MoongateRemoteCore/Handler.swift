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
    func summary(itemID: String) async throws -> RemoteSummary
    func minutes(itemID: String, action: SummaryAction, device: PairedDevice) async throws -> SummaryState
    func subtitles(itemID: String) async throws -> RemoteSubtitles
    func cover(itemID: String, maxPixelWidth: Int) async throws -> Data
    func file(id: String) async throws -> ServedFile
    /// Events for one subscriber; ends when the subscriber goes away.
    func events() -> AsyncStream<RemoteEvent>
    func addOptions(device: PairedDevice) async throws -> AddOptions
    func previewAdd(_ request: AddRequest, device: PairedDevice) async throws -> AddPreview
    func add(_ request: AddRequest, device: PairedDevice) async throws -> AddReply
    func control(_ request: ControlRequest, device: PairedDevice) async throws
    func remove(_ request: RemoveItemRequest, device: PairedDevice, check: @escaping PairingCheck) async throws -> RemoveItemReply
    func upload(_ upload: VideoUpload, device: PairedDevice) async throws -> UploadReply
    /// The current state of one task, for the checks the handler makes
    /// before passing a control on.
    func task(id: String) async -> RemoteTask?
    func reprocessOptions(itemID: String, device: PairedDevice) async throws -> RemoteReprocessOptions
    /// Starts processing one video again. Calls `approve` with what the run
    /// would pay for, worked out with the Mac's settings at that moment and
    /// in the same step that starts it; starts nothing when it throws.
    func reprocess(_ request: RemoteReprocessRequest, device: PairedDevice, approve: @escaping ReprocessApproval) async throws -> ReprocessReply
}

/// The handler's yes or no to the paid steps of a new pass: throws
/// `needsPaidConfirmation`, naming them, when the phone did not confirm them.
public typealias ReprocessApproval = @Sendable (_ paidSteps: [AddPreview.PaidStep], _ service: String?) throws -> Void

extension RemoteHostSource {
    public func remove(_ request: RemoveItemRequest, device: PairedDevice, check: @escaping PairingCheck) async throws -> RemoveItemReply {
        throw RemoteFailure(.unsupported, "这台 Mac 还不支持移除视频")
    }

    public func upload(_ upload: VideoUpload, device: PairedDevice) async throws -> UploadReply {
        throw RemoteFailure(.unsupported, "这台 Mac 还不支持接收视频")
    }

    public func minutes(itemID: String, action: SummaryAction, device: PairedDevice) async throws -> SummaryState {
        throw RemoteFailure(.unsupported, "请更新 Mac 上的月之门")
    }

    public func summary(itemID: String) async throws -> RemoteSummary {
        throw RemoteFailure(.unsupported, "这台 Mac 还不能提供总结")
    }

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

    public func reprocessOptions(itemID: String, device: PairedDevice) async throws -> RemoteReprocessOptions {
        throw RemoteFailure(.unsupported, "这台 Mac 上的月之门还不能从手机重新处理")
    }

    public func reprocess(_ request: RemoteReprocessRequest, device: PairedDevice, approve: @escaping ReprocessApproval) async throws -> ReprocessReply {
        throw RemoteFailure(.unsupported, "这台 Mac 上的月之门还不能从手机重新处理")
    }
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
    private let receipts: MutationReceipts

    public init(source: RemoteHostSource, gate: PairingGate, receiptDirectory: URL? = nil) {
        self.source = source
        self.gate = gate
        receipts = MutationReceipts(directory: receiptDirectory)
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
            // Only what the phone can read: an older phone fails on a name it
            // does not know.
            return try json(HelloReply(hostName: source.hostName, hostVersion: source.hostVersion,
                                       capabilities: hello.understood(source.capabilities), paired: paired))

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

        case let .minutes(itemID, action):
            try require(.minutes)
            return try json(try await source.minutes(itemID: validated(itemID: itemID), action: action, device: device))

        case let .summary(itemID):
            try require(.summary)
            let summary = try await source.summary(itemID: validated(itemID: itemID))
            let data = try RemoteJSON.encoder.encode(summary)
            guard data.count <= RemoteProtocol.maxFrameBytes else {
                throw RemoteFailure(.outOfRange, "这份总结包含的图片较多，请在 Mac 上查看")
            }
            // The read awaits stock library work. Do not disclose a saved
            // archive if this pairing was removed or replaced in the meantime.
            guard gate.pairedDevices.contains(where: { $0.id == deviceID && $0.pairedAt == device.pairedAt }) else {
                throw RemoteFailure(.notPaired, "这台手机还没和 Mac 配对")
            }
            return .json(data)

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
            let input = try validated(add)
            var preview = try await source.previewAdd(input.request, device: device)
            preview.rejected += input.rejected
            return try json(preview)

        case let .add(add):
            try require(.add)
            let input = try validated(add)
            let add = input.request
            // Never trust the phone's flag alone: ask what would be paid now,
            // with the Mac's settings at this moment.
            let preview = try await source.previewAdd(add, device: device)
            if !preview.paidSteps.isEmpty, add.paidStepsConfirmed, add.confirmedPaidSteps.isEmpty {
                throw Self.phoneTooOld
            }
            if !add.covers(preview) {
                throw RemoteFailure(.needsPaidConfirmation, "这次可能产生费用，需要在手机上单独确认")
            }
            var reply = try await source.add(add, device: device)
            reply.rejected += input.rejected
            return try json(reply)

        case let .control(control):
            try require(.control)
            guard let task = await source.task(id: control.taskID) else {
                throw RemoteFailure(.notFound, "找不到这个任务")
            }
            // Resume and retry approve a paid step in the app; from the phone
            // only the explicit confirmation does.
            if task.attention == .paidConfirmation, control.action == .resume || control.action == .retry {
                throw RemoteFailure(.needsPaidConfirmation, "这一步可能产生费用，请用“确认继续”")
            }
            if control.action == .confirmPaid, task.attention != .paidConfirmation {
                throw RemoteFailure(.refused, "这个任务现在不需要确认费用")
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
                throw RemoteFailure(.needsPaidConfirmation, "这一步可能产生费用，需要在手机上单独确认")
            }
            // The yes to a waiting paid step is for the plan the phone showed;
            // if the Mac would now pay for more or someone else, ask again.
            if control.action == .confirmPaid, let plan = task.paidPlan(for: .confirmPaid), !control.covers(plan) {
                throw RemoteFailure(.needsPaidConfirmation, "会产生费用的步骤变了，请在手机上重新确认")
            }
            try await source.control(control, device: device)
            return try json(task)

        case .upload:
            try require(.upload)
            throw RemoteFailure(.badRequest, "请使用视频上传通道")

        case let .removeItem(request):
            try require(.removeItem)
            _ = try validated(itemID: request.itemID)
            guard !request.itemID.contains("/"), !request.itemID.contains("\\") else {
                throw RemoteFailure(.badRequest, "请提供资料库项目编号")
            }
            let check = pairingCheck(device)
            do {
                let result = try await receipts.remove(request, device: device) { [source] in
                    try check()
                    return try await source.remove(request, device: device, check: check)
                }
                try check()
                return try json(result)
            } catch {
                try check()
                throw error as? RemoteFailure ?? RemoteFailure(.hostError, "Mac 无法确认移除结果，请刷新资料库")
            }

        case .unpair:
            gate.forget(deviceID)
            return try json(PairReply(hostName: source.hostName))

        case let .reprocessOptions(itemID):
            try require(.reprocess)
            return try json(try await source.reprocessOptions(itemID: try validated(itemID: itemID), device: device))

        case .lan:
            // The server answers this one itself, where it has a channel.
            throw RemoteFailure(.unsupported, "这台 Mac 没有局域网通道")

        case let .reprocess(request):
            try require(.reprocess)
            _ = try validated(itemID: request.itemID)
            return try json(try await source.reprocess(request, device: device) { steps, service in
                try Self.approve(request, paidSteps: steps, service: service)
            })
        }
    }

    private func pairingCheck(_ device: PairedDevice) -> PairingCheck {
        { [gate] in
            try Task.checkCancellation()
            guard gate.pairedDevices.contains(where: { $0.id == device.id && $0.pairedAt == device.pairedAt }) else {
                throw RemoteFailure(.notPaired, "配对已失效，请重新配对")
            }
        }
    }

    public func handleUpload(
        _ request: UploadRequest, from deviceID: String,
        ready: @escaping @Sendable () async throws -> Void,
        read: @escaping @Sendable (@escaping PairingCheck) async throws -> Data
    ) async -> RemoteReply {
        guard let device = gate.pairedDevices.first(where: { $0.id == deviceID }) else {
            return .failure(RemoteFailure(.notPaired, "这台手机还没和 Mac 配对"))
        }
        let check = pairingCheck(device)
        do {
            try require(.upload)
            let request = try request.validated()
            let result = try await receipts.upload(request, device: device) { itemID in
                try check()
                let upload = VideoUpload(request: request, itemID: itemID, check: check, ready: ready, read: { try await read(check) })
                return try await source.upload(upload, device: device)
            }
            try check()
            return try json(result)
        } catch {
            if !gate.pairedDevices.contains(where: { $0.id == device.id && $0.pairedAt == device.pairedAt }) {
                return .failure(RemoteFailure(.notPaired, "配对已失效，请重新配对"))
            }
            return .failure(error as? RemoteFailure ?? RemoteFailure(.hostError, "视频上传中断，请重新上传"))
        }
    }

    /// A new pass that would pay for something runs only when the phone
    /// showed those steps and the person said yes to them. Otherwise the
    /// failure names them, so the phone can ask.
    public static func approve(_ request: RemoteReprocessRequest, paidSteps: [AddPreview.PaidStep], service: String?) throws {
        try approve(paidSteps: paidSteps, service: service, confirmed: request.paidStepsConfirmed,
                    confirmedSteps: request.confirmedPaidSteps, confirmedService: request.confirmedPaidService)
    }

    static func approve(paidSteps: [AddPreview.PaidStep], service: String?, confirmed: Bool,
                        confirmedSteps: [AddPreview.PaidStep], confirmedService: String?) throws {
        guard !paidSteps.isEmpty else { return }
        let message: String
        if !confirmed {
            message = "这次可能产生费用，需要在手机上单独确认"
        } else if !Set(paidSteps).isSubset(of: Set(confirmedSteps)) {
            message = "会产生费用的步骤变了，请在手机上重新确认"
        } else if let service, service != confirmedService {
            message = "用到的服务换了，请在手机上重新确认"
        } else {
            return
        }
        throw RemoteFailure(.needsPaidConfirmation, message, paidSteps: paidSteps, paidService: service)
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
    public static let phoneTooOld = RemoteFailure(.refused, "没能确认费用：手机上的月之门可能太旧，请重新安装后再试")

    private func require(_ capability: HostCapability) throws {
        guard source.capabilities.contains(capability) else {
            throw RemoteFailure(.unsupported, "这台 Mac 上的月之门还不支持这个操作")
        }
    }

    /// http(s) links only, at most 50 admitted for processing. Keep a
    /// reason for input the existing normalisation would have dropped.
    private func validated(_ request: AddRequest) throws -> (request: AddRequest, rejected: [Rejection]) {
        var seen = Set<String>(), links: [String] = [], rejected: [Rejection] = []
        for raw in request.links {
            let link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard seen.insert(link).inserted else { continue }
            guard let url = URL(string: link), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", url.host?.isEmpty == false else {
                rejected.append(Rejection(link: link, reason: "不是可添加的网页链接"))
                continue
            }
            links.append(link)
        }
        guard !links.isEmpty else { throw RemoteFailure(.badRequest, "没有可以添加的链接") }
        guard links.count <= 50 else { throw RemoteFailure(.badRequest, "一次最多添加 50 个链接") }
        var out = request
        out.links = links
        return (out, rejected)
    }

    private func validated(itemID: String) throws -> String {
        guard !itemID.isEmpty, itemID.count <= 200 else { throw RemoteFailure(.badRequest, "请求格式不对") }
        return itemID
    }

    private func json<T: Encodable>(_ value: T) throws -> RemoteReply {
        .json(try RemoteJSON.encoder.encode(value))
    }
}
