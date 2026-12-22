import AVFoundation
import MoongateRemoteCore
import MoongateStream
import PhoneWhisper
import SwiftUI

/// Downloads and decoding are owned by the phone, independent of the settings
/// sheet. A single owner limits memory when moving between online and saved video.
@MainActor
@Observable
final class SpeechJobs {
    static let shared = SpeechJobs()
    static let preference = "phone.speech.engine"
    private static var folder: URL { URL.applicationSupportDirectory.appending(path: "SpeechModels", directoryHint: .isDirectory) }
    static func file(_ model: SpeechModel) -> URL { folder.appending(path: model.filename) }
    static var selected: SpeechModel? {
        SpeechModel(rawValue: enginePreference)
    }

    /// Shared by Settings and the kept-video picker, independent of job ID.
    @ObservationIgnored private var whisperSelection = WhisperSelectionGate()

    func noteSpeechSelectionChange() { whisperSelection.selectionChanged() }

    private static var speechLanguage: String { UserDefaults.standard.string(forKey: "speechLocale") ?? "en-US" }
    private static var enginePreference: String { UserDefaults.standard.string(forKey: preference) ?? "" }

    private(set) var installed = Set(SpeechModel.allCases.filter { model in
        let values = try? SpeechJobs.file(model).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return values?.isRegularFile == true && values?.fileSize == Int(model.bytes)
    })
    private(set) var downloading: SpeechModel?
    private(set) var itemID: String?
    /// Keep the original choice across a download, sheet dismissal and retry.
    private struct Transcription {
        let videoID: String
        let savedAt: Date
        let file: RemoteFile
        let sourceHost: String?
        let fileName: String
        let fileURL: URL
        let storeID: ObjectIdentifier
        let keptSource: KeptSpeechSource?
        let model: SpeechModel
        let language: String

        @MainActor init?(_ id: String, model: SpeechModel, in store: DownloadStore) {
            guard store.canTranscribe(id), let saved = store.download(id), let url = store.videoURL(id) else { return nil }
            videoID = id
            savedAt = saved.savedAt
            file = saved.file
            sourceHost = saved.sourceHost
            fileName = saved.fileName
            fileURL = url
            storeID = ObjectIdentifier(store)
            if saved.file.role == .original {
                keptSource = try? KeptSpeechSource(url: url, directoryName: DownloadStore.folderName(id),
                                                  fileName: saved.fileName, declaredSize: saved.file.size)
            } else {
                keptSource = nil
            }
            self.model = model
            language = SpeechJobs.speechLanguage
        }

        @MainActor func current(in store: DownloadStore) -> DownloadStore.Download? {
            guard ObjectIdentifier(store) == storeID, store.canTranscribe(videoID),
                  let saved = store.download(videoID), let url = store.videoURL(videoID),
                  saved.item.id == videoID, saved.savedAt == savedAt, saved.file == file,
                  saved.sourceHost == sourceHost, saved.fileName == fileName, url == fileURL,
                  file.role != .original || keptSource?.matches(url) == true else { return nil }
            return saved
        }
    }

    private struct ModelDownload {
        let model: SpeechModel
        let selection: WhisperSelectionGate.Ticket?
        let video: Transcription?
    }

    private struct FileWork {
        let request: Transcription
        let selection: WhisperSelectionGate.Ticket
    }

    private var retryDownload: ModelDownload?
    private var pendingVideo: FileWork?
    @ObservationIgnored private var clearResult: Task<Void, Never>?
    @ObservationIgnored var changed: (() -> Void)?
    var visible: Bool { busy || result != nil }
    var canRetry: Bool { failed && (itemID != nil || retryDownload != nil) }
    var icon: String { downloading == nil ? "waveform" : "arrow.down" }
    var status: String {
        if let result { return result }
        guard let fraction else { return "实时转写" }
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        if downloading != nil { return fraction == 1 ? "正在校验" : "下载中 · \(percent)" }
        return "转写中 · \(percent)"
    }

    func retry(in store: DownloadStore) {
        guard failed, !busy else { return }
        if let retryDownload {
            // Activity retries the transfer, not the model/language choice.
            // Even when that original choice is stale the bytes may be kept.
            install(retryDownload, in: store)
        } else if let pendingVideo, isCurrent(pendingVideo, in: store) != nil {
            transcribe(pendingVideo, in: store)
        } else {
            dismissResult()
        }
    }

