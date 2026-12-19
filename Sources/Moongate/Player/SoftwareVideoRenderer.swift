import AVFoundation
import CoreMedia
import Foundation
import MoongateCore
import QuartzCore

/// AV1 software playback (TV4, plan A of the AV1 trial): AVPlayer keeps the
/// sound, the clock, the controls, resume and subtitles; this draws the AV1
/// picture that AVFoundation cannot decode on this Mac.
///
/// - The picture goes to an AVSampleBufferDisplayLayer whose control timebase
///   is derived from the player item's timebase, so it follows play, pause,
///   rate changes and seeks without being told (a derived timebase's time is
///   a function of its source's time).
/// - A decode thread reads compressed samples (AVAssetReader passthrough),
///   decodes them with dav1d, and enqueues at most `maximumLead` seconds (and
///   at most `memoryBudget` bytes) ahead of the clock. Frames that end before
///   the clock are dropped before conversion.
/// - A seek (AVPlayerItem.timeJumpedNotification) flushes the layer and the
///   decoder and restarts reading at the keyframe at or before the new time;
///   frames before the target are decoded but not shown.
/// - It watches its own speed (`Configuration` fallback rule) and says once,
///   through `onCannotKeepUp`, when this Mac cannot play the file in real time.
///
/// The layer must be placed by the caller (see `layout(in:)`), under the
/// subtitle overlay.
final class SoftwareVideoRenderer: @unchecked Sendable {
    struct Configuration {
        /// Media seconds queued ahead of the clock.
        var maximumLead: Double = 0.5
        /// Bytes of decoded frames queued ahead of the clock; caps the lead at 4K.
        var memoryBudget: Int = 200 << 20
        var decoder = Dav1dDecoder.Configuration()
        /// Skip ahead to a later keyframe when the picture is this far behind.
        var catchUpThreshold: Double = 1.0
        /// While playing, a time jump that lands at most this far before the
        /// oldest queued frame needs no restart. AVPlayer steps its clock back
        /// 30–60 ms whenever it (re)starts the sound: on play, on a rate
        /// change, and once more ~20 ms after a seek during playback.
        var backstepTolerance: Double = 0.15

        /// When to give up on real-time playback (see KeepUpWatchdog).
        var keepUp = KeepUpWatchdog.Rule()
        /// Falling behind, show a late frame at least this often (seconds)
        /// instead of none at all, so the picture keeps moving.
        var lateFrameInterval: Double = 0.25
        /// Decode errors in a row (no good picture in between) before the
        /// renderer gives up. Each one skips to the next keyframe first.
        var maximumDecodeRecoveries = 3
        init() {}
    }

    /// A GPU reset can happen *during* a back-pressure wait. Flush once,
    /// then use the same fallback as decoder failure if no picture gets
    /// through. The two waits together fit inside the player's seek hold.
    struct DisplayRecovery {
        enum Action { case wait, flush, fail }
        private var blockedSince: TimeInterval?
        private var flushedAt: TimeInterval?

        mutating func action(needsFlush: Bool, waitingForPicture: Bool, now: TimeInterval) -> Action {
            guard needsFlush || waitingForPicture else {
                // Full queues, future frames and a paused clock are not stalls.
                self = DisplayRecovery()
                return .wait
            }
            if let flushedAt { return now - flushedAt >= 1 ? .fail : .wait }
            let start = blockedSince ?? now
            blockedSince = start
            guard needsFlush || now - start >= 1 else { return .wait }
            flushedAt = now
            return .flush
        }
    }

    /// `enqueue` has no result. Do not count a submission as queued while
    /// the renderer already reports failure or requires a flush.
    struct EnqueueAdmission {
        enum Action: Equatable { case queued, noLongerCurrent, flushAndRetry, fail }
        private var retried = false

        mutating func action(current: Bool, rendererFailed: Bool, requiresFlush: Bool) -> Action {
            guard current else { return .noLongerCurrent }
            if rendererFailed || requiresFlush {
                guard !retried else { return .fail }
                retried = true
                return .flushAndRetry
            }
            retried = false
            return .queued
        }
    }

