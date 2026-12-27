import AVFoundation
import MoongateRemoteCore
import os
import SwiftUI
import MoongateStream
import UIKit

/// The player. Upright it reads like Now Playing in Music: a handle, the
/// picture, the title with "…", the transcript in the middle like lyrics,
/// and at the bottom the timeline and one row of 字幕, back, play, forward
/// and the transcript switch. With the transcript off, the title stays over
/// the timeline and the picture sits in the middle of the room above it.
/// Turned sideways the picture fills the screen and a tap brings the
/// controls over it. One tree for both, so the picture keeps playing through
/// a rotation. Always dark.
struct PlayerScreen: View {
    let controller: PlayerController

    var body: some View {
        PlayerPage(controller: controller)
            // A new video starts with fresh controls and a fresh picture layer.
            .id(ObjectIdentifier(controller))
            .preferredColorScheme(.dark)
            .onAppear { OrientationLock.set(.allButUpsideDown) }
    }
}

/// The cover's zoom transition can also pinch back into the mini player.
/// Give only the landscape picture's pinch priority. Leave the system's
/// single-finger dismissal and the controls' taps alone.
private struct PicturePinch: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let setFill: (Bool) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPinchGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
        let pinch = UIPinchGestureRecognizer()
        pinch.delegate = context.coordinator
        pinch.isEnabled = enabled
        return pinch
    }

    func updateUIGestureRecognizer(_ pinch: UIPinchGestureRecognizer, context: Context) {
        pinch.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ pinch: UIPinchGestureRecognizer, context: Context) {
        guard pinch.state == .ended, enabled else { return }
        setFill(pinch.scale > 1)
    }
}

/// What a control tells the page: it was used, so the controls stay a while
/// longer, or a menu opened or closed, so they stay while it is open.
struct ControlsActivity {
    var interacted: () -> Void = {}
    var menu: (_ isOpen: Bool) -> Void = { _ in }
}

/// Held by the whole player so resizing or hiding the controls cannot
/// dismiss a document. Live transcript lines are frozen while reading.
@Observable @MainActor final class PlayerReading {
    enum Page: Identifiable {
        case transcript(RemoteSubtitles)
        case summary(RemoteSubtitles?, PlayerSummaryCaptionRoute?, SummaryArchiveSelection)

        var id: String {
            switch self {
            case .transcript: "transcript"
            case .summary: "summary"
            }
        }
    }

    var page: Page?

    func showSummary(on controller: PlayerController, model: AppModel) {
        let track = controller.hasFullTranscript ? controller.subtitles : nil
        page = .summary(track, PlayerSummaryCaptionRoute(controller, track: track),
                        SummaryArchiveSelection(model: model, item: controller.item, playing: controller.file))
    }

    static func jump(to seconds: Double, on controller: PlayerController) {
        guard seconds.isFinite, seconds >= 0 else { return }
        // play() can reset a finished video to zero. Seek after that reset.
        if !controller.intendsToPlay { controller.play() }
        controller.seek(to: seconds)
    }
}

/// A caption jump within this already playing item, not a witness that
/// a summary image came from this recording or that .original is raw media.
@MainActor
final class PlayerSummaryCaptionRoute {
    enum Owner { case screen, docked }

    private weak var controller: PlayerController?
    private weak var item: AVPlayerItem?
    private let identity: SummaryCaptionPlaybackIdentity
    private let owner: Owner

    init?(_ controller: PlayerController, track: RemoteSubtitles?, owner: Owner = .screen) {
        guard let track, let edition = controller.transcript, edition.subtitles == track,
              let item = Self.readyLocalItem(controller, owner: owner) else { return nil }
        self.controller = controller
        self.item = item
        self.owner = owner
        identity = .init(controller: ObjectIdentifier(controller), playerItem: ObjectIdentifier(item), edition: edition.id)
    }

    func selectedTrack(on controller: PlayerController) -> RemoteSubtitles? {
        verifiedSelection(on: controller)?.track
    }

    private func verifiedSelection(on controller: PlayerController)
        -> (item: AVPlayerItem, track: RemoteSubtitles, identity: SummaryCaptionPlaybackIdentity)? {
        guard self.controller === controller, let item,
              Self.readyLocalItem(controller, owner: owner) === item, let edition = controller.transcript else { return nil }
        let current = SummaryCaptionPlaybackIdentity(
            controller: ObjectIdentifier(controller), playerItem: ObjectIdentifier(item), edition: edition.id
        )
        guard current == identity else { return nil }
        return (item, edition.subtitles, current)
    }