    var ready: Bool {
        guard let model = Self.selected else { return false }
        return installed.contains(model)
    }
    private struct ModelIssue {
        let model: SpeechModel
        let message: String
        var isInstallFailure = true
    }
    private var modelIssue: ModelIssue?

    var failedInstall: SpeechModel? { modelIssue?.isInstallFailure == true ? modelIssue?.model : nil }

    func readiness(of model: SpeechModel, language: String) -> SpeechRecognizerStatus {
        .whisper(installed: installed.contains(model), downloading: downloading == model,
                 failed: failedInstall == model, supportsLanguage: model != .english || language.hasPrefix("en"))
    }

    func modelError(for model: SpeechModel) -> String? {
        modelIssue?.model == model ? modelIssue?.message : nil
    }
    private(set) var title = ""
    private(set) var fraction: Double?
    private(set) var result: String?
    private(set) var failed = false
    private(set) var job: UUID?
    var busy: Bool { job != nil }
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var importProgress: (@MainActor (Double) -> Void)?
    @ObservationIgnored private var cancelStream: (() -> Void)?

    func cancel() {
        worker?.cancel()
        cancelStream?()
        if let job { finish(job) }
    }

    func begin(_ label: String, stop: (() -> Void)? = nil) -> UUID? {
        guard !busy else { return nil }
        clearResult?.cancel()
        retryDownload = nil
        pendingVideo = nil
        itemID = nil
        let token = UUID()
        job = token
        title = label
        result = nil
        failed = false
        fraction = nil
        cancelStream = stop
        return token
    }

