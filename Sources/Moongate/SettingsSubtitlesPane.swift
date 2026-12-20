import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 字幕

/// 「字幕与翻译」页按处理顺序分四段：翻译（SettingsTranslationPane）、字幕来源、字幕外观、
/// 高级（SettingsTranslationPane）。云端识别在「语音识别」页。
extension SettingsView {
    @ViewBuilder
    var subtitlesPane: some View {
        recognitionSection
        styleSection
    }

    // MARK: 画面翻译时上传（在「高级」里）

    /// 画面翻译判断哪些文字重要时发什么。选「文字和截图」而还没同意过上传时先问一次；
    /// 不同意就保持「只发文字」。
    var screenTextJudgementPicker: some View {
        Picker(selection: screenTextJudgementBinding) {
            Text(localizer.t(L.ScreenText.judgementWithScreenshots)).tag(ScreenTextJudgement.textWithScreenshots)
            Text(localizer.t(L.ScreenText.judgementTextOnly)).tag(ScreenTextJudgement.textOnly)
        } label: {
            Text(localizer.t(L.ScreenText.judgementTitle))
            Text(localizer.t(L.ScreenText.judgementHelp))
        }
        .confirmationDialog(
            localizer.t(L.ScreenText.judgementConfirmTitle),
            isPresented: $showScreenTextScreenshotConfirm
        ) {
            Button(localizer.t(L.ScreenText.judgementConfirmAction)) {
                draft.screenTextJudgement = .textWithScreenshots
                draft.screenTextScreenshotConsentAccepted = true
            }
            Button(localizer.t(L.Common.cancel), role: .cancel) {}
        } message: {
            Text(localizer.t(L.ScreenText.consentMessage))
        }
    }

    private var screenTextJudgementBinding: Binding<ScreenTextJudgement> {
        Binding(
            // What is actually sent: until the person has agreed to screenshots, only
            // text is, so that is what shows. Picking screenshots then asks first.
            get: { draft.effectiveScreenTextJudgement },
            set: { judgement in
                if judgement == .textWithScreenshots, !draft.screenTextScreenshotConsentAccepted {
                    // 先问清楚：确认后才改过去，同时记下已同意。
                    showScreenTextScreenshotConfirm = true
                } else {
                    draft.screenTextJudgement = judgement
                }
            }
        )
    }

    // MARK: 字幕外观

    /// 播放和压进画面用同一套样式。最后一项「压进画面的字幕」只管压字幕。
    private var styleSection: some View {
        Section {
            Picker(selection: $draft.subtitleFontScale) {
                Text(localizer.t(L.Settings.subtitleFontScaleSmall)).tag(SubtitleFontScale.small)
                Text(localizer.t(L.Settings.subtitleFontScaleStandard)).tag(SubtitleFontScale.standard)
                Text(localizer.t(L.Settings.subtitleFontScaleLarge)).tag(SubtitleFontScale.large)
                Text(localizer.t(L.Settings.subtitleFontScaleExtraLarge)).tag(SubtitleFontScale.extraLarge)
            } label: {
                Label(localizer.t(L.Settings.subtitleFontScale), systemImage: "textformat.size")
            }
            // 两个位置用画面示意图表示，文字留给悬停和读屏。
            Picker(selection: $draft.subtitlePosition) {
                Image(systemName: "rectangle.bottomthird.inset.filled")
                    .help(localizer.t(L.Settings.subtitlePositionBottom))
                    .accessibilityLabel(localizer.t(L.Settings.subtitlePositionBottom))
                    .tag(SubtitlePosition.bottom)
                Image(systemName: "rectangle.topthird.inset.filled")
                    .help(localizer.t(L.Settings.subtitlePositionTop))
                    .accessibilityLabel(localizer.t(L.Settings.subtitlePositionTop))
                    .tag(SubtitlePosition.top)
            } label: {
                Label(localizer.t(L.Settings.subtitlePosition), systemImage: "arrow.up.and.down")
            }
            .pickerStyle(.segmented)
            Picker(selection: $draft.subtitleColor) {
                Text(localizer.t(L.Settings.subtitleColorWhite)).tag(SubtitleColor.white)
                Text(localizer.t(L.Settings.subtitleColorYellow)).tag(SubtitleColor.yellow)
            } label: {
                Label(localizer.t(L.Settings.subtitleColor), systemImage: "paintpalette")
            }
            Picker(selection: $draft.subtitleStyle) {
                Text(localizer.t(L.Settings.subtitleStyleBilingual)).tag(SubtitleStyle.bilingual)
                Text(localizer.t(L.Settings.subtitleStyleChineseOnly)).tag(SubtitleStyle.chineseOnly)
            } label: {
                Label(localizer.t(L.Settings.subtitleStyle), systemImage: "film")
            }
            // 实时预览：随上面四项即时重绘。纯视觉示意，不调用嵌入字幕的处理流程。
            HStack {
                Spacer(minLength: 0)
                SubtitleStylePreview(
                    style: draft.subtitleStyle,
                    fontScale: draft.subtitleFontScale,
                    position: draft.subtitlePosition,
                    textColor: draft.subtitleColor == .white ? .white : .yellow,
                    sampleTranslated: localizer.t(L.Settings.subtitlePreviewSampleTranslated),
                    sampleSource: localizer.t(L.Settings.subtitlePreviewSampleSource),
                    accessibilityLabelText: localizer.t(L.Settings.subtitlePreview)
                )
                Spacer(minLength: 0)
            }
            .padding(.vertical, Spacing.xs)
        } header: {
            Text(localizer.t(L.Settings.styleSection))
        } footer: {
            Text(localizer.t(L.Settings.styleFooter))
        }
    }

