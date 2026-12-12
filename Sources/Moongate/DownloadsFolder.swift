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
    }

    /// Checks a folder someone picked: it exists or can be made, it is a
    /// folder, a test file can be written there, and it is not inside the
    /// app, its support folder or `/`. Symlinks are resolved first, so a link
    /// cannot point the downloads into one of those. Returns the resolved
    /// folder to store.
    static func validate(
        _ folder: URL,
        reserved: [URL] = DownloadsFolder.reservedLocations,
        fileManager: FileManager = .default
    ) -> Result<URL, Problem> {
        guard folder.isFileURL, folder.path.hasPrefix("/") else { return .failure(.notAFolder) }
        // Checked before anything is created, so a refused choice leaves no folder behind.
        let requested = folder.standardizedFileURL
        guard requested.path != "/", !reserved.contains(where: { isLocated(requested, inside: $0) }) else {
            return .failure(.reserved)
        }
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
        guard fileManager.isWritableFile(atPath: resolved.path), canWrite(in: resolved, fileManager: fileManager) else {
            return .failure(.notWritable)
        }
        return .success(resolved)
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