    func finish(_ token: UUID, message: String? = nil, error: Bool = false) {
        guard job == token else { return }
        job = nil
        importProgress = nil
        downloading = nil
        fraction = nil
        worker = nil
        cancelStream = nil
        failed = error
        result = message
        changed?()
        if !error, message != nil {
            clearResult = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.dismissResult()
            }
        }
    }

    func dismissResult() {
        guard !busy else { return }
        clearResult?.cancel()
        result = nil
        failed = false
        retryDownload = nil
        pendingVideo = nil
    }

    private func advance(_ token: UUID, _ value: Double) {
        guard token == job, value.isFinite else { return }
        fraction = min(1, max(fraction ?? 0, value))
        if let fraction { importProgress?(fraction) }
        changed?()
    }

    /// An explicit picker selection, as distinct from downloading the
    /// already-selected asset or retrying a transfer from Activity.
    func install(_ model: SpeechModel) {
        guard !busy else { return }
        noteSpeechSelectionChange()
        install(.init(model: model, selection: selectionTicket(), video: nil), in: nil)
    }

    func install(_ model: SpeechModel, then videoID: String, in store: DownloadStore) {
        guard !busy, let request = Transcription(videoID, model: model, in: store) else { return }
        noteSpeechSelectionChange()
        install(.init(model: model, selection: selectionTicket(), video: request), in: store)
    }

    func downloadAsset(_ model: SpeechModel) {
        install(.init(model: model, selection: nil, video: nil), in: nil)
    }

    private func selectionTicket() -> WhisperSelectionGate.Ticket {
        whisperSelection.ticket(language: Self.speechLanguage, preference: Self.enginePreference)
    }

    private func install(_ request: ModelDownload, in store: DownloadStore?) {
        guard !busy else { return }
        let model = request.model
        guard model.hasMemory else {
            modelIssue = ModelIssue(model: model, message: "内存不足，请选较小的模型。")
            return
        }
        guard let token = begin(model.name) else { return }
        downloading = model
        modelIssue = nil
        fraction = 0
        changed?()
        worker = Task {
            do {
                try await ModelTransfer.fetch(model) { value in
                    Task { @MainActor in self.advance(token, value) }
                }
                guard self.job == token else { return }
                installed.insert(model)
                guard let selection = request.selection else {
                    finish(token, message: "已下载")
                    return
                }
                let language = Self.speechLanguage
                guard model != .english || language.hasPrefix("en"),
                      let selected = whisperSelection.committing(selection, language: language,
                                                                preference: Self.enginePreference,
                                                                selecting: model.rawValue),
                      request.video.map({ video in
                          video.model == model && video.language == language && store.flatMap { video.current(in: $0) } != nil
                      }) ?? true else {
                    finish(token, message: request.video == nil ? "已下载，未切换模型" : "已下载，未转写")
                    return
                }
                UserDefaults.standard.set(model.rawValue, forKey: Self.preference)
                // Continue from the original menu even after the sheet is gone.
                finish(token, message: "已下载并选用")
                if let video = request.video, let store {
                    transcribe(.init(request: video, selection: selected), in: store)
                }
            } catch {
                guard job == token else { return }
                retryDownload = request
                let message = error is RecognitionFailure ? "校验失败，请重试。" : "下载失败，请检查网络和空间。"
                modelIssue = ModelIssue(model: model, message: message)
                finish(token, message: message, error: true)
            }
        }
    }

    func remove(_ model: SpeechModel) {
        guard !busy else { return }
        do {
            try FileManager.default.removeItem(at: Self.file(model))
            installed.remove(model)
            if modelIssue?.model == model { modelIssue = nil }
            if pendingVideo?.request.model == model || retryDownload?.model == model || !failed { dismissResult() }
        } catch {
            modelIssue = ModelIssue(model: model, message: "移除失败，请重试。", isInstallFailure: false)
        }
    }

    /// The import owns only the decoder it actually started. Never install a
    /// model here or cancel another job that has since taken over.
    func transcribeImport(_ id: String, in store: DownloadStore, progress: @escaping @MainActor (Double) -> Void) async throws {
        try Task.checkCancellation()
        guard !busy else { throw PhoneImportError.message("本机识别器正在使用中，请稍后重试。") }
        guard let model = Self.selected else { throw PhoneImportError.message("请先在设置中选择已下载的 Whisper 模型进行文件转写。") }
        let status = readiness(of: model, language: Self.speechLanguage)
        guard status == .ready else { throw PhoneImportError.message("本机识别器\(status.text)，请在设置中检查模型和语言。") }
        guard store.canTranscribe(id) else { throw PhoneImportError.changed }
        transcribe(id, in: store)
        guard let token = job, let worker else { throw PhoneImportError.unreadable }
        importProgress = progress
        await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
            Task { @MainActor in if self.job == token { self.cancel() } }
        }
        if store.download(id)?.subtitles?.cues.isEmpty == false { return }
        if worker.isCancelled { throw CancellationError() }
        throw PhoneImportError.message(result ?? "本机转写中断，请重试。")
    }

    func transcribe(_ id: String, in store: DownloadStore) {
        guard !busy, let model = Self.selected, installed.contains(model),
              model != .english || Self.speechLanguage.hasPrefix("en"),
              store.canTranscribe(id) else { return }
        guard let request = Transcription(id, model: model, in: store) else {
            reportExplicitUnreadableVideo()
            return
        }
        transcribe(.init(request: request, selection: selectionTicket()), in: store, reportsUnreadableVideo: true)
    }

    private func reportExplicitUnreadableVideo() {
        // A current user action was refused before any decoding. Activity's
        // generic retry must not reinterpret it as a new transcription.
        guard let token = begin("本机转写") else { return }
        finish(token, message: "本机视频暂时无法读取。", error: true)
    }

    private func ownsSelection(_ work: FileWork) -> Bool {
        let language = Self.speechLanguage
        let model = work.request.model
        return Self.selected == model && work.request.language == language
            && (model != .english || language.hasPrefix("en"))
            && whisperSelection.owns(work.selection, language: language, preference: Self.enginePreference)
    }

    private func isCurrent(_ work: FileWork, in store: DownloadStore) -> DownloadStore.Download? {
        guard ownsSelection(work), installed.contains(work.request.model) else { return nil }
        return work.request.current(in: store)
    }

    private func transcribe(_ work: FileWork, in store: DownloadStore, reportsUnreadableVideo: Bool = false) {
        let request = work.request
        let id = request.videoID
        let model = request.model
        guard let saved = isCurrent(work, in: store) else {
            if reportsUnreadableVideo { reportExplicitUnreadableVideo() }
            return
        }
        guard let token = begin(saved.item.title) else { return }
        let video = request.fileURL
        pendingVideo = work
        itemID = id
        let language = request.language
        let weights = Self.file(model)
        fraction = 0
        changed?()
        worker = Task {
            guard job == token else { return }
            guard ownsSelection(work) else {
                finish(token, message: "识别设置已更改，未保存字幕。")
                return
            }
            guard request.current(in: store) != nil else {
                finish(token, message: "视频或字幕已更改，已保留现有内容。")
                return
            }
            do {
                let progress: @Sendable (Double) -> Void = { value in
                    Task { @MainActor in self.advance(token, value) }
                }
                let cues: [RemoteCue]
                switch saved.file.role {
                case .original:
                    guard let keptSource = request.keptSource else { throw KeptSpeechSource.Failure.changed }
                    let stillSelected: @MainActor @Sendable () -> Bool = {
                        self.job == token && self.isCurrent(work, in: store) != nil
                    }
                    do {
                        cues = try await FileSpeech.decode(keptSource, model: model, weights: weights, language: language,
                                                           stillSelected: stillSelected, progress: progress)
                    } catch KeptSpeechSource.Failure.unsupportedVolume {
                        // Preserve ordinary transcription if cloning really
                        // is unavailable. This does not attest source custody.
                        try Task.checkCancellation()
                        guard stillSelected(), keptSource.matches(video) else { throw KeptSpeechSource.Failure.changed }
                        cues = try await FileSpeech.decodeUnprovenLocalFile(video, model: model, weights: weights,
                                                                          language: language, progress: progress)
                    }
                case .playbackCopy:
                    cues = try await FileSpeech.decodeUnprovenLocalFile(video, model: model, weights: weights,
                                                                      language: language, progress: progress)
                case .burned:
                    throw RecognitionFailure.audio
                }
                try Task.checkCancellation()
                guard job == token else { return }
                guard ownsSelection(work) else {
                    finish(token, message: "识别设置已更改，未保存字幕。")
                    return
                }
                guard let current = request.current(in: store) else {
                    finish(token, message: "视频或字幕已更改，已保留现有内容。")
                    return
                }
                let subs = RemoteSubtitles(originalLanguage: model == .english ? "en" : String(language.prefix(2)), targetLanguage: nil,
                                           cues: cues, screenLabels: current.subtitles?.screenLabels)
                store.refreshSubtitles(subs, for: id, local: true)
                guard store.download(id)?.subtitles == subs else { throw RecognitionFailure.audio }
                // The ready player's current decoder may still be serving
                // another edition or a remote file. Read these saved cues on
                // the next kept-source open; don't inject them into that player.
                finish(token, message: "字幕已保存 · \(cues.count) 句")
            } catch {
                guard job == token else { return }
                if ownsSelection(work) {
                    finish(token, message: Self.describe(error), error: true)
                } else {
                    finish(token, message: "识别设置已更改，未保存字幕。")
                }
            }
        }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case KeptSpeechSource.Failure.changed: "视频或字幕已更改，已保留现有内容。"
        case KeptSpeechSource.Failure.snapshotUnavailable: "暂时无法读取本机视频，请重试。"
        case RecognitionFailure.integrity: "模型校验失败，请移除后重新下载。"
        case RecognitionFailure.silence: "没有识别出语音，请检查视频语言。"
        case RecognitionFailure.memory: "内存不足，请选较小的模型。"
        case RecognitionFailure.thermal: "设备过热，待降温后再试。"
        default: "转写失败，请检查音轨、模型和剩余空间。"
        }
    }
}

private enum ModelTransfer {
    static func fetch(_ model: SpeechModel, progress: @escaping @Sendable (Double) -> Void) async throws {
        let file = await SpeechJobs.file(model)
        var folder = file.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        // The async download API need not deliver download-delegate progress
        // callbacks. This ephemeral session has exactly one transfer.
        let meter = Task {
            while !Task.isCancelled {
                if let task = await session.allTasks.first {
                    let received = task.countOfBytesReceived
                    if received > model.bytes { task.cancel(); break }
                    progress(Double(received) / Double(model.bytes))
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { meter.cancel() }
        let (temporary, response) = try await session.download(from: model.source)
        progress(1)
        defer { try? fm.removeItem(at: temporary) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https" else {
            throw URLError(.badServerResponse)
        }
        try model.verify(temporary)
        try Task.checkCancellation()
        if fm.fileExists(atPath: file.path) {
            _ = try fm.replaceItemAt(file, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: file)
        }
    }
}