    func destination(_ cue: RemoteSummary.CueReference, on controller: PlayerController) -> Double? {
        guard let (item, track, current) = verifiedSelection(on: controller),
              controller.duration.isFinite, controller.duration > 0,
              controller.intendsToPlay || controller.currentTime < controller.duration - 1 else { return nil }
        // The existing seek clips the last half-second. Don't promise a cue
        // destination that would hit that clamp or the native item's endpoint.
        let nativeEnd = item.duration.seconds
        guard nativeEnd.isFinite, cue.start < nativeEnd else { return nil }
        return identity.destination(for: cue, current: current, track: track,
                                    lastSeekableTime: max(0, controller.duration - 0.5))
    }

    private static func readyLocalItem(_ controller: PlayerController, owner: Owner) -> AVPlayerItem? {
        let presenter = PlayerPresenter.shared
        switch owner {
        case .screen:
            guard presenter.controller === controller else { return nil }
        case .docked:
            guard presenter.controller == nil, presenter.docked === controller,
                  !controller.isPictureInPictureActive else { return nil }
        }
        guard controller.stream == nil,
              controller.file.role == .original, !controller.isPreparing, controller.failure == nil,
              controller.hasFullTranscript, let item = controller.player.currentItem, item.status == .readyToPlay,
              let url = (item.asset as? AVURLAsset)?.url, url.isFileURL,
              url == controller.summaryMedia else { return nil }
        return item
    }
}

private struct PlayerPage: View {
    @State private var reading = PlayerReading()
    @State private var summaryOwnerMounted = false
    @Bindable var controller: PlayerController
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    /// A menu is open: the controls under it stay.
    @State private var isMenuOpen = false
    @State private var fills = false
    @State private var skipFlash: SkipFlash?
    @State private var stageWidth: CGFloat = 0
    /// Top of the sideways timeline, in screen points: subtitles stay above
    /// it while the controls show.
    @State private var controlsTop: CGFloat?
    /// The full-screen item locked the screen sideways (true) or upright
    /// (false). Rotation goes back to the phone once the screen has turned
    /// and the phone is held the same way, so it never flips straight back.
    @State private var lockedLandscape: Bool?
    @State private var rotationRequest: UUID?
    /// The first tap of a possible double tap and whether the controls
    /// showed before it, so a double tap leaves them as they were.
    @State private var lastTap: (date: Date, controlsWereVisible: Bool)?

    /// Without a touch for this long while playing, the controls go.
    private static let hideDelay: Duration = .seconds(3)

