import Foundation

/// Whether the Mac's application firewall keeps phones from reaching this
/// app directly. Blocked, a phone still connects through the relay, only
/// slower, so the iPhone panel says why and where to change it.
public enum FirewallVerdict: Equatable, Sendable {
    case open
    /// "Block all incoming connections" is on.
    case blocksEverything
    /// This app is set to block incoming connections.
    case blocksApp
}

public enum Firewall {
    static let tool = URL(fileURLWithPath: "/usr/libexec/ApplicationFirewall/socketfilterfw")

    /// Network › Firewall in System Settings.
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension?Firewall")!

    /// Reads the firewall with its own tool (no administrator rights needed
    /// for reading). nil when it could not be read.
    public static func check(appPath: String) async -> FirewallVerdict? {
        await Task.detached(priority: .utility) {
            guard let global = run(["--getglobalstate"]) else { return nil }
            return verdict(globalState: global, blockAll: run(["--getblockall"]), app: run(["--getappblocked", appPath]))
        }.value
    }

    /// From the tool's answers, e.g. "Firewall is enabled. (State = 1)",
    /// "Firewall has block all state set to enabled.", "Incoming connection
    /// to /Applications/X.app is blocked." An app the firewall does not list
    /// reads as permitted.
    static func verdict(globalState: String, blockAll: String?, app: String?) -> FirewallVerdict? {
        let global = globalState.lowercased()
        if global.contains("state = 0") || global.contains("disabled") { return .open }
        guard global.contains("enabled") else { return nil }
        if let blockAll, blockAll.lowercased().contains("set to enabled") { return .blocksEverything }
        if let app, app.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix("is blocked.") { return .blocksApp }
        return .open
    }

    private static func run(_ arguments: [String]) -> String? {
        guard FileManager.default.isExecutableFile(atPath: tool.path) else { return nil }
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
