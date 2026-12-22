import AVFoundation
import NaturalLanguage
import Observation
import SwiftUI
import MoongateSubtitleTranslation
import WebKit

public struct LiveCue: Equatable, Sendable {
    public let start: Double
    public var end: Double
    public let original: String
    public var translation: String?
}

@MainActor @Observable
public final class StreamSession: NSObject, AVPlayerItemLegibleOutputPushDelegate, WKNavigationDelegate {
    public let entry: StreamEntry
    private let localRuntime: SubtitleTranslationRuntime
    private var usingSpeech = false
    public let web: WKWebView?
    public private(set) var message = ""
    public private(set) var language: String?
    public private(set) var cues: [LiveCue] = []
    @ObservationIgnored public var changed: (() -> Void)?
    @ObservationIgnored public var webTime: ((Double, Double, Bool, CGSize) -> Void)?
    @ObservationIgnored public var webFailed: (() -> Void)?
    @ObservationIgnored public var noTrack: (() -> Void)?
    @ObservationIgnored public var translate: ((String) async throws -> String)?
    @ObservationIgnored private weak var item: AVPlayerItem?
    @ObservationIgnored private var output: AVPlayerItemLegibleOutput?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var pending: [UUID: Task<Void, Never>] = [:]
    public private(set) var cloudEnabled = false
    private var stopped = false
    @ObservationIgnored public var nativePlaying: (() -> Bool)?
    @ObservationIgnored public var redirectResolved: (() -> Void)?
    @ObservationIgnored var checkpoint: CaptionCheckpoint?
    @ObservationIgnored private var checkpointKey: String?
    @ObservationIgnored private var captionEndpoint: SubtitleEndpoint?
    @ObservationIgnored private var initialOffer: (() -> Void)?
    /// Visible captions can still be from the previous choice while a
    /// replacement is being prepared (or has failed and can be resumed).
    private var replacingFullTrack = false
    @ObservationIgnored private var replacementHasPrefix = false
    public var translationComplete: Bool {
        !replacingFullTrack && fullTrack && !cues.isEmpty && cues.last?.translation != nil
    }

    /// Restore an exact match before asking to send anything. A saved
    /// translation never carries consent for subsequent network requests.
    public func offerWhenNeeded(endpoint: SubtitleEndpoint?, _ offer: @escaping () -> Void) {
        captionEndpoint = endpoint
        initialOffer = offer
    }

    // A live cue can arrive well before the full track. Wait for discovery
    // before either the menu or an automatic prompt can authorize billing.
    private var liveReady = false
    public var canOfferCloud: Bool {
        guard entry.translation.isCloud, !stopped, !usesLibrary, !awaitingRedirect, !cloudEnabled else { return false }
        return web == nil || ((fullTrack || liveReady) && onOriginalPage)
    }

    public func beginCloudOffer() -> Bool {
        guard canOfferCloud, !translationComplete else { return false }
        initialOffer = nil
        return true
    }

    private func offerIfNeeded() {
        guard let offer = initialOffer, !cloudEnabled, !disabled, onOriginalPage else { return }
        initialOffer = nil
        if !translationComplete { offer() }
    }

    public private(set) var sourceID = UUID()
    @ObservationIgnored public var sourceChanged: (() -> Void)?

    public func resumesTranslation(with endpoint: SubtitleEndpoint) -> Bool {
        guard captionEndpoint == endpoint, fullTrack, !translationComplete else { return false }
        return replacingFullTrack ? replacementHasPrefix : cues.first?.translation != nil
    }

    private func invalidateSource() {
        sourceID = UUID()
        liveReady = false
        triedWithCaptions = false
        probeCount = 0
        lastProbe = .distantPast
        checkpointKey = nil
        replacingFullTrack = false
        replacementHasPrefix = false
        stopCloud()
        sourceChanged?()
    }

    private var redirectedURL: URL?
    private var webPlaying = false
    private var lastVideo: (time: Double, duration: Double, size: CGSize)?

    private func pauseOriginalVideo() {
        if webPlaying, let lastVideo { webTime?(lastVideo.time, lastVideo.duration, false, lastVideo.size) }
        webPlaying = false
        cancelTranslations()
    }
    public var awaitingRedirect: Bool { entry.url.host?.lowercased() == "b23.tv" && redirectedURL == nil }

