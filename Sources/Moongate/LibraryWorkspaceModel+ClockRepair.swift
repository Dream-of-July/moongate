import Foundation
import MoongateCore

/// Subtitles made by local recognition with `--vad` before word times were put back on the
/// video's clock run ahead of the speech, more the later in the video (minutes in a long talk).
/// They are repaired when the video is opened: only whisper.cpp's VAD tool runs (seconds), and
/// only the times of the source subtitle, its translations and their documents move. Text and
/// corrections stay; a burned video gets the existing "lacks the latest changes" mark.
extension LibraryWorkspaceModel {
    func repairSubtitleClockIfNeeded(itemID: UUID) {
        guard let item = libraryItem(id: itemID), let version = item.latestVersion,
              !clockRepairCheckedVersionIDs.contains(version.id),
              accessProblem == nil, canEditSubtitles(itemID: itemID) else { return }
        let root = version.root(default: ViewModel.appDownloadsDirectory)
        func urls(_ role: LibraryArtifactRole) -> [URL] {
            version.artifacts.filter { $0.role == role }.compactMap { LibraryFileLocation.url(for: $0, root: root) }
        }
        guard let source = urls(.sourceSubtitle).first(where: { Self.localASRLanguageCode(of: $0) != nil }),
              let languageCode = Self.localASRLanguageCode(of: source),
              let video = (urls(.video) + urls(.renderedVideo)).first(where: { FileManager.default.fileExists(atPath: $0.path) })
        else { return }
        clockRepairCheckedVersionIDs.insert(version.id)
        let subtitles = urls(.translatedSubtitle)
        let versionID = version.id
        let settings = appModel.settings
        // Holds off corrections, burned exports and screen text edits while the
        // files are rewritten, until the record says a burned video lacks the new times.
        revisingSubtitleItemIDs.insert(itemID)
        retimingSubtitleItemIDs.insert(itemID)
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> LocalASRClockRepairResult in
                // Off the main thread: readiness checks the model file.
                guard let generator = LocalASRGeneratorFactory.make(settings: settings) else { return .unavailable }
                return await generator.repairDriftedSubtitleClock(
                    videoFile: video, languageCode: languageCode, sourceSubtitle: source,
                    subtitles: subtitles, control: nil
                )
            }.value
            guard let self else { return }
            defer {
                self.revisingSubtitleItemIDs.remove(itemID)
                self.retimingSubtitleItemIDs.remove(itemID)
            }
            guard result.status == .repaired else { return }
            do {
                _ = try await self.store.mutate { library in
                    guard let index = library.items.firstIndex(where: { $0.id == itemID }),
                          let updated = SubtitleRevisionMark.recordingRetiming(
                              in: library.items[index], versionID: versionID
                          ) else { return }
                    library.items[index] = updated
                }
                try await self.reloadLibrary()
            } catch {
                self.libraryOperationFailed(error)
            }
        }
    }

    /// `<stem>.local-asr.<language>.srt` → `<language>`; nil for any other subtitle.
    static func localASRLanguageCode(of url: URL) -> String? {
        let name = url.lastPathComponent
        guard name.lowercased().hasSuffix(".srt"), let marker = name.range(of: ".local-asr.") else { return nil }
        let language = name[marker.upperBound...].dropLast(4)
        return language.isEmpty || language.contains(".") ? nil : String(language)
    }
}
