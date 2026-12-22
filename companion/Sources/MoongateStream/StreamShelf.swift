import Foundation
import Observation
@_exported import MoongateSubtitleTranslation

public enum StreamLink {
    public static func parse(_ text: String) -> URL? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.utf8.count <= 8192, !input.contains(where: \.isWhitespace),
              let url = URL(string: input), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    public static func youtubeID(_ url: URL) -> String? {
        let host = url.host()?.lowercased() ?? ""
        let parts = url.pathComponents.dropFirst()
        let identifier: String?
        if host == "youtu.be" {
            identifier = parts.first
        } else if host == "youtube.com" || host.hasSuffix(".youtube.com") {
            if ["live", "shorts", "embed"].contains(parts.first ?? "") {
                identifier = parts.dropFirst().first
            } else if url.path == "/watch" {
                identifier = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value
            } else { return nil }
        } else { return nil }
        guard let identifier, identifier.range(of: "^[a-zA-Z0-9_-]{11}$", options: .regularExpression) != nil else { return nil }
        return identifier
    }

    static func sameVideo(_ source: URL, _ current: URL) -> Bool {
        if let id = youtubeID(source) { return youtubeID(current) == id }
        return source == current
    }

    static func isBilibiliVideo(_ destination: URL) -> Bool {
        guard destination.scheme == "https", destination.user == nil, destination.password == nil,
              destination.port == nil, ["www.bilibili.com", "m.bilibili.com"].contains(destination.host?.lowercased()) else { return false }
        return destination.path.range(of: "^/video/(BV[a-zA-Z0-9]+|av[0-9]+)/?$", options: .regularExpression) != nil
    }

    public static func title(_ url: URL) -> String {
        if let id = youtubeID(url) { return "YouTube · \(id)" }
        let name = url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? ""
        if ["master", "index", "playlist", "video", "stream"].contains(name.lowercased()) {
            let parent = url.deletingLastPathComponent().lastPathComponent
            let host = url.host() ?? "在线视频"
            return parent.isEmpty || parent == "/" ? host : "\(parent.replacingOccurrences(of: "_", with: " ")) · \(host)"
        }
        return name.isEmpty || name == "/" ? url.host() ?? "在线视频" : name.replacingOccurrences(of: "_", with: " ")
    }

    /// Mac source descriptors intentionally discard all query parameters.
    /// Do not silently break a query-dependent stream or persist access tokens.
    public static func permanent(_ text: String) -> URL? {
        guard let url = parse(text) else { return nil }
        if let id = youtubeID(url) { return URL(string: "https://youtu.be/" + id) }
        guard url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    public static func native(_ url: URL) -> Bool {
        ["mp4", "m4v", "mov", "m3u8"].contains(url.pathExtension.lowercased())
    }
}

public enum StreamTranslation: String, Codable, CaseIterable, Sendable {
    case original = "仅原文", local = "系统翻译", deepSeek = "DeepSeek"
    case openAI = "OpenAI", responses = "OpenAI Responses", anthropic = "Anthropic"
    case automatic = "自动", appleIntelligence = "本机 Apple Intelligence"

    public var preference: SubtitleTranslationPreference? {
        switch self {
        case .original: nil
        case .local: .system
        case .automatic: .automatic
        case .appleIntelligence: .appleIntelligence
        case .deepSeek, .openAI, .responses, .anthropic: .configuredAPI
        }
    }

    // Persist the actual protocol on the link. A later change to the default
    // service must never redirect the link or its locally transcribed speech.
    public init?(preference: SubtitleTranslationPreference, configuredService: Self?) {
        switch preference {
        case .system: self = .local
        case .automatic: self = .automatic
        case .appleIntelligence: self = .appleIntelligence
        case .configuredAPI:
            guard let configuredService, configuredService.isCloud else { return nil }
            self = configuredService
        }
    }