    // MARK: 字幕来源

    /// 这里只说结果：字幕从哪里来、本机识别现在用哪个模型、歌曲要不要参考公开歌词。
    /// 模型的选择、下载和删除只在「语音识别」页；这里那一行的箭头带过去，不再另列一行「识别模型」。
    /// 段标题不要：第一行的选择器就叫「字幕来源」。
    private var recognitionSection: some View {
        Section {
            Picker(selection: localRecognitionModeBinding) {
                Text(localizer.t(L.Settings.subtitleRecognitionAutomatic)).tag(SubtitleRecognitionMode.automatic)
                Text(localizer.t(L.Settings.subtitleRecognitionAlwaysLocal)).tag(SubtitleRecognitionMode.alwaysLocal)
                Text(localizer.t(L.Settings.subtitleRecognitionPlatformOnly)).tag(SubtitleRecognitionMode.platformOnly)
            } label: {
                Label(localizer.t(L.Settings.subtitleRecognitionMode), systemImage: "captions.bubble")
            }
            localRecognitionRow
            // 识别出来的歌曲在翻译前查一下公开歌词。不花钱、不上传声音，打开时不弹确认框；
            // 发出去的只有歌名和频道名，写在开关下面。
            Toggle(isOn: $draft.lyricsReferenceEnabled) {
                Label(localizer.t(L.Lyrics.settingToggle), systemImage: "music.note")
                Text(localizer.t(L.Lyrics.settingFooter))
            }
        }
    }

