import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit

/// The library keeps its clean video. Only the temporary file handed to
/// Photos, Files or another app has the captions drawn into the picture.
struct VideoShareSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let itemID: String

    private struct Output: Identifiable {
        let url: URL
        var id: URL { url }
    }

    @State private var output: Output?
    @State private var folder: URL?
    @State private var message: LocalizedStringKey?
    @State private var progress: Double?
    @State private var attempt = 0
    @State private var uncaptioned: URL?

    var body: some View {
        VStack(spacing: 16) {
            if let message {
                Text(message).multilineTextAlignment(.center)
                if let uncaptioned {
                    Button("分享无字幕视频") { output = Output(url: uncaptioned) }
                } else {
                    Button("重试") { attempt += 1 }
                }
            } else {
                Text(progress == nil ? "正在准备视频" : "正在把字幕压进画面")
                if let progress {
                    ProgressView(value: progress)
                    Text(progress.formatted(.percent)).monospacedDigit()
                } else {
                    ProgressView()
                }
            }
            Button("取消", role: .cancel) { dismiss() }
        }
        .padding()
        .presentationDetents([.height(240), .large])
        .task(id: attempt) { await prepare() }
        .sheet(item: $output, onDismiss: { dismiss() }) { file in
            VideoActivity(url: file.url)
        }
        .onDisappear {
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }
    }

    private func prepare() async {
        message = nil
        uncaptioned = nil
        progress = nil
        guard let kept = model.downloads.download(itemID),
              let source = model.downloads.videoURL(itemID),
              FileManager.default.fileExists(atPath: source.path) else {
            message = "找不到视频，请重新存至本机"
            return
        }
        if kept.file.role == .burned {
            output = Output(url: source)
            return
        }
        let listed = model.library?.items.first { $0.id == itemID }
        let sameSource = model.pairing.flatMap { pairing in
            listed.map { SaveToPhone.matches(kept.file, sourceHost: kept.sourceHost, host: pairing.hostID, listing: $0) }
        } == true
        let item = sameSource ? (listed ?? kept.item) : kept.item
        var subtitles = kept.subtitles
        if sameSource, model.isOnline, let latest = await model.subtitles(for: item), !latest.cues.isEmpty || latest.screenLabels?.isEmpty == false {
            subtitles = latest
        }
        guard !Task.isCancelled else { return }
        func stillSameDownload() -> Bool {
            guard let current = model.downloads.download(itemID) else { return false }
            return current.savedAt == kept.savedAt && current.file == kept.file && current.sourceHost == kept.sourceHost
        }
        guard stillSameDownload() else {
            message = "本机视频已更换，请重新分享"
            return
        }
        guard !SaveToPhone.needsSubtitles(for: item, cached: subtitles),
              !SaveToPhone.needsSubtitles(for: kept.item, cached: subtitles) else {
            message = "字幕不完整，请连上原来的 Mac 后重试"
            return
        }
        guard let subtitles, !subtitles.cues.isEmpty || subtitles.screenLabels?.isEmpty == false else {
            if !item.hasScreenText && !kept.item.hasScreenText && item.subtitleTracks.isEmpty && kept.item.subtitleTracks.isEmpty {
                uncaptioned = source
                message = "这个视频没有字幕"
            } else {
                message = "没有读到字幕，请连上 Mac 后重试"
            }
            return
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = directory.appendingPathComponent(source.deletingPathExtension().lastPathComponent).appendingPathExtension("mp4")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            progress = 0
            try await Self.export(source, to: url, subtitles: subtitles) { progress = $0 }
            try Task.checkCancellation()
            guard stillSameDownload() else {
                try? FileManager.default.removeItem(at: directory)
                message = "本机视频已更换，请重新分享"
                return
            }
            folder = directory
            output = Output(url: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            guard !Task.isCancelled else { return }
            message = "带字幕的视频导出失败，请检查本机剩余空间和视频格式后重试"
        }
    }

    private static func export(_ source: URL, to url: URL, subtitles: RemoteSubtitles,
                               progress: @escaping @MainActor (Double) -> Void) async throws {
        let asset = AVURLAsset(url: source)
        let drawer = PictureSubtitles()
        // Turning captions off in the player only affects local playback.
        // The PiP renderer doubles the text size for a tiny window. Export at the
        // normal player size (about 4.5% of the shorter side).
        drawer.update(subtitles: subtitles, mode: .bilingual, scale: 0.5,
                      originalLanguage: subtitles.originalLanguage, translationLanguage: subtitles.targetLanguage)
        let duration = try await asset.load(.duration).seconds
        guard subtitles.hasExportContent(duration: duration), let composition = await drawer.composition(for: asset),
           let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality),
           session.supportedFileTypes.contains(.mp4) else { throw CocoaError(.fileWriteUnknown) }
        session.videoComposition = composition
        let monitor = Task {
            for await state in session.states(updateInterval: 0.5) {
                if case let .exporting(value) = state { progress(value.fractionCompleted) }
            }
        }
        defer { monitor.cancel() }
        try Task.checkCancellation()
        try await session.export(to: url, as: .mp4)
    }
}

private struct VideoActivity: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