    /// Why the picture stopped for good. The app falls
    /// back to conversion (or reloads the file if it was replaced).
    enum Failure: Equatable, CustomStringConvertible {
        /// libdav1d is missing, too old, or refused to open.
        case decoderUnavailable(String)
        /// The file could not be read (moved, replaced, or damaged).
        case reader(String)
        /// Decoding failed again and again.
        case decode(String)
        /// A picture the converter does not handle (4:4:4, 12-bit, …).
        case unsupportedPicture(String)
        case displayStalled

        var description: String {
            switch self {
            case .decoderUnavailable(let why): return "decoder unavailable: \(why)"
            case .reader(let why): return "cannot read the file: \(why)"
            case .decode(let why): return "decoding keeps failing: \(why)"
            case .displayStalled: return "the display did not recover after flushing"
            case .unsupportedPicture(let why): return "unsupported picture: \(why)"
            }
        }
    }

    let displayLayer = AVSampleBufferDisplayLayer()
    /// Holds `displayLayer` and clips it. Deliberately not geometry-flipped:
    /// the rotation is converted to y-up instead (VideoGeometry.layerOrientation),
    /// so nothing depends on how Core Animation flips a video layer's contents.
    let containerLayer = CALayer()
    let info: VideoTrackInfo
    let geometry: VideoGeometry
    private(set) var timebase: CMTimebase?
    /// Called once, on the decode thread, when this Mac cannot hold 1×. The
    /// app then falls back to conversion (the renderer keeps going meanwhile).
    var onCannotKeepUp: ((GiveUpReason) -> Void)?
    /// Called once, on the decode thread, when the picture cannot continue
    /// at all (see `Failure`). Nothing more is decoded afterwards.
    var onFailure: ((Failure) -> Void)?
    /// An apparently accepted sample enters the layer's queue after a restart,
    /// or the tracked queue already covers a jump (the target twice). This is
    /// queue evidence, not confirmation that the compositor drew the frame.
    /// On the decode thread.
    var onPictureCurrent: ((_ start: CMTime, _ end: CMTime) -> Void)?

    private let asset: AVAsset
    private let item: AVPlayerItem
    private let configuration: Configuration
    private var renderer: AVSampleBufferVideoRenderer { displayLayer.sampleBufferRenderer }

    // Guarded by `condition`: the decode thread's orders.
    private let condition = NSCondition()
    private var running = false
    /// Bumped by every jump notice; the decode thread compares it with the
    /// one it last acted on.
    private var generation = 0
    private var restartTime = CMTime.zero
    private var thread: Thread?
    private var started = false
    private var observers: [NSObjectProtocol] = []

    init(asset: AVAsset, item: AVPlayerItem, info: VideoTrackInfo, configuration: Configuration = Configuration()) {
        self.asset = asset
        self.item = item
        self.info = info
        self.configuration = configuration
        geometry = VideoGeometry(naturalSize: info.naturalSize, preferredTransform: info.preferredTransform)
        containerLayer.masksToBounds = true
        // Covers whatever AVPlayerView draws for an item without a picture.
        containerLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        containerLayer.addSublayer(displayLayer)
        displayLayer.videoGravity = .resize
        let containerTags = ColorTags.resolve(
            signalled: SignalledColor(primaries: 2, transfer: 2, matrix: 2, fullRange: false, chromaPosition: 0),
            container: info.formatDescription, width: Int(info.naturalSize.width),
            height: Int(info.naturalSize.height), contentLight: nil, mastering: nil)
        // `wantsExtendedDynamicRangeContent` is deprecated on macOS 26;
        // preferredDynamicRange replaces it. Set again when the bitstream's
        // own tags are known (they win over the container's).
        displayLayer.preferredDynamicRange = containerTags.isHDR ? .high : .standard
    }

    deinit { stop() }