    /// 一行说完本机识别：能用时是正在用的模型名和去「语音识别」的箭头，不能用时是「启用…」。
    /// 「已启用 / 未启用」不写出来（模型名或按钮已经说明），只给读屏。锁表示不上传。
    private var localRecognitionRow: some View {
        LabeledContent {
            HStack(spacing: Spacing.md) {
                if case .downloading(let fraction) = localRecognitionDownload.phase {
                    ProgressView(value: fraction)
                        .frame(width: Layout.settingsProgressWidth)
                        .accessibilityLabel(localizer.t(L.Settings.localRecognitionDownloadingTitle))
                    Button(localizer.t(L.Settings.localRecognitionCancelDownload)) {
                        cancelLocalRecognitionInstall()
                    }
                } else if localRecognitionDownload.phase == .cancelling {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(localizer.t(L.Settings.localRecognitionCancellingTitle))
                } else if localRecognitionIsAvailable {
                    Text(currentRecognitionModelName)
                        .foregroundStyle(.secondary)
                    Button {
                        selectedPane = .recognition
                    } label: {
                        Image(systemName: "arrow.forward.circle")
                            .imageScale(.large)
                    }
                    .buttonStyle(.borderless)
                    .help(localizer.t(L.Models.manageInRecognition))
                    .accessibilityLabel(localizer.t(L.Models.manageInRecognition))
                } else {
                    Button(localizer.t(L.Settings.localRecognitionEnable)) {
                        // 「自动」下启用只是让本机识别可用，不把方式改成「始终在本机」。
                        let keepsAutomatic: Bool = draft.subtitleRecognitionMode == .automatic
                        presentLocalRecognitionCapability(targetMode: keepsAutomatic ? .automatic : .alwaysLocal)
                    }
                }
            }
        } label: {
            HStack(spacing: Spacing.xs) {
                Label(localizer.t(L.Settings.localRecognitionRow), systemImage: "waveform")
                Image(systemName: "lock.shield")
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
                    .help(localizer.t(L.Settings.localRecognitionPrivacy))
                    .accessibilityLabel(localizer.t(L.Settings.localRecognitionPrivacy))
            }
        }
        .accessibilityValue(localizer.t(localRecognitionIsAvailable
            ? L.Settings.localRecognitionStatusOn
            : L.Settings.localRecognitionStatusOff))
    }

    private var localRecognitionModeBinding: Binding<SubtitleRecognitionMode> {
        Binding(
            get: { draft.subtitleRecognitionMode },
            set: { mode in
                guard mode == .alwaysLocal else {
                    draft.subtitleRecognitionMode = mode
                    draft.localASREnabled = mode != .platformOnly
                    return
                }
                // 「始终在本机识别」要先确认这台 Mac 能用，由能力面板决定是否真的切过去。
                presentLocalRecognitionCapability()
            }
        )
    }

    // MARK: 本机识别的状态与启用流程

    /// 状态行说的是事实：这台 Mac 现在能不能自己生成字幕。
    /// 「自动」和「始终在本机」两种方式下，只要文件齐全就都算能用。
    var localRecognitionIsAvailable: Bool {
        draft.subtitleRecognitionMode != .platformOnly
            && draft.localASREnabled
            && availableLocalASRRuntimePath != nil
            && localASRModelReady
    }

    var localRecognitionCapabilityPresentation: LocalRecognitionCapabilityPresentation {
        _ = localASRModelCatalogVersion
        // Same states as the main window's sheet: LocalRecognitionCapabilityPresentation.runtimeMissing,
        // LocalRecognitionCapabilityPresentation.modelRequired, LocalRecognitionCapabilityPresentation.enabled.
        return LocalRecognitionReadiness.presentation(
            settings: draft,
            download: localRecognitionDownload,
            storeURL: localASRModelStoreURL
        )
    }

    func consumePendingLocalRecognitionCapabilityRequest() {
        guard let request = model.localRecognitionCapabilitySetupRequest else { return }
        model.localRecognitionCapabilitySetupRequest = nil
        presentLocalRecognitionCapability(for: request)
    }

    func consumePendingCloudRecognitionConfigurationRequest() {
        guard model.cloudRecognitionConfigurationRequested else { return }
        model.cloudRecognitionConfigurationRequested = false
        let queueID = model.cloudRecognitionConfigurationRequestQueueID
        model.cloudRecognitionConfigurationRequestQueueID = nil
        pendingCloudRecognitionTaskID = queueID
        // 同时到达的分区跳转（旧标识指向「账号」）不再生效。云端识别在「语音识别」页，
        // 那一段自己说为什么被带到这里。
        model.pendingSettingsPaneID = nil
        showsCloudRecognitionSetupHint = true
        selectedPane = .recognition
    }

    var activeQueuedCapabilityTaskID: UUID? {
        localRecognitionCapabilityRequest?.queuedTaskID
    }

    func presentLocalRecognitionCapability(
        for request: LocalRecognitionCapabilitySetupRequest = .defaults,
        targetMode: SubtitleRecognitionMode = .alwaysLocal
    ) {
        localRecognitionCapabilityRequest = request
        localRecognitionTargetMode = targetMode
        // 下载还在进行时，结果改记到这次请求名下；上次失败的提示不再保留。
        localRecognitionDownload.retarget(.init(capabilityRequest: request, targetMode: targetMode))
        clearLocalRecognitionInstallFailure()
        if availableLocalASRRuntimePath == nil {
            _ = model.adoptExistingLocalASRRuntime()
            // 只接收刚找到的组件位置，不丢掉草稿里还没保存的其他修改。
            draft.localASRRuntimePath = model.settings.localASRRuntimePath
        }
        enableLocalRecognitionIfReady()
        showLocalRecognitionCapability = true
    }

    func recheckExistingLocalRecognition() {
        clearLocalRecognitionInstallFailure()
        _ = model.adoptExistingLocalASRRuntime()
        draft.localASRRuntimePath = model.settings.localASRRuntimePath
        enableLocalRecognitionIfReady()
    }

    func enableLocalRecognitionIfReady() {
        // A model already on this Mac is used without asking; the picker is only for a first download.
        if !localASRModelReady,
           let installed = LocalRecognitionReadiness.installedModelToAdopt(storeURL: localASRModelStoreURL) {
            draft = LocalRecognitionReadiness.settings(draft, usingModelID: installed.id, path: installed.path)
        }
        guard availableLocalASRRuntimePath != nil, localASRModelReady else { return }
        draft.localASREnabled = true
        draft.subtitleRecognitionMode = localRecognitionTargetMode
        if commitDraftImmediately(), let queueID = activeQueuedCapabilityTaskID {
            _ = model.refreshQueuedLocalRecognitionCapability(id: queueID)
        }
    }

    /// Retry with nothing left to retry: the model recommended for this Mac. First-time
    /// setup itself downloads the model picked in the capability sheet.
    func installRecommendedLocalRecognitionModel() {
        guard let entry = recommendedModelForDevice() else { return }
        installLocalRecognitionModel(id: entry.id, origin: .capabilitySetup)
    }

    /// One download at a time, whether it was asked for by first-time setup or from the
    /// model list; `origin` decides what the finished download changes.
    func installLocalRecognitionModel(id modelID: String, origin: LocalRecognitionModelDownload.Request.Origin) {
        guard !localRecognitionDownload.isRunning else { return }
        clearLocalRecognitionInstallFailure()
        let storeURL = localASRModelStoreURL
        let model = model
        localRecognitionDownload.start(
            modelID: modelID,
            request: .init(
                capabilityRequest: origin == .capabilitySetup ? localRecognitionCapabilityRequest : nil,
                targetMode: localRecognitionTargetMode,
                origin: origin
            ),
            install: { modelID, progress in
                let installer = ASRModelLibrary(directoryURL: storeURL).installer()
                return try await installer.installModel(id: modelID, progress: progress)
            },
            finishUnattended: { outcome, request in
                Self.applyFinishedLocalRecognitionDownload(outcome, request: request, to: model)
            }
        )
    }

    func cancelLocalRecognitionInstall() {
        localRecognitionDownload.cancel()
    }

    /// Retry asks again for the model whose download failed, for whatever it was for.
    func retryLocalRecognitionInstall() {
        if let metadata = localRecognitionDownload.request?.addedFromLink {
            downloadRecognitionModelFromLink(metadata)
            return
        }
        guard let modelID = localRecognitionDownload.modelID else {
            installRecommendedLocalRecognitionModel()
            return
        }
        let origin = localRecognitionDownload.request?.origin ?? .capabilitySetup
        installLocalRecognitionModel(id: modelID, origin: origin)
    }

    func clearLocalRecognitionInstallFailure() {
        if localRecognitionDownload.phase == .failed {
            localRecognitionDownload.acknowledge()
        }
    }

    /// 设置窗口打开时接回下载：还在进行的、或关着窗口时失败的，当初为谁而下，现在（重试）仍然为谁。
    func reattachLocalRecognitionDownload() {
        localRecognitionDownload.attach()
        if let request = localRecognitionDownload.request {
            localRecognitionCapabilityRequest = request.capabilityRequest
            localRecognitionTargetMode = request.targetMode
        }
        applyFinishedLocalRecognitionDownloadIfNeeded()
    }

    func localRecognitionDownloadPhaseChanged(from oldPhase: LocalRecognitionModelDownload.Phase) {
        applyFinishedLocalRecognitionDownloadIfNeeded()
        // A cancel deletes the partial file and a failure keeps it: read the
        // disk again so the row offers Download or Continue as it now stands.
        switch localRecognitionDownload.phase {
        case .idle, .failed: recognitionModels.reload(directoryURL: localASRModelStoreURL)
        default: break
        }
    }

    /// 下载在设置开着时完成：写进草稿并启用，和以前一样。
    private func applyFinishedLocalRecognitionDownloadIfNeeded() {
        guard case .finished(let outcome) = localRecognitionDownload.phase else { return }
        if localRecognitionDownload.request?.origin == .modelList {
            let update = localRecognitionDownload.request?.addedFromLink
            localRecognitionDownload.acknowledge()
            if let update, update.reviewedName != nil {
                if draft == sanitizeRemovedRecognitionExpertSettings(model.settings) {
                    if Self.activateReviewedUpdate(outcome, update: update, model: model, showMainWarning: false) {
                        draft = sanitizeRemovedRecognitionExpertSettings(model.settings)
                    }
                } else if draft.subtitleRecognitionMode != .platformOnly {
                    // Leave pending edits untouched. Both models remain available.
                    model.reportSettingsSaveFailure(AppSettings.ReviewedASRSelectionFailure.changed)
                }
            } else {
                draft = RecognitionModelChoice.settings(draft, afterModelListDownload: outcome)
            }
            localASRModelCatalogVersion += 1
            storageSizes["asrModels"] = nil
            return
        }
        if let request = localRecognitionDownload.request {
            localRecognitionCapabilityRequest = request.capabilityRequest
            localRecognitionTargetMode = request.targetMode
        }
        localRecognitionDownload.acknowledge()
        // The picked model is the one in use; enableLocalRecognitionIfReady sets the mode.
        draft = RecognitionFirstModel.settings(draft, afterDownload: outcome, targetMode: nil)
        localASRModelCatalogVersion += 1
        storageSizes["asrModels"] = nil
        enableLocalRecognitionIfReady()
        if !showLocalRecognitionCapability {
            localRecognitionCapabilityRequest = nil
        }
    }

    /// 下载在设置关着时完成：没有草稿可写，直接把同样的结果存进设置。
    @MainActor
    static func applyFinishedLocalRecognitionDownload(
        _ outcome: LocalRecognitionModelDownload.Outcome,
        request: LocalRecognitionModelDownload.Request,
        to model: ViewModel
    ) {
        if request.origin == .modelList, let update = request.addedFromLink, update.reviewedName != nil {
            _ = activateReviewedUpdate(outcome, update: update, model: model, showMainWarning: true)
            return
        }
        // 保存前先补齐凭证，否则空的密钥会被当成删除写回去。
        model.hydrateCredentials()
        if request.origin == .modelList {
            let updated = RecognitionModelChoice.settings(model.settings, afterModelListDownload: outcome)
            guard updated != model.settings else { return }
            model.settings = updated
            _ = model.saveSettings()
            return
        }
        let recognitionTool = model.settings.localASRRuntimePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolReady = !recognitionTool.isEmpty && FileManager.default.isExecutableFile(atPath: recognitionTool)
        model.settings = RecognitionFirstModel.settings(
            model.settings,
            afterDownload: outcome,
            targetMode: toolReady ? request.targetMode : nil
        )
        guard model.saveSettings(), toolReady,
              let queueID = request.capabilityRequest?.queuedTaskID else { return }
        _ = model.refreshQueuedLocalRecognitionCapability(id: queueID)
    }

    @MainActor
    private static func activateReviewedUpdate(
        _ outcome: LocalRecognitionModelDownload.Outcome,
        update: HuggingFaceModelMetadata,
        model: ViewModel,
        showMainWarning: Bool
    ) -> Bool {
        let before = model.settings
        guard before.subtitleRecognitionMode != .platformOnly else { return false }

        do {
            var isDirectory: ObjCBool = false
            let files = FileManager.default
            guard update.modelID == outcome.modelID,
                  files.fileExists(atPath: outcome.installedPath, isDirectory: &isDirectory),
                  !isDirectory.boolValue, files.isReadableFile(atPath: outcome.installedPath) else {
                throw AppSettings.ReviewedASRSelectionFailure.unavailable
            }
            let after = try before.committingReviewedASRSelection(
                modelID: outcome.modelID, modelPath: outcome.installedPath
            )
            guard after != before else { return false }
            model.settings = after
            // Keep the previous usable model for explicit manual rollback.
            return true
        } catch {
            // Neither private document contents nor underlying paths enter a log.
            model.reportSettingsSaveFailure(AppSettings.ReviewedASRSelectionFailure.changed)
            if showMainWarning { model.showMainWindowWarning?(CoreL10n.t(L.Settings.saveFailed)) }
            return false
        }
    }

    func useAutomaticSubtitles() {
        if let queueID = activeQueuedCapabilityTaskID {
            _ = model.applyQueuedRecognitionFallback(id: queueID, fallback: .platformSubtitles)
            return
        }
        draft.subtitleRecognitionMode = .platformOnly
        draft.localASREnabled = false
        _ = commitDraftImmediately()
    }

    func openCloudRecognitionSettings() {
        if let queueID = activeQueuedCapabilityTaskID {
            _ = model.applyQueuedRecognitionFallback(id: queueID, fallback: .cloudRecognition)
            pendingCloudRecognitionTaskID = queueID
            showsCloudRecognitionSetupHint = true
        }
        selectedPane = .recognition
    }

    func continueWithVideoOnly() {
        if let queueID = activeQueuedCapabilityTaskID {
            _ = model.applyQueuedRecognitionFallback(id: queueID, fallback: .videoOnly)
            return
        }
        draft.lastSubtitleMode = ChineseSubtitleMode.off.rawValue
        _ = commitDraftImmediately()
    }

    var availableLocalASRRuntimePath: String? {
        LocalRecognitionReadiness.runtimePath(in: draft)
    }

    func recommendedModelForDevice() -> ASRModelCatalogEntry? {
        _ = localASRModelCatalogVersion
        return LocalRecognitionReadiness.recommendedModel(storeURL: localASRModelStoreURL)
    }

    /// The model in use, by name. Not "Whisper" or a file location: the person picks
    /// models by these names on the Recognition page.
    var currentRecognitionModelName: String {
        let id = draft.localASRModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        // Added models are named from their list on disk (read again only when it changes),
        // so a model added while this page is open is named at once.
        if let name = RecognitionModelPresentation.displayName(
            forModelID: id,
            custom: AddedRecognitionModels.shared.current(modelsDirectory: localASRModelStoreURL),
            { localizer.t($0) }
        ) {
            return name
        }
        let file = draft.localASRModelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return file.isEmpty ? localizer.t(L.Models.noModel) : URL(fileURLWithPath: file).lastPathComponent
    }

    var localASRModelReady: Bool {
        _ = localASRModelCatalogVersion
        return LocalRecognitionReadiness.modelReady(in: draft, storeURL: localASRModelStoreURL)
    }

    var localASRModelStoreURL: URL {
        LocalRecognitionReadiness.modelStoreURL
    }

    var localASRVADStoreURL: URL {
        LocalRecognitionReadiness.helperStoreURL
    }

    func useLocalASRModel(_ entry: ASRModelCatalogEntry) {
        draft = LocalRecognitionReadiness.settings(draft, using: entry)
    }
}
