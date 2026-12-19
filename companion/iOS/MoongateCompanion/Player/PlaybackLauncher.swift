import MoongateRemoteCore
import SwiftUI
import MoongateStream
import UIKit

/// Picks the file and opens the player at once; the subtitles follow as
/// soon as the Mac sends them. One per screen that can start playback.
@MainActor
@Observable
final class PlaybackLauncher {
    private(set) var isStarting = false
    /// Why this video cannot play, in plain words; nil when it can.
    private(set) var message: String?

    private func openStream(_ entry: StreamEntry, item: RemoteItem, model: AppModel, from start: Double?, prepared: RemoteSubtitles?) {
        let session = model.streams.playback(entry)
        if let prepared {
            let translated = prepared.cues.lazy.filter { $0.displayTranslation?.isEmpty == false }.count
            session.usesLibrary = !prepared.cues.isEmpty && translated * 2 >= prepared.cues.count
        }
        let file = RemoteFile(id: entry.id, name: "在线", role: .original, size: 0, container: "online")
        let controller = PlayerController(item: item, file: file, url: entry.url, subtitles: session.usesLibrary ? prepared : nil,
                                          positions: model.onlinePositions, artwork: nil, stream: session)
        controller.link = { PlaybackLink(isOnline: true, isRelay: false, description: "在线") }
        PlayerPresenter.shared.present(controller)
        controller.start(at: start ?? model.resumePoint(for: item))
    }

    func play(_ item: RemoteItem, model: AppModel, from start: Double? = nil, subtitles cached: RemoteSubtitles? = nil) {
        guard !isStarting, !PlayerPresenter.shared.isOpening else { return }
        message = nil
        // Already playing in the bar: open it there, rather than start it again.
        if start == nil, let docked = PlayerPresenter.shared.docked, docked.item.id == item.id {
            PlayerPresenter.shared.expand()
            return
        }
        if let entry = model.streams.entries.first(where: { $0.id == item.id }) {
            // System Translation and original captions belong to this phone session.
            // Only an explicitly chosen provider mode may reuse an already translated Mac track.
            if entry.translation.isCloud, let videoID = StreamLink.youtubeID(entry.url),
               let source = model.items.first(where: { other in
                   !other.isStream && !other.subtitleTracks.isEmpty && other.sourceURL.flatMap(StreamLink.youtubeID) == videoID
               }) {
                isStarting = true
                Task {
                    defer { isStarting = false }
                    let ready = await model.subtitles(for: source)
                    // A removed link must not reopen after a slow Mac reply.
                    guard !Task.isCancelled, !PlayerPresenter.shared.isOpening,
                          model.streams.entries.contains(entry) else { return }
                    openStream(entry, item: item, model: model, from: start, prepared: ready)
                }
            } else {
                openStream(entry, item: item, model: model, from: start, prepared: nil)
            }
            return
        }
        if let kept = model.downloads.download(item.id), let url = model.downloads.videoURL(item.id) {

            playKept(item, kept: kept, url: url, model: model, from: start, subtitles: cached)
            return
        }
        switch PlaybackChoice.choose(files: item.files, decoders: DeviceInfo.decoders) {
        case let .unplayable(reason):
            message = Self.explain(reason)
        case let .play(file, soft):
            isStarting = true
            Task {
                defer { isStarting = false }
                // Instant when it is listening; rebinds when the system took
                // the socket away while the app was suspended.
                let bridge = model.bridge
                do {
                    try await bridge.start()
                } catch {
                    PlaybackLog.note("桥：开始监听失败 \(PlaybackLog.errorCode(error))")
                }
                let at = start ?? ResumePolicy.startTime(stored: model.positions.position(for: item.id), duration: item.duration ?? 0)
                // A burned copy already shows its subtitles: drawing them again would double them.
                let controller = PlayerController(
                    item: item, file: file, url: bridge.url(for: file),
                    // A burned copy gets them too, for the transcript; it draws none.
                    subtitles: cached, positions: model.positions,
                    artwork: model.covers.cached(item, width: 640) ?? model.covers.cached(item, width: 1280)
                )
                controller.freshURL = {
                    do {
                        try await bridge.start()
                    } catch {
                        PlaybackLog.note("桥：重新监听失败 \(PlaybackLog.errorCode(error))")
                    }
                    return bridge.url(for: file)
                }
                controller.link = { [weak model] in
                    guard let model, model.isOnline else { return .offline }
                    if model.client?.readsOverLan == true { return PlaybackLink(isOnline: true, isRelay: false, description: "局域网") }
                    let route = model.client?.route
                    return PlaybackLink(isOnline: true, isRelay: route?.kind == .relay, description: route?.logDescription ?? "已连接")
                }
                if SaveToPhone.needsSubtitles(for: item, cached: cached) {
                    controller.loadSubtitles { await model.subtitles(for: item) }
                }
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                PlayerPresenter.shared.present(controller)
                controller.start(at: at)
            }
        }
    }

    /// A video kept on this phone plays from its own file: no Mac, no link.
    /// Its subtitles are the ones saved with it; the Mac's, when it is there,
    /// are newer if it was reprocessed since.
    private func playKept(_ item: RemoteItem, kept: DownloadStore.Download, url: URL, model: AppModel, from start: Double?, subtitles cached: RemoteSubtitles?) {
        let at = start ?? ResumePolicy.startTime(stored: model.positions.position(for: item.id), duration: item.duration ?? 0)
        let initial = cached.map {
            SaveToPhone.merging($0, into: kept.subtitles, localTranscript: kept.localTranscript == true)
        } ?? kept.subtitles
        let controller = PlayerController(
            item: item, file: kept.file, url: url,
            subtitles: initial, positions: model.positions,
            artwork: model.covers.cached(item, width: 640) ?? model.covers.cached(item, width: 1280)
        )
        controller.link = { PlaybackLink(isOnline: true, isRelay: false, description: "本机文件") }
        if model.isOnline, model.isListedOnMac(item), SaveToPhone.needsSubtitles(for: item, cached: cached) {
            let fallback = kept.subtitles
            controller.loadSubtitles { await model.subtitles(for: item) ?? fallback }
        }
        PlaybackLog.note("播放 \(PlaybackLog.short(kept.file.id))：本机文件")
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        PlayerPresenter.shared.present(controller)
        controller.start(at: at)
    }

    /// Plain words: why it cannot play is the Mac's business, not the viewer's.
    static func explain(_ reason: PlaybackChoice.Unplayable) -> String {
        switch reason {
        case .noVideo: return "这个视频在 Mac 上找不到了"
        case .codec, .container: return "这个视频暂时不能在手机上播放"
        }
    }
}
