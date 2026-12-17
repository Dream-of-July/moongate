import CoreTransferable
import Foundation
import MoongateRemoteCore
import os
import UIKit
import UniformTypeIdentifiers

/// What happened on the way to a picture: the link, the bridge's answers to
/// the player, the player's own errors and each rebuild. Kept on the phone
/// so "视频没有加载出来" can be traced afterwards; shared only by the person,
/// from the Mac menu. No titles, file names or addresses: file ids are cut
/// to a few characters, as the Mac's log does with devices.
enum PlaybackLog {
    private static let lock = NSLock()
    private static var lines: [String] = []
    private static var loaded = false
    private static let keep = 600
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Moongate", category: "playback")

    static func errorCode(_ error: Error) -> String {
        PlaybackDiagnostic.errorCode(error)
    }

    // Don't re-export legacy cached lines that may contain full NSError text.
    private static var fileURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("playback-log-v2.txt")
    }

    static func note(_ text: String) {
        logger.info("\(text, privacy: .private)")
        let line = "\(stamp()) \(text)"
        lock.withLock {
            loadIfNeeded()
            lines.append(line)
            if lines.count > keep { lines.removeFirst(lines.count - keep) }
            // A whole rewrite of a few dozen KB; notes come seconds apart.
            try? (lines.joined(separator: "\n") + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }

    /// A short, stable handle for a file id, enough to tell reads apart.
    static func short(_ id: String) -> String { String(id.prefix(6)) }

    /// The record with a header saying which app and system wrote it.
    static func export() throws -> URL {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let header = "月之门 iPhone \(version) (\(build)), iOS \(UIDevice.current.systemVersion)\n"
        let body = lock.withLock { () -> String in
            loadIfNeeded()
            return lines.joined(separator: "\n")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("月之门连接记录.txt")
        try (header + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let old = try? String(contentsOf: fileURL, encoding: .utf8) {
            lines = old.split(separator: "\n").suffix(keep).map(String.init)
        }
    }

    private static func stamp() -> String {
        Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
    }
}

/// The record as a file for the share sheet, written when it is chosen.
struct PlaybackLogExport: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { _ in
            SentTransferredFile(try PlaybackLog.export())
        }
    }
}