    var body: some View {
        GeometryReader { geo in
            // A wide, tall window has room for the transcript beside the
            // picture. Only a phone held sideways needs the full-screen overlay.
            let wide = geo.size.width >= 600 && geo.size.height >= 500
            let landscape = !wide && geo.size.width > geo.size.height
            // No transcript upright: as Music's artwork, the picture sits in
            // the middle of the room between the handle and the title, which
            // stays over the timeline.
            let hasMiddle = !landscape && PortraitPanel.hasMiddle(controller)
            let lowered = !landscape && !wide && !hasMiddle
            // A landscape movie in a tall iPad window needs the full width.
            // Keep tall video and unfolded phone transcripts side by side.
            let stacked = wide && hasMiddle && UIDevice.current.userInterfaceIdiom == .pad
                && geo.size.height > geo.size.width && (pictureAspect ?? 16 / 9) > 1
            let transcriptWidth = wide && hasMiddle && !stacked ? min(410, geo.size.width * 0.38) : 0
            let room = geo.size.height - 226
            let card = landscape ? nil : wide
                ? fittedSize(width: geo.size.width - transcriptWidth - 40, height: stacked ? room * 0.56 : room)
                : uprightStageSize(in: geo.size, hasMiddle: hasMiddle)
            VStack(spacing: 0) {
                if !landscape {
                    CollapseHandle(action: close)
                        // Without a status bar above it (the folded iPhone
                        // keeps it at the side) it would sit on the edge.
                        .padding(.top, geo.safeAreaInsets.top < 12 ? 8 : 0)
                }
                if lowered { Spacer(minLength: 0) }
                HStack(spacing: 0) {
                    stage(landscape: landscape, safeArea: geo.safeAreaInsets)
                        .frame(width: card?.width, height: card?.height)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: pictureAspect)
                        .modifier(UprightCard(
                            isOn: !landscape,
                            isPlaying: controller.wantsPlay || controller.failure != nil,
                            reduceMotion: reduceMotion
                        ))
                        .frame(maxHeight: landscape ? .infinity : nil)
                        .frame(maxWidth: wide ? .infinity : nil)
                    if transcriptWidth > 0 {
                        TranscriptPanel(controller: controller)
                            .frame(width: transcriptWidth)
                    }
                }
                .frame(maxHeight: wide && !stacked ? .infinity : nil)
                if stacked {
                    TranscriptPanel(controller: controller)
                        .frame(maxWidth: 820, maxHeight: .infinity)
                        .padding(.top, 12)
                }
                if lowered { Spacer(minLength: 0) }
                if wide {
                    WidePlayerControls(controller: controller, activity: activity)
                } else if !landscape {
                    PortraitPanel(
                        controller: controller, activity: activity, fullScreen: uprightFullScreen,
                        pictureControlsVisible: controlsVisible
                    )
                    .fixedSize(horizontal: false, vertical: lowered)
                }
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.45), value: lowered)
            .background { Backdrop(controller: controller, landscape: landscape) }
            // 重新处理… and 存到手机 from the player's "…".
            .playerVolume(compact: landscape)
            .environment(reading)
            .itemActionSheet($controller.itemAction)
            .sheet(item: $reading.page) { page in
                readingPage(page)
                    .presentationDetents([.large])
            }
            .alert(controller.cloudOffer?.resuming == true ? "继续翻译剩余字幕？" : "这次使用在线翻译？",
                   isPresented: $controller.confirmCloud, presenting: controller.cloudOffer) { offer in
                Button("暂不翻译", role: .cancel) {}
                Button(offer.resuming ? "继续翻译" : "开始翻译") { controller.startCloudTranslation(offer) }
            } message: { offer in
                if controller.stream?.fullTrack == true {
                    Text("将待译字幕和上下文发送至 \(offer.endpoint.origin)（\(offer.endpoint.model)），可能产生费用。暂停播放仍会继续翻译。最多 600 次请求，可在「…」中停止。")
                } else {
                    Text("仅将播放时的字幕发送至 \(offer.endpoint.origin)（\(offer.endpoint.model)），可能产生费用。最多 600 次请求，可在「…」中停止。")
                }
            }
            .statusBarHidden(landscape)
            .persistentSystemOverlays(landscape && !controlsVisible ? .hidden : .automatic)
            .onChange(of: landscape) {
                releaseLockIfSettled(landscape: landscape)
                // Turning the screen closes any open menu.
                isMenuOpen = false
                showControls()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                releaseLockIfSettled(landscape: landscape)
            }
        }
        .onAppear {
            summaryOwnerMounted = true
            showControls()
        }
        .onDisappear {
            summaryOwnerMounted = false
            pauseControlClock()
            rotationRequest = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, controlSurfaceActive { showControls() } else { pauseControlClock() }
        }
        .onChange(of: controller.isPictureInPictureActive) {
            if controlSurfaceActive { showControls() } else { pauseControlClock() }
        }
        .onChange(of: controller.intendsToPlay) { _, playing in
            if playing { scheduleHide() } else { showControls(autoHide: false) }
        }
        // A pick from a menu keeps the controls up a little longer.
        .onChange(of: controller.subtitleMode) { extendControls() }
        .onChange(of: controller.subtitleSize) { extendControls() }
        .onChange(of: controller.rate) { extendControls() }
        .onChange(of: controller.showsTranscript) { extendControls() }
        .onChange(of: voiceOver) { showControls() }
        // Back from 连不上 Mac: carry on from where it stopped without a tap.
        .onChange(of: model.isOnline) { _, online in
            if online, controller.failure == .offline { controller.retry(automatic: true) }
        }
    }

    @ViewBuilder
    private func readingPage(_ page: PlayerReading.Page) -> some View {
        switch page {
        case let .transcript(subtitles):
            NavigationStack {
                TranscriptPage(item: controller.item, subtitles: subtitles, mode: controller.transcriptMode, play: jump)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(role: .close) { reading.page = nil }
                        }
                    }
            }
            .presentationBackground(Color.black)
        case let .summary(subtitles, route, selection):
            PhoneSummaryPage(item: controller.item, archiveSelection: selection, subtitles: subtitles, media: controller.summaryMedia,
                             currentExportTrack: { controller.hasFullTranscript ? controller.subtitles : nil }, play: jump,
                             pictureCaptionControl: route.map { route in
                SummaryPictureCaptionControl(
                    canJump: { pictureCaptionDestination($0, route: route) != nil },
                    jump: { cue in
                        guard let seconds = pictureCaptionDestination(cue, route: route) else { return }
                        jump(seconds)
                    }
                )
            }, currentReadingTrack: {
                guard summaryOwnerMounted, PlayerPresenter.shared.controller === controller,
                      controller.hasFullTranscript else { return nil }
                return controller.subtitles
            })
        }
    }

    private func pictureCaptionDestination(
        _ cue: RemoteSummary.CueReference, route: PlayerSummaryCaptionRoute
    ) -> Double? {
        guard summaryOwnerMounted, case let .summary(_, activeRoute, _)? = reading.page,
              activeRoute === route else { return nil }
        return route.destination(cue, on: controller)
    }

    private func jump(_ seconds: Double) {
        reading.page = nil
        PlayerReading.jump(to: seconds, on: controller)
        showControls()
    }

    private var activity: ControlsActivity {
        ControlsActivity(interacted: { extendControls() }, menu: { menuChanged(isOpen: $0) })
    }

    // MARK: Picture

    /// Width over height of the video, once known.
    private var pictureAspect: CGFloat? {
        PictureGeometry.aspect(picture: controller.presentationSize, fallback: controller.file.video)
    }

    /// Fit the card to the picture itself. With the transcript open, leave
    /// enough space for the current bilingual cue above the controls.
    private func uprightStageSize(in size: CGSize, hasMiddle: Bool) -> CGSize {
        fittedSize(width: size.width - 2 * UprightCard.margin, height: size.height * (hasMiddle ? 0.30 : 0.45))
    }

    private func fittedSize(width: CGFloat, height maxHeight: CGFloat) -> CGSize {
        let aspect = pictureAspect ?? 16 / 9
        let height = max(0, min(width / aspect, maxHeight))
        return CGSize(width: height * aspect, height: height)
    }

    private func stage(landscape: Bool, safeArea: EdgeInsets) -> some View {
        let fill = fills && landscape
        // Sideways the picture runs under the rounded corners and the island;
        // the controls and the subtitles stay clear of them.
        let insets = landscape ? safeArea : EdgeInsets()
        let visible = controlsVisible || controller.failure != nil
        // Upright with the transcript on, the line is read there: the
        // picture does not show it a second time.
        let drawsLines = landscape || !controller.isTranscriptShown
        return ZStack {
            GeometryReader { geo in
                let bounds = CGRect(origin: .zero, size: geo.size)
                let picture = PictureGeometry.rect(picture: controller.presentationSize, fallback: controller.file.video, in: geo.size, fills: fill)
                let shown = picture.intersection(bounds)
                ZStack {
                    Color.black
                    if let web = controller.stream?.web {
                        StreamWeb(web: web)
                            .simultaneousGesture(TapGesture().onEnded { if landscape { showControls() } })
                    } else {
                        VideoSurface(controller: controller, fills: fill)
                    }
                    if controller.isPreparing {
                        PosterFrame(item: controller.item, rect: shown, landscape: landscape)
                    }
                    if !controller.isPreparing, controller.failure == nil, !controller.isPictureInPictureActive {
                        ForEach(Array(controller.screenLabels.enumerated()), id: \.offset) { _, label in
                            screenLabel(label, picture: picture, shown: shown)
                        }
                    }
                    SubtitleLayer(
                        // Out of sync while loading, hidden by the dimmed failure, absent in the small window.
                        lines: !drawsLines || controller.isPreparing || controller.failure != nil || controller.isPictureInPictureActive ? [] : controller.currentLines,
                        area: shown,
                        referenceHeight: PictureGeometry.subtitleReferenceHeight(shown: shown, bounds: bounds),
                        bottom: subtitleBottom(visible: shown, bounds: bounds, insets: insets, originY: geo.frame(in: .global).minY, landscape: landscape),
                        maxWidth: PictureGeometry.subtitleWidth(shown: shown, bounds: bounds, insets: insets),
                        scale: controller.subtitleSize.scale
                    )
                }
                .animation(.easeOut(duration: 0.3), value: controller.isPreparing)
                .accessibilityHidden(controller.stream?.web == nil)
            }
            .ignoresSafeArea(edges: landscape ? .all : [])

            if controller.failure != nil {
                Color.black.opacity(0.55).ignoresSafeArea(edges: landscape ? .all : [])
            } else if controller.isPictureInPictureActive {
                Label("正在画中画播放", systemImage: "pip")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if controller.isLoading, !(landscape && visible) {
                // Sideways with the controls up, the play button turns into the spinner instead.
                VStack(spacing: 12) {
                    Spinner()
                    // A long wait says what it waits for.
                    if controller.isWaitingForLink {
                        Text("正在等 Mac 连上")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let flash = skipFlash {
                SkipFlashView(flash: flash)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: flash.forward ? .trailing : .leading)
                    .padding(.horizontal, stageWidth * 0.12)
                    .allowsHitTesting(false)
            }
            // Taps, pinches and the swipe land on the picture only: every
            // button above this layer gets its touch first, with no wait
            // for a double tap to fail.
            Color.clear
                .contentShape(.rect)
                .ignoresSafeArea(edges: landscape ? .all : [])
                .onTapGesture { tapped() }
                .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { skipFromDoubleTap(at: $0.location) })
                .gesture(PicturePinch(enabled: landscape) { fill in
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { fills = fill }
                })
                .accessibilityHidden(true)
                .allowsHitTesting(controller.stream?.web == nil)
            if landscape {
                LandscapeControls(
                    controller: controller,
                    visible: visible,
                    activity: activity,
                    close: close,
                    fullScreen: FullScreenItem(isOn: true, isOffered: turns) { rotate(to: .portrait) },
                    reportTop: { controlsTop = $0 }
                )
            }
            if let failure = controller.failure {
                // The last frame stays under it, darkened, so the sentence
                // reads over any picture and old burned-in subtitles.
                Color.black.opacity(0.6)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                FailureMessage(failure: failure) { controller.retry() }
                    // A narrow picture needs the room for the connection hint and retry button.
                    .padding(landscape ? 24 : UprightCard.margin)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stageWidth = $0 }
    }

    @ViewBuilder
    private func screenLabel(_ label: RemoteScreenLabel, picture: CGRect, shown: CGRect) -> some View {
        let centerX = picture.minX + CGFloat(label.x + label.width / 2) * picture.width
        let centerY = picture.minY + CGFloat(label.y + label.height / 2) * picture.height
        let center = CGPoint(x: centerX, y: centerY)
        if shown.contains(center) {
            let labelHeight = picture.height * CGFloat(label.height)
            let width = min(shown.width, max(48, picture.width * CGFloat(label.width) + 10))
            let height = min(shown.height, max(19, labelHeight + 5))
            let scale: CGFloat = label.text.contains("\n") ? 0.4 : 0.76
            let pointSize = max(11, labelHeight * scale)
            let x = min(shown.maxX - width / 2, max(shown.minX + width / 2, center.x))
            let y = min(shown.maxY - height / 2, max(shown.minY + height / 2, center.y))
            Text(verbatim: label.text)
                .font(.system(size: pointSize, weight: .semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(width: width, height: height)
                .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4))
                .position(x: x, y: y)
                .allowsHitTesting(false)
        }
    }

    /// The lowest the last subtitle line may sit: the Mac's 5 % margin, at
    /// least 16 pt above the home indicator, and sideways above the
    /// timeline while the controls show (upright no control sits on the
    /// bottom of the picture).
    private func subtitleBottom(visible: CGRect, bounds: CGRect, insets: EdgeInsets, originY: CGFloat, landscape: Bool) -> CGFloat {
        var bottom = min(visible.maxY - visible.height * 0.05, bounds.maxY - insets.bottom - 16)
        if landscape, controlsVisible, let top = controlsTop { bottom = min(bottom, top - originY - 12) }
        return max(bottom, visible.minY)
    }

    // MARK: Gestures

    /// One tap shows or hides the controls at once. The second tap of a
    /// double tap puts them back as they were before the first, so
    /// skipping never flips them.
    private func tapped() {
        guard controlSurfaceActive else { return }
        // A tap reaching the picture means no menu is open (closing one
        // takes the tap), whatever the last word from the menus was.
        isMenuOpen = false
        let now = Date()
        if let last = lastTap, now.timeIntervalSince(last.date) < 0.35 {
            lastTap = nil
            if last.controlsWereVisible { showControls() } else { hideControls() }
            return
        }
        lastTap = (now, controlsVisible)
        toggleControls()
    }

    private func skipFromDoubleTap(at location: CGPoint) {
        guard controlSurfaceActive else { return }
        let forward = location.x > stageWidth / 2
        controller.skip(by: forward ? 10 : -10)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let flash = SkipFlash(forward: forward)
        withAnimation(.easeOut(duration: 0.15)) { skipFlash = flash }
        Task {
            try? await Task.sleep(for: .milliseconds(650))
            if skipFlash == flash { withAnimation(.easeIn(duration: 0.25)) { skipFlash = nil } }
        }
    }

    // MARK: Controls visibility

    private var controlSurfaceActive: Bool {
        scenePhase == .active && !controller.isPictureInPictureActive &&
            PlayerPresenter.shared.controller === controller
    }

    private func pauseControlClock() {
        hideTask?.cancel()
        hideTask = nil
        isMenuOpen = false
        lastTap = nil
    }

    private func toggleControls() {
        if controlsVisible && controller.intendsToPlay && !voiceOver {
            hideControls()
        } else {
            showControls()
        }
    }

    private func hideControls() {
        hideTask?.cancel()
        guard controlSurfaceActive, !voiceOver else { return }
        withAnimation(fade) { controlsVisible = false }
    }

    private func showControls(autoHide: Bool = true) {
        guard controlSurfaceActive else { return }
        if !controlsVisible { withAnimation(fade) { controlsVisible = true } }
        if autoHide { scheduleHide() } else { hideTask?.cancel() }
    }

    /// A control was used: the controls stay a while longer if they show.
    /// Upright the row under the picture is always there, and using it does
    /// not bring back the buttons on the picture.
    private func extendControls() {
        if controlsVisible { scheduleHide() }
    }

    /// Hides the controls once nothing has touched them for a while: not
    /// while paused, scrubbing, a menu is open, something failed, or
    /// VoiceOver is on (it needs them where it found them).
    private func scheduleHide() {
        hideTask?.cancel()
        guard controlSurfaceActive, !voiceOver, !isMenuOpen else { return }
        hideTask = Task {
            try? await Task.sleep(for: Self.hideDelay)
            guard !Task.isCancelled, controlSurfaceActive, !voiceOver,
                  controller.intendsToPlay, controller.scrubTime == nil,
                  controller.failure == nil, !isMenuOpen else { return }
            withAnimation(fade) { controlsVisible = false }
        }
    }

    private func menuChanged(isOpen: Bool) {
        isMenuOpen = isOpen
        if isOpen { hideTask?.cancel() } else { extendControls() }
    }

    private var fade: Animation { .easeOut(duration: reduceMotion ? 0.15 : 0.2) }

    // MARK: Actions

    /// 收起: the video plays on in the bar above the tabs.
    private func close() {
        hideTask?.cancel()
        PlayerPresenter.shared.collapse()
    }

    /// "…" upright: full screen turns the phone sideways; held sideways with
    /// rotation locked, the way it already faces.
    private var uprightFullScreen: FullScreenItem {
        FullScreenItem(isOn: false, isOffered: turns) {
            rotate(to: UIDevice.current.orientation == .landscapeRight ? .landscapeLeft : .landscapeRight)
        }
    }

    /// A phone-sized screen, where turning to full screen means something.
    private var turns: Bool {
        UIDevice.current.userInterfaceIdiom != .pad && !(widthClass == .regular && heightClass == .regular)
    }

    /// Locks the screen to `mask` first, so the request is allowed even
    /// with the phone held the other way or rotation locked, then asks for
    /// the turn. When the system refuses, rotation goes back to the phone.
    private func rotate(to mask: UIInterfaceOrientationMask) {
        guard controlSurfaceActive, PlayerPresenter.shared.controller === controller,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) })
        else { return }
        let request = UUID()
        rotationRequest = request
        lockedLandscape = mask.contains(.landscapeLeft) || mask.contains(.landscapeRight)
        OrientationLock.set(mask)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            Logger.player.error("Turning the player failed: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in
                guard rotationRequest == request, PlayerPresenter.shared.controller === controller else { return }
                rotationRequest = nil
                lockedLandscape = nil
                PlayerPage.releaseLock()
            }
        }
    }

    /// Hands rotation back once the screen faces the way it was asked to
    /// and the phone agrees (or lies flat): turning the phone then works
    /// both ways again.
    private func releaseLockIfSettled(landscape: Bool) {
        guard controlSurfaceActive, PlayerPresenter.shared.controller === controller,
              let locked = lockedLandscape, locked == landscape else { return }
        let device = UIDevice.current.orientation
        let agrees = device.isLandscape ? landscape : (device.isPortrait ? !landscape : true)
        guard agrees else { return }
        rotationRequest = nil
        lockedLandscape = nil
        Self.releaseLock()
    }

    private static func releaseLock() {
        // Closing the player turns it upright and locks portrait; leave that alone.
        guard PlayerPresenter.shared.controller != nil else { return }
        OrientationLock.set(.allButUpsideDown)
    }
}

