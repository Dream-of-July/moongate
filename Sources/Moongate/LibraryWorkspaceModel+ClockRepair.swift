import Foundation
import MoongateCore

/// Subtitles made by local recognition with `--vad` before word times were put back on the
/// video's clock run ahead of the speech, more the later in the video (minutes in a long talk).
/// They are repaired when the video is opened: only whisper.cpp's VAD tool runs (seconds), and
/// only the times of the source subtitle, its translations and their documents move. Text and
/// corrections stay; a burned video gets the existing "lacks the latest changes" mark.
extension LibraryWorkspaceModel {
    /// Starts the check without waiting for it (opening the player).
    func repairSubtitleClockIfNeeded(itemID: UUID) {
        guard let work = beginSubtitleClockRepair(itemID: itemID) else { return }
        Task { await work() }
    }

    /// Runs the check before the subtitles are reused (reprocess, export), and returns when the
    /// files are on the video's clock or nothing could be done. Returns at once when this version
    /// was looked at already in this session.
    func repairSubtitleClockBeforeReuse(itemID: UUID) async {
        await beginSubtitleClockRepair(itemID: itemID)?()
    }

    /// The busy marks are set at once, before the returned work runs.
    private func beginSubtitleClockRepair(itemID: UUID) -> (() async -> Void)? {
        guard let item = libraryItem(id: itemID), let version = item.latestVersion,
              !clockRepairCheckedVersionIDs.contains(version.id),
              accessProblem == nil, canEditSubtitles(itemID: itemID) else { return nil }
        let root = version.root(default: ViewModel.appDownloadsDirectory)
        func urls(_ role: LibraryArtifactRole) -> [URL] {
            version.artifacts.filter { $0.role == role }.compactMap { LibraryFileLocation.url(for: $0, root: root) }
        }
        guard let source = urls(.sourceSubtitle).first(where: { Self.localASRLanguageCode(of: $0) != nil }),
              let languageCode = Self.localASRLanguageCode(of: source),
              let video = (urls(.video) + urls(.renderedVideo)).first(where: { FileManager.default.fileExists(atPath: $0.path) })
        else { return nil }
        clockRepairCheckedVersionIDs.insert(version.id)
        let subtitles = urls(.translatedSubtitle)
        let versionID = version.id
        let settings = appModel.settings
        // Holds off corrections, exports, reprocessing, Move to Trash and screen text edits while
        // the files are rewritten, until the record says a burned video lacks the new times.
        revisingSubtitleItemIDs.insert(itemID)
        retimingSubtitleItemIDs.insert(itemID)
        return { [weak self] in
            let (result, generator) = await Task.detached(priority: .utility) { () -> (LocalASRClockRepairResult, (any LocalASRSubtitleGenerator)?) in
                // Off the main thread: readiness checks the model file.
                guard let generator = LocalASRGeneratorFactory.make(settings: settings) else { return (.unavailable, nil) }
                let result = await generator.repairDriftedSubtitleClock(
                    videoFile: video, languageCode: languageCode, sourceSubtitle: source,
                    subtitles: subtitles, control: nil
                )
                return (result, generator)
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
                // Only now is the repair done for good; until then it is reported again.
                await Task.detached(priority: .utility) { generator?.confirmSubtitleClockRepair(sourceSubtitle: source) }.value
                try await self.reloadLibrary()
            } catch {
                // Tried again the next time the video is opened.
                self.clockRepairCheckedVersionIDs.remove(versionID)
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
