import Foundation
import MoongateCore

/// Binds an action to the file edition drawn in the transcript, without
/// accepting an in-progress read as the displayed document.
struct TranscriptFileReads {
    struct Edition: Equatable {
        struct Artifact: Equatable {
            let id: UUID
            let role: String
            let path: String
        }

        let itemID: UUID
        let versionID: UUID
        let root: URL
        let targetLanguage: String?
        let artifacts: [Artifact]
    }

    struct Intent: Equatable {
        let edition: Edition
        /// Includes the revision/read cache key, unlike the stable edition.
        let key: String
        /// Keep the resolver input separate from the editor's stable edition:
        /// a correction can add the first generated sidecar.
        var artifacts: [Edition.Artifact] = []
    }

    struct DraftScope: Equatable {
        let edition: Edition
        let source: URL
    }

    struct Read: Equatable {
        fileprivate init(intent: Intent) { self.intent = intent }
        let intent: Intent
        private let id = UUID()
    }

    struct Presented {
        let read: Read
        let loaded: LoadedSubtitleDocument
    }

    private var requested: Read?
    private var presented: Presented?

    /// Earlier text may remain visible while a read is in flight.
    var presentedEdition: Edition? { presented?.read.intent.edition }

    var presentedDraftScope: DraftScope? {
        guard let presented else { return nil }
        let edition = presented.read.intent.edition
        let url = presented.loaded.url.standardizedFileURL
        if presented.loaded.origin == .sidecar {
            // The app's correction sidecar is the same editable source only
            // if it has one unambiguous recorded subtitle partner.
            let matches = Set(edition.artifacts.map { edition.root.appendingPathComponent($0.path).standardizedFileURL }
                .filter { $0 != url && SubtitleDocument.sidecarURL(forTranslatedSubtitle: $0) == url })
            if matches.count == 1, let subtitle = matches.first { return DraftScope(edition: edition, source: subtitle) }
        }
        return DraftScope(edition: edition, source: url)
    }

    mutating func begin(_ intent: Intent?) -> Read? {
        requested = intent.map { Read(intent: $0) }
        return requested
    }

    mutating func finish(_ read: Read?, loaded: LoadedSubtitleDocument?) {
        guard read == requested else { return }
        presented = read.flatMap { read in loaded.map { Presented(read: read, loaded: $0) } }
    }

    func current(matching intent: Intent?) -> Presented? {
        guard let intent, let presented, presented.read == requested, presented.read.intent == intent else { return nil }
        return presented
    }

    mutating func adopt(_ loaded: LoadedSubtitleDocument, after read: Read) -> Bool {
        guard current(matching: read.intent)?.read == read else { return false }
        let next = begin(read.intent)
        finish(next, loaded: loaded)
        return true
    }
}