extension Logger {
    static let player = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Moongate", category: "player")
}

// MARK: - Around the picture

/// Behind the upright player, as Music's behind Now Playing: the
/// picture's colours flowing slowly and swelling with the sound
/// (`AmbientBackdrop`); the cover's colours until the first frame. Plain
/// black sideways, where the picture fills the screen.
private struct Backdrop: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let controller: PlayerController
    let landscape: Bool

    var body: some View {
        Color.black
            .overlay {
                // An overlay, so the background never sizes the page.
                if !landscape {
                    AmbientBackdrop(ambience: controller.ambience, isPlaying: controller.isPlaying)
                }
            }
            .clipped()
            .ignoresSafeArea()
            .task(id: controller.item.id) {
                // Loaded, not only looked up: a cover not cached any more left the page black.
                let item = controller.item
                if let cover = await model.covers.image(for: item, width: 640) {
                    await controller.ambience.useCover(cover)
                }
            }
            .task(id: !landscape && scenePhase == .active) {
                guard !landscape, scenePhase == .active else { return }
                while !Task.isCancelled {
                    await controller.ambience.sample()
                    try? await Task.sleep(for: .seconds(2.5))
                }
            }
    }
}

/// The cover in the picture's place until the first frame, instead of a
/// black box. Only a cover already on the phone; no placeholder.
private struct PosterFrame: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem
    let rect: CGRect
    let landscape: Bool

    var body: some View {
        if let image = model.covers.cached(item, width: 1280) ?? model.covers.cached(item, width: 640) {
            Color.clear
                .aspectRatio(landscape ? Theme.cardAspect : rect.width / max(rect.height, 1), contentMode: .fit)
                .overlay {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
                .clipped()
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
                .transition(.opacity)
        }
    }
}

