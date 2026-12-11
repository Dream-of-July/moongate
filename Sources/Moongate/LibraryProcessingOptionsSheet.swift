import MoongateCore
import SwiftUI

/// Options for one item: either a task that has not started yet, or a new
/// pass over a finished video.
///
/// The sheet uses the same words as New Download: one "Subtitles" choice,
/// everything else under More Options. It edits its own copy of the options,
/// taken once for the item it was opened for, so a change of selection
/// behind the sheet cannot swap or reset what is being edited. Cancel throws
/// the copy away; the confirming button applies it.
struct ProcessingOptionsSheet: View {
    let item: MoongateCore.LibraryItem
    let mode: LibraryWorkspaceModel.ProcessingSheet
    @ObservedObject var workspace: LibraryWorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var localizer: Localizer
    @State private var draft: LibraryProcessingConfiguration
    @State private var moreOptionsExpanded = false
    @State private var isWorking = false
    @State private var errorText: String?
    private let original: LibraryProcessingConfiguration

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
    }

    private var isQueued: Bool {
        if case .queued = mode { return true }
        return false
    }

    private var itemID: UUID { mode.itemID }

    private var subtitleMode: ChineseSubtitleMode {
        ChineseSubtitleMode(rawValue: draft.subtitleMode ?? "") ?? .off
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
                    Label(errorText, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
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
            Picker(localizer.t(L.Download.subtitleResult), selection: subtitleModeBinding) {
                Text(localizer.t(LibraryDisplay.subtitleOutcomeKey(.off))).tag(ChineseSubtitleMode.off)
                Text(localizer.t(LibraryDisplay.subtitleOutcomeKey(.burnOriginal))).tag(ChineseSubtitleMode.burnOriginal)
                Text(localizer.t(LibraryDisplay.subtitleOutcomeKey(.srtOnly))).tag(ChineseSubtitleMode.srtOnly)
                Text(localizer.t(LibraryDisplay.subtitleOutcomeKey(.burnIn))).tag(ChineseSubtitleMode.burnIn)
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

    private var subtitleModeBinding: Binding<ChineseSubtitleMode> {
        Binding(
            get: { subtitleMode },
            set: { draft.subtitleMode = $0.rawValue }
        )
    }

    // MARK: More options

    private var moreOptionsSection: some View {
        Section {
            DisclosureGroup(localizer.t(L.Download.moreOptions), isExpanded: $moreOptionsExpanded) {
                qualityPicker
                outputFormatPicker
                if subtitleMode.requiresTranslation {
                    targetLanguagePicker
                    if subtitleMode.requiresBurner {
                        subtitleStylePicker
                    }
                }
                if subtitleMode != .off {
                    recognitionPicker
                }
            }
        }
    }

    private struct QualityOption: Identifiable {
        let selector: String
        let key: String
        var id: String { selector }
    }

    private static let qualityOptions: [QualityOption] = [
        QualityOption(selector: "best", key: L.Download.qualityBestAvailable),
        QualityOption(selector: "bv*[height<=1080]+ba/b[height<=1080]", key: L.Download.quality1080p),
        QualityOption(selector: "bv*[height<=720]+ba/b[height<=720]", key: L.Download.quality720p),
    ]

    /// A task that already picked an exact format keeps it under its own
    /// entry, so the menu never opens with nothing selected.
    private var currentQualityOutsideList: String? {
        guard let current = original.quality, !current.isEmpty,
              !Self.qualityOptions.contains(where: { $0.selector == current }) else {
            return nil
        }
        return current
    }

    private var qualityPicker: some View {
        Picker(localizer.t(L.Download.quality), selection: qualityBinding) {
            if let current = currentQualityOutsideList {
                Text(localizer.t(L.Library.keepCurrentQuality)).tag(current)
            }
            ForEach(Self.qualityOptions) { option in
                Text(localizer.t(option.key)).tag(option.selector)
            }
        }
    }

    private var qualityBinding: Binding<String> {
        Binding(
            get: { draft.quality ?? "best" },
            set: { draft.quality = $0 }
        )
    }

    private var outputFormatPicker: some View {
        Picker(localizer.t(L.Download.outputFormat), selection: outputFormatBinding) {
            Text(localizer.t(L.Download.outputOriginal)).tag(OutputFormat.original.rawValue)
            Text(localizer.t(L.Download.outputMP4H264)).tag(OutputFormat.mp4H264.rawValue)
            Text(localizer.t(L.Download.outputMP4H265)).tag(OutputFormat.mp4H265.rawValue)
            Text(localizer.t(L.Download.outputMKV)).tag(OutputFormat.mkv.rawValue)
        }
    }

    private var outputFormatBinding: Binding<String> {
        Binding(
            get: { draft.outputFormat ?? OutputFormat.original.rawValue },
            set: { draft.outputFormat = $0 }
        )
    }

    private static let listedTargetLanguages: [String] = ["zh-Hans", "zh-Hant", "en"]

    private var targetLanguagePicker: some View {
        let current = draft.targetLanguage ?? workspace.defaultTargetLanguage
        return Picker(localizer.t(L.Download.targetLanguage), selection: targetLanguageBinding) {
            Text(localizer.t(L.Download.languageChineseSimplified)).tag("zh-Hans")
            Text(localizer.t(L.Download.languageChineseTraditional)).tag("zh-Hant")
            Text(localizer.t(L.Download.languageEnglish)).tag("en")
            if !Self.listedTargetLanguages.contains(current) {
                Text(current).tag(current)
            }
        }
    }

    private var targetLanguageBinding: Binding<String> {
        Binding(
            get: { draft.targetLanguage ?? workspace.defaultTargetLanguage },
            set: { draft.targetLanguage = $0 }
        )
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

    private static func recognitionChoice(for source: String?) -> DownloadRecognitionChoice {
        if source == SubtitleSourceKind.localASR.rawValue { return .local }
        if source == SubtitleSourceKind.cloudASR.rawValue { return .cloud }
        return .automatic
    }

    // MARK: What a new pass will do

    private var planSection: some View {
        Section {
            if let plan = workspace.reprocessPlan(itemID: itemID, draft: draft) {
                ForEach(plan.steps, id: \.self) { step in
                    Label(
                        LibraryDisplay.reprocessStepLabel(step, localizer: localizer),
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                }
                if let reason = workspace.reprocessBlockerReason(for: plan, itemID: itemID) {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            } else {
                Text(localizer.t(L.Library.reprocessNoPlan))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(localizer.t(L.Library.reprocessImpact))
        } footer: {
            Text(localizer.t(L.Library.reprocessNoOverwrite))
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
        guard draft != original else {
            close()
            return
        }
        if workspace.applyQueuedOptions(draft, itemID: itemID) {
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
