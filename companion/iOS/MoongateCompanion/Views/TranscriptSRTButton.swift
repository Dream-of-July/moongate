import MoongateRemoteCore
import SwiftUI
import UIKit

struct TranscriptSRTButton: View {
    let title: String
    let subtitles: RemoteSubtitles
    let mode: SubtitleMode

    @State private var preparing = false
    @State private var output: TranscriptSRT.File?
    @State private var failure: String?

    var body: some View {
        Button { preparing = true } label: {
            if preparing { ProgressView() } else { Image(systemName: "square.and.arrow.up") }
        }
        .accessibilityLabel("导出 SRT 字幕")
        .accessibilityIdentifier("transcript.shareSRT")
        .disabled(preparing || subtitles.cues.isEmpty || mode == .off)
        .task(id: preparing) {
            guard preparing else { return }
            defer { preparing = false }
            do {
                let file = try await Self.prepare(title: title, subtitles: subtitles, mode: mode)
                guard !Task.isCancelled else { return }
                output = file
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case TranscriptSRT.Failure.noText: failure = "没有可导出的字幕。"
                case TranscriptSRT.Failure.invalidTime: failure = "字幕时间无效，无法导出 SRT。"
                default: failure = "无法创建字幕文件，请检查储存空间后重试。"
                }
            }
        }
        .sheet(item: $output) { file in
            TranscriptActivity(file: file) { if output?.id == file.id { output = nil } }
        }
        .alert("无法导出", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    /// Do not block the player or the share animation for a long transcript.
    nonisolated private static func prepare(title: String, subtitles: RemoteSubtitles, mode: SubtitleMode) async throws -> TranscriptSRT.File {
        try Task.checkCancellation()
        return try TranscriptSRT.File(subtitles: subtitles, mode: mode, title: title)
    }
}

private struct TranscriptActivity: UIViewControllerRepresentable {
    let file: TranscriptSRT.File
    let finished: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        // Keep the file alive even if our presenting sheet goes away while an extension reads it.
        controller.completionWithItemsHandler = { [file, finished] _, _, _, _ in
            Task { @MainActor in withExtendedLifetime(file) { finished() } }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
