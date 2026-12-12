import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 字幕

extension SettingsView {
    @ViewBuilder
    var subtitlesPane: some View {
        styleSection
        recognitionSection
        cloudRecognitionServiceSection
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

    /// 这里只说结果：要不要在这台 Mac 上生成字幕、现在能不能用。
    /// 背后用到的文件和组件不在这里展示。
    private var recognitionSection: some View {
        Section {
            Picker(localizer.t(L.Settings.subtitleRecognitionMode), selection: localRecognitionModeBinding) {
                Text(localizer.t(L.Settings.subtitleRecognitionAutomatic)).tag(SubtitleRecognitionMode.automatic)
                Text(localizer.t(L.Settings.subtitleRecognitionAlwaysLocal)).tag(SubtitleRecognitionMode.alwaysLocal)
                Text(localizer.t(L.Settings.subtitleRecognitionPlatformOnly)).tag(SubtitleRecognitionMode.platformOnly)
            }
            LabeledContent {
                if !localRecognitionIsAvailable {
                    Button(localizer.t(L.Settings.localRecognitionEnable)) {
                        // 「自动」下启用只是让本机识别可用，不把方式改成「始终在本机」。
                        let keepsAutomatic: Bool = draft.subtitleRecognitionMode == .automatic
                        presentLocalRecognitionCapability(targetMode: keepsAutomatic ? .automatic : .alwaysLocal)
                    }
                }
            } label: {
                SettingsStatusLabel(
                    text: localizer.t(localRecognitionIsAvailable
                        ? L.Settings.localRecognitionStatusOn
                        : L.Settings.localRecognitionStatusOff),
                    tone: localRecognitionIsAvailable ? .positive : .neutral
                )
            }
        } header: {
            Text(localizer.t(L.Settings.localASRSection))
        } footer: {
            Text(localizer.t(L.Settings.recognitionFooter))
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
        if localRecognitionInstallCancelling {
            return .cancelling
        }
        if localRecognitionInstallTask != nil {
            return .downloading(progress: localRecognitionInstallProgress)
        }
        if localRecognitionInstallFailure {
            return .failed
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
        localRecognitionInstallFailure = false
        if availableLocalASRRuntimePath == nil {
            _ = model.adoptExistingLocalASRRuntime()
            // 只接收刚找到的组件位置，不丢掉草稿里还没保存的其他修改。
            draft.localASRRuntimePath = model.settings.localASRRuntimePath
        }
        enableLocalRecognitionIfReady()
        showLocalRecognitionCapability = true
    }

    func recheckExistingLocalRecognition() {
        localRecognitionInstallFailure = false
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

    func installRecommendedLocalRecognitionModel() {
        guard localRecognitionInstallTask == nil,
              let entry = recommendedModelForDevice() else {
            return
        }
        localRecognitionInstallFailure = false
        localRecognitionInstallCancelling = false
        localRecognitionInstallProgress = 0
        localRecognitionInstallTask = Task {
            do {
                let store = ASRModelStore(directoryURL: localASRModelStoreURL)
                let installer = ASRModelInstaller(manifest: .recommendedWhisperCpp, store: store)
                let status = try await installer.installModel(id: entry.id) { progress in
                    guard let fraction = progress.fraction else { return }
                    Task { @MainActor in
                        localRecognitionInstallProgress = fraction
                    }
                }
                guard !Task.isCancelled else {
                    finishLocalRecognitionInstall(cancelled: true)
                    return
                }
                draft.localASRModelID = entry.id
                draft.localASRModelPath = status.installedURL.path
                draft.localASREnabled = true
                localASRModelCatalogVersion += 1
                storageSizes["asrModels"] = nil
                finishLocalRecognitionInstall(cancelled: false)
                enableLocalRecognitionIfReady()
            } catch is CancellationError {
                finishLocalRecognitionInstall(cancelled: true)
            } catch {
                let cancelled = Task.isCancelled
                finishLocalRecognitionInstall(cancelled: cancelled)
                if !cancelled {
                    localRecognitionInstallFailure = true
                }
            }
        }
    }

    func cancelLocalRecognitionInstall() {
        guard let task = localRecognitionInstallTask else { return }
        localRecognitionInstallCancelling = true
        task.cancel()
    }

    func retryLocalRecognitionInstall() {
        localRecognitionInstallFailure = false
        installRecommendedLocalRecognitionModel()
    }

    func finishLocalRecognitionInstall(cancelled: Bool) {
        localRecognitionInstallTask = nil
        localRecognitionInstallProgress = nil
        localRecognitionInstallCancelling = false
        if cancelled {
            model.settingsNotice = nil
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

    var selectedCatalogLocalASRModel: ASRModelCatalogEntry? {
        let selectedID = draft.localASRModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selectedID.isEmpty else { return nil }
        return unsortedLocalASRModelCatalogEntries.first { $0.id == selectedID }
    }

    func recommendedModelForDevice() -> ASRModelCatalogEntry? {
        let entries = unsortedLocalASRModelCatalogEntries
        guard !entries.isEmpty else { return nil }
        let memoryGB = ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)
        let preferredID = if memoryGB >= 32 {
            "whisper.cpp:large-v3-turbo-q5_0"
        } else if memoryGB >= 8 {
            "whisper.cpp:small-q5_1"
        } else if memoryGB >= 4 {
            "whisper.cpp:base-q5_1"
        } else {
            "whisper.cpp:tiny-q5_1"
        }
        return entries.first(where: { $0.id == preferredID }) ?? entries.first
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
