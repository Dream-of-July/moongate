import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 字幕

extension SettingsView {
    @ViewBuilder
    var subtitlesPane: some View {
        styleSection
        platformSubtitlesSection
        screenTextSection
        recognitionSection
        lyricsReferenceSection
        cloudRecognitionServiceSection
    }

    // MARK: 参考公开歌词

    /// 识别出来的歌曲在翻译前查一下公开歌词。不花钱、不上传声音，打开时不弹确认框；
    /// 发出去的只有歌名和频道名，说明写在分区下面，不和「本机识别不上传」那句放在一起。
    private var lyricsReferenceSection: some View {
        Section {
            Toggle(localizer.t(L.Lyrics.settingToggle), isOn: $draft.lyricsReferenceEnabled)
        } footer: {
            Text(localizer.t(L.Lyrics.settingFooter))
        }
    }

    // MARK: 视频自带译文语言的字幕

    /// 视频自带翻译目标语言的人工字幕时：每次询问、直接用、还是照常 AI 翻译。
    private var platformSubtitlesSection: some View {
        Section {
            Picker(
                localizer.t(
                    L.PlatformSubtitles.settingTitle,
                    PlatformSubtitleWording.languageName(draft.translationTargetLanguage, localizer: localizer)
                ),
                selection: $draft.platformTargetSubtitleChoice
            ) {
                Text(localizer.t(L.PlatformSubtitles.settingAsk)).tag(PlatformTargetSubtitlePreference.ask)
                Text(localizer.t(L.PlatformSubtitles.settingUsePlatform)).tag(PlatformTargetSubtitlePreference.usePlatform)
                Text(localizer.t(L.PlatformSubtitles.settingAITranslate)).tag(PlatformTargetSubtitlePreference.aiTranslate)
            }
        } footer: {
            Text(localizer.t(L.PlatformSubtitles.settingFooter))
        }
    }

    // MARK: 画面翻译