    private var onOriginalPage: Bool {
        guard let url = web?.url, !awaitingRedirect else { return false }
        return StreamLink.sameVideo(redirectedURL ?? entry.url, url)
    }

    public func allowCloud(for source: UUID? = nil, endpoint: SubtitleEndpoint? = nil) {
        guard canOfferCloud, source == nil || source == sourceID,
              endpoint == nil || endpoint?.service == entry.translation else { return }
        guard requests < 600 else { message = "已达到本次播放的翻译上限"; return }
        disabled = false
        initialOffer = nil
        let switching = endpoint != nil && captionEndpoint != endpoint
        if let endpoint { captionEndpoint = endpoint }
        if switching {
            checkpointKey = nil
            replacementHasPrefix = false
        }
        if fullTrack {
            guard !translationComplete || switching else { return }
            cloudEnabled = true
            prepareTrack(reload: switching || checkpointKey == nil)
        } else {
            cloudEnabled = true
            // Consent for live captions can arrive after the first cue.
            if web != nil, webPlaying, !lastWebText.isEmpty, let current = cues.last,
               current.original == lastWebText, current.translation == nil,
               let time = lastVideo?.time, current.start <= time, time < current.end {
                schedule(current.original, at: current.start)
            }
        }
    }

    public func stopCloud() {
        cloudEnabled = false
        if message.hasPrefix("准备字幕") { message = "" }
        if entry.translation.isCloud { cancelTranslations() }
    }

    public func cancelTranslations() {
        preparing?.cancel()
        preparing = nil
        preparationID = UUID()
        work?.cancel()
        for job in pending.values { job.cancel() }
        pending.removeAll()
    }

    private func mayTranslate() -> Bool {
        guard !stopped, !disabled else { return false }
        guard entry.translation.isCloud else { return entry.translation != .original }
        guard cloudEnabled else { return false }
        if web == nil { return nativePlaying?() == true }
        return webPlaying && onOriginalPage
    }
    private var lastWebText = ""
    private var pendingStart: Double?
    private var requests = 0
    private var lastRequest = Date.distantPast
    private var disabled = false

    public init(_ entry: StreamEntry, localRuntime: SubtitleTranslationRuntime = .installed(lowLatency: false)) {
        self.localRuntime = localRuntime
        self.entry = entry
        if StreamLink.native(entry.url) {
            web = nil
        } else {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            #if os(iOS)
            config.allowsInlineMediaPlayback = true
            // Online video is part of the same phone player: keep its picture here too.
            config.allowsPictureInPictureMediaPlayback = false
            #endif
            web = WKWebView(frame: .zero, configuration: config)
        }
        super.init()
    }

    public func startWeb(at seconds: Double?) {
        guard let web else { return }
        pendingStart = seconds
        web.navigationDelegate = self
        if let id = StreamLink.youtubeID(entry.url), let bundle = Bundle.main.bundleIdentifier,
           let embed = URL(string: "https://www.youtube.com/embed/\(id)?playsinline=1&cc_load_policy=1") {
            var request = URLRequest(url: embed)
            request.setValue("https://\(bundle.lowercased())", forHTTPHeaderField: "Referer")
            #if DEBUG
            if ProcessInfo.processInfo.environment["MOONGATE_MUTED"] == "1" {
                request.url?.append(queryItems: [URLQueryItem(name: "mute", value: "1")])
            }
            #endif
            web.load(request)
        } else {
            web.load(URLRequest(url: entry.url))
        }
    }

    public func loadOriginalPage() {
        pendingStart = nil
        web?.load(URLRequest(url: entry.url))
    }

    public func play() { command("play()") }
    public func pause() {
        webPlaying = false
        work?.cancel()
        command("pause()")
    }
    public func seek(_ value: Double) {
        guard value.isFinite else { return }
        command("currentTime = \(max(0, value))")
        if fullTrack, !entry.translation.isCloud { prepareTrack() }
    }
    public func speed(_ value: Float) {
        guard value.isFinite else { return }
        command("playbackRate = \(value)")
    }

