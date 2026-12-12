import Foundation

// MARK: - HTTP transport

public struct ComponentHTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    /// URL that finally served the body (after redirects).
    public let finalURL: URL

    public init(statusCode: Int, finalURL: URL) {
        self.statusCode = statusCode
        self.finalURL = finalURL
    }
}

/// Network boundary for managed components. Tests inject a fake; production uses
/// `URLSessionComponentTransport`. Every redirect is offered to `allowRedirect` first and must be
/// refused (not followed) when it returns false.
public protocol ComponentDownloadTransport: Sendable {
    func data(
        from url: URL,
        allowRedirect: @escaping @Sendable (URL) -> Bool
    ) async throws -> (Data, ComponentHTTPResponse)

    /// Streams the body to `destination` (created or truncated). Throws once more than
    /// `maxBytes` arrive. `progress` receives (received, expected total if known).
    func download(
        from url: URL,
        to destination: URL,
        maxBytes: Int64,
        allowRedirect: @escaping @Sendable (URL) -> Bool,
        progress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> ComponentHTTPResponse
}

public enum ComponentTransportError: Error, Equatable, Sendable {
    case tooLarge(limit: Int64)
}

#if os(macOS)
public struct URLSessionComponentTransport: ComponentDownloadTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(
        from url: URL,
        allowRedirect: @escaping @Sendable (URL) -> Bool
    ) async throws -> (Data, ComponentHTTPResponse) {
        let delegate = RedirectGuard(allowRedirect: allowRedirect)
        let (data, response) = try await session.data(for: Self.request(url), delegate: delegate)
        return (data, Self.httpResponse(response, requested: url))
    }

    public func download(
        from url: URL,
        to destination: URL,
        maxBytes: Int64,
        allowRedirect: @escaping @Sendable (URL) -> Bool,
        progress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws -> ComponentHTTPResponse {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        fm.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let delegate = RedirectGuard(allowRedirect: allowRedirect)
        let (bytes, response) = try await session.bytes(for: Self.request(url), delegate: delegate)
        let info = Self.httpResponse(response, requested: url)
        guard (200..<300).contains(info.statusCode) else { return info }
        let expected = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        if let expected, expected > maxBytes { throw ComponentTransportError.tooLarge(limit: maxBytes) }
        progress(0, expected)

        var received: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(256 * 1024)
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 256 * 1024 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if received > maxBytes { throw ComponentTransportError.tooLarge(limit: maxBytes) }
                progress(received, expected)
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
            if received > maxBytes { throw ComponentTransportError.tooLarge(limit: maxBytes) }
        }
        progress(received, expected)
        return info
    }

    private static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        if url.host == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        }
        return request
    }

    private static func httpResponse(_ response: URLResponse, requested: URL) -> ComponentHTTPResponse {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return ComponentHTTPResponse(statusCode: status, finalURL: response.url ?? requested)
    }

    /// Refuses a redirect the allowlist does not accept: the 3xx response is returned as is and
    /// the installer fails on its status instead of following it.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let allowRedirect: @Sendable (URL) -> Bool

        init(allowRedirect: @escaping @Sendable (URL) -> Bool) {
            self.allowRedirect = allowRedirect
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if let url = request.url, allowRedirect(url) {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }
}
#endif

// MARK: - Process runner

public struct ComponentProcessResult: Equatable, Sendable {
    public let exitCode: Int32
    public let standardOutput: String
    public let standardError: String
    public let timedOut: Bool

    public init(exitCode: Int32, standardOutput: String, standardError: String = "", timedOut: Bool = false) {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.timedOut = timedOut
    }
}

/// Subprocess boundary for unpacking (`ditto`, `zipinfo`) and the `--version` trial run.
public protocol ComponentProcessRunner: Sendable {
    func run(_ executable: URL, arguments: [String], timeout: TimeInterval) async throws -> ComponentProcessResult
}

#if os(macOS)
public struct FoundationComponentProcessRunner: ComponentProcessRunner {
    public init() {}

    public func run(
        _ executable: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ComponentProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                let out = Pipe()
                let err = Pipe()
                process.standardOutput = out
                process.standardError = err
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let state = TimeoutState()
                let pid = process.processIdentifier
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard process.isRunning else { return }
                    state.markTimedOut()
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if process.isRunning { kill(pid, SIGKILL) }
                    }
                }

                let group = DispatchGroup()
                let collected = CollectedOutput()
                group.enter()
                DispatchQueue.global().async {
                    collected.setOut(out.fileHandleForReading.readDataToEndOfFile())
                    group.leave()
                }
                group.enter()
                DispatchQueue.global().async {
                    collected.setErr(err.fileHandleForReading.readDataToEndOfFile())
                    group.leave()
                }
                process.waitUntilExit()
                group.wait()
                continuation.resume(returning: ComponentProcessResult(
                    exitCode: process.terminationStatus,
                    standardOutput: String(decoding: collected.out, as: UTF8.self),
                    standardError: String(decoding: collected.err, as: UTF8.self),
                    timedOut: state.timedOut
                ))
            }
        }
    }

    private final class TimeoutState: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var timedOut: Bool { lock.withLock { value } }
        func markTimedOut() { lock.withLock { value = true } }
    }

    private final class CollectedOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var outData = Data()
        private var errData = Data()
        var out: Data { lock.withLock { outData } }
        var err: Data { lock.withLock { errData } }
        func setOut(_ data: Data) { lock.withLock { outData = data } }
        func setErr(_ data: Data) { lock.withLock { errData = data } }
    }
}
#endif
