import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

#if canImport(Darwin)
/// Why a lookup gave nothing. Logs carry only this, never the song or the query.
public enum LRCLIBFailure: String, Sendable, Equatable, Error {
    case network
    case timeout
    case rateLimited
    case server
    case badResponse
    case tooLarge
    case cancelled
    case outOfTime
}

public enum LRCLIBSearchOutcome: Sendable, Equatable {
    case records([LyricsCandidate], fromCache: Bool)
    case failed(LRCLIBFailure)

    public var records: [LyricsCandidate] {
        if case .records(let records, _) = self { return records }
        return []
    }
}

/// The limits the client keeps; tests shrink the waits.
public struct LRCLIBClientConfiguration: Sendable {
    public var baseURL = URL(string: "https://lrclib.net")!
    public var requestTimeout: TimeInterval = 8
    public var maximumResponseBytes = 2 * 1024 * 1024
    public var maximumRecords = 20
    /// Between two requests: this, plus up to `maximumSpacingJitter`.
    public var minimumSpacing: TimeInterval = 0.4
    public var maximumSpacingJitter: TimeInterval = 0.1
    /// A 429 asking to wait longer than this ends the lookup.
    public var maximumRetryAfter: TimeInterval = 10
    /// A 429 without Retry-After waits this long.
    public var defaultRetryAfter: TimeInterval = 1
    public var serverErrorRetryDelay: TimeInterval = 1
    public var cacheDirectory: URL?
    public var resultLifetime: TimeInterval = 30 * 24 * 3600
    /// An empty result, or one the scoring did not accept.
    public var emptyResultLifetime: TimeInterval = 3 * 24 * 3600
    public var maximumCacheFiles = 200
    public var maximumCacheBytes = 10 * 1024 * 1024

    public init(cacheDirectory: URL? = nil) {
        self.cacheDirectory = cacheDirectory
    }
}