    private func command(_ body: String) {
        web?.evaluateJavaScript("(() => {const v=Array.from(document.querySelectorAll('video')).find(x=>!x.paused)||document.querySelector('video'); if(v){v.\(body);}})()",
                                in: nil, in: .defaultClient, completionHandler: nil)
    }

    public func attach(_ item: AVPlayerItem) {
        detach()
        usingSpeech = false
        self.item = item
        let output = AVPlayerItemLegibleOutput()
        output.suppressesPlayerRendering = true
        output.setDelegate(self, queue: .main)
        item.add(output)
        self.output = output
        monitor = Task { [weak self] in
            do {
                let group = try await item.asset.loadMediaSelectionGroup(for: .legible)
                while item.status == .unknown { try await Task.sleep(for: .milliseconds(100)) }
                try Task.checkCancellation()
                guard item.status == .readyToPlay else { return }
                if let group, let selected = group.options.first(where: {
                    $0.mediaType == .subtitle && !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
                }) ?? group.defaultOption ?? group.options.first {
                    self?.language = selected.locale?.identifier(.bcp47)
                    item.select(selected, in: group)
                } else {
                    self?.beginSpeechFallback()
                }
            } catch {
                if !Task.isCancelled { self?.message = "暂时无法读取字幕轨" }
            }
        }
    }

    // The absence of a subtitle track changes only the source of the text.
    // Keep the link's exact API and the existing per-playback consent gate.
    func beginSpeechFallback() {
        guard !stopped, !usesLibrary, web == nil else { return }
        usingSpeech = true
        language = nil
        message = "视频没有可读取的字幕轨"
        noTrack?()
    }

    public func notice(_ text: String) { message = text }

    private func detach() {
        monitor?.cancel()
        probing?.cancel()
        probing = nil
        probeCount = 0
        cancelTranslations()
        if let output { item?.remove(output) }
        output = nil
        item = nil
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        invalidateSource()
        detach()
        web?.navigationDelegate = nil
        web?.stopLoading()
        web?.loadHTMLString("", baseURL: nil)
    }

