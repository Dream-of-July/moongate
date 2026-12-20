import Foundation
import MoongateCore

/// Where new downloads and imported videos go (M5). The default stays
/// `~/Downloads/Moongate`; a chosen folder is kept in
/// `AppSettings.downloadsFolderPath`. Library items keep the folder they were
/// made in (`LibraryVersion.rootPath`), so changing this never moves or
/// loses anything already in the library, and a running or resumed task keeps
/// the folder its request already carries.
enum DownloadsFolder {
    /// `~/Downloads/Moongate`, the folder every record before M5 is relative to.
    static var defaultURL: URL {
        // 极少数沙箱/无 Downloads 目录的环境下 urls(for:) 可能为空，回退到家目录下 Downloads，避免越界崩溃。
        let base = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        return base.appendingPathComponent("Moongate", isDirectory: true)
    }

    /// The folder new downloads go to for these settings.
    static func current(for settings: AppSettings, defaultURL: URL = DownloadsFolder.defaultURL) -> URL {
        guard let path = settings.downloadsFolderPath, path.hasPrefix("/") else { return defaultURL }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    enum RevealDecision: Equatable {
        case show(URL)
        case defaultUnavailable
        case chosenUnavailable
    }

    /// Finder shows the recorded location only. Never validate a choice
    /// (which can create it) or resolve a fallback intended for new work.
    static func revealDecision(
        for settings: AppSettings,
        defaultURL: URL = DownloadsFolder.defaultURL,
        fileManager: FileManager = .default
    ) -> RevealDecision {
        let directory: URL
        let unavailable: RevealDecision
        if let path = settings.downloadsFolderPath {
            guard path.hasPrefix("/") else { return .chosenUnavailable }
            directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            unavailable = .chosenUnavailable
        } else {
            directory = defaultURL
            unavailable = .defaultUnavailable
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, fileManager.isReadableFile(atPath: directory.path) else {
            return unavailable
        }
        return .show(directory)
    }

    /// What to store for a chosen folder: nil when it is the default one, so
    /// choosing the default again leaves the settings file as it was.
    static func storedPath(for folder: URL, defaultURL: URL = DownloadsFolder.defaultURL) -> String? {
        LibraryVersion.storedRootPath(for: folder, defaultRoot: defaultURL)
    }

    enum Problem: Error, Equatable {
        /// It does not exist and cannot be made.
        case cannotCreate
        case notAFolder
        case notWritable
        /// Inside the app itself, its support folder or the disk's top level.
        case reserved
        /// Inside the default `~/Downloads/Moongate` folder, or holding it (the
        /// home folder, `~/Downloads`): the library would see the same video
        /// under two folders, and "Find videos on disk" would offer it again.
        case overlapsDefault
    }

    /// Checks a folder someone picked: it exists or can be made, it is a
    /// folder, a test file can be written there, it is not inside the app,
    /// its support folder or `/`, and it neither sits inside the default
    /// folder nor holds it (choosing the default folder itself is fine).
    /// Symlinks are resolved first, so a link cannot point the downloads into
    /// one of those. Returns the resolved folder to store.
    static func validate(
        _ folder: URL,
        reserved: [URL] = DownloadsFolder.reservedLocations,
        defaultURL: URL = DownloadsFolder.defaultURL,
        fileManager: FileManager = .default
    ) -> Result<URL, Problem> {
        guard folder.isFileURL, folder.path.hasPrefix("/") else { return .failure(.notAFolder) }
        // Checked before anything is created, so a refused choice leaves no folder behind.
        let requested = folder.standardizedFileURL
        guard requested.path != "/", !reserved.contains(where: { isLocated(requested, inside: $0) }) else {
            return .failure(.reserved)
        }
        if overlapsWithoutBeingEqual(requested, defaultURL) { return .failure(.overlapsDefault) }
        var isDirectory: ObjCBool = false
        if !fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory) {
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                return .failure(.cannotCreate)
            }
            isDirectory = true
        }
        guard isDirectory.boolValue else { return .failure(.notAFolder) }
        let resolved = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path != "/" else { return .failure(.reserved) }
        for location in reserved where isLocated(resolved, inside: location) {
            return .failure(.reserved)
        }
        if overlapsWithoutBeingEqual(resolved, defaultURL) { return .failure(.overlapsDefault) }
        guard fileManager.isWritableFile(atPath: resolved.path), canWrite(in: resolved, fileManager: fileManager) else {
            return .failure(.notWritable)
        }
        return .success(resolved)
    }

    /// The folder new downloads and imports should go to right now. The
    /// stored choice is checked again here, without creating anything: an
    /// unplugged drive, a deleted folder, or a hand-edited settings file that
    /// points somewhere refused falls back to the default folder, and
    /// `unavailable` names the folder that could not be used so the caller
    /// can say so.
    static func folderForNewWork(
        settings: AppSettings,
        reserved: [URL] = DownloadsFolder.reservedLocations,
        defaultURL: URL = DownloadsFolder.defaultURL,
        fileManager: FileManager = .default
    ) -> (folder: URL, unavailable: URL?) {
        let chosen = current(for: settings, defaultURL: defaultURL)
        guard storedPath(for: chosen, defaultURL: defaultURL) != nil else { return (defaultURL, nil) }
        let usable = problemInUse(chosen, reserved: reserved, defaultURL: defaultURL, fileManager: fileManager) == nil
        return usable ? (chosen, nil) : (defaultURL, chosen)
    }

