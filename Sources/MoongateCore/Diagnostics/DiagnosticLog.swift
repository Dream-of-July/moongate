import Foundation
#if canImport(os)
import os
#endif

/// The app's log: every line goes to the unified system log (`os.Logger`) and,
/// once file logging is on, to `<support>/logs/moongate.log`.
///
/// - Every line passes through `DiagnosticRedactor` before it is written
///   anywhere, so tool output can be logged as is.
/// - The file is created with permission 0600 in a 0700 folder. At 1 MB it is
///   renamed to `moongate.1.log` (the older one to `moongate.2.log`); three
///   files at most are kept, the current one included.
/// - Writes run on one serial queue and never block the caller. A failed write
///   is dropped; logging must never break a task.
public final class DiagnosticLog: @unchecked Sendable {
    public enum Level: String, Sendable {
        case info
        case error
    }

    /// The shared log. It writes to the system log only until the app calls
    /// `enableFileLogging(in:)` at launch, so tests and the CLI never create files.
    public static let shared = DiagnosticLog()

    public static let fileName = "moongate.log"
    public static let defaultMaxBytes = 1_000_000
    public static let defaultKeptFiles = 3

    private let queue = DispatchQueue(label: "moongate.diagnostic-log")
    private let redactor: DiagnosticRedactor
    private let maxBytes: Int
    private let keptFiles: Int
    private let now: @Sendable () -> Date
    private let knownSecrets: @Sendable () -> [String]
    private let subsystem: String
    /// The last lines logged in this process, for the diagnostics export when
    /// there is no log file (tests, CLI). Touched only on `queue`.
    private var recent: [String] = []
    public static let recentLimit = 200
    // Touched only on `queue`.
    private var directory: URL?
    private var handle: FileHandle?
    private var currentSize = 0

    public init(
        directory: URL? = nil,
        maxBytes: Int = defaultMaxBytes,
        keptFiles: Int = defaultKeptFiles,
        redactor: DiagnosticRedactor = DiagnosticRedactor(),
        knownSecrets: @escaping @Sendable () -> [String] = { DiagnosticSecrets.shared.current },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.directory = directory
        self.maxBytes = max(1, maxBytes)
        self.keptFiles = max(1, keptFiles)
        self.redactor = redactor
        self.now = now
        self.knownSecrets = knownSecrets
        self.subsystem = Bundle.main.bundleIdentifier ?? "Moongate"
    }

    /// Starts writing `moongate.log` in `directory` (the app passes
    /// `AppSettings.supportDirectory/logs`).
    public func enableFileLogging(in directory: URL) {
        queue.async {
            self.closeFile()
            self.directory = directory
        }
    }

    public func info(_ message: String, category: String) {
        log(message, category: category, level: .info)
    }

    public func error(_ message: String, category: String) {
        log(message, category: category, level: .error)
    }

    public func log(_ message: String, category: String, level: Level) {
        // The credentials held at this moment are masked too; they are only compared, never kept.
        let redacted = redactor.addingKnownSecrets(knownSecrets()).redact(message)
        let date = now()
        #if canImport(os)
        let logger = Logger(subsystem: subsystem, category: category)
        switch level {
        // Already redacted, so it is safe to show unmasked in Console.
        case .info: logger.info("\(redacted, privacy: .public)")
        case .error: logger.error("\(redacted, privacy: .public)")
        }
        #endif
        queue.async {
            let entry = Self.format(redacted, category: category, level: level, date: date)
            self.remember(entry)
            self.append(entry)
        }
    }

    /// The most recent log lines, oldest first: from the log files when file
    /// logging is on (earlier sessions included), else from this process.
    /// Every line was redacted when it was written.
    public func recentLines(limit: Int = DiagnosticLog.recentLimit) -> [String] {
        queue.sync {
            let lines: [String]
            if let directory {
                try? handle?.synchronize()
                lines = (0 ..< keptFiles).reversed().flatMap { index -> [String] in
                    guard let data = try? Data(contentsOf: fileURL(in: directory, index: index)),
                          let text = String(data: data, encoding: .utf8) else { return [] }
                    return text.components(separatedBy: "\n").filter { !$0.isEmpty }
                }
            } else {
                lines = recent.flatMap { $0.components(separatedBy: "\n").filter { !$0.isEmpty } }
            }
            return Array(lines.suffix(max(0, limit)))
        }
    }

    private func remember(_ entry: String) {
        recent.append(entry)
        if recent.count > Self.recentLimit { recent.removeFirst(recent.count - Self.recentLimit) }
    }

    /// Waits until every line logged so far has been written. For tests and shutdown.
    public func flush() {
        queue.sync {}
    }

    // MARK: - File

    static func format(_ message: String, category: String, level: Level, date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let lines = message.isEmpty ? [""] : message.components(separatedBy: "\n")
        let head = "\(formatter.string(from: date)) [\(level.rawValue)] [\(category)] "
        let indent = String(repeating: " ", count: 2)
        return lines.enumerated()
            .map { $0.offset == 0 ? head + $0.element : indent + $0.element }
            .joined(separator: "\n") + "\n"
    }

    private func append(_ entry: String) {
        guard let directory else { return }
        let data = Data(entry.utf8)
        if handle == nil { openFile(in: directory) }
        if handle != nil, currentSize > 0, currentSize + data.count > maxBytes {
            rotate(in: directory)
        }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            currentSize += data.count
        } catch {
            closeFile()
        }
    }

    private func fileURL(in directory: URL, index: Int) -> URL {
        index == 0
            ? directory.appendingPathComponent(Self.fileName)
            : directory.appendingPathComponent("moongate.\(index).log")
    }

    private func openFile(in directory: URL) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = fileURL(in: directory, index: 0)
            if !fm.fileExists(atPath: url.path) {
                guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
            }
            // A file left by an older build or copied in may be wider; narrow it.
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let handle = try FileHandle(forWritingTo: url)
            currentSize = Int(try handle.seekToEnd())
            self.handle = handle
        } catch {
            handle = nil
        }
    }

    private func closeFile() {
        try? handle?.close()
        handle = nil
        currentSize = 0
    }

    private func rotate(in directory: URL) {
        closeFile()
        let fm = FileManager.default
        if keptFiles > 1 {
            try? fm.removeItem(at: fileURL(in: directory, index: keptFiles - 1))
            for index in stride(from: keptFiles - 2, through: 0, by: -1) {
                let source = fileURL(in: directory, index: index)
                guard fm.fileExists(atPath: source.path) else { continue }
                try? fm.moveItem(at: source, to: fileURL(in: directory, index: index + 1))
            }
        } else {
            try? fm.removeItem(at: fileURL(in: directory, index: 0))
        }
        openFile(in: directory)
    }
}