/// One plain sentence and one way out, over a dimmed picture.
private struct FailureMessage: View {
    let failure: PlaybackFailure
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                Text(failure.text)
                    .font(.callout.weight(.medium))
                if let hint = failure.hint {
                    Text(hint)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            if failure.canRetry {
                Button("重试", action: retry)
                    .buttonStyle(.glass)
            }
        }
    }
}

private struct Spinner: View {
    var body: some View {
        ProgressView()
            .controlSize(.large)
            .tint(.white)
            .accessibilityLabel("正在加载")
    }
}

private struct SkipFlash: Equatable {
    let forward: Bool
    let id = UUID()
}

private struct SkipFlashView: View {
    let flash: SkipFlash

    var body: some View {
        Image(systemName: flash.forward ? "goforward.10" : "gobackward.10")
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 72, height: 72)
            .glassEffect(.clear, in: .circle)
            .transition(.scale(scale: 0.8).combined(with: .opacity))
            .accessibilityHidden(true)
    }
}

// MARK: - Picture and subtitles

/// Where the picture lands inside its area. Filled, it runs past the edges;
/// the caller keeps the part that shows.
private enum PictureGeometry {
    static func aspect(picture: CGSize, fallback: VideoTrackInfo?) -> CGFloat? {
        if picture.width > 0, picture.height > 0 { return picture.width / picture.height }
        if let v = fallback, v.width > 0, v.height > 0 { return CGFloat(v.width) / CGFloat(v.height) }
        return nil
    }

