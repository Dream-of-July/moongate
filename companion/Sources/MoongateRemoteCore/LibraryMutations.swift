import CryptoKit
import Foundation

public struct RemoveItemRequest: Codable, Equatable, Sendable {
    public let itemID: String
    public let requestID: UUID

    public init(itemID: String, requestID: UUID = UUID()) {
        self.itemID = itemID
        self.requestID = requestID
    }
}

/// Only .completed means the library record and its owned files are gone.
public enum RemoveItemReply: Codable, Equatable, Sendable {
    case completed
    case refused(RemoteFailure)
    case partialFailure(RemoteFailure)

    public static let missing = Self.refused(RemoteFailure(.notFound, "视频已移除或找不到"))
    public static let busy = Self.refused(RemoteFailure(.refused, "这个视频正在处理，处理完再试"))
}

public struct UploadRequest: Codable, Equatable, Sendable {
    public static let maximumBytes: Int64 = 20_000_000_000
    public let requestID: UUID
    public let fileName: String
    public let byteCount: Int64
    public let transcribe: Bool
    public var paidStepsConfirmed: Bool
    public var confirmedPaidSteps: [AddPreview.PaidStep]
    public var confirmedPaidService: String?

    public init(fileName: String, byteCount: Int64, requestID: UUID = UUID(), transcribe: Bool = false,
                paidStepsConfirmed: Bool = false, confirmedPaidSteps: [AddPreview.PaidStep] = [],
                confirmedPaidService: String? = nil) {
        self.requestID = requestID
        self.fileName = fileName
        self.byteCount = byteCount
        self.transcribe = transcribe
        self.paidStepsConfirmed = paidStepsConfirmed
        self.confirmedPaidSteps = confirmedPaidSteps
        self.confirmedPaidService = confirmedPaidService
    }

    func validated() throws -> Self {
        guard (1...Self.maximumBytes).contains(byteCount) else {
            throw RemoteFailure(.outOfRange, "视频不能为空或超过 20 GB")
        }
        let leaf = fileName.split(omittingEmptySubsequences: false) { "/\\:".contains($0) }.last ?? ""
        let clean = String(leaf.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard clean.utf8.count <= 255, !clean.isEmpty, !(clean as NSString).pathExtension.isEmpty else {
            throw RemoteFailure(.badRequest, "视频文件名无效")
        }
        return Self(fileName: clean, byteCount: byteCount, requestID: requestID, transcribe: transcribe,
                    paidStepsConfirmed: paidStepsConfirmed, confirmedPaidSteps: confirmedPaidSteps,
                    confirmedPaidService: confirmedPaidService)
    }

    public func approve(_ steps: [AddPreview.PaidStep], service: String?) throws {
        try RemoteRequestHandler.approve(paidSteps: steps, service: service, confirmed: paidStepsConfirmed,
                                         confirmedSteps: confirmedPaidSteps, confirmedService: confirmedPaidService)
    }
}

public struct UploadReply: Codable, Equatable, Sendable {
    public let itemID: String
    public let taskID: String?

    public init(itemID: String, taskID: String? = nil) {
        self.itemID = itemID
        self.taskID = taskID
    }
}

public typealias PairingCheck = @Sendable () throws -> Void

/// One receipt per pairing and request. Store only digests, opaque ids and safe
/// results. A retry after a lost reply can skip the entire body.
actor MutationReceipts {
    private enum Receipt: Codable {
        case removal(String, RemoveItemReply)
        case upload(String, UploadReply)
    }

    private let directory: URL?
    private var completed: [String: Receipt] = [:]
    private var removals: [String: (String, Task<RemoveItemReply, Error>)] = [:]
    private var uploading: [String: String] = [:]

    init(directory: URL?) { self.directory = directory }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func key(_ id: UUID, _ device: PairedDevice) -> String {
        Self.digest("\(device.id)|\(device.pairedAt.timeIntervalSince1970)|\(id)")
    }

    private var conflict: RemoteFailure { RemoteFailure(.badRequest, "请求编号已用于其他操作") }

    private func receipt(_ key: String) throws -> Receipt? {
        if let saved = completed[key] { return saved }
        guard let directory else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(key)
        do { return try RemoteJSON.decoder.decode(Receipt.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func save(_ receipt: Receipt, key: String) throws {
        completed[key] = receipt
        if let directory {
            try RemoteJSON.encoder.encode(receipt).write(to: directory.appendingPathComponent(key), options: .atomic)
            completed[key] = nil
        }
    }

    func remove(_ request: RemoveItemRequest, device: PairedDevice,
                action: @escaping @Sendable () async throws -> RemoveItemReply) async throws -> RemoveItemReply {
        let key = key(request.requestID, device)
        guard uploading[device.id] != key else { throw conflict }
        if let saved = try receipt(key) {
            guard case let .removal(id, result) = saved, id == request.itemID else { throw conflict }
            return result
        }
        if let (id, running) = removals[key] {
            guard id == request.itemID else { throw conflict }
            return try await running.value
        }
        let task = Task { try await action() }
        removals[key] = (request.itemID, task)
        defer { removals[key] = nil }
        let result = try await task.value
        try save(.removal(request.itemID, result), key: key)
        return result
    }

    func upload(_ request: UploadRequest, device: PairedDevice,
                action: @Sendable (UUID) async throws -> UploadReply) async throws -> UploadReply {
        let key = key(request.requestID, device)
        let fingerprint = Self.digest("\(request.byteCount)|\(request.transcribe)|\(request.fileName)")
        if let saved = try receipt(key) {
            guard case let .upload(id, result) = saved, id == fingerprint else { throw conflict }
            return result
        }
        guard removals[key] == nil else { throw conflict }
        guard uploading[device.id] == nil else { throw RemoteFailure(.refused, "这台手机正在上传另一个视频，请稍后再试") }
        uploading[device.id] = key
        defer { uploading[device.id] = nil }
        // The same pairing always gets the same library id, even if the Mac
        // quit after inserting the item but before writing the receipt.
        let hex = Array(key.prefix(32))
        let id = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(hex[$0]) }.joined(separator: "-")
        guard let itemID = UUID(uuidString: id) else { throw conflict }
        let result = try await action(itemID)
        try save(.upload(fingerprint, result), key: key)
        return result
    }
}