    public static func rows(source: String?, configuredService: Self?,
                            runtime: SubtitleTranslationRuntime = .installed(lowLatency: false)) async -> [SubtitleRoutePresentation] {
        let pair = source.flatMap { SubtitleTranslationPair(from: $0, to: TranslationPackInstallState.targetLanguage) }
        let readiness: SubtitleTranslationReadiness?
        if let pair { readiness = await runtime.readiness(pair) } else { readiness = nil }
        return SubtitleRouteLanguage.zhHans.rows(pair: pair, readiness: readiness,
                                                 apiConfigured: configuredService?.isCloud == true)
    }
}

public struct StreamEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let url: URL
    public let title: String
    public let added: Date
    public let translation: StreamTranslation
    public init(id: String, url: URL, title: String, added: Date, translation: StreamTranslation) {
        self.id = id
        self.url = url
        self.title = title
        self.added = added
        self.translation = translation
    }

    public var site: String { url.host()?.replacingOccurrences(of: "www.", with: "") ?? "在线" }
}

/// A private, device-local list. It is never included in a Mac pairing,
/// a host's library snapshot, a playback log or a subtitle cache.
@MainActor @Observable
public final class StreamShelf {
    public private(set) var entries: [StreamEntry] = []
    private let file: URL
    private var unreadable = false
    @ObservationIgnored private var checkpoints = [String: CaptionCheckpoint]()
    // A collapsed player can keep translating even while paused. Track its
    // session without extending the lifetime of the player or its web view.
    @ObservationIgnored private let sessions = NSHashTable<StreamSession>.weakObjects()
    private let captionDirectory: URL
    public enum Problem: Error { case invalid, unreadable }

    public init(directory: URL = .applicationSupportDirectory) {
        file = directory.appending(path: "Moongate/Online/links.json")
        let root = directory == .applicationSupportDirectory ? URL.cachesDirectory : directory
        captionDirectory = root.appending(path: "Moongate/Online/Captions")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            entries = try JSONDecoder().decode([StreamEntry].self, from: Data(contentsOf: file))
            guard entries.allSatisfy({ $0.id.hasPrefix("stream:") && StreamLink.parse($0.url.absoluteString) != nil }),
                  Set(entries.map(\.id)).count == entries.count else { throw Problem.unreadable }
        } catch { entries = []; unreadable = true }
    }

    public func add(_ links: [String], titles: [String: String] = [:], translation: StreamTranslation = .local) throws {
        var next = entries
        for link in links.reversed() {
            guard let url = StreamLink.parse(link) else { throw Problem.invalid }
            let existing = next.first { $0.url == url }
            let fallback = StreamLink.title(url)
            let title = titles[link]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            next.removeAll { $0.url == url }
            next.insert(StreamEntry(id: existing?.id ?? "stream:" + UUID().uuidString, url: url,
                                    title: title.isEmpty ? existing?.title ?? fallback : title,
                                    added: existing?.added ?? Date(), translation: translation), at: 0)
        }
        try save(next)
    }

    public func rename(_ id: String, title: String) throws {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = entries.firstIndex(where: { $0.id == id }) else { throw Problem.invalid }
        var next = entries
        let old = next[index]
        next[index] = StreamEntry(id: old.id, url: old.url, title: String(trimmed.prefix(180)), added: old.added, translation: old.translation)
        try save(next)
    }

    public func playback(_ entry: StreamEntry) -> StreamSession {
        let session = StreamSession(entry)
        sessions.add(session)
        guard entry.translation.isCloud, session.web != nil, entries.contains(entry) else { return session }
        let checkpoint = checkpoints[entry.id] ?? CaptionCheckpoint(directory: captionDirectory, id: entry.id)
        checkpoints[entry.id] = checkpoint
        session.checkpoint = checkpoint
        return session
    }

    public func remove(_ id: String) throws {
        guard entries.contains(where: { $0.id == id }) else { return }
        try save(entries.filter { $0.id != id })
        // Revoke approval immediately, but only after the removal committed.
        for session in sessions.allObjects where session.entry.id == id { session.stop() }
        let checkpoint = checkpoints.removeValue(forKey: id) ?? CaptionCheckpoint(directory: captionDirectory, id: id)
        Task { await checkpoint.discard() }
    }

    private func save(_ next: [StreamEntry]) throws {
        guard !unreadable else { throw Problem.unreadable }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        #if os(iOS)
        try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtection])
        #else
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        #endif
        entries = next
    }
}