    /// How wide the subtitles may run. Over a wide picture, nine tenths of
    /// it. Over an upright one they may reach past its sides onto the dark
    /// on either side, as wide as a 16:9 picture of the same height would
    /// be: inside a narrow picture they broke into five lines.
    static func subtitleWidth(shown: CGRect, bounds: CGRect, insets: EdgeInsets) -> CGFloat {
        let room = bounds.width - insets.leading - insets.trailing - 16
        let wideBox = max(shown.width, min(bounds.width, shown.height * 16 / 9))
        return max(0, min(wideBox * 0.92, room))
    }

    /// The picture height the subtitles' size is taken from: an upright
    /// picture counts as the 16:9 picture as wide as the stage would show,
    /// so its lines are the size a wide video's are, not giant.
    static func subtitleReferenceHeight(shown: CGRect, bounds: CGRect) -> CGFloat {
        min(shown.height, max(shown.width, bounds.width) * 9 / 16)
    }

    static func rect(picture: CGSize, fallback: VideoTrackInfo?, in area: CGSize, fills: Bool) -> CGRect {
        var size = picture
        if size.width <= 0 || size.height <= 0, let v = fallback, v.width > 0, v.height > 0 {
            size = CGSize(width: v.width, height: v.height)
        }
        guard size.width > 0, size.height > 0, area.width > 0, area.height > 0 else { return CGRect(origin: .zero, size: area) }
        let fit = min(area.width / size.width, area.height / size.height)
        let scale = fills ? max(area.width / size.width, area.height / size.height) : fit
        let shown = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (area.width - shown.width) / 2, y: (area.height - shown.height) / 2, width: shown.width, height: shown.height)
    }
}

