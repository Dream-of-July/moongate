import CryptoKit
import Foundation

/// Both ends keep their wire vocabulary and saved editions across betas.
/// Only enabled features are offered, requested or expected at handshake.
public enum BetaFeatures {
    public static let videoSummary = false
    // Reading an archive uses only the paired, authenticated .summary RPC.
    // .minutes covers generation AND uploads. Without `videoSummary` no upload
    // is sent or accepted; see `summaryRequests` for generation on the Mac.
    public static let capabilities = Set(HostCapability.allCases)
        .subtracting(videoSummary ? [] : [.minutes])
    /// What the apps use: the set above, plus asking the Mac to generate one
    /// saved summary after the person confirms its offer. A host has to opt
    /// in (`AppLibrarySource.init(acceptsSummaryRequests:)`).
    public static let summaryRequests = capabilities.union([.minutes])
    // An older paired Mac can still play normally without serving saved summaries.
    public static let expectedCapabilities = capabilities.subtracting(videoSummary ? [.removeItem, .upload] : [.summary, .removeItem, .upload])
}

/// Only a confirmed, one-use offer can contact the Mac's model. Receiving
/// phone minutes is a separate operation and never invokes a language model.
public enum SummaryAction: Codable, Equatable, Sendable {
    case inspect
    case generate(offer: UUID)
    case progress(job: UUID)
    case receive(revision: String, text: RemoteSummary)
}

public enum SummaryState: Codable, Equatable, Sendable {
    case ready
    case offer(id: UUID, service: String, model: String, count: Int)
    case working(UUID)
    case failed(Issue)
    public enum Issue: String, Codable, Sendable {
        case settings, subtitles, changed, format, image, failed, conflict, tooLarge, busy
    }
}

extension RemoteSubtitles {
    /// Compare the actual track sent to the phone, including revisions to the
    /// translation. Overlay positions and original language hints can differ.
    public func summaryRevision() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(cues))).base64EncodedString()
    }
}

extension RemoteSummary {
    /// The Mac extracts its own frames. No image payload, URL or key is uploaded.
    public var textOnly: Self {
        .init(cueCount: cueCount, overview: overview, relations: relations, chapters: chapters.map {
            .init(title: $0.title, lead: $0.lead, seconds: $0.seconds, jpeg: Data(),
                  frameSeconds: $0.frameSeconds, paragraphs: $0.paragraphs, relations: $0.relations,
                  evidence: $0.evidence, pictureCue: $0.pictureCue)
        }, sourceRevision: sourceRevision)
    }
}

public enum SummaryRoute: Equatable, Sendable {
    case mac, phone, offlineCopy, unavailable
    public static func resolve(stream: Bool, listed: Bool, online: Bool, saved: Bool, phoneTranscript: Bool = false) -> Self {
        if stream || (saved && phoneTranscript) { return .phone }
        if online && listed { return .mac }
        if saved { return listed ? .offlineCopy : .phone }
        return .unavailable
    }
}