    nonisolated public func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                                         nativeSampleBuffers: [Any], forItemTime itemTime: CMTime) {
        let text = strings.map(\.string).joined(separator: "\n")
        Task { @MainActor [weak self] in
            guard self?.output === output else { return }
            self?.receive(text, at: itemTime.seconds)
        }
    }

    public func receive(_ text: String, at time: Double, replacingPartial: Bool = false) {
        guard !usesLibrary, !fullTrack, !stopped, time.isFinite, time >= 0 else { return }
        let line = String(text.prefix(600)).trimmingCharacters(in: .whitespacesAndNewlines)
        if replacingPartial && !cues.isEmpty { cues.removeLast() }
        if let last = cues.last, last.start == time && last.original == line { return }
        if let last = cues.last, last.start >= time { cancelTranslations(); cues.removeAll { $0.start >= time } }
        if let last = cues.last, last.end > time { cues[cues.count - 1].end = time }
        if !line.isEmpty {
            cues.append(.init(start: time, end: time + 8, original: line))
            if cues.count > 200 { cues.removeFirst(cues.count - 200) }
        }
        changed?()
        guard !line.isEmpty, !disabled else { return }
        if usingSpeech, entry.translation.isCloud, !cloudEnabled {
            message = translate == nil
                ? "请在设置中配置或解锁 \(entry.translation.rawValue)，当前显示转写原文"
                : "确认后才会发送转写字幕，可能产生费用。当前显示原文"
            return
        }
        message = ""
        schedule(line, at: time)
    }

    private func schedule(_ line: String, at time: Double) {
        guard mayTranslate() else { return }
        // Coalesce volatile captions without cancelling a translation already sent.
        work?.cancel()
        work = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled, let self, mayTranslate() else { return }
            if entry.translation.isCloud {
                let delay = min(1, max(0, 1 - Date().timeIntervalSince(lastRequest)))
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, mayTranslate() else { return }
            }
            guard pending.count < 3 else { message = "翻译暂时跟不上，当前显示原文"; return }
            let job = UUID()
            pending[job] = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                defer { pending[job] = nil }
                await translateCue(line, at: time)
            }
        }
    }

    private func translateCue(_ line: String, at time: Double) async {
        guard mayTranslate() else { return }
        do {
            let result: String
            if entry.translation.isCloud {
                guard let translate, requests < 600 else {
                    message = "已暂停翻译，请检查密钥或本次用量"; return
                }
                requests += 1
                lastRequest = Date()
                result = try await translate(line)
            } else {
                let input = [SubtitleTranslationCue(id: String(time.bitPattern), text: line)]
                guard let local = try await translateLocal(input)?.first else { return }
                result = local.text
            }
            try Task.checkCancellation()
            guard !stopped, let index = cues.lastIndex(where: { $0.start == time && $0.original == line }) else { return }
            cues[index].translation = result
            changed?()
        } catch {
            if !Task.isCancelled {
                message = translationFailure(error)
                if entry.translation.isCloud { disabled = true; stopCloud() }
            }
        }
    }

    private func translateLocal(_ input: [SubtitleTranslationCue]) async throws -> [SubtitleTranslationCue]? {
        guard let preference = entry.translation.preference, preference != .configuredAPI else { return nil }
        let sample = input.map(\.text).joined(separator: " ")
        let code = language?.isEmpty == false ? language : NLLanguageRecognizer.dominantLanguage(for: sample)?.rawValue
        guard let code, let pair = SubtitleTranslationPair(from: code, to: TranslationPackInstallState.targetLanguage) else {
            message = SubtitleRouteLanguage.zhHans.unknownPair
            return nil
        }
        // Any Chinese is readable here: a script or region tag is not a
        // reason to translate, nor to say that the pair is unsupported.
        if Locale.Language(identifier: pair.source).languageCode == Locale.Language(identifier: pair.target).languageCode {
            message = ""
            return nil
        }
        return try await localRuntime.translate(input, pair: pair, preference: preference)
    }

    private func translationFailure(_ error: Error) -> String {
        if entry.translation.isCloud {
            return (error as? SubtitleEndpoint.Problem)?.errorDescription ?? "API 翻译中断，当前显示原文"
        }
        return SubtitleRouteLanguage.zhHans.failure(error)
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, action.targetFrame != nil, !action.shouldPerformDownload,
              StreamLink.parse(url.absoluteString) != nil else { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { webFailed?() }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { webFailed?() }
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        monitor?.cancel()
        probing?.cancel()
        probing = nil
        probeCount = 0
        lastProbe = .distantPast
        invalidateSource()
        pauseOriginalVideo()
        lastWebText = ""
        language = nil
        fullTrack = false
        cues.removeAll()
        changed?()
        message = "正在打开视频…"
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !stopped else { return }
        if awaitingRedirect, let destination = webView.url, StreamLink.isBilibiliVideo(destination) {
            redirectedURL = destination
            if entry.translation.isCloud { redirectResolved?() }
        }
        message = usesLibrary ? "" : "正在查找字幕…"
        monitor?.cancel()
        probing?.cancel()
        probing = nil
        probeCount = 0
        monitor = Task { [weak self, weak webView] in
            var stalled = 0
            var previous: Double?
            var leftOriginal = false
            while !Task.isCancelled, let webView {
                guard let page = webView.url, self?.onOriginalPage == true else {
                    if let self, !leftOriginal {
                        leftOriginal = true
                        invalidateSource()
                        pauseOriginalVideo()
                        lastWebText = ""
                        fullTrack = false
                        probing?.cancel()
                        probing = nil
                        cues.removeAll()
                        changed?()
                        message = "页面已跳转，已暂停字幕和进度记录。可在更多中重新加载原网页，或单独添加新链接。"
                    }
                    try? await Task.sleep(for: .milliseconds(400))
                    continue
                }
                if leftOriginal { self?.message = ""; leftOriginal = false }
                let result = try? await webView.evaluateJavaScript(Self.readCaptions, in: nil, contentWorld: .defaultClient)
                guard !Task.isCancelled else { return }
                guard webView.url == page, self?.onOriginalPage == true else { continue }
                if (result as? [String: Any])?["advertisement"] as? Bool == true {
                    // A long ad is not a video load failure. Preserve the last
                    // program clock, player binding and pending resume point.
                    stalled = 0
                    try? await Task.sleep(for: .milliseconds(320))
                    continue
                }
                if let info = result as? [String: Any], let seconds = info["time"] as? Double, seconds.isFinite,
                   let duration = info["duration"] as? Double, let playing = info["playing"] as? Bool,
                   let text = info["text"] as? String, let self {
                    if !usesLibrary && seconds > 0 && seconds != previous && cues.isEmpty && lastWebText.isEmpty && !disabled {
                        message = "请在网站播放器中开启字幕"
                    }
                    stalled = playing && previous == seconds ? stalled + 1 : 0
                    if stalled == 20 {
                        message = "视频加载较慢，可在更多菜单中重新加载原网页"
                    }
                    previous = seconds
                    if let start = pendingStart, duration > start {
                        pendingStart = nil
                        seek(start)
                    }
                    if info["switched"] as? Bool == true {
                        probing?.cancel()
                        probing = nil
                        invalidateSource()
                        cancelTranslations()
                        fullTrack = false
                        probeCount = 0
                        lastWebText = ""
                        cues.removeAll()
                        changed?()
                        message = "视频已切换，正在查找字幕…"
                    }
                    webPlaying = playing
                    let size = CGSize(width: info["width"] as? Double ?? 0, height: info["height"] as? Double ?? 0)
                    lastVideo = (seconds, duration, size)
                    webTime?(seconds, duration, playing, size)
                    if !fullTrack { language = info["lang"] as? String }
                    if !usesLibrary && !fullTrack && playing {
                        if !text.isEmpty && !triedWithCaptions {
                            triedWithCaptions = true
                            probeCount = 0
                        }
                        probe(webView)
                    }
                    if !playing && entry.translation.isCloud { work?.cancel() }
                    if !usesLibrary && !fullTrack && playing && lastWebText != text {
                        lastWebText = text
                        receive(text, at: seconds)
                    }
                    if liveReady && playing && !text.isEmpty { offerIfNeeded() }
                } else if let self {
                    webPlaying = false
                    stalled += 1
                    if stalled == 30 { message = "未检测到视频，请在网页中播放或换一个链接" }
                }
                try? await Task.sleep(for: .milliseconds(320))
            }
        }
    }

    public private(set) var fullTrack = false
    @ObservationIgnored public var translateTrack: ((String) async throws -> String)?
    @ObservationIgnored private var preparing: Task<Void,Never>?
    @ObservationIgnored private var probing: Task<Void,Never>?
    private var preparationID = UUID()
    private var triedWithCaptions = false
    private static let probeLimit = 12

    // Reserve the end of a short clip for the viewer to actually use live
    // translation. Unknown duration (including a live stream) keeps the full
    // search. Use the media clock so a pause never advances this fallback.
    static func nearEndOfShortClip(time: Double, duration: Double) -> Bool {
        duration > 0 && duration <= 30 && time >= duration * 0.6
    }
    private var probeCount = 0
    private var lastProbe = Date.distantPast
    public var usesLibrary = false

    private func probe(_ view: WKWebView) {
        let duration = lastVideo?.duration ?? 0
        let interval = duration > 0 && duration <= 10 ? 0.45 : 1.5
        guard !usesLibrary, !fullTrack, !liveReady, probing == nil, onOriginalPage,
              probeCount < Self.probeLimit, Date().timeIntervalSince(lastProbe) > interval else { return }
        probeCount += 1
        lastProbe = Date()
        let page = view.url
        let videoID = StreamLink.youtubeID(entry.url) ?? ""
        probing = Task { [weak self] in
            // A new link also needs the full window. Sites often expose a
            // live cue seconds before the track needed for context arrives.
            defer {
                if !Task.isCancelled, let self {
                    probing = nil
                    if entry.translation.isCloud, !fullTrack, triedWithCaptions,
                       probeCount >= Self.probeLimit || Self.nearEndOfShortClip(time: lastVideo?.time ?? 0, duration: duration) {
                        liveReady = true
                    }
                }
            }
            // YouTube embeds may expose caption tracks in their public player
            // response without a timed-text entry in WebKit's resource timings.
            var trackURL = ""
            if !videoID.isEmpty, let page, StreamLink.youtubeID(page) == videoID {
                let pick = """
                (() => {
                    const player = document.getElementById('movie_player');
                    const response = player?.getPlayerResponse?.();
                    const data = response?.captions?.playerCaptionsTracklistRenderer;
                    const tracks = data?.captionTracks || [];
                    const active = player?.getOption?.('captions','track')?.languageCode;
                    const match = tracks.find(t=>t.languageCode===active && t.kind!=='asr')
                        || tracks.find(t=>t.languageCode===active)
                        || (tracks.length===1 ? tracks[0] : null);
                    return match?.baseUrl || '';
                })()
                """
                trackURL = (try? await view.evaluateJavaScript(pick, in:nil, contentWorld:.page) as? String) ?? ""
            }
            guard !Task.isCancelled, view.url == page,
                  let info = try? await view.callAsyncJavaScript(Self.readTrack, arguments: ["videoID":videoID,"trackURL":trackURL],
                    in:nil,contentWorld:.defaultClient) as? [String:Any],
                  let raw = info["data"] as? String else { return }
            let language = info["lang"] as? String
            guard let entry = self?.entry else { return }
            let endpoint = self?.captionEndpoint
            let (rows, key) = await Task.detached {
                let rows = CaptionTrack.parse(raw)
                return (rows, CaptionCheckpoint.key(entry: entry, language: language, rows: rows, endpoint: endpoint))
            }.value
            var prefix: [String] = []
            if let key, let store = self?.checkpoint {
                prefix = await store.resume(key: key, count: rows.count)
            }
            let same = try? await view.evaluateJavaScript("""
            (() => {
                const v = Array.from(document.querySelectorAll('video')).find(x => !x.paused && !x.ended) || document.querySelector('video');
                return !!v && v === globalThis.moongateVideo && v.currentSrc === globalThis.moongateSource;
            })()
            """, in:nil,contentWorld:.defaultClient)
            guard same as? Bool == true else { return }
            guard !Task.isCancelled, let self, !stopped, view.url == page, onOriginalPage,
                  rows.count > 1, let video = lastVideo, video.duration > 0,
                  let end = rows.last?.end, end >= video.duration*0.75, end <= video.duration+15 else { return }
            cancelTranslations()
            self.language = language
            fullTrack = true
            checkpointKey = endpoint == captionEndpoint ? key : nil
            cues = rows
            if checkpointKey != nil {
                for (i, value) in prefix.enumerated() { cues[i].translation = value }
            }
            message = ""
            changed?()
            if translationComplete {
                cloudEnabled = false
                sourceChanged?()
            }
            offerIfNeeded()
            prepareTrack(reload: cloudEnabled && checkpointKey == nil)
        }
    }

    private func prepareTrack(reload: Bool = false) {
        let reloadPrefix = reload || replacingFullTrack
        let replacing = CaptionTrack.shouldKeepVisible(cues, reloading: reload, alreadyStaged: replacingFullTrack)
        guard fullTrack, !stopped, preparing == nil, onOriginalPage, !disabled,
              entry.translation != .original, (!entry.translation.isCloud || cloudEnabled),
              reloadPrefix || !translationComplete else { return }
        let id = UUID()
        let source = sourceID
        let endpoint = captionEndpoint
        preparationID = id
        if replacing { replacingFullTrack = true }
        preparing = Task { [weak self] in
            guard let self else { return }
            defer {
                if preparationID == id {
                    preparing = nil
                    if captionEndpoint != endpoint { cloudEnabled = false }
                }
            }
            @MainActor func ownsPreparation() -> Bool {
                self.preparationID == id && self.sourceID == source && self.captionEndpoint == endpoint
                    && self.fullTrack && !self.stopped && self.onOriginalPage
            }
            var staged: [LiveCue]?
            @MainActor func rows() -> [LiveCue] { staged ?? self.cues }
            do {
                // The approved replacement gets only its own checkpoint and
                // context. The previous display is not the working track.
                if reloadPrefix {
                    let (entry, language, original) = (self.entry, self.language, cues)
                    let key = await Task.detached {
                        CaptionCheckpoint.key(entry: entry, language: language, rows: original, endpoint: endpoint)
                    }.value
                    var prefix: [String] = []
                    if let key, let checkpoint { prefix = await checkpoint.resume(key: key, count: original.count) }
                    try Task.checkCancellation()
                    guard ownsPreparation() else { return }
                    guard let candidate = CaptionTrack.replacementRows(original, prefix: prefix) else {
                        throw SubtitleEndpoint.Problem.format
                    }
                    checkpointKey = key
                    if replacing {
                        staged = candidate
                        replacementHasPrefix = !prefix.isEmpty
                    } else {
                        // An initial translation with no previous result can
                        // still appear progressively, as it always has.
                        cues = candidate
                        changed?()
                    }
                }
                var start = 0
                while start < rows().count {
                    try Task.checkCancellation()
                    guard ownsPreparation() else { return }
                    if rows()[start].translation != nil { start += 1; continue }
                    var upper = start, chars = 0
                    while upper < rows().count, upper - start < 32, chars < 2800, rows()[upper].translation == nil {
                        chars += rows()[upper].original.count
                        upper += 1
                    }
                    let range = start..<upper
                    message = "准备字幕 · \(100*start/rows().count)%"
                    let values: [String]
                    if entry.translation.isCloud {
                        guard cloudEnabled, let translateTrack, requests < 600 else { throw SubtitleEndpoint.Problem.format }
                        let input = try CaptionTrack.prompt(rows(), range: range)
                        requests += 1
                        let output = try await translateTrack(input)
                        values = try CaptionTrack.decode(output,range:range)
                    } else {
                        let input = range.map { SubtitleTranslationCue(id: String($0), text: rows()[$0].original) }
                        guard let local = try await translateLocal(input) else { return }
                        values = try CaptionTrack.appleBatch(range: range, responses: local.map { ($0.id, $0.text) })
                    }
                    try Task.checkCancellation()
                    guard ownsPreparation(), upper <= rows().count else { return }
                    if replacing {
                        for (i, text) in zip(range, values) { staged?[i].translation = text }
                        replacementHasPrefix = true
                    } else {
                        for (i, text) in zip(range, values) { cues[i].translation = text }
                        changed?()
                    }
                    if let checkpointKey, let checkpoint {
                        await checkpoint.save(rows().prefix(upper).compactMap(\.translation), key: checkpointKey)
                        try Task.checkCancellation()
                        guard ownsPreparation() else { return }
                    }
                    start = upper
                }
                if replacing {
                    try Task.checkCancellation()
                    guard ownsPreparation() else { return }
                    guard let staged, let finished = CaptionTrack.completeReplacement(
                        staged, visible: cues, issuedFor: source, current: sourceID
                    ) else { throw SubtitleEndpoint.Problem.format }
                    cues = finished
                    replacingFullTrack = false
                    replacementHasPrefix = false
                    changed?()
                }
                message = ""
                cloudEnabled = false
            } catch {
                if !Task.isCancelled, ownsPreparation() {
                    message = translationFailure(error)
                    if entry.translation.isCloud { cloudEnabled = false }
                }
            }
        }
    }
    // Read the loaded video's own timed text, never follow a URL supplied by a subtitle.
    private static let readTrack = #"""
    const videos = Array.from(document.querySelectorAll('video'));
    const playing = videos.filter(x => !x.paused && !x.ended);
    const v = playing.length === 1 ? playing[0] : videos.length === 1 ? videos[0] : null;
    const original = v?.currentSrc;
    const same = () => v?.isConnected && v.currentSrc === original && !document.querySelector(".ad-showing, .ad-interrupting") &&
      (Array.from(document.querySelectorAll('video')).find(x => !x.paused && !x.ended) || document.querySelector('video')) === v;
    if (document.querySelector(".ad-showing, .ad-interrupting") || !v || !Number.isFinite(v.duration) || v.duration <= 0) return null;
    const host = location.hostname;
    globalThis.moongateVideo = v;
    globalThis.moongateSource = original;
    const youtube = /(^|\.)youtube\.com$/.test(host);
    for (const t of v.textTracks) {
        if (!['subtitles','captions'].includes(t.kind) || !t.cues || t.cues.length < 2) continue;
        if (t.mode !== "showing" || !same()) continue;
        if (Array.from(v.textTracks).filter(x => x.mode === 'showing').length !== 1) return null;
        if (t.cues.length > 20000 || t.cues[t.cues.length-1].endTime < v.duration * .75) continue;
        const events = Array.from(t.cues).map(c => ({tStartMs:c.startTime*1000,dDurationMs:(c.endTime-c.startTime)*1000,segs:[{utf8:c.getCueAsHTML?.().textContent || c.text || ''}]}));
        return {data:JSON.stringify({events}), lang:t.language || ''};
    }
    if (!youtube || !videoID) return null;
    const list = performance.getEntriesByType('resource').filter(e=>e.name.includes('/api/timedtext')).reverse();
    if (trackURL && trackURL.length < 12000 && trackURL.startsWith('https://')) list.push({name:trackURL});
    for (const resource of list) {
        const u = new URL(resource.name);
        if (u.username || u.password || u.origin !== location.origin || u.pathname !== '/api/timedtext' || u.searchParams.get('v') !== videoID || u.searchParams.has('tlang')) continue;
        u.searchParams.set('fmt','json3');
        if (globalThis.moongateTried === u.href) continue;
        globalThis.moongateTried = u.href;
        const r = await fetch(u.href,{redirect:'error',cache:'force-cache',signal:AbortSignal.timeout(7000)});
        if (!r.ok || Number(r.headers.get('content-length')) > 6000000) continue;
        const data = await r.text();
        if (same() && data.length < 6000000 && data.includes('"events"')) return {data,lang:u.searchParams.get('lang')||''};
    }
    return null;
    """#

    static let readCaptions = #"""
    (() => {
      // Do not bind a pre-roll to the library item, or report its clock
      // as the program's duration while restoring a saved position.
      if (document.querySelector(".ad-showing, .ad-interrupting")) return {advertisement:true};
      const bound = globalThis.moongateActive;
      const v = Array.from(document.querySelectorAll('video')).find(x => !x.paused && !x.ended) || (bound?.isConnected ? bound : document.querySelector('video'));
      if (!v) return null;
      // Bind to the first playing media, even if there is no whole track.
      // The asynchronous caption lookup must not replace this identity.
      const switched = !!bound && (bound !== v || globalThis.moongateActiveSource !== v.currentSrc);
      if ((!v.paused || switched) && v.currentSrc) {
          globalThis.moongateActive = v;
          globalThis.moongateActiveSource = v.currentSrc;
      } else if (switched) {
          globalThis.moongateActive = null;
          globalThis.moongateActiveSource = null;
      }
      const info = { switched, time:v.currentTime, duration:Number.isFinite(v.duration)?v.duration:0,
                     playing:!v.paused && !v.ended, width:v.videoWidth, height:v.videoHeight };
      for (const t of v.textTracks) {
        if (t.mode !== 'showing' || !['captions','subtitles'].includes(t.kind)) continue;
        const text = Array.from(t.activeCues || []).map(c => c.getCueAsHTML?.().textContent || c.text || '').join('\n');
        if (text) return { ...info, text: text.slice(0,600), lang: t.language || null };
      }
      const host = location.hostname;
      const selector = /(^|\.)youtube\.com$/.test(host) ? '.ytp-caption-segment'
        : /(^|\.)bilibili\.com$/.test(host) ? '.bpx-player-subtitle-panel-text, .bilibili-player-video-subtitle-panel-text' : null;
      if (!selector) return { ...info, text: '' };
      const nodes = document.querySelectorAll(selector);
      const text = Array.from(nodes).filter(n => n.checkVisibility()).map(n => n.innerText).join('\n');
      return { ...info, text: text.slice(0,600) };
    })()
    """#
}

#if os(iOS)
public struct StreamWeb: UIViewRepresentable {
    let web: WKWebView
    public init(web: WKWebView) { self.web = web }
    public func makeUIView(context: Context) -> WKWebView { web }
    public func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
public struct StreamWeb: NSViewRepresentable {
    let web: WKWebView
    public init(web: WKWebView) { self.web = web }
    public func makeNSView(context: Context) -> WKWebView { web }
    public func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif
