import Foundation

/// The 2K/4K playback conversion of one run while it runs behind the subtitle steps.
///
/// A 4K AV1 download can take half an hour to convert to H.265, and recognising,
/// translating and annotating the subtitles never read the picture. So the conversion
/// starts right after the download and runs beside them; only the steps that read the
/// picture (on-screen text, the burn) and every end of the run wait for it.
///
/// The handle is all the background task writes, apart from the item's
/// `backgroundConversionProgress` (and, once it succeeded, `conversionOutput`; when it
/// failed, the same `isConversionPending` and note a conversion in front leaves). The
/// item's files, its downloaded video and everything the item shows stay with the main
/// chain: it takes a finished conversion at its next step (`applyFinishedPlaybackConversion`)
/// and waits for an unfinished one where it has to (`joinPlaybackConversion`). Missing a
/// step therefore only ever leaves the original file in place, never a file that is gone.
@MainActor
final class BackgroundPlaybackConversion {
    enum Outcome: Equatable {
        case running
        case converted(URL)
        /// It failed; the original stays, like a failed conversion in front.
        case failed
        /// Cancelled, or its run was replaced; the conversion stays pending.
        case cancelled
    }

    let generation: Int
    /// The downloaded video being converted.
    let original: URL
    /// Live owner identity pairs with generation when projecting a task row.
    let ownerControl: TaskControlToken
    /// A linked child of the run's token: the run's pause and cancel reach it, and it
    /// can be paused and cancelled on its own.
    let control: TaskControlToken
    let startedAt: Date
    var task: Task<Void, Never>?
    var outcome: Outcome = .running
    /// The latest fraction the converter reported.
    var fraction: Double = 0
    /// The fraction last written to the item (updates go out per whole percent).
    var reportedFraction: Double = -1
    /// The main chain waits for it, and the item shows the conversion in front.
    var isForeground = false
    /// The main chain took the outcome.
    var isApplied = false
    /// The task was resumed just before the conversion started and is still taking its
    /// download slot back: the slot that comes back is the conversion's.
    var takesResumedSlot = false
    /// Presentation observes the existing reservation after the parked map is
    /// consumed and before the async acquire returns.
    var isReacquiringSlot = false

    var isRunning: Bool { outcome == .running }

    init(generation: Int, original: URL, ownerControl: TaskControlToken, control: TaskControlToken, startedAt: Date) {
        self.generation = generation
        self.original = original
        self.ownerControl = ownerControl
        self.control = control
        self.startedAt = startedAt
    }
}

extension PipelineRunner {

    // MARK: Which runs convert in the background

    /// Cloud recognition uploads the video file itself (the converted MP4, not an MKV it
    /// may not take), so a run that can call it converts first, as before. The output
    /// format a person chose (`transcodeExistingVideoIfNeeded`) always converts first:
    /// its failure fails the task, which must not come after a paid translation.
    func convertsPlaybackInBackground(_ context: RunContext) -> Bool {
        context.asr.cloud == nil
    }

    /// This run's background conversion, if it started one.
    func backgroundConversion(for context: RunContext) -> BackgroundPlaybackConversion? {
        guard let handle = backgroundConversions[context.id], handle.generation == context.generation else {
            return nil
        }
        return handle
    }

    private func currentPlaybackConversion(for item: QueueItem) -> BackgroundPlaybackConversion? {
        guard isRunActive(id: item.id, generation: item.generation, control: item.control),
              let handle = backgroundConversions[item.id],
              handle.generation == item.generation, handle.ownerControl === item.control,
              handle.isRunning, !handle.control.isCancelled else { return nil }
        return handle
    }

    /// The task badge counts only an independent child that owns its slot
    /// and is allowed to advance. Its retained fraction says neither.
    public func independentPlaybackConversionIsWorking(for item: QueueItem) -> Bool {
        guard let handle = currentPlaybackConversion(for: item), !handle.isForeground,
              conversionHolding[item.id]?.generation == item.generation else { return false }
        return !handle.control.isPaused
    }

    /// The main chain is awaiting this exact conversion. A reserved slot
    /// still being taken back is waiting, not a running conversion.
    public func joinedPlaybackConversionIsWaitingForSlot(for item: QueueItem) -> Bool {
        guard !item.isPaused, let handle = currentPlaybackConversion(for: item), handle.isForeground,
              handle.control.isPaused,
              conversionHolding[item.id]?.generation != item.generation else { return false }
        return conversionResumePool[item.id]?.generation == item.generation
            || handle.isReacquiringSlot || handle.takesResumedSlot
    }

    /// Acquiring a child slot need not change a progress amount. Refresh the
    /// live observer without changing an item or recording a durable job.
    func publishWorkingConversionForTaskBadge(id: UUID) {
        guard let current = item(id), let handle = currentPlaybackConversion(for: current),
              conversionHolding[id]?.generation == current.generation, !handle.control.isPaused,
              handle.isForeground || current.isWaitingForStageSlot else { return }
        onChange?(items)
    }

    /// The run has a background conversion whose outcome the main chain has not taken yet.
    func hasUntakenPlaybackConversion(_ context: RunContext) -> Bool {
        guard let handle = backgroundConversion(for: context) else { return false }
        return !handle.isApplied
    }

    // MARK: Starting

    /// The decision of `convertForPlaybackIfNeeded`, but the conversion runs behind the
    /// next steps instead of in front of them. Called inside the download slot; the
    /// conversion takes that slot over, so as many conversions run at once as before.
    /// Only cancellation is thrown.
    func startPlaybackConversionIfNeeded(_ files: [URL], context: RunContext) async throws {
        let id = context.id
        let generation = context.generation
        let request = context.request
        guard PlaybackConversion.isAutomatic(outputFormat: request.outputFormat, formatID: request.formatID),
              let videoFile = files.first(where: { Self.videoExtensions.contains($0.pathExtension.lowercased()) }),
              // Converting replaces the file: never one this task did not download itself.
              Self.mayRemoveConversionSource(
                  videoFile, initialFiles: context.initialFiles, downloadedVideo: item(id)?.downloadedVideo
              ) else {
            return
        }
        let shape = await playbackShape(videoFile)
        guard PlaybackConversion.needsConversion(
            outputFormat: request.outputFormat, formatID: request.formatID,
            codec: shape.codec, width: shape.width, height: shape.height,
            hardwareDecodes: playbackHardwareDecodes
        ) else {
            if item(id)?.isConversionPending == true {
                update(id, generation: generation) { $0.isConversionPending = false }
            }
            return
        }
        guard ensureRunActive(context) else { throw MoongateError.cancelled }

        let settings = context.settings
        update(id, generation: generation) {
            $0.workPlan = Self.workPlan(
                for: request, mode: context.mode, settings: settings, convertsForPlayback: true
            )
            $0.isConversionPending = true
            $0.playbackConversionNote = nil
            $0.conversionOutput = nil
            $0.backgroundConversionProgress = 0
        }
        let handle = BackgroundPlaybackConversion(
            generation: generation,
            original: videoFile,
            ownerControl: context.control,
            control: context.control.makeLinkedChild(),
            startedAt: Date()
        )
        // The download slot goes with the conversion: the download step's own release
        // then has nothing left to release.
        if let holding = holdingPool[id], holding.generation == generation, holding.pool === downloadPool {
            holdingPool.removeValue(forKey: id)
            conversionHolding[id] = holding
        } else if let parked = resumePool[id], parked.generation == generation, parked.pool === downloadPool {
            // Paused between the download and here: the slot was given up already. The
            // conversion takes it back once the task resumes and the slot is free again.
            resumePool.removeValue(forKey: id)
            conversionResumePool[id] = parked
            handle.control.pause()
        } else if context.control.isPaused {
            // Resumed between the download and here, and still waiting for the slot it gave
            // up (another task holds it): the download step ends before the slot is back,
            // so the slot that comes back goes to the conversion (`handOverResumedSlot`).
            handle.takesResumedSlot = true
        }
        if softwarePlaybackActive { handle.control.setBackgroundPriority(true) }
        backgroundConversions[id] = handle
        handle.task = Task { [weak self] in
            await self?.runBackgroundConversion(handle, context: context)
        }
    }

    private func runBackgroundConversion(_ handle: BackgroundPlaybackConversion, context: RunContext) async {
        let id = context.id
        let generation = context.generation
        defer { finishConversionLane(handle, id: id) }
        let backend = mediaSettings(context.settings, outputFormat: .mp4H265).encodeBackend
        do {
            let converted = try await playbackConverter(
                handle.original, backend, context.request.preferHDR, handle.control
            ) { [weak self] fraction in
                Task { @MainActor in
                    self?.backgroundConversionProgressed(handle, context: context, fraction: fraction)
                }
            }
            // The child alone may have been cancelled (the run stops before a paid stage)
            // just as the converter finished: a finished file is still worth keeping.
            guard isRunActive(id: id, generation: generation, control: context.control) else {
                settleConversionCancelled(handle, context: context)
                return
            }
            handle.outcome = .converted(converted)
            handle.fraction = 1
            update(id, generation: generation) {
                $0.conversionOutput = converted
                if !handle.isForeground {
                    $0.backgroundConversionProgress = 1
                    self.refreshOverallProgress(&$0)
                }
            }
            if !handle.isForeground {
                recordPhaseDuration(.transcode, seconds: Date().timeIntervalSince(handle.startedAt))
            }
        } catch {
            guard isRunActive(id: id, generation: generation, control: context.control),
                  !handle.control.isCancelled,
                  !isCancellation(error) else {
                settleConversionCancelled(handle, context: context)
                return
            }
            // Exactly what a failed conversion in front leaves, and nothing else: the
            // step in front keeps its own progress and state.
            handle.outcome = .failed
            update(id, generation: generation) {
                $0.isConversionPending = false
                $0.playbackConversionNote = CoreL10n.t(L.Queue.playbackConversionKeptOriginal)
                $0.backgroundConversionProgress = nil
            }
        }
    }

    private func settleConversionCancelled(_ handle: BackgroundPlaybackConversion, context: RunContext) {
        handle.outcome = .cancelled
        update(context.id, generation: context.generation) { $0.backgroundConversionProgress = nil }
    }

    /// The conversion ended: its slot goes back, and a slot given up while paused is not
    /// taken back by anyone.
    private func finishConversionLane(_ handle: BackgroundPlaybackConversion, id: UUID) {
        if let holding = conversionHolding[id], holding.generation == handle.generation {
            conversionHolding.removeValue(forKey: id)
            holding.pool.release()
        }
        if conversionResumePool[id]?.generation == handle.generation {
            conversionResumePool.removeValue(forKey: id)
        }
    }

    private func backgroundConversionProgressed(
        _ handle: BackgroundPlaybackConversion,
        context: RunContext,
        fraction: Double
    ) {
        guard handle.isRunning,
              !handle.control.isCancelled,
              isRunActive(id: context.id, generation: context.generation, control: context.control),
              let fraction = QueueProgressEstimator.normalizedFraction(fraction) else { return }
        handle.fraction = fraction
        if handle.isForeground {
            // The task waits for it: the item shows the conversion, as a conversion in
            // front always did.
            update(context.id, generation: context.generation) {
                self.applyProgress(&$0, id: context.id, generation: context.generation, phase: .transcode, phaseProgress: fraction)
            }
            return
        }
        // Behind another step: every whole percent is enough, each change of the item is
        // seen by the library, the job record and the window.
        guard fraction - handle.reportedFraction >= 0.01 || (fraction >= 1 && handle.reportedFraction < 1) else {
            return
        }
        handle.reportedFraction = fraction
        update(context.id, generation: context.generation) {
            $0.backgroundConversionProgress = fraction
            self.refreshOverallProgress(&$0)
        }
    }

    // MARK: Progress

    /// Phases that run beside the item's current one, with their fractions.
    static func concurrentPhaseProgress(of item: QueueItem) -> [QueueProgressPhase: Double] {
        guard let fraction = item.backgroundConversionProgress, item.progressPhase != .transcode else { return [:] }
        return [.transcode: fraction]
    }

    /// The task's overall progress again, with the conversion that runs behind the
    /// current step. Never goes back.
    func refreshOverallProgress(_ item: inout QueueItem) {
        item.overallProgress = QueueProgressEstimator.taskOverallProgress(
            workPlan: item.workPlan,
            currentPhase: item.progressPhase,
            phaseProgress: item.progress,
            concurrentPhaseProgress: Self.concurrentPhaseProgress(of: item),
            previousOverallProgress: item.overallProgress
        )
    }

    /// A phase that ran without being the item's current phase still feeds the
    /// remaining-time estimates.
    func recordPhaseDuration(_ phase: QueueProgressPhase, seconds: Double) {
        var samples = phaseDurationSamples[phase] ?? []
        samples.append(max(0.1, seconds))
        if samples.count > 9 {
            samples.removeFirst(samples.count - 9)
        }
        phaseDurationSamples[phase] = samples
    }

    // MARK: Taking the outcome

    /// Takes a conversion that ended into the run's files, without waiting for one that
    /// still runs: exactly what a conversion in front did when it ended. The original
    /// goes only now, after the steps before this point stopped reading it.
    func applyFinishedPlaybackConversion(_ files: inout [URL], context: RunContext) {
        guard let handle = backgroundConversion(for: context), !handle.isApplied else { return }
        switch handle.outcome {
        case .running:
            return
        case .cancelled:
            handle.isApplied = true
        case .failed:
            handle.isApplied = true
            update(context.id, generation: context.generation) { $0.backgroundConversionProgress = nil }
        case .converted(let converted):
            handle.isApplied = true
            let original = handle.original
            if converted != original {
                try? FileManager.default.removeItem(at: original)
            }
            files = Self.replacing(original, with: converted, in: files)
            update(context.id, generation: context.generation) {
                $0.resultFiles = Self.replacing(original, with: converted, in: $0.resultFiles)
                if $0.downloadedVideo == original { $0.downloadedVideo = converted }
                $0.isConversionPending = false
                $0.conversionOutput = nil
                $0.backgroundConversionProgress = nil
            }
        }
    }

    nonisolated static func replacing(_ original: URL, with converted: URL, in files: [URL]) -> [URL] {
        var result = files.map { $0 == original ? converted : $0 }
        if !result.contains(converted) { result.append(converted) }
        return result
    }

    /// Waits for the conversion and takes its outcome. While it waits, the item shows
    /// the conversion in front, as it always did ("Converting", with its own progress
    /// and remaining time from when the conversion started). Returns false when the run
    /// was cancelled or replaced meanwhile.
    func joinPlaybackConversion(_ files: inout [URL], context: RunContext) async -> Bool {
        guard ensureRunActive(context) else { return false }
        guard let handle = backgroundConversion(for: context) else { return true }
        if handle.isRunning {
            let id = context.id
            let generation = context.generation
            handle.isForeground = true
            // Remaining time counts from the start of the conversion, not from now.
            progressPhaseStarts[id] = (generation, .transcode, handle.startedAt)
            update(id, generation: generation) {
                $0.stage = .downloading
                $0.clearProgress()
                $0.statusText = nil
                $0.isPostDownloadProcessing = true
                $0.postDownloadProcessingKind = .transcoding
                $0.backgroundConversionProgress = nil
                self.applyProgress(&$0, id: id, generation: generation, phase: .transcode, phaseProgress: handle.fraction)
            }
            await handle.task?.value
            guard ensureRunActive(context) else { return false }
            if case .converted = handle.outcome {
                completeProgressPhase(id, generation: generation, phase: .transcode)
            }
            update(id, generation: generation) {
                $0.clearProgress()
                $0.statusText = nil
                $0.isPostDownloadProcessing = false
                $0.postDownloadProcessingKind = nil
            }
        }
        guard ensureRunActive(context) else { return false }
        applyFinishedPlaybackConversion(&files, context: context)
        return true
    }

    /// The run stops before a paid stage and waits for Continue: the conversion stops
    /// too and stays pending (Continue converts again), so nothing keeps running behind
    /// a task that waits. A conversion that already finished is taken.
    func abandonPlaybackConversion(_ files: inout [URL], context: RunContext) async {
        guard let handle = backgroundConversion(for: context) else { return }
        if handle.isRunning {
            handle.control.cancel()
            handle.task?.cancel()
            // A conversion that waits to take its slot back after a resume stops waiting
            // too; parked on, it would take the task's next wake-up from the pool.
            downloadPool.wake(id: context.id)
            await handle.task?.value
        }
        guard runMatches(context) else { return }
        applyFinishedPlaybackConversion(&files, context: context)
    }

    /// The run ended. A conversion still running belongs to a run that was cancelled or
    /// replaced (every other end waited for it): it stops, and the run's own end waits
    /// until its process has. One that finished is taken, as a conversion in front would
    /// have been before the cancel.
    func endBackgroundConversion(_ context: RunContext) async {
        guard let handle = backgroundConversion(for: context) else { return }
        if handle.isRunning {
            handle.control.cancel()
            handle.task?.cancel()
            await handle.task?.value
        }
        if runMatches(context), !handle.isApplied, case .converted = handle.outcome {
            var files = item(context.id)?.resultFiles ?? []
            applyFinishedPlaybackConversion(&files, context: context)
        }
        if backgroundConversions[context.id] === handle {
            backgroundConversions.removeValue(forKey: context.id)
        }
        if conversionResumePool[context.id]?.generation == context.generation {
            conversionResumePool.removeValue(forKey: context.id)
        }
    }

    // MARK: Pause and resume

    /// Pausing the task: the conversion gives up its download slot too, and stays paused
    /// after the task resumes until it has a slot again.
    func pauseConversionLane(_ id: UUID, generation: Int) {
        guard let holding = conversionHolding[id], holding.generation == generation,
              let handle = backgroundConversions[id], handle.generation == generation, handle.isRunning else { return }
        conversionHolding.removeValue(forKey: id)
        holding.pool.release()
        conversionResumePool[id] = holding
        handle.control.pause()
    }

    /// Resuming the task: the steps in front go on at once; the conversion first takes
    /// its download slot back, then goes on.
    func resumeConversionLane(_ id: UUID, generation: Int) {
        guard let parked = conversionResumePool[id], parked.generation == generation,
              let handle = backgroundConversions[id], handle.generation == generation else { return }
        conversionResumePool.removeValue(forKey: id)
        guard handle.isRunning else { return }
        let control = handle.control
        handle.isReacquiringSlot = true
        Task { [weak self] in
            defer { handle.isReacquiringSlot = false }
            do {
                try await parked.pool.acquire(id: id, control: control, respectPause: false)
            } catch {
                return
            }
            guard let self, handle.isRunning, !control.isCancelled, self.backgroundConversions[id] === handle else {
                parked.pool.release()
                return
            }
            self.conversionHolding[id] = (generation, parked.pool)
            control.resume()
            self.publishWorkingConversionForTaskBadge(id: id)
        }
    }

    /// A resume took back the download slot the task gave up while paused, after the
    /// download step had already handed over to a background conversion: the slot is the
    /// conversion's, or goes back when the conversion ended meanwhile. False when the
    /// slot is the step in front's, as always.
    func handOverResumedSlot(_ id: UUID, generation: Int, pool: StageSlotPool) -> Bool {
        guard pool === downloadPool,
              let handle = backgroundConversions[id], handle.generation == generation,
              handle.takesResumedSlot else { return false }
        handle.takesResumedSlot = false
        if handle.isRunning, conversionHolding[id] == nil, conversionResumePool[id] == nil {
            conversionHolding[id] = (generation, pool)
        } else {
            pool.release()
        }
        return true
    }

    // MARK: Software playback

    /// The app draws a video itself (TV4) or stopped doing so. Meanwhile every
    /// background conversion, and one run in front, runs in the background band, so the picture keeps
    /// its frames; it is lowered, never paused, so a video watched to the end
    /// still gets its H.265 copy. A pause the person chose is left as it is.
    public func setSoftwarePlaybackActive(_ active: Bool) {
        guard softwarePlaybackActive != active else { return }
        softwarePlaybackActive = active
        for handle in backgroundConversions.values where handle.isRunning {
            handle.control.setBackgroundPriority(active)
        }
        for control in foregroundPlaybackConversions.values {
            control.setBackgroundPriority(active)
        }
    }

    // MARK: Resuming after a force quit

    /// A task resumed after a force quit whose background conversion had finished, but
    /// not been taken yet: the converted file is taken as it is when it is still there
    /// and is H.265, instead of converting again. True when it was taken.
    func adoptFinishedConversionOutput(_ files: inout [URL], context: RunContext) async -> Bool {
        let id = context.id
        guard let current = item(id), current.isConversionPending,
              let output = current.conversionOutput,
              FileManager.default.fileExists(atPath: output.path),
              let original = files.first(where: { Self.videoExtensions.contains($0.pathExtension.lowercased()) }),
              original.standardizedFileURL != output.standardizedFileURL,
              Self.mayRemoveConversionSource(
                  original, initialFiles: context.initialFiles, downloadedVideo: current.downloadedVideo
              ) else {
            return false
        }
        let shape = await playbackShape(output)
        guard FFmpegBurner.normalizedVideoCodec(shape.codec) == "hevc", ensureRunActive(context) else { return false }
        try? FileManager.default.removeItem(at: original)
        files = Self.replacing(original, with: output, in: files)
        update(id, generation: context.generation) {
            $0.resultFiles = Self.replacing(original, with: output, in: $0.resultFiles)
            if $0.downloadedVideo == original { $0.downloadedVideo = output }
            $0.isConversionPending = false
            $0.conversionOutput = nil
        }
        return true
    }
}