    /// Starts following the item. Call once the item is ready to play (its
    /// timebase exists). Returns false if there is no timebase yet. The
    /// decode thread keeps the renderer alive: the owner must call `stop()`.
    @discardableResult
    func start() -> Bool {
        // Single use: after stop() make a new renderer.
        guard !started, let source = item.timebase else { return false }
        started = true
        var derived: CMTimebase?
        guard CMTimebaseCreateWithSourceTimebase(allocator: kCFAllocatorDefault, sourceTimebase: source,
                                                 timebaseOut: &derived) == noErr, let derived else { return false }
        // Child time = source time: rate 1 relative to the source, same anchor.
        CMTimebaseSetRateAndAnchorTime(derived, rate: 1, anchorTime: .zero, immediateSourceTime: .zero)
        timebase = derived
        displayLayer.controlTimebase = derived

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVPlayerItem.timeJumpedNotification, object: item, queue: nil) { [weak self] _ in
                self?.timeJumped()
            })
        // Play, pause and rate changes: wake the decode thread so it paces by
        // the new rate at once instead of at its next poll.
        observers.append(center.addObserver(
            forName: NSNotification.Name(kCMTimebaseNotification_EffectiveRateChanged as String),
            object: derived, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.condition.lock(); self.condition.broadcast(); self.condition.unlock()
            })
        condition.lock()
        running = true
        restartTime = CMTimebaseGetTime(derived)
        generation += 1
        condition.unlock()
        let thread = Thread { [weak self] in self?.decodeLoop() }
        thread.name = "SoftwareVideoRenderer.decode"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
        return true
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        condition.lock()
        running = false
        condition.broadcast()
        condition.unlock()
        thread = nil
    }

    /// Places the picture in `bounds` (the player view's overlay bounds), as
    /// AVPlayerLayer with `.resizeAspect` would. Main thread.
    func layout(in bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.frame = bounds
        let layout = geometry.layerLayout(in: containerLayer.bounds)
        displayLayer.bounds = layout.bounds
        displayLayer.position = layout.position
        displayLayer.setAffineTransform(layout.transform)
        CATransaction.commit()
    }

    // MARK: Seeking

    /// The item's clock moved discontinuously (any thread).
    private func timeJumped() {
        guard let timebase else { return }
        let time = CMTimebaseGetTime(timebase)
        condition.lock()
        restartTime = time
        generation += 1
        condition.broadcast()
        condition.unlock()
    }

    // MARK: Decode thread

    private func decodeLoop() {
        guard let timebase else { return }
        let decoder: Dav1dDecoder
        do { decoder = try Dav1dDecoder(configuration.decoder) } catch {
            onFailure?(.decoderUnavailable("\(error)"))
            return
        }
        let frameDuration = info.frameDuration.seconds
        // Fatal: nothing more is decoded; the thread waits for stop().
        var failed = false
        // Decode errors since the last good picture.
        var decodeFailures = 0
        var converter: FrameConverter?
        var maxAhead = 2
        var source: CompressedVideoSource?
        var currentGeneration = -1
        var dropBefore = CMTime.zero
        var tags: ColorTags?
        // Since the last restart: a frame was enqueued; one was enqueued on time.
        var shownSinceRestart = false
        var onTimeSinceRestart = false
        var lastCatchUp: UInt64 = 0
        // The frames the layer still holds: enqueued and not yet past the clock.
        var ahead: [(start: CMTime, end: CMTime)] = []
        // A decoded picture that was waiting for its turn when a jump notice
        // arrived that needed no restart.
        var held: DecodedPicture?
        // End of the last picture decoded since the restart.
        var decodedThrough = CMTime.invalid
        // The track ended; `ahead` is no longer kept current.
        var idleAtEnd = false
        // The newest picture dropped as lying before the target, while
        // nothing has been shown since the restart: what a seek to the very
        // end of the track shows.
        var lastPreroll: (picture: DecodedPicture, duration: CMTime)?
        var enqueueAdmission = EnqueueAdmission()

        var watchdog = KeepUpWatchdog(rule: configuration.keepUp, frameDuration: frameDuration)
        /// Counts decode work towards the fallback rule.
        func account(media: Double, busy: Double) {
            if let giveUp = watchdog.work(media: media, busy: busy)?.giveUp { onCannotKeepUp?(giveUp) }
        }
        /// A frame that was due at steady 1× (or slower) playback. After a
        /// seek the first frames are late by design, and above 1× drops are
        /// acceptable, so neither counts.
        func due(late: Bool, rate: Double) {
            guard onTimeSinceRestart, rate > 0, rate <= 1.01 else { return }
            watchdog.frameDue(late: late)
        }
        // When a frame last went to the layer.
        var lastEnqueue: UInt64 = 0

        func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        func seconds(since t: UInt64) -> Double { Double(now() - t) / 1e9 }
        func fail(_ failure: Failure) {
            guard !failed else { return }
            failed = true
            source?.cancel()
            source = nil
            held = nil
            onFailure?(failure)
        }
        func generationIsCurrent() -> Bool {
            condition.lock()
            defer { condition.unlock() }
            return running && generation == currentGeneration
        }

        func offer(_ sample: CMSampleBuffer) -> EnqueueAdmission.Action {
            guard generationIsCurrent() else { return .noLongerCurrent }
            renderer.enqueue(sample)
            return enqueueAdmission.action(
                current: generationIsCurrent(), rendererFailed: renderer.status == .failed,
                requiresFlush: renderer.requiresFlushToResumeDecoding
            )
        }

        func clearQueuedFrames() {
            // Do not flush while holding the condition lock.
            renderer.flush()
            ahead.removeAll()
        }

        func restart(at target: CMTime, from key: CMTime) {
            // Keeps the image on screen until the new one.
            clearQueuedFrames()
            enqueueAdmission = EnqueueAdmission()
            held = nil
            lastPreroll = nil
            idleAtEnd = false
            watchdog.forgetFramesDue()
            decoder.flush()
            source?.cancel()
            do {
                source = try AssetReaderVideoSource(asset: asset, info: info, start: key)
            } catch {
                source = nil
                fail(.reader("\(error)"))
            }
            dropBefore = target
            decodedThrough = .invalid
            shownSinceRestart = false
            onTimeSinceRestart = false
        }
        /// The pool and the colour tags for `picture`'s format.
        func prepare(_ picture: DecodedPicture) {
            if converter == nil {
                let bytes = picture.width * picture.height * 3 / 2 * (picture.bitsPerComponent > 8 ? 2 : 1)
                let byLead = Int((configuration.maximumLead / frameDuration).rounded(.up)) + 1
                maxAhead = max(2, min(byLead, configuration.memoryBudget / max(bytes, 1)))
                // The renderer keeps the shown frame and may hold one or two more.
                converter = FrameConverter(maximumBuffers: maxAhead + 3)
            }
            if tags == nil || picture.startsNewSequence {
                let resolved = ColorTags.resolve(
                    signalled: picture.signalledColor, container: info.formatDescription,
                    width: picture.width, height: picture.height,
                    contentLight: picture.contentLight.map { cl in
                        Data([UInt8(cl.maxCLL >> 8), UInt8(cl.maxCLL & 0xff), UInt8(cl.maxFALL >> 8), UInt8(cl.maxFALL & 0xff)])
                    },
                    mastering: picture.masteringDisplayST2086)
                if resolved != tags {
                    tags = resolved
                    let layer = displayLayer
                    DispatchQueue.main.async { layer.preferredDynamicRange = resolved.isHDR ? .high : .standard }
                }
            }
        }
        outer: while true {
            condition.lock()
            if !running { condition.unlock(); break }
            if failed {
                while running { condition.wait() }
                condition.unlock()
                break
            }
            if generation != currentGeneration {
                currentGeneration = generation
                let target = restartTime
                condition.unlock()
                let state = JumpPolicy.State(
                    queued: ahead.first.map { ($0.start, ahead.last!.end) },
                    shownSinceRestart: shownSinceRestart, idleAtEnd: idleAtEnd,
                    restartTarget: source == nil ? nil : dropBefore,
                    decodedThrough: decodedThrough.isValid ? decodedThrough : nil)
                let decision = JumpPolicy.decide(
                    target: target, playing: CMTimebaseGetEffectiveRate(timebase) != 0, state: state,
                    frameDuration: frameDuration, backstepTolerance: configuration.backstepTolerance)
                if decision != .restart {
                    if decision == .retarget { dropBefore = target } else { onPictureCurrent?(target, target) }
                    continue
                }
                // Without a sample table to ask, start reading at the target:
                // a passthrough reader begins at the sync sample at or before
                // its range by itself (measured), never from the file's start.
                let key = info.keyframe(atOrBefore: target) ?? target
                restart(at: target, from: key)
                continue
            }
            condition.unlock()

            // The renderer can fail (for instance when the GPU is reset);
            // flushing brings it back.
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
                ahead.removeAll()
            }

            // Decode the next picture.
            let busyStart = now()
            let wasHeld = held != nil
            let decoded: DecodedPicture?
            if let waiting = held {
                decoded = waiting
                held = nil
            } else {
                do {
                    decoded = try source.flatMap { try decoder.decodeNext(from: $0) }
                } catch let error as Dav1dDecoder.DecodeError {
                    // A damaged frame: everything up to the next keyframe
                    // depends on it. Skip there; the picture on screen stays
                    // until then. Give up when that keeps failing.
                    decodeFailures += 1
                    if !error.isDamagedData || decodeFailures > configuration.maximumDecodeRecoveries {
                        fail(.decode("\(error)"))
                    } else {
                        decoder.resynchronize()
                    }
                    continue
                } catch {
                    // The reader failed: the file is gone, replaced or damaged.
                    fail(.reader("\(error)"))
                    continue
                }
            }
            guard let picture = decoded else {
                // End of the track. After a seek to (or past) its end every
                // frame lay before the target: show the last one, as a
                // player does, instead of leaving the picture from before.
                if !shownSinceRestart, let last = lastPreroll {
                    prepare(last.picture)
                    var attempts = 0
                    while attempts < 25 {
                        attempts += 1
                        do {
                            if let sample = try converter!.makeSampleBuffer(last.picture, tags: tags!, duration: last.duration) {
                                switch offer(sample) {
                                case .queued:
                                    lastEnqueue = now()
                                    shownSinceRestart = true
                                    onTimeSinceRestart = true
                                    onPictureCurrent?(last.picture.presentationTime, last.picture.presentationTime + last.duration)
                                case .flushAndRetry:
                                    clearQueuedFrames()
                                case .noLongerCurrent:
                                    clearQueuedFrames()
                                    continue outer
                                case .fail:
                                    fail(.displayStalled)
                                    continue outer
                                }
                                if shownSinceRestart { break }
                            }
                        } catch {
                            fail(.unsupportedPicture("\(error)"))
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.002)    // the flushed frames are still being let go
                    }
                }
                lastPreroll = nil
                // Damage all the way to the end and nothing to show for
                // this position: say so, rather than keep an old picture.
                if !shownSinceRestart, decodeFailures > 0, !failed {
                    fail(.decode("no frame could be decoded before the end of the track"))
                    continue
                }
                // Wait for a seek or stop.
                idleAtEnd = true
                condition.lock()
                while running && generation == currentGeneration { condition.wait() }
                condition.unlock()
                continue
            }
            decodeFailures = 0
            let pts = picture.presentationTime
            // A sample without a duration lasts one frame.
            let duration = picture.duration > .zero ? picture.duration : info.frameDuration
            let end = pts + duration
            decodedThrough = end
            // A held picture was counted when it was decoded.
            let busy = wasHeld ? 0 : seconds(since: busyStart)
            let media = wasHeld ? 0 : duration.seconds
            if !wasHeld { account(media: media, busy: busy) }

            if end <= dropBefore {
                if !shownSinceRestart { lastPreroll = (picture, duration) }
                continue
            }
            lastPreroll = nil
            prepare(picture)

            // Too late already? Skip conversion. The first frame after a seek
            // is always shown, so the picture changes at once.
            var clock = CMTimebaseGetTime(timebase)
            var rate = CMTimebaseGetEffectiveRate(timebase)
            // Falling behind for long, a late frame still goes up every
            // `lateFrameInterval`, so the picture is slow rather than frozen.
            func isLate() -> Bool {
                rate > 0 && end <= clock && shownSinceRestart
                    && seconds(since: lastEnqueue) < configuration.lateFrameInterval
            }
            if isLate() {
                due(late: true, rate: rate)
                // Far behind with a keyframe closer to the clock: jump to it.
                if (clock - pts).seconds > configuration.catchUpThreshold, seconds(since: lastCatchUp) > 0.5,
                   let key = info.keyframe(atOrBefore: clock), key > end {
                    lastCatchUp = now()
                    restart(at: clock, from: key)
                    shownSinceRestart = true    // something from before is on screen; keep dropping late frames
                }
                continue
            }

            // Pace: wait until the frame is within the lead and there is room.
            var recovery = DisplayRecovery()
            func recover(_ action: DisplayRecovery.Action) {
                // Never flush or invoke the client's fallback under the lock.
                if action == .flush {
                    renderer.flush()
                    ahead.removeAll()
                } else if action == .fail {
                    fail(.displayStalled)
                }
            }
            while true {
                condition.lock()
                if !running || generation != currentGeneration {
                    condition.unlock()
                    held = picture      // the jump may need no restart; restart() discards it
                    continue outer
                }
                clock = CMTimebaseGetTime(timebase)
                rate = CMTimebaseGetEffectiveRate(timebase)
                ahead.removeAll { $0.end <= clock }
                let lead = (pts - clock).seconds
                let needsFlush = renderer.status == .failed || renderer.requiresFlushToResumeDecoding
                let inRange = lead <= configuration.maximumLead && ahead.count < maxAhead
                if inRange, !needsFlush, renderer.isReadyForMoreMediaData {
                    condition.unlock()
                    break
                }
                let action = recovery.action(
                    needsFlush: needsFlush,
                    waitingForPicture: inRange && ahead.isEmpty && (rate > 0 || !shownSinceRestart),
                    now: ProcessInfo.processInfo.systemUptime)
                if action != .wait {
                    condition.unlock()
                    recover(action)
                    if failed { continue outer }
                    continue
                }
                // Playing: until the frame comes within the lead, or a short
                // poll for room in the renderer. Paused: until something
                // changes (a rate change or a jump wakes the thread), with a
                // slow poll as a safety net.
                let wait = rate > 0 ? min(max((lead - configuration.maximumLead) / rate, 0.002), 0.05) : 0.25
                _ = condition.wait(until: Date(timeIntervalSinceNow: wait))
                condition.unlock()
            }
            if isLate() {
                due(late: true, rate: rate)
                continue
            }

            // Convert and enqueue.
            var sample: CMSampleBuffer?
            do {
                while true {
                    sample = try converter!.makeSampleBuffer(picture, tags: tags!, duration: duration)
                    if sample != nil { break }
                    // The layer can also stop returning buffers to the pool.
                    let action = recovery.action(
                        needsFlush: renderer.status == .failed || renderer.requiresFlushToResumeDecoding,
                        waitingForPicture: CMTimebaseGetEffectiveRate(timebase) > 0 || !shownSinceRestart,
                        now: ProcessInfo.processInfo.systemUptime)
                    recover(action)
                    if failed { continue outer }
                    condition.lock()
                    let changed = !running || generation != currentGeneration
                    if !changed { _ = condition.wait(until: Date(timeIntervalSinceNow: 0.002)) }
                    condition.unlock()
                    if changed { held = picture; continue outer }
                }
            } catch {
                // Every later picture would fail the same way.
                fail(.unsupportedPicture("\(error)"))
                continue
            }
            let copy = converter!.lastCopyDuration
            switch offer(sample!) {
            case .queued:
                break
            case .flushAndRetry, .noLongerCurrent:
                clearQueuedFrames()
                held = picture
                continue outer
            case .fail:
                fail(.displayStalled)
                continue outer
            }
            lastEnqueue = now()
            ahead.append((pts, end))
            clock = CMTimebaseGetTime(timebase)
            let lead = (pts - clock).seconds
            if !shownSinceRestart { onPictureCurrent?(pts, end) }
            if !onTimeSinceRestart, lead >= 0 || rate == 0 { onTimeSinceRestart = true }
            shownSinceRestart = true
            due(late: lead < 0, rate: rate)
            account(media: 0, busy: copy)
        }
        source?.cancel()
    }
}
