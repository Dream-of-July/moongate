import MoongateCore
import SwiftUI

/// Options for one item: either a task that has not started yet, or a new
/// pass over a finished video.
///
/// The sheet uses the same words as New Download: the same three subtitle
/// choices and "translate into" menu, everything else under More Options. It
/// edits its own copy of the options, taken once for the item it was opened
/// for, so a change of selection
/// behind the sheet cannot swap or reset what is being edited. Cancel throws
/// the copy away; the confirming button applies it.
struct ProcessingOptionsSheet: View {
    let item: MoongateCore.LibraryItem
    let mode: LibraryWorkspaceModel.ProcessingSheet
    @ObservedObject var workspace: LibraryWorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var localizer: Localizer
    @State private var draft: LibraryProcessingConfiguration
    /// The subtitle choice and language as the two controls show them.
    @State private var subtitleChoice: ProcessingSubtitleChoice
    @State private var format: DownloadFormatChoice
    /// nil stands for the exact format the task already has.
    @State private var resolution: DownloadResolution?
    @State private var moreOptionsExpanded = false
    @State private var isWorking = false
    @State private var errorText: String?
    private let original: LibraryProcessingConfiguration
    /// Installed recognition models, read once when the sheet opens (file names only).
    private let installedModels: [RecognitionModelOption]

    init(
        item: MoongateCore.LibraryItem,
        mode: LibraryWorkspaceModel.ProcessingSheet,
        configuration: LibraryProcessingConfiguration,
        workspace: LibraryWorkspaceModel
    ) {
        self.item = item
        self.mode = mode
        self.workspace = workspace
        self.original = configuration
        self._draft = State(initialValue: configuration)
        self._subtitleChoice = State(initialValue: ProcessingSubtitleChoice(
            reading: configuration, defaultLanguage: workspace.defaultTargetLanguage
        ))
        self._format = State(initialValue: configuration.formatChoice)
        self._resolution = State(initialValue: configuration.resolutionChoice)
        if case .queued = mode {
            self.installedModels = []
        } else {
            self.installedModels = RecognitionModelPresentation.installedOptions(
                library: RecognitionModelPresentation.appLibrary(),
                { CoreL10n.t($0) }
            )
        }
    }

    private var isQueued: Bool {
        if case .queued = mode { return true }
        return false
    }

    private var itemID: UUID { mode.itemID }

    private var subtitleMode: ChineseSubtitleMode {
        ChineseSubtitleMode(rawValue: draft.subtitleMode ?? "") ?? .off
    }

    /// "No translation" with a subtitle file, where that can run.
    private var offersUntranslatedFile: Bool {
        ProcessingSubtitleChoice.offersUntranslatedFile(isQueued: isQueued, original: original)
    }