/// An AVPlayerLayer in a view, handed to the controller for Picture in Picture.
private struct VideoSurface: UIViewRepresentable {
    let controller: PlayerController
    let fills: Bool

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        // Clear: the stage's black, or the ambient glow, shows in the bars.
        view.backgroundColor = .clear
        // Only a picture: touches go to the controls and gestures above it.
        view.isUserInteractionEnabled = false
        view.playerLayer.player = controller.player
        controller.attach(view.playerLayer)
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== controller.player { view.playerLayer.player = controller.player }
        view.playerLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
    }

    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// The current lines over the visible picture, sized from its height like
/// the Mac draws them but never below what a phone can read, their last
/// line resting on `bottom`. The translation sits above the original, as
/// on the Mac.
private struct SubtitleLayer: View {
    let lines: [ShownLine]
    let area: CGRect
    /// The picture height the type size follows (see PictureGeometry).
    let referenceHeight: CGFloat
    let bottom: CGFloat
    let maxWidth: CGFloat
    let scale: Double
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let height = Double(referenceHeight)
        let span = max(0, bottom - area.minY)
        // Increase Contrast thickens the outline and drops the fade, as on the Mac.
        let increased = contrast == .increased
        VStack(spacing: 4 * scale) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let size = Self.fontSize(line.role, pictureHeight: height) * scale
                OutlinedText(
                    text: line.text,
                    language: line.language,
                    size: size,
                    // The Mac's outline is 1/13 of the main size.
                    outline: max(1, size / 13) * (increased ? 1.6 : 1),
                    opacity: increased ? 1 : (line.role == .main ? 0.96 : 0.8)
                )
            }
        }
        .frame(maxWidth: max(0, maxWidth))
        .frame(width: max(area.width, maxWidth), height: span, alignment: .bottom)
        .position(x: area.midX, y: area.minY + span / 2)
        .animation(.easeOut(duration: 0.2), value: bottom)
        .allowsHitTesting(false)
    }

    /// 16 pt for the main line and 13 pt for the second at the least: an
    /// upright 16:9 picture is only ~220 pt tall.
    static func fontSize(_ role: SubtitleLine.Role, pictureHeight: Double) -> Double {
        max(SubtitleLine.fontSize(role: role, pictureHeight: pictureHeight), role == .main ? 16 : 13)
    }
}

