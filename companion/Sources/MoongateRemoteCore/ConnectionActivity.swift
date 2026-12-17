import Foundation

/// Holds one system activity while at least one phone is connected, so the
/// Mac serves it as it would a person at the keyboard. Without it, a locked
/// screen or another app in front lets App Nap slow this app's timers until
/// the direct path is lost, the link falls back to a slow relay and reads
/// stall; an idle Mac could also sleep mid-film.
public final class ConnectionActivity: @unchecked Sendable {
    public typealias Begin = @Sendable () -> NSObjectProtocol
    public typealias End = @Sendable (NSObjectProtocol) -> Void

    private let lock = NSLock()
    private var connections = 0
    private var token: NSObjectProtocol?
    private let begin: Begin
    private let end: End

    public init(
        begin: @escaping Begin = {
            ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Serving videos to a paired iPhone")
        },
        end: @escaping End = { ProcessInfo.processInfo.endActivity($0) }
    ) {
        self.begin = begin
        self.end = end
    }

    public var isHolding: Bool { lock.withLock { token != nil } }

    public func opened() {
        lock.withLock {
            connections += 1
            if token == nil { token = begin() }
        }
    }

    public func closed() {
        lock.withLock {
            connections = max(0, connections - 1)
            if connections == 0, let held = token {
                end(held)
                token = nil
            }
        }
    }
}
