import Foundation

/// Chooses an already saved edition. No provider, import, sync or credential API.
public enum SavedSummaryLookup {
    public enum Copy: Equatable, Sendable {
        case phone, synced, unsynced, conflict, changed
    }
    /// The media identity the person opened, not a later snapshot with the same item ID.
    public struct Media: Equatable, Sendable {
        private struct File: Equatable, Hashable, Sendable {
            let id: String
            let size: Int64

            init?(_ value: RemoteFile) {
                guard !value.id.isEmpty, value.size > 0 else { return nil }
                id = value.id
                size = value.size
            }
        }

        let itemID: String
        private let updatedAt: Date
        private let files: Set<File>
        private let playing: File?

        public init?(item: RemoteItem, playing: RemoteFile? = nil) {
            guard let files = Self.identities(item.files) else { return nil }
            if let playing {
                guard let file = File(playing), files.contains(file) else { return nil }
                self.playing = file
            } else {
                self.playing = nil
            }
            itemID = item.id
            updatedAt = item.updatedAt
            self.files = files
        }

        fileprivate func matches(_ listing: RemoteItem) -> Bool {
            guard listing.id == itemID, listing.updatedAt == updatedAt,
                  let listed = Self.identities(listing.files), listed == files else { return false }
            return playing.map(listed.contains) ?? true
        }

        private static func identities(_ files: [RemoteFile]) -> Set<File>? {
            let entries = Set(files.compactMap(File.init))
            guard !entries.isEmpty, entries.count == files.count,
                  Set(entries.map(\.id)).count == entries.count else { return nil }
            return entries
        }
    }

    public struct Origin: Equatable, Sendable {
        let host: String
        let media: Media

        /// A retained file can never cross hosts or source editions. Proving
        /// ownership now still requires the same media captured when opened.
        public static func prove(host: String?, media: Media?, listing: RemoteItem?,
                                 kept: RemoteFile?, storedHost: String?) -> Self? {
            guard let host, let media, let listing, media.matches(listing) else { return nil }
            if let kept, !SaveToPhone.matches(kept, sourceHost: storedHost, host: host, listing: listing) { return nil }
            return Self(host: host, media: media)
        }
    }
    public enum Source: Equatable, Sendable {
        case mac, legacyMac, local(Copy), connectionFallback, differentMacTrack, differentMacFile, unlinkedMacEdition
    }
    public enum Outcome: Equatable, Sendable {
        /// Neither the legacy Mac response nor the existing phone caches bind
        /// an archive to a playable file. A matching caption hash is insufficient.
        case reference(RemoteSummary, Source)
        case noLocal, reconnect, unsupported, noRemote, differentItem, tooLargeOnMac, notPaired, retry
    }

    /// Caller supplies only a copy validated against its owning item and selected
    /// subtitle revision. A synced copy cannot shadow an updated Mac archive.
    /// Catalogue proof authorizes reading, not representing it as current media.
    /// `readMac` is the legacy read-only `.summary` RPC only.
    @MainActor
    public static func resolve(
        route: SummaryRoute, mayRead: Bool, local: (RemoteSummary, Copy)?,
        selectedRevision: String?, originVerified: Bool, readMac: () async throws -> RemoteSummary
    ) async throws -> Outcome {
        if route == .mac && !originVerified {
            if let local { return .reference(local.0, .differentMacFile) }
            return .differentItem
        }
        if let local, local.1 != .synced || route != .mac || !mayRead {
            return .reference(local.0, .local(local.1))
        }
        guard route == .mac else { return route == .phone ? .noLocal : .reconnect }
        guard mayRead else { return .unsupported }
        do {
            let remote = try await readMac()
            try Task.checkCancellation()
            if let selectedRevision, let revision = remote.sourceRevision, revision != selectedRevision {
                if let local { return .reference(local.0, .differentMacTrack) }
                return .reference(remote, .unlinkedMacEdition)
            }
            return .reference(remote, remote.sourceRevision == nil ? .legacyMac : .mac)
        } catch is CancellationError { throw CancellationError() }
        catch let failure as RemoteFailure {
            // Missing/denied is not permission to resurrect a stale synced copy.
            if failure.code == .notFound { return .noRemote }
            if failure.code == .unsupported { return .unsupported }
            // The network is fine: only pairing again can help.
            if failure.code == .notPaired { return .notPaired }
            // Only the summary RPC enters this closure. Its source and
            // response cap both use outOfRange for an oversized archive;
            // outOfRange for byte-range reads is not handled here.
            if failure.code == .outOfRange { return .tooLargeOnMac }
            return .retry
        } catch {
            try Task.checkCancellation()
            if let local { return .reference(local.0, .connectionFallback) }
            return .retry
        }
    }
}