/// Looks lyrics up on LRCLIB (https://lrclib.net), one request at a time, politely:
/// identified User-Agent, spacing between requests, `Retry-After` honoured, results
/// cached on this Mac. Only the cleaned song title and channel name are ever sent.
public actor LRCLIBClient {
    public static func userAgent(version: String) -> String {
        "Moongate/\(version) (https://github.com/Dream-of-July/moongate)"
    }

    /// The `lyrics-cache` folder in the app's support folder.
    public static let cacheFolderName = "lyrics-cache"

    private let session: URLSession
    private let userAgent: String
    private let configuration: LRCLIBClientConfiguration
    private let log: @Sendable (String) -> Void
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let now: @Sendable () -> Date

    private var lastRequestEnded: Date?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        userAgent: String,
        configuration: LRCLIBClientConfiguration = LRCLIBClientConfiguration(),
        session: URLSession? = nil,
        log: @escaping @Sendable (String) -> Void = { DiagnosticLog.shared.info($0, category: "lyrics") },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            guard seconds > 0 else { return }
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.userAgent = userAgent
        self.configuration = configuration
        self.session = session ?? Self.makeSession()
        self.log = log
        self.sleep = sleep
        self.now = now
    }

    /// No cookies, no URL cache: nothing about the lookups stays outside the lyrics cache.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    /// `/api/search` for one request of the plan. `+` and `&` in a name stay part of it.
    public nonisolated static func searchURL(for request: LyricsQuery.Request, baseURL: URL) -> URL? {
        var items: [URLQueryItem] = []
        if let freeText = request.freeText {
            items.append(URLQueryItem(name: "q", value: freeText))
        } else {
            guard let track = request.trackName else { return nil }
            items.append(URLQueryItem(name: "track_name", value: track))
            if let artist = request.artistName { items.append(URLQueryItem(name: "artist_name", value: artist)) }
        }
        guard var components = URLComponents(url: baseURL.appendingPathComponent("api/search"), resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.queryItems = items
        // URLComponents leaves "+" as is, which a server reads as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    /// Records for `request`, from the cache when fresh, else from LRCLIB.
    /// Never throws: a failure is an outcome. `deadline` bounds every wait.
    public func search(
        _ request: LyricsQuery.Request,
        control: TaskControlToken? = nil,
        deadline: Date? = nil
    ) async -> LRCLIBSearchOutcome {
        guard let url = Self.searchURL(for: request, baseURL: configuration.baseURL) else {
            return .records([], fromCache: false)
        }
        if let cached = cachedRecords(for: url) {
            log("lyrics: cache hit (\(cached.count) records)")
            return .records(cached, fromCache: true)
        }
        await acquire()
        defer { release() }
        let outcome = await fetch(url, control: control, deadline: deadline)
        lastRequestEnded = now()
        switch outcome {
        case .records(let records, _):
            store(records, for: url)
            log("lyrics: lookup returned \(records.count) records")
        case .failed(let failure):
            log("lyrics: lookup failed (\(failure.rawValue))")
        }
        return outcome
    }

    /// The scoring accepted nothing from `request`: keep its cached result only briefly.
    public func markUnaccepted(_ request: LyricsQuery.Request) {
        guard let url = Self.searchURL(for: request, baseURL: configuration.baseURL),
              let file = cacheFile(for: url),
              var envelope = readEnvelope(at: file) else { return }
        let shorter = envelope.savedAt.addingTimeInterval(configuration.emptyResultLifetime)
        guard shorter < envelope.expiresAt else { return }
        envelope.expiresAt = shorter
        writeEnvelope(envelope, to: file)
    }

    // MARK: - Serial requests

    private func acquire() async {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    // MARK: - Network

    private func fetch(_ url: URL, control: TaskControlToken?, deadline: Date?) async -> LRCLIBSearchOutcome {
        let jitter = Self.jitterFraction(for: url)
        if let lastRequestEnded {
            let spacing = configuration.minimumSpacing + configuration.maximumSpacingJitter * jitter
            let wait = lastRequestEnded.addingTimeInterval(spacing).timeIntervalSince(now())
            if let failure = await pause(wait, control: control, deadline: deadline) { return .failed(failure) }
        }
        var retriedRateLimit = false
        var retriedServer = false
        while true {
            if control?.isCancelled == true { return .failed(.cancelled) }
            let remaining = deadline.map { $0.timeIntervalSince(now()) } ?? configuration.requestTimeout
            guard remaining > 0 else { return .failed(.outOfTime) }
            let attempt = await send(url, timeout: min(configuration.requestTimeout, remaining), control: control)
            switch attempt {
            case .success(let data):
                return decode(data)
            case .failure(let failure):
                return .failed(failure)
            case .retryAfter(let seconds):
                guard !retriedRateLimit else { return .failed(.rateLimited) }
                retriedRateLimit = true
                let wait = seconds ?? configuration.defaultRetryAfter
                guard wait <= configuration.maximumRetryAfter else { return .failed(.rateLimited) }
                // LRCLIB asks for a small jitter on top, so throttled clients do not retry together.
                if let failure = await pause(wait * (1 + 0.3 * jitter), control: control, deadline: deadline) {
                    return .failed(failure == .outOfTime ? .rateLimited : failure)
                }
            case .serverError(let retryAfter):
                guard !retriedServer else { return .failed(.server) }
                retriedServer = true
                let wait = min(retryAfter ?? configuration.serverErrorRetryDelay, configuration.maximumRetryAfter)
                if let failure = await pause(wait, control: control, deadline: deadline) {
                    return .failed(failure == .outOfTime ? .server : failure)
                }
            }
        }
    }

    private enum Attempt {
        case success(Data)
        case failure(LRCLIBFailure)
        case retryAfter(TimeInterval?)
        case serverError(TimeInterval?)
    }

    private func send(_ url: URL, timeout: TimeInterval, control: TaskControlToken?) async -> Attempt {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        let session = self.session
        let maximumBytes = configuration.maximumResponseBytes
        do {
            return try await withThrowingTaskGroup(of: Attempt.self) { group in
                group.addTask {
                    try await Self.load(request, session: session, maximumBytes: maximumBytes)
                }
                group.addTask {
                    // Stops the request when the task is cancelled or the time is up.
                    let started = Date()
                    while true {
                        try await Task.sleep(nanoseconds: 100_000_000)
                        if control?.isCancelled == true { return .failure(.cancelled) }
                        if Date().timeIntervalSince(started) > timeout + 0.5 { return .failure(.timeout) }
                    }
                }
                let first = try await group.next() ?? .failure(.network)
                group.cancelAll()
                return first
            }
        } catch {
            return .failure(Self.failure(for: error))
        }
    }

    private static func load(_ request: URLRequest, session: URLSession, maximumBytes: Int) async throws -> Attempt {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { return .failure(.badResponse) }
        switch http.statusCode {
        case 200...299:
            break
        case 429:
            return .retryAfter(retryAfterSeconds(http.value(forHTTPHeaderField: "Retry-After")))
        case 500...599:
            return .serverError(retryAfterSeconds(http.value(forHTTPHeaderField: "Retry-After")))
        default:
            return .failure(.badResponse)
        }
        guard response.expectedContentLength <= Int64(maximumBytes) else { return .failure(.tooLarge) }
        var data = Data()
        data.reserveCapacity(min(maximumBytes, max(0, Int(response.expectedContentLength))))
        for try await byte in bytes {
            guard data.count < maximumBytes else { return .failure(.tooLarge) }
            if data.count % 65_536 == 0 { try Task.checkCancellation() }
            data.append(byte)
        }
        return .success(data)
    }

    static func retryAfterSeconds(_ value: String?) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value), seconds >= 0, seconds.isFinite { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: value) { return max(0, date.timeIntervalSinceNow) }
        return nil
    }

    private static func failure(for error: Error) -> LRCLIBFailure {
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return .timeout
            case .cancelled: return .cancelled
            default: return .network
            }
        }
        return .network
    }

    private func decode(_ data: Data) -> LRCLIBSearchOutcome {
        guard let list = LyricsCandidate.lenientList(from: data) else { return .failed(.badResponse) }
        // Instrumentals and records without lyrics are no use to the scoring.
        let records = list.prefix(configuration.maximumRecords)
            .filter { !$0.instrumental && !$0.lyricLines.isEmpty }
            .map(Self.trimmed)
        return .records(records, fromCache: false)
    }

    /// Only what the scoring reads: synced lyrics go when there are plain ones.
    private static func trimmed(_ record: LyricsCandidate) -> LyricsCandidate {
        var record = record
        if let plain = record.plainLyrics, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            record.syncedLyrics = nil
        }
        return record
    }

    /// Waits `seconds`, unless that runs past the deadline or the task is cancelled.
    private func pause(_ seconds: TimeInterval, control: TaskControlToken?, deadline: Date?) async -> LRCLIBFailure? {
        guard seconds > 0 else { return nil }
        if let deadline, now().addingTimeInterval(seconds) > deadline { return .outOfTime }
        if control?.isCancelled == true { return .cancelled }
        do { try await sleep(seconds) } catch { return .cancelled }
        return control?.isCancelled == true ? .cancelled : nil
    }

    /// A fixed fraction in [0, 1) from the URL: the same lookup always waits the same.
    nonisolated static func jitterFraction(for url: URL) -> Double {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return Double(hash % 1000) / 1000
    }

    // MARK: - Cache

    struct Envelope: Codable {
        var savedAt: Date
        var expiresAt: Date
        var records: [LyricsCandidate]
    }

    private func cacheFile(for url: URL) -> URL? {
        guard let directory = configuration.cacheDirectory else { return nil }
        return directory.appendingPathComponent(Self.cacheKey(for: url) + ".json", isDirectory: false)
    }

    nonisolated static func cacheKey(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func cachedRecords(for url: URL) -> [LyricsCandidate]? {
        guard let file = cacheFile(for: url), let envelope = readEnvelope(at: file) else { return nil }
        guard envelope.expiresAt > now() else { return nil }
        return envelope.records
    }

    private func readEnvelope(at file: URL) -> Envelope? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Envelope.self, from: data)
    }

    private func writeEnvelope(_ envelope: Envelope, to file: URL) {
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func store(_ records: [LyricsCandidate], for url: URL) {
        guard let directory = configuration.cacheDirectory, let file = cacheFile(for: url) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let savedAt = now()
        let lifetime = records.isEmpty ? configuration.emptyResultLifetime : configuration.resultLifetime
        writeEnvelope(Envelope(savedAt: savedAt, expiresAt: savedAt.addingTimeInterval(lifetime), records: records), to: file)
        prune(directory, keeping: file)
    }

    /// Drops expired files, then the oldest ones until the folder is within its limits.
    private func prune(_ directory: URL, keeping newest: URL) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return }
        var kept: [(url: URL, savedAt: Date, size: Int)] = []
        let current = now()
        for file in files where file.pathExtension == "json" {
            let values = try? file.resourceValues(forKeys: Set(keys))
            let size = values?.fileSize ?? 0
            guard let envelope = readEnvelope(at: file), envelope.expiresAt > current else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            kept.append((file, envelope.savedAt, size))
        }
        kept.sort { $0.savedAt == $1.savedAt ? $0.url.lastPathComponent < $1.url.lastPathComponent : $0.savedAt < $1.savedAt }
        var totalBytes = kept.reduce(0) { $0 + $1.size }
        var count = kept.count
        for entry in kept where count > configuration.maximumCacheFiles || totalBytes > configuration.maximumCacheBytes {
            guard entry.url.standardizedFileURL != newest.standardizedFileURL else { continue }
            try? FileManager.default.removeItem(at: entry.url)
            count -= 1
            totalBytes -= entry.size
        }
    }
}
#endif