    /// 画面翻译判断哪些文字重要时发什么。选「文字和截图」而还没同意过上传时先问一次；
    /// 不同意就保持「只发文字」。
    private var screenTextSection: some View {
        Section {
            Picker(localizer.t(L.ScreenText.judgementTitle), selection: screenTextJudgementBinding) {
                Text(localizer.t(L.ScreenText.judgementWithScreenshots)).tag(ScreenTextJudgement.textWithScreenshots)
                Text(localizer.t(L.ScreenText.judgementTextOnly)).tag(ScreenTextJudgement.textOnly)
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
        } header: {
            Text(localizer.t(L.ScreenText.optionTitle))
        } footer: {
            Text(localizer.t(L.ScreenText.judgementHelp))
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

    // MARK: 字幕样式

    private var styleSection: some View {
        Section {
            Picker(localizer.t(L.Settings.subtitleStyle), selection: $draft.subtitleStyle) {
                Text(localizer.t(L.Settings.subtitleStyleBilingual)).tag(SubtitleStyle.bilingual)
                Text(localizer.t(L.Settings.subtitleStyleChineseOnly)).tag(SubtitleStyle.chineseOnly)
            }
            Picker(localizer.t(L.Settings.subtitleFontScale), selection: $draft.subtitleFontScale) {
                Text(localizer.t(L.Settings.subtitleFontScaleSmall)).tag(SubtitleFontScale.small)
                Text(localizer.t(L.Settings.subtitleFontScaleStandard)).tag(SubtitleFontScale.standard)
                Text(localizer.t(L.Settings.subtitleFontScaleLarge)).tag(SubtitleFontScale.large)
                Text(localizer.t(L.Settings.subtitleFontScaleExtraLarge)).tag(SubtitleFontScale.extraLarge)
            }
            Picker(localizer.t(L.Settings.subtitlePosition), selection: $draft.subtitlePosition) {
                Text(localizer.t(L.Settings.subtitlePositionBottom)).tag(SubtitlePosition.bottom)
                Text(localizer.t(L.Settings.subtitlePositionTop)).tag(SubtitlePosition.top)
            }
            Picker(localizer.t(L.Settings.subtitleColor), selection: $draft.subtitleColor) {
                Text(localizer.t(L.Settings.subtitleColorWhite)).tag(SubtitleColor.white)
                Text(localizer.t(L.Settings.subtitleColorYellow)).tag(SubtitleColor.yellow)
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

    // MARK: 没有字幕时怎么办

    /// 这里只说结果：要不要在这台 Mac 上生成字幕、现在能不能用、用的是哪个模型。
    /// 背后用到的文件和组件不在这里展示；模型的下载和管理在「语音识别」页。
    private var recognitionSection: some View {
        Section {
            Picker(localizer.t(L.Settings.subtitleRecognitionMode), selection: localRecognitionModeBinding) {
                Text(localizer.t(L.Settings.subtitleRecognitionAutomatic)).tag(SubtitleRecognitionMode.automatic)
                Text(localizer.t(L.Settings.subtitleRecognitionAlwaysLocal)).tag(SubtitleRecognitionMode.alwaysLocal)
                Text(localizer.t(L.Settings.subtitleRecognitionPlatformOnly)).tag(SubtitleRecognitionMode.platformOnly)
            }
            LabeledContent {
                if case .downloading(let fraction) = localRecognitionDownload.phase {
                    HStack(spacing: Spacing.md) {
                        ProgressView(value: fraction)
                            .frame(width: 120)
                        Button(localizer.t(L.Settings.localRecognitionCancelDownload)) {
                            cancelLocalRecognitionInstall()
                        }
                    }
                } else if localRecognitionDownload.phase == .cancelling {
                    ProgressView()
                        .controlSize(.small)
                } else if !localRecognitionIsAvailable {
                    Button(localizer.t(L.Settings.localRecognitionEnable)) {
                        // 「自动」下启用只是让本机识别可用，不把方式改成「始终在本机」。
                        let keepsAutomatic: Bool = draft.subtitleRecognitionMode == .automatic
                        presentLocalRecognitionCapability(targetMode: keepsAutomatic ? .automatic : .alwaysLocal)
                    }
                }
            } label: {
                SettingsStatusLabel(
                    text: localizer.t(localRecognitionStatusKey),
                    tone: localRecognitionIsAvailable && !localRecognitionDownload.isRunning ? .positive : .neutral
                )
            }
            // 选哪个模型、下载和删除都在「语音识别」页；这里只说现在用的是哪个。
            LabeledContent(localizer.t(L.Models.rowTitle)) {
                HStack(spacing: Spacing.md) {
                    Text(currentRecognitionModelName)
                        .foregroundStyle(.secondary)
                    Button(localizer.t(L.Models.manage)) {
                        selectedPane = .recognition
                    }
                }
            }
        } header: {
            Text(localizer.t(L.Settings.localASRSection))
        } footer: {
            Text(localizer.t(L.Settings.recognitionFooter))
        }
    }

    /// 下载期间状态行说的是下载，其余时候说能不能用。
    private var localRecognitionStatusKey: String {
        switch localRecognitionDownload.phase {
        case .downloading:
            return L.Settings.localRecognitionDownloadingTitle
        case .cancelling:
            return L.Settings.localRecognitionCancellingTitle
        case .idle, .failed, .finished:
            return localRecognitionIsAvailable
                ? L.Settings.localRecognitionStatusOn
                : L.Settings.localRecognitionStatusOff
        }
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

    // MARK: 云端识别（默认关闭，需要明确同意）

    /// 云端识别会上传音频并可能产生费用：只有一个开关，打开时先弹确认框，
    /// 确认后才同时写入「允许」和「同意」，服务地址和密钥也才出现。关掉只关「允许」。
    private var cloudRecognitionServiceSection: some View {
        Section {
            Toggle(localizer.t(L.Settings.cloudASREnabled), isOn: cloudRecognitionBinding)
                .confirmationDialog(
                    localizer.t(L.Settings.cloudASRConfirmTitle),
                    isPresented: $showCloudRecognitionConfirm
                ) {
                    Button(localizer.t(L.Settings.cloudASRConfirmAction)) {
                        draft.setCloudRecognitionEnabled(true)
                    }
                    Button(localizer.t(L.Common.cancel), role: .cancel) {}
                } message: {
                    Text(localizer.t(L.Settings.cloudASRConfirmMessage))
                }
            if draft.cloudRecognitionEnabled {
                cloudRecognitionServiceFields
            }
        } header: {
            Text(localizer.t(L.Settings.cloudASRSection))
        } footer: {
            Text(localizer.t(draft.cloudRecognitionEnabled
                ? L.Settings.cloudASRFooterEnabled
                : L.Settings.cloudASRFooterDisabled))
        }
    }

    private var cloudRecognitionBinding: Binding<Bool> {
        Binding(
            get: { draft.cloudRecognitionEnabled },
            set: { isOn in
                if isOn {
                    // 先问清楚：确认框里点「打开」才真的打开。
                    showCloudRecognitionConfirm = true
                } else {
                    draft.setCloudRecognitionEnabled(false)
                }
            }
        )
    }

    @ViewBuilder
    private var cloudRecognitionServiceFields: some View {
        TextField(localizer.t(L.Settings.serviceURL), text: $draft.cloudASRBaseURL)
            .autocorrectionDisabled()
        TextField(localizer.t(L.Settings.cloudASRModel), text: $draft.cloudASRModel)
            .autocorrectionDisabled()
        LabeledContent(localizer.t(L.Settings.apiKey)) {
            HStack(spacing: Spacing.md) {
                SecureField(localizer.t(L.Settings.apiKey), text: $draft.cloudASRAuthToken)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 160)
                    .focused($cloudASRAuthTokenFocused)
                    .onSubmit { _ = commitDraftImmediately() }
                if draft.cloudASRAuthToken != model.settings.cloudASRAuthToken {
                    Button(localizer.t(L.Settings.saveKey)) {
                        _ = commitDraftImmediately()
                    }
                } else if !draft.cloudASRAuthToken.isEmpty {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel(localizer.t(L.Settings.keySaved))
                }
            }
        }
        .onChange(of: cloudASRAuthTokenFocused) { wasFocused, isFocused in
            guard wasFocused, !isFocused else { return }
            _ = commitDraftImmediately()
        }
        if pendingCloudRecognitionTaskID != nil {
            LabeledContent(localizer.t(L.Settings.localRecognitionCloudTaskHint)) {
                Button(localizer.t(L.Settings.localRecognitionSaveCloudTask)) {
                    saveCloudRecognitionForPendingTask()
                }
            }
        }
    }

    private func saveCloudRecognitionForPendingTask() {
        guard commitDraftImmediately(), let queueID = pendingCloudRecognitionTaskID else { return }
        guard model.refreshQueuedCloudRecognitionCapability(id: queueID) else { return }
        pendingCloudRecognitionTaskID = nil
        model.settingsNotice = localizer.t(L.Settings.localRecognitionCloudTaskSaved)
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
        switch localRecognitionDownload.phase {
        case .cancelling:
            return .cancelling
        case .downloading(let progress):
            return .downloading(progress: progress)
        case .failed:
            return .failed
        case .idle, .finished:
            break
        }
        guard availableLocalASRRuntimePath != nil else {
            return LocalRecognitionCapabilityPresentation.runtimeMissing
        }
        if localASRModelReady {
            return LocalRecognitionCapabilityPresentation.enabled
        }
        let bytes = recommendedModelForDevice()?.sizeBytes ?? 0
        return LocalRecognitionCapabilityPresentation.modelRequired(sizeBytes: bytes)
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
        // 同时到达的分区跳转（旧标识指向「账号」）不再生效。
        model.pendingSettingsPaneID = nil
        selectedPane = .subtitlesTranslation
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
        if !localASRModelReady,
           let recommended = recommendedModelForDevice(),
           recommended.isInstalled {
            useLocalASRModel(recommended)
        }
        guard availableLocalASRRuntimePath != nil, localASRModelReady else { return }
        draft.localASREnabled = true
        draft.subtitleRecognitionMode = localRecognitionTargetMode
        model.settingsNotice = nil
        if commitDraftImmediately(), let queueID = activeQueuedCapabilityTaskID {
            _ = model.refreshQueuedLocalRecognitionCapability(id: queueID)
        }
    }

    /// First-time setup installs the model recommended for this Mac.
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
        if oldPhase == .cancelling, localRecognitionDownload.phase == .idle {
            model.settingsNotice = nil
        }
        applyFinishedLocalRecognitionDownloadIfNeeded()
    }

    /// 下载在设置开着时完成：写进草稿并启用，和以前一样。
    private func applyFinishedLocalRecognitionDownloadIfNeeded() {
        guard case .finished(let outcome) = localRecognitionDownload.phase else { return }
        if localRecognitionDownload.request?.origin == .modelList {
            localRecognitionDownload.acknowledge()
            draft = RecognitionModelChoice.settings(draft, afterModelListDownload: outcome)
            localASRModelCatalogVersion += 1
            storageSizes["asrModels"] = nil
            return
        }
        if let request = localRecognitionDownload.request {
            localRecognitionCapabilityRequest = request.capabilityRequest
            localRecognitionTargetMode = request.targetMode
        }
        localRecognitionDownload.acknowledge()
        draft.localASRModelID = outcome.modelID
        draft.localASRModelPath = outcome.installedPath
        draft.localASREnabled = true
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
        // 保存前先补齐凭证，否则空的密钥会被当成删除写回去。
        model.hydrateCredentials()
        if request.origin == .modelList {
            let updated = RecognitionModelChoice.settings(model.settings, afterModelListDownload: outcome)
            guard updated != model.settings else { return }
            model.settings = updated
            _ = model.saveSettings()
            return
        }
        var settings = model.settings
        settings.localASRModelID = outcome.modelID
        settings.localASRModelPath = outcome.installedPath
        settings.localASREnabled = true
        let recognitionTool = settings.localASRRuntimePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolReady = !recognitionTool.isEmpty && FileManager.default.isExecutableFile(atPath: recognitionTool)
        if toolReady {
            settings.subtitleRecognitionMode = request.targetMode
        }
        model.settings = settings
        guard model.saveSettings(), toolReady,
              let queueID = request.capabilityRequest?.queuedTaskID else { return }
        _ = model.refreshQueuedLocalRecognitionCapability(id: queueID)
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
        }
        selectedPane = .subtitlesTranslation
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
        let path = draft.localASRRuntimePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    /// The built-in model the settings point at, with its state. Only its own file is looked
    /// at: every pane of the window is built again on each tab switch, keystroke and
    /// download step, and checking the whole list each time kept the main thread busy.
    var selectedCatalogLocalASRModel: ASRModelCatalogEntry? {
        _ = localASRModelCatalogVersion
        let selectedID = draft.localASRModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedID.isEmpty,
              let model = ASRModelManifest.recommendedWhisperCpp.models.first(where: { $0.id == selectedID }),
              let status = try? ASRModelStore(directoryURL: localASRModelStoreURL).status(for: model) else {
            return nil
        }
        return ASRModelCatalogEntry(model: model, status: status)
    }

    func recommendedModelForDevice() -> ASRModelCatalogEntry? {
        let entries = unsortedLocalASRModelCatalogEntries
        guard !entries.isEmpty else { return nil }
        let preferredID = RecognitionModelPresentation.recommendedModelID()
        return entries.first(where: { $0.id == preferredID }) ?? entries.first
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
        if let entry = selectedCatalogLocalASRModel {
            if case .installed = entry.installState {
                return true
            }
        }
        if let imported = importedLocalASRModelURL {
            return FileManager.default.fileExists(atPath: imported.path)
        }
        return false
    }

    var unsortedLocalASRModelCatalogEntries: [ASRModelCatalogEntry] {
        _ = localASRModelCatalogVersion
        let store = ASRModelStore(directoryURL: localASRModelStoreURL)
        return (try? ASRModelCatalog(manifest: .recommendedWhisperCpp, store: store).entries) ?? []
    }

    var localASRModelStoreURL: URL {
        AppSettings.supportDirectory
            .appendingPathComponent("asr", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
    }

    var localASRVADStoreURL: URL {
        AppSettings.supportDirectory
            .appendingPathComponent("asr", isDirectory: true)
            .appendingPathComponent("vad", isDirectory: true)
    }

    func useLocalASRModel(_ entry: ASRModelCatalogEntry) {
        draft.localASREnabled = draft.subtitleRecognitionMode != .platformOnly
        draft.localASRModelID = entry.id
        draft.localASRModelPath = entry.installedURL.path
    }

    var importedLocalASRModelURL: URL? {
        _ = localASRModelCatalogVersion
        let path = draft.localASRModelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        let isCatalogModel = ASRModelManifest.recommendedWhisperCpp.models.contains { $0.id == draft.localASRModelID }
        guard !isCatalogModel else { return nil }
        return URL(fileURLWithPath: path)
    }
}
