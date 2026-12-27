import Foundation
import Observation

/// One user-confirmed operation. Only an unanswered request can be retried.
/// A new action after a terminal receipt must use a fresh request ID.
@MainActor @Observable
public final class PhoneMacRemoval {
    public enum State: Equatable {
        case idle, removing, completed, refused(String), partialFailure(String), unconfirmed(String)
    }

    public private(set) var state: State = .idle
    public private(set) var request: RemoveItemRequest?
    private var pending: [String: (SaveToPhone.PairingGeneration, RemoveItemRequest)] = [:]

    public init() {}

    public var canRetry: Bool {
        if case .unconfirmed = state { return true }
        return false
    }

    public func hasPendingRequest(for itemID: String) -> Bool { pending[itemID] != nil }

    public func remove(itemID: String, current: () -> SaveToPhone.PairingGeneration?,
                       send: (RemoveItemRequest) async throws -> RemoveItemReply, refresh: () async -> Void) async {
        guard state != .removing else { return }
        guard let generation = current() else { state = .refused("请先连接已配对的 Mac。"); return }
        let (pairing, request) = pending[itemID] ?? (generation, RemoveItemRequest(itemID: itemID))
        self.request = request
        guard generation == pairing else {
            pending[itemID] = nil
            state = .refused("配对已更改，请重新确认移除。")
            return
        }
        pending[itemID] = (generation, request)
        state = .removing
        do {
            try Task.checkCancellation()
            let reply = try await send(request)
            pending[itemID] = nil
            guard current() == pairing else { state = .refused("配对已更改，无法确认移除结果。"); return }
            switch reply {
            case .completed:
                await refresh()
                state = current() == pairing ? .completed : .refused("配对已更改，请检查原 Mac。")
            case .refused(let failure):
                state = .refused(failure.message)
            case .partialFailure(let failure):
                state = .partialFailure("部分文件或记录未能移除，请在 Mac 上检查。\(failure.message)")
            }
        } catch let failure as RemoteFailure where failure.code != .hostError {
            pending[itemID] = nil
            state = .refused(failure.message)
        } catch {
            state = .unconfirmed("未收到 Mac 的移除回执，请重试以核对结果。")
        }
    }
}