    /// Why a stored folder cannot take new files now; nil when it can. Unlike
    /// `validate`, a missing folder is not made again: it may be a drive that
    /// is not plugged in.
    static func problemInUse(
        _ folder: URL,
        reserved: [URL] = DownloadsFolder.reservedLocations,
        defaultURL: URL = DownloadsFolder.defaultURL,
        fileManager: FileManager = .default
    ) -> Problem? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory) else { return .cannotCreate }
        guard isDirectory.boolValue else { return .notAFolder }
        let resolved = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path != "/", !reserved.contains(where: { isLocated(resolved, inside: $0) }) else {
            return .reserved
        }
        if overlapsWithoutBeingEqual(resolved, defaultURL) { return .overlapsDefault }
        guard fileManager.isWritableFile(atPath: resolved.path) else { return .notWritable }
        return nil
    }

    /// The folders whose videos belong to the library: the default one and,
    /// when a different one is chosen that neither holds it nor sits inside
    /// it, that one too. Used to measure their size and to look for videos
    /// missing from the library, so no file is counted or offered twice and a
    /// chosen `~/Downloads` never makes Moongate walk the whole folder.
    static func libraryFolders(current: URL, defaultURL: URL = DownloadsFolder.defaultURL) -> [URL] {
        if isSameFolder(current, defaultURL) || overlapsWithoutBeingEqual(current, defaultURL) {
            return [defaultURL]
        }
        return [defaultURL, current]
    }

    /// The found videos the library does not have yet, compared by where
    /// the file really is (folder with symlinks resolved, plus its path in
    /// it), not by the (folder, path) pair: the same file reached from two
    /// folders, one inside the other, is one file. When two candidates are
    /// the same file, the one recorded under the innermost folder is kept.
    static func videosMissingFromLibrary(
        _ candidates: [LibraryRecoveredCandidate],
        knownLocations: Set<String>,
        defaultURL: URL = DownloadsFolder.defaultURL
    ) -> [LibraryRecoveredCandidate] {
        var resolvedRoots: [String: String] = [:]
        func absolutePath(rootPath: String?, relativePath: String) -> String {
            let key = rootPath ?? ""
            let root: String
            if let cached = resolvedRoots[key] {
                root = cached
            } else {
                let url = rootPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultURL
                root = url.standardizedFileURL.resolvingSymlinksInPath().path
                resolvedRoots[key] = root
            }
            return URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent(relativePath).standardizedFileURL.path
        }
        var known = Set<String>()
        for location in knownLocations {
            let parts = location.split(separator: "\u{0}", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                known.insert(absolutePath(rootPath: String(parts[0]), relativePath: String(parts[1])))
            } else {
                known.insert(absolutePath(rootPath: nil, relativePath: location))
            }
        }
        func rootLength(_ candidate: LibraryRecoveredCandidate) -> Int {
            absolutePath(rootPath: candidate.rootPath, relativePath: "").count
        }
        let innermostFirst = candidates.enumerated().sorted { lhs, rhs in
            let left = rootLength(lhs.element), right = rootLength(rhs.element)
            return left != right ? left > right : lhs.offset < rhs.offset
        }
        var kept: [(offset: Int, candidate: LibraryRecoveredCandidate)] = []
        for (offset, candidate) in innermostFirst {
            let path = absolutePath(rootPath: candidate.rootPath, relativePath: candidate.relativePath)
            guard known.insert(path).inserted else { continue }
            kept.append((offset, candidate))
        }
        return kept.sorted { $0.offset < $1.offset }.map(\.candidate)
    }

    private static func isSameFolder(_ a: URL, _ b: URL) -> Bool {
        isLocated(a, inside: b) && isLocated(b, inside: a)
    }

    /// One folder holds the other, and they are not the same folder.
    static func overlapsWithoutBeingEqual(_ a: URL, _ b: URL) -> Bool {
        guard !isSameFolder(a, b) else { return false }
        return isLocated(a, inside: b) || isLocated(b, inside: a)
    }

    /// The app bundle and its support folder (settings, library, components).
    static var reservedLocations: [URL] {
        [Bundle.main.bundleURL, AppSettings.supportDirectory, AppSettings.legacySupportDirectory]
    }

    /// The same folder, or one inside it (both with symlinks resolved).
    static func isLocated(_ url: URL, inside location: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let base = location.standardizedFileURL.resolvingSymlinksInPath().path
        guard base != "/" else { return false }
        return path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// `isWritableFile` can say yes on a read-only volume; writing a file is the real test.
    private static func canWrite(in folder: URL, fileManager: FileManager) -> Bool {
        let probe = folder.appendingPathComponent(".moongate-write-check-\(UUID().uuidString)")
        guard fileManager.createFile(atPath: probe.path, contents: Data()) else { return false }
        try? fileManager.removeItem(at: probe)
        return true
    }

    /// `~/Movies/Moongate` style: the home folder shown as `~`.
    static func displayPath(_ folder: URL) -> String {
        let path = folder.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