/// Copies of the glyphs around a circle make the outline, faded as one layer
/// so overlaps do not darken.
private struct OutlinedText: View {
    let text: String
    let language: Locale.Language?
    let size: Double
    let outline: Double
    let opacity: Double

    var body: some View {
        let label = Text(text)
            .typesettingLanguage(language ?? Locale.Language(identifier: "und"), isEnabled: language != nil)
            .font(.system(size: size, weight: .medium))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        ZStack {
            ZStack {
                ForEach(0..<8, id: \.self) { i in
                    let angle = Double(i) / 8 * 2 * .pi
                    label.foregroundStyle(.black).offset(x: cos(angle) * outline, y: sin(angle) * outline)
                }
            }
            .compositingGroup()
            label.foregroundStyle(.white)
        }
        .opacity(opacity)
    }
}

/// Upright, the picture is a card, as Music's artwork: a little in from the
/// sides, its corners rounded, a touch smaller while paused, and back to
/// full size with a small bounce when it plays. Sideways it fills the
/// screen as before.
private struct UprightCard: ViewModifier {
    let isOn: Bool
    let isPlaying: Bool
    let reduceMotion: Bool

    static let margin: CGFloat = 10
    static let cornerRadius: CGFloat = 14
    /// Fraction of the playing size while paused.
    static let pausedScale: CGFloat = 0.9

    // Keep the same video layer through a turn. A zero-radius clip still
    // cuts off the part of the sideways picture outside the safe area.
    func body(content: Content) -> some View {
        content
            .mask {
                RoundedRectangle(cornerRadius: isOn ? Self.cornerRadius : 0, style: .continuous)
                    .ignoresSafeArea(edges: isOn ? [] : .all)
            }
            .scaleEffect(isOn && !isPlaying && !reduceMotion ? Self.pausedScale : 1)
            .animation(motion, value: isPlaying)
            .padding(.horizontal, isOn ? Self.margin : 0)
    }

    private var motion: Animation? {
        guard isOn, !reduceMotion else { return nil }
        return isPlaying
            ? .spring(response: 0.42, dampingFraction: 0.62)
            : .spring(response: 0.38, dampingFraction: 0.9)
    }
}