    // A macOS sheet has no title bar, so the sheet draws its own title and
    // bottom buttons, like New Download.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(sheetTitle)
                .font(.headline)
                .padding(.horizontal, Spacing.xxl)
                .padding(.top, Spacing.xxl)
            optionsForm
            buttonRow
                .padding(.horizontal, Spacing.xxl)
                .padding(.bottom, Spacing.xxl)
        }
        .frame(minWidth: 460, minHeight: 440)
        .interactiveDismissDisabled(isWorking)
    }

    private var sheetTitle: String {
        isQueued ? localizer.t(L.Library.changeOptionsTitle) : localizer.t(L.Library.reprocessTitle)
    }

    private var optionsForm: some View {
        Form {
            subtitleSection
            moreOptionsSection
            if !isQueued {
                planSection
            }
            if let errorText {
                Section {
                    warning(errorText)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var buttonRow: some View {
        HStack {
            Spacer()
            Button(localizer.t(L.Common.cancel)) { close() }
                .keyboardShortcut(.cancelAction)
                .disabled(isWorking)
            confirmButton
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: Subtitles

    private var subtitleSection: some View {
        Section {
            Picker(localizer.t(L.Download.subtitleResult), selection: choiceBinding) {
                ForEach(AddChoice.allCases) { choice in
                    Text(localizer.t(choiceTitleKey(choice))).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            if subtitleChoice.choice != .videoOnly {
                Picker(localizer.t(L.Add.translateInto), selection: languageBinding) {
                    ForEach(
                        TranslationTargetLanguages.choices(including: subtitleChoice.language), id: \.self
                    ) { code in
                        Text(TranslationTargetLanguages.name(for: code, localizer: localizer)).tag(Optional(code))
                    }
                    // Burning the original subtitles always works; a subtitle file
                    // without translation only where this sheet can keep one.
                    if subtitleChoice.choice == .burnIn || offersUntranslatedFile {
                        Divider()
                        Text(localizer.t(L.Add.noTranslation)).tag(String?.none)
                    }
                }
            }
        } header: {
            Text(item.title)
                .lineLimit(1)
        } footer: {
            Text(isQueued
                 ? localizer.t(L.Library.queuedOptionsDetail)
                 : localizer.t(L.Library.reprocessOptionsDetail))
        }
    }

    /// The popover's words for a task that has not started; a new pass over a
    /// finished video downloads nothing, so its first choice is "video only".
    private func choiceTitleKey(_ choice: AddChoice) -> String {
        choice == .videoOnly && !isQueued ? L.Library.reprocessVideoOnly : choice.titleKey
    }

    private var choiceBinding: Binding<AddChoice> {
        Binding(
            get: { subtitleChoice.choice },
            set: { choice in
                var next = subtitleChoice
                next.choice = choice
                applySubtitleChoice(next)
            }
        )
    }

    private var languageBinding: Binding<String?> {
        Binding(
            get: { subtitleChoice.language },
            set: { language in
                var next = subtitleChoice
                next.language = language
                applySubtitleChoice(next)
            }
        )
    }

    private func applySubtitleChoice(_ next: ProcessingSubtitleChoice) {
        let defaultLanguage = workspace.defaultTargetLanguage
        subtitleChoice = next.allowed(offersUntranslatedFile: offersUntranslatedFile, defaultLanguage: defaultLanguage)
        draft = subtitleChoice.applied(to: draft, original: original, defaultLanguage: defaultLanguage)
    }

    // MARK: More options

    private var moreOptionsSection: some View {
        Section {
            DisclosureGroup(localizer.t(L.Download.moreOptions), isExpanded: $moreOptionsExpanded) {
                qualityPicker
                outputFormatPicker
                if subtitleMode.requiresTranslation, subtitleMode.requiresBurner {
                    subtitleStylePicker
                }
                if subtitleMode != .off {
                    recognitionPicker
                }
                if RecognitionModelPresentation.showsReprocessModelPicker(
                    isQueued: isQueued, subtitleMode: subtitleMode, subtitleSource: draft.subtitleSource
                ) {
                    transcriptionModelPicker
                }
            }
        }
    }

    /// A task that already picked an exact format keeps it under its own
    /// entry, so the menu never opens with nothing selected.
    private var hasExactFormat: Bool {
        original.resolutionChoice == nil
    }

    private var qualityPicker: some View {
        Picker(localizer.t(L.Download.quality), selection: resolutionBinding) {
            if hasExactFormat {
                Text(localizer.t(L.Library.keepCurrentQuality)).tag(DownloadResolution?.none)
            }
            ForEach(DownloadResolution.allCases) { resolution in
                Text(localizer.t(resolution.localizationKey)).tag(Optional(resolution))
            }
        }
    }

    private var resolutionBinding: Binding<DownloadResolution?> {
        Binding(get: { resolution }, set: { resolution = $0; updateVideoOptions() })
    }

    private var formatBinding: Binding<DownloadFormatChoice> {
        Binding(get: { format }, set: { format = $0; updateVideoOptions() })
    }

    private func updateVideoOptions() {
        (draft.outputFormat, draft.quality) = original.choosing(
            format: format, resolution: resolution, isFinished: !isQueued
        )
    }

    private var outputFormatPicker: some View {
        Picker(localizer.t(L.Download.outputFormat), selection: formatBinding) {
            ForEach(DownloadFormatChoice.allCases) { format in
                Text(localizer.t(format.localizationKey)).tag(format)
            }
        }
    }

    private var subtitleStylePicker: some View {
        Picker(localizer.t(L.Download.subtitleStyle), selection: subtitleStyleBinding) {
            Text(localizer.t(L.Download.subtitleStyleBilingual)).tag(SubtitleStyle.bilingual.rawValue)
            Text(localizer.t(L.Download.subtitleStyleTranslationOnly)).tag(SubtitleStyle.chineseOnly.rawValue)
        }
    }

    private var subtitleStyleBinding: Binding<String> {
        Binding(
            get: { draft.subtitleStyle ?? workspace.defaultSubtitleStyle },
            set: { draft.subtitleStyle = $0 }
        )
    }

    private var recognitionPicker: some View {
        Picker(localizer.t(L.Library.recognitionMethod), selection: recognitionBinding) {
            ForEach(DownloadRecognitionChoice.allCases) { choice in
                Text(localizer.t(choice.localizationKey)).tag(choice)
            }
        }
    }

    /// Three plain choices instead of the pipeline's source kinds. "Automatic"
    /// keeps whatever source the item already had when that was not an
    /// explicit on-device or cloud choice.
    private var recognitionBinding: Binding<DownloadRecognitionChoice> {
        Binding(
            get: { Self.recognitionChoice(for: draft.subtitleSource) },
            set: { choice in
                switch choice {
                case .local:
                    draft.subtitleSource = SubtitleSourceKind.localASR.rawValue
                case .cloud:
                    draft.subtitleSource = SubtitleSourceKind.cloudASR.rawValue
                case .automatic:
                    let wasExplicit = Self.recognitionChoice(for: original.subtitleSource) != .automatic
                    draft.subtitleSource = wasExplicit ? nil : original.subtitleSource
                }
            }
        )
    }

    /// Which model recognizes the speech again. Picking another one makes the new pass
    /// recognize again; the earlier version keeps its subtitles and any edits to them.
    @ViewBuilder
    private var transcriptionModelPicker: some View {
        Picker(localizer.t(L.Models.reprocessPicker), selection: transcriptionModelBinding) {
            ForEach(transcriptionModelOptions) { option in
                Text(option.name).tag(option.id)
            }
        }
        if let note = transcriptionModelNote {
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var transcriptionModelOptions: [RecognitionModelOption] {
        RecognitionModelPresentation.reprocessOptions(
            installed: installedModels,
            original: original.transcriptionModel,
            currentModelName: currentModelName,
            { localizer.t($0) }
        )
    }

    private var currentModelName: String? {
        RecognitionModelPresentation.displayName(
            forModelID: workspace.currentTranscriptionModelID,
            custom: AddedRecognitionModels.shared.current(),
            { localizer.t($0) }
        )
    }

    private var transcriptionModelBinding: Binding<String> {
        Binding(
            get: { draft.transcriptionModel ?? "" },
            set: { draft.transcriptionModel = $0.isEmpty ? nil : $0 }
        )
    }

    /// Said only when this pass recognizes again.
    private var transcriptionModelNote: String? {
        guard workspace.reprocessPlan(itemID: itemID, draft: draft)?.steps.contains(.transcribe) == true else {
            return nil
        }
        let selected = draft.transcriptionModel ?? ""
        let originalIsMissing = !selected.isEmpty
            && selected == original.transcriptionModel
            && !installedModels.contains { $0.id == selected }
        if originalIsMissing {
            let current = currentModelName ?? localizer.t(L.Models.noModel)
            return localizer.t(L.Models.originalMissingUsesCurrent, current) + "\n" + localizer.t(L.Models.reprocessEditsNote)
        }
        return localizer.t(L.Models.reprocessEditsNote)
    }

    private static func recognitionChoice(for source: String?) -> DownloadRecognitionChoice {
        if source == SubtitleSourceKind.localASR.rawValue { return .local }
        if source == SubtitleSourceKind.cloudASR.rawValue { return .cloud }
        return .automatic
    }

    // MARK: What a new pass will do

    /// The steps a new pass will run, in words only. With nothing to run the
    /// group is not there and "Start" cannot be clicked.
    @ViewBuilder
    private var planSection: some View {
        if let plan = workspace.reprocessPlan(itemID: itemID, draft: draft), !plan.steps.isEmpty {
            Section(localizer.t(L.Library.reprocessImpact)) {
                ForEach(plan.steps, id: \.self) { step in
                    Text(LibraryDisplay.reprocessStepLabel(step, localizer: localizer))
                }
                if let reason = workspace.reprocessBlockerReason(for: plan, itemID: itemID) {
                    warning(reason)
                }
            }
        }
    }

    /// Why it cannot go on: only the symbol is orange, so the reason stays readable.
    private func warning(_ text: String) -> some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    // MARK: Buttons

    @ViewBuilder
    private var confirmButton: some View {
        if isQueued {
            Button(localizer.t(L.Common.done)) { applyQueuedOptions() }
        } else {
            Button(isWorking ? localizer.t(L.Library.creatingTask) : localizer.t(L.Library.createTask)) {
                startReprocess()
            }
            .disabled(isWorking || !workspace.canCreateReprocess(itemID: itemID, draft: draft))
        }
    }

    private func close() {
        workspace.dismissProcessingSheet()
        dismiss()
    }

    private func applyQueuedOptions() {
        // A subtitle file with or without its own-language subtitle is the same
        // "no subtitle processing" in the options; the choice tells them apart.
        let keepsChanged = subtitleChoice.keepsSourceSubtitle != ProcessingSubtitleChoice.keepsSourceSubtitle(original)
        guard draft != original || keepsChanged else {
            close()
            return
        }
        if workspace.applyQueuedOptions(
            draft, keepsSourceSubtitle: subtitleChoice.keepsSourceSubtitle, itemID: itemID
        ) {
            close()
        } else {
            errorText = localizer.t(L.Library.optionsNoLongerEditable)
        }
    }

    private func startReprocess() {
        guard !isWorking else { return }
        isWorking = true
        errorText = nil
        Task { @MainActor in
            switch await workspace.createReprocessTask(itemID: itemID, configuration: draft) {
            case .success:
                isWorking = false
                close()
            case .failure(let message):
                errorText = message
                isWorking = false
            }
        }
    }
}
