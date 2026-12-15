import Foundation

/// One search order for every external executable the app runs (yt-dlp, deno, ffmpeg, ffprobe;
/// the local recognition runtime has its own list of places, see `locateLocalRecognitionRuntime`):
///
///     env var override -> app-managed (<support>/components/bin) -> Homebrew -> /usr/bin -> PATH
///
/// An explicit env var override always wins (same rule as the Windows `BinaryLocator`): whoever
/// sets `MOONGATE_YTDLP_PATH` & co. means that binary, even when a managed copy exists.
/// `ComponentManager` never installs or updates a component while its override is in use.
///
/// Homebrew means `HOMEBREW_PREFIX`, `/opt/homebrew` and `/usr/local`; for ffmpeg/ffprobe the
/// keg-only `opt/ffmpeg-full/bin` directories are included too. `MOONGATE_IGNORE_HOMEBREW=1` skips
/// every Homebrew/`/usr/local` location (also when it appears in PATH) to simulate a Mac
/// without Homebrew.
///
/// The type is a pure function over an injected environment and file-system probe, so tests can
/// describe any machine without touching the real disk.
public struct ComponentLocator: Sendable {

    /// Where a located executable came from.
    public enum Source: String, Codable, Equatable, Sendable {
        case appManaged
        case environmentOverride
        case homebrew
        case system
        case path
    }

    public struct Location: Equatable, Sendable {
        public let path: String
        public let source: Source

        public init(path: String, source: Source) {
            self.path = path
            self.source = source
        }

        public var directory: String { (path as NSString).deletingLastPathComponent }
    }

    /// What to look for. Each lookup keeps its historical env var name.
    public struct Tool: Equatable, Sendable {
        public let name: String
        public let environmentVariable: String?
        /// Homebrew keg-only formulas whose `opt/<keg>/bin` also holds this executable.
        public let homebrewOptKegs: [String]
        /// true: keg-only dirs are searched before `<prefix>/bin` (subtitle rendering wants
        /// ffmpeg-full); false: after it (keeps the historical choice, only adds a fallback).
        public let prefersOptKegs: Bool

        public init(
            name: String,
            environmentVariable: String? = nil,
            homebrewOptKegs: [String] = [],
            prefersOptKegs: Bool = false
        ) {
            self.name = name
            self.environmentVariable = environmentVariable
            self.homebrewOptKegs = homebrewOptKegs
            self.prefersOptKegs = prefersOptKegs
        }

        public static let ytDlp = Tool(name: "yt-dlp", environmentVariable: "MOONGATE_YTDLP_PATH")
        public static let deno = Tool(name: "deno", environmentVariable: "MOONGATE_DENO_PATH")
        /// ffmpeg handed to yt-dlp (`--ffmpeg-location`): plain Homebrew ffmpeg first, ffmpeg-full as fallback.
        public static let ffmpeg = Tool(
            name: "ffmpeg", environmentVariable: "MOONGATE_FFMPEG_PATH",
            homebrewOptKegs: ["ffmpeg-full"], prefersOptKegs: false
        )
        public static let ffprobe = Tool(
            name: "ffprobe", environmentVariable: "MOONGATE_FFPROBE_PATH",
            homebrewOptKegs: ["ffmpeg-full"], prefersOptKegs: false
        )
        /// ffmpeg for subtitle conversion and local ASR audio extraction: ffmpeg-full first.
        public static let ffmpegPreferringFull = Tool(
            name: "ffmpeg", environmentVariable: "MOONGATE_FFMPEG_PATH",
            homebrewOptKegs: ["ffmpeg-full"], prefersOptKegs: true
        )
        /// ffmpeg for burning subtitles; callers additionally require libass.
        public static let subtitleRendererFFmpeg = Tool(
            name: "ffmpeg", environmentVariable: "MOONGATE_BURN_FFMPEG_PATH",
            homebrewOptKegs: ["ffmpeg-full"], prefersOptKegs: true
        )

        /// The tool a bare executable name refers to in the setup check.
        public static func named(_ name: String) -> Tool {
            switch name {
            case "yt-dlp": return .ytDlp
            case "deno": return .deno
            case "ffmpeg": return .ffmpeg
            case "ffprobe": return .ffprobe
            default: return Tool(name: name)
            }
        }
    }

    public static let ignoreHomebrewVariable = "MOONGATE_IGNORE_HOMEBREW"
    public static let standardHomebrewPrefixes = ["/opt/homebrew", "/usr/local"]
    public static let systemDirectories = ["/usr/bin"]

    public let environment: [String: String]
    /// `<support>/components/bin`; nil disables the app-managed location.
    public let managedBinDirectory: String?
    private let isExecutable: @Sendable (String) -> Bool

    public init(
        environment: [String: String],
        managedBinDirectory: String?,
        isExecutable: @escaping @Sendable (String) -> Bool
    ) {
        self.environment = environment
        self.managedBinDirectory = managedBinDirectory.flatMap { $0.isEmpty ? nil : $0 }
        self.isExecutable = isExecutable
    }

