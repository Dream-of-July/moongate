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
        SpeechModel(rawValue: UserDefaults.standard.string(forKey: preference) ?? "")
    }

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
            if saved.file.role == .original {
                keptSource = try? KeptSpeechSource(url: url, directoryName: DownloadStore.folderName(id),
                                                  fileName: saved.fileName, declaredSize: saved.file.size)
            } else {
                keptSource = nil
            }
            self.model = model
            language = UserDefaults.standard.string(forKey: "speechLocale") ?? "en-US"
        }

        func matches(_ current: DownloadStore.Download, at url: URL?) -> Bool {
            current.item.id == videoID && current.savedAt == savedAt && current.file == file
                && current.sourceHost == sourceHost && current.fileName == fileName && url == fileURL
        }
    }
    private var retryModel: SpeechModel?
    private var pendingVideo: Transcription?
    @ObservationIgnored private var clearResult: Task<Void, Never>?
    @ObservationIgnored var changed: (() -> Void)?
    var visible: Bool { busy || result != nil }
    var canRetry: Bool { failed && (itemID != nil || retryModel != nil) }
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
        if let pendingVideo {
            let id = pendingVideo.videoID
            guard let current = store.download(id), pendingVideo.matches(current, at: store.videoURL(id)),
                  store.canTranscribe(id) else {
                dismissResult()
                return
            }
        }
        if let retryModel { install(retryModel, request: pendingVideo, in: store) }
        else if let pendingVideo { transcribe(pendingVideo, in: store) }
        else { dismissResult() }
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
    @ObservationIgnored private var cancelStream: (() -> Void)?

    func cancel() {
        worker?.cancel()
        cancelStream?()
        if let job { finish(job) }
    }

    func begin(_ label: String, stop: (() -> Void)? = nil) -> UUID? {
        guard !busy else { return nil }
        clearResult?.cancel()
        retryModel = nil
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
        retryModel = nil
        pendingVideo = nil
    }

    private func advance(_ token: UUID, _ value: Double) {
        guard token == job, value.isFinite else { return }
        fraction = min(1, max(fraction ?? 0, value))
        changed?()
    }

    func install(_ model: SpeechModel) {
        install(model, request: nil, in: nil)
    }

    func install(_ model: SpeechModel, then videoID: String, in store: DownloadStore) {
        guard let request = Transcription(videoID, model: model, in: store) else { return }
        install(model, request: request, in: store)
    }

    private func install(_ model: SpeechModel, request: Transcription?, in store: DownloadStore?) {
        guard !busy else { return }
        guard model.hasMemory else {
            modelIssue = ModelIssue(model: model, message: "内存不足，请选较小的模型。")
            return
        }
        guard let token = begin(model.name) else { return }
        pendingVideo = request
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
                UserDefaults.standard.set(model.rawValue, forKey: Self.preference)
                // Continue from the original menu even after the sheet is gone.
                finish(token, message: "已下载并选用")
                if let request, let store { transcribe(request, in: store) }
            } catch {
                guard job == token else { return }
                retryModel = model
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
            if pendingVideo?.model == model || !failed { dismissResult() }
        } catch {
            modelIssue = ModelIssue(model: model, message: "移除失败，请重试。", isInstallFailure: false)
        }
    }

    func transcribe(_ id: String, in store: DownloadStore) {
        guard let model = Self.selected, let request = Transcription(id, model: model, in: store) else { return }
        transcribe(request, in: store)
    }

    private func transcribe(_ request: Transcription, in store: DownloadStore) {
        let id = request.videoID
        let model = request.model
        guard installed.contains(model), store.canTranscribe(id),
              let saved = store.download(id), let video = store.videoURL(id), request.matches(saved, at: video),
              let token = begin(saved.item.title) else { return }
        pendingVideo = request
        itemID = id
        let language = request.language
        let weights = Self.file(model)
        fraction = 0
        changed?()
        worker = Task {
            do {
                let progress: @Sendable (Double) -> Void = { value in
                    Task { @MainActor in self.advance(token, value) }
                }
                let cues: [RemoteCue]
                switch saved.file.role {
                case .original:
                    guard let keptSource = request.keptSource else { throw KeptSpeechSource.Failure.changed }
                    let stillSelected: @MainActor @Sendable () -> Bool = {
                        guard self.job == token, let current = store.download(id), store.canTranscribe(id) else { return false }
                        return request.matches(current, at: store.videoURL(id))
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
                guard job == token, let current = store.download(id), request.matches(current, at: store.videoURL(id)),
                      request.keptSource?.matches(video) != false, current.subtitles?.cues.isEmpty != false else {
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
                finish(token, message: Self.describe(error), error: true)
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
