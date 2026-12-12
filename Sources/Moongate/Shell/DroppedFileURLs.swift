import Foundation

/// File URLs of one drop, collected from the item providers' callbacks,
/// which arrive on any thread.
final class DroppedFileURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [Int: URL] = [:]

    func set(_ url: URL, at index: Int) {
        lock.lock()
        urls[index] = url
        lock.unlock()
    }

    /// In the order the files were dropped.
    var ordered: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls.sorted { $0.key < $1.key }.map(\.value)
    }
}