    /// The real machine: process environment, the app's components directory, the real disk.
    public static var standard: ComponentLocator {
        ComponentLocator(
            environment: ProcessInfo.processInfo.environment,
            managedBinDirectory: defaultManagedBinDirectory.path,
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }
        )
    }

    /// `<AppSettings.supportDirectory>/components`.
    public static var defaultComponentsDirectory: URL {
        AppSettings.supportDirectory.appendingPathComponent("components", isDirectory: true)
    }

    public static var defaultManagedBinDirectory: URL {
        defaultComponentsDirectory.appendingPathComponent("bin", isDirectory: true)
    }

    // MARK: Search order

    public var ignoresHomebrew: Bool {
        guard let value = environment[Self.ignoreHomebrewVariable]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return ["1", "true", "yes"].contains(value)
    }

    /// Homebrew prefixes in search order (custom HOMEBREW_PREFIX first); empty when ignored.
    public var homebrewPrefixes: [String] {
        guard !ignoresHomebrew else { return [] }
        var prefixes: [String] = []
        if let custom = environment["HOMEBREW_PREFIX"], !custom.isEmpty {
            prefixes.append(Self.trimmingTrailingSlashes(custom))
        }
        prefixes.append(contentsOf: Self.standardHomebrewPrefixes)
        return Self.deduplicated(prefixes)
    }

    /// `<prefix>/bin` for every Homebrew prefix; empty when ignored.
    public var homebrewBinDirectories: [String] {
        homebrewPrefixes.map { $0 + "/bin" }
    }

    /// PATH entries, minus Homebrew locations when they are ignored.
    public var pathDirectories: [String] {
        guard let path = environment["PATH"], !path.isEmpty else { return [] }
        let dirs = path.split(separator: ":").map(String.init).filter { !$0.isEmpty }
        guard ignoresHomebrew else { return Self.deduplicated(dirs) }
        return Self.deduplicated(dirs.filter { !isHomebrewLocation($0) })
    }

    /// Whether `path` lies under a Homebrew prefix (including the custom one, even when ignored).
    public func isHomebrewLocation(_ path: String) -> Bool {
        var prefixes = Self.standardHomebrewPrefixes
        if let custom = environment["HOMEBREW_PREFIX"], !custom.isEmpty {
            prefixes.append(Self.trimmingTrailingSlashes(custom))
        }
        let normalized = Self.trimmingTrailingSlashes(path)
        return prefixes.contains { normalized == $0 || normalized.hasPrefix($0 + "/") }
    }

    /// Directories searched after the override and the managed copy, in order (Homebrew, system, PATH).
    public func searchDirectories(for tool: Tool) -> [String] {
        var dirs: [String] = []
        let prefixes = homebrewPrefixes
        let optDirs = prefixes.flatMap { prefix in tool.homebrewOptKegs.map { "\(prefix)/opt/\($0)/bin" } }
        let binDirs = prefixes.map { $0 + "/bin" }
        dirs.append(contentsOf: tool.prefersOptKegs ? optDirs + binDirs : binDirs + optDirs)
        dirs.append(contentsOf: Self.systemDirectories)
        dirs.append(contentsOf: pathDirectories)
        return Self.deduplicated(dirs)
    }

    /// Every candidate in search order, without checking the disk.
    public func candidates(for tool: Tool) -> [Location] {
        var result: [Location] = []
        var seen = Set<String>()
        func add(_ path: String, _ source: Source) {
            if seen.insert(path).inserted { result.append(Location(path: path, source: source)) }
        }
        if let variable = tool.environmentVariable,
           let custom = environment[variable], !custom.isEmpty,
           // yt-dlp finds deno by name on PATH; an override with another file
           // name would satisfy the setup check but never reach yt-dlp.
           tool.name != "deno" || (custom as NSString).lastPathComponent == "deno" {
            add(custom, .environmentOverride)
        }
        if let managed = managedBinDirectory {
            add(Self.trimmingTrailingSlashes(managed) + "/" + tool.name, .appManaged)
        }
        let homebrewDirs = Set(homebrewPrefixes.flatMap { prefix in
            [prefix + "/bin"] + tool.homebrewOptKegs.map { "\(prefix)/opt/\($0)/bin" }
        })
        let systemDirs = Set(Self.systemDirectories)
        for dir in searchDirectories(for: tool) {
            let source: Source = homebrewDirs.contains(dir) ? .homebrew
                : systemDirs.contains(dir) ? .system
                : .path
            add(dir + "/" + tool.name, source)
        }
        return result
    }

    /// First executable candidate that also passes `accept` (e.g. Burner's libass check).
    public func locate(_ tool: Tool, where accept: (String) -> Bool = { _ in true }) -> Location? {
        candidates(for: tool).first { isExecutable($0.path) && accept($0.path) }
    }

    /// First executable candidate outside the app-managed directory (the Homebrew/PATH fallback).
    public func locateExternal(_ tool: Tool) -> Location? {
        candidates(for: tool).first { $0.source != .appManaged && isExecutable($0.path) }
    }

    // MARK: Local recognition runtime

    /// Executable names of the local recognition runtime (whisper.cpp's CLI).
    public static let localRecognitionRuntimeNames = ["whisper-cli", "whisper-cli.exe"]

    /// whisper.cpp's VAD tool, shipped beside whisper-cli (bundled runtime, Homebrew).
    public static let localRecognitionVADToolNames = ["whisper-vad-speech-segments", "whisper-vad-speech-segments.exe"]

    /// The VAD tool next to the local recognition runtime `runtime` (its folder, then that
    /// folder's `bin`), else in a standard Homebrew bin. nil when none is there: only the repair
    /// of old drifted subtitle times needs it, and it is skipped without one.
    public static func localRecognitionVADTool(
        nextTo runtime: URL,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        let folder = runtime.deletingLastPathComponent()
        var folders = [folder, folder.appendingPathComponent("bin", isDirectory: true)]
        folders.append(contentsOf: standardHomebrewPrefixes.map { URL(fileURLWithPath: "\($0)/bin", isDirectory: true) })
        for directory in folders {
            for name in localRecognitionVADToolNames {
                let candidate = directory.appendingPathComponent(name, isDirectory: false)
                if isExecutable(candidate.path) { return candidate }
            }
        }
        return nil
    }

    /// `<support>/asr/runtime`: where a staged runtime and its manifest live.
    public static var defaultLocalRecognitionRuntimeDirectory: URL {
        AppSettings.supportDirectory
            .appendingPathComponent("asr", isDirectory: true)
            .appendingPathComponent("runtime", isDirectory: true)
    }

    /// The places the local recognition runtime is looked for before PATH, in order:
    /// the app's runtime folder and its `bin`, the path saved in Settings, the runtime
    /// inside the app bundle and its `bin`, then the standard Homebrew bins. Homebrew is
    /// named outright because an app opened from Finder gets a PATH without it.
    public func localRecognitionRuntimeSearchURLs(
        runtimeDirectory: URL,
        configuredPath: String,
        bundledRuntimeDirectory: URL?
    ) -> [URL] {
        var urls = [
            runtimeDirectory,
            runtimeDirectory.appendingPathComponent("bin", isDirectory: true),
        ]
        let configured = configuredPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty {
            urls.append(URL(fileURLWithPath: configured))
        }
        if let bundledRuntimeDirectory {
            urls.append(bundledRuntimeDirectory)
            urls.append(bundledRuntimeDirectory.appendingPathComponent("bin", isDirectory: true))
        }
        let name = Self.localRecognitionRuntimeNames[0]
        urls.append(contentsOf: Self.standardHomebrewPrefixes.map {
            URL(fileURLWithPath: "\($0)/bin/\(name)")
        })
        return urls
    }

    /// The local recognition runtime on this machine: the places above, then PATH.
    /// A folder with a runtime manifest only counts when its executable passes the
    /// manifest's checks (`ASRRuntimeLocator`).
    public func locateLocalRecognitionRuntime(
        runtimeDirectory: URL,
        configuredPath: String,
        bundledRuntimeDirectory: URL?
    ) -> ASRRuntimeInfo? {
        ASRRuntimeLocator(
            extraSearchURLs: localRecognitionRuntimeSearchURLs(
                runtimeDirectory: runtimeDirectory,
                configuredPath: configuredPath,
                bundledRuntimeDirectory: bundledRuntimeDirectory
            ),
            environmentPath: environment["PATH"]
        ).locate()
    }

    // MARK: Subprocess PATH

    /// PATH for yt-dlp and friends. yt-dlp finds deno through PATH only, so the directory of the
    /// deno this locator picks (override, managed, Homebrew or PATH) goes first; that way the
    /// setup check and the engine agree on which deno runs. Then the managed bin, then Homebrew's
    /// standard bins unless ignored, then the inherited PATH.
    public func subprocessPath() -> String {
        let inherited = (environment["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin:/bin")
            .components(separatedBy: ":")
            .filter { !$0.isEmpty }
        var parts = ignoresHomebrew ? inherited.filter { !isHomebrewLocation($0) } : inherited
        if !ignoresHomebrew {
            // Historical behaviour: only insert the standard bins when PATH lacks them.
            for dir in ["/usr/local/bin", "/opt/homebrew/bin"] where !parts.contains(dir) {
                parts.insert(dir, at: 0)
            }
        }
        if let managed = managedBinDirectory.map(Self.trimmingTrailingSlashes) {
            parts.removeAll { $0 == managed }
            parts.insert(managed, at: 0)
        }
        if let deno = locate(.deno) {
            let denoDirectory = Self.trimmingTrailingSlashes(deno.directory)
            if !denoDirectory.isEmpty {
                parts.removeAll { $0 == denoDirectory }
                parts.insert(denoDirectory, at: 0)
            }
        }
        if parts.isEmpty { parts = ["/usr/bin", "/bin"] }
        return parts.joined(separator: ":")
    }

    // MARK: Helpers

    private static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func trimmingTrailingSlashes(_ path: String) -> String {
        var value = path
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
