import AppKit
import MoongateCore
import SwiftUI

/// The popover under ＋: the links, three choices side by side with none
/// picked, and one quiet row for language and quality. Picking a choice,
/// by click or by 1, 2 or 3, starts at once and closes it.
struct AddPopover: View {
    @Bindable var popover: AddPopoverModel
    let adds: AddQueue
    @ObservedObject var model: ViewModel
    /// Shown as a sheet on a video's page: a sheet needs its own way out.
    var isSheet = false
    /// Imports the chosen video files with the picked configuration.
    var importFiles: ([URL], QueuedProcessingConfiguration?) -> Void = { _, _ in }
    /// Closes the popover and asks for videos on this Mac instead of a link
    /// (File > Import Videos…). Nil leaves the button out.
    var chooseFiles: (() -> Void)?
    let close: () -> Void
    @EnvironmentObject private var localizer: Localizer
    @FocusState private var linkFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            linkSection
            choices
            if popover.recognitionProblem {
                recognitionNotice
            }
            if popover.translationProblem != nil {
                translationNotice
            }
            secondaryOptions
            if isSheet {
                HStack {
                    Spacer()
                    Button(localizer.t(L.Common.cancel), action: close)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(Spacing.xl)
        .frame(width: 480)
        .onAppear { linkFieldFocused = popover.isEditingLinks }
        .onChange(of: popover.options) { popover.clearTranslationProblem() }
        .onPasteCommand(of: [.url, .utf8PlainText, .plainText]) { _ in
            // The link field pastes for itself; this is for the rest.
            if let links = model.clipboardLinksForNewDownload() { popover.append(links) }
        }
    }

    // MARK: Links

    @ViewBuilder
    private var linkSection: some View {
        if popover.isImportingFiles {
            HStack(spacing: Spacing.md) {
                Image(systemName: "film")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(fileSummary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(popover.files.map(\.lastPathComponent).joined(separator: "\n"))
                Spacer(minLength: 0)
            }
        } else if popover.isEditingLinks {
            HStack(alignment: .top, spacing: Spacing.sm) {
                TextField(localizer.t(L.Download.linkPlaceholder), text: $popover.linkText, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .focused($linkFieldFocused)
                    .onSubmit {
                        // Return leaves the field, so the number keys choose again.
                        if !popover.links.isEmpty { popover.isEditingLinks = false }
                    }
                    .accessibilityLabel(localizer.t(L.Main.urlInputAccessibility))
                if let chooseFiles {
                    // A video already on this Mac instead of a link: the same
                    // choices follow once it is picked.
                    Button(action: chooseFiles) {
                        Image(systemName: "folder")
                    }
                    .help(localizer.t(L.Import.fromMac))
                    .accessibilityLabel(localizer.t(L.Import.fromMac))
                }
            }
        } else {
            HStack(spacing: Spacing.md) {
                Image(systemName: "link")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(linkSummary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(popover.links.joined(separator: "\n"))
                Spacer(minLength: Spacing.md)
                Button(localizer.t(L.Add.editLinks)) {
                    popover.isEditingLinks = true
                    linkFieldFocused = true
                }
                .buttonStyle(.link)
            }
        }
    }

    private var fileSummary: String {
        let files = popover.files
        if files.count == 1, let only = files.first { return only.lastPathComponent }
        return localizer.t(L.Import.fileCount, files.count)
    }

    private var linkSummary: String {
        let links = popover.links
        if links.count == 1, let only = links.first { return only }
        return localizer.t(L.Download.linkCount, links.count)
    }

    // MARK: Choices

    private var choices: some View {
        HStack(spacing: Spacing.md) {
            ForEach(AddChoice.allCases) { choice in
                choiceButton(choice)
            }
        }
    }

    private func choiceButton(_ choice: AddChoice) -> some View {
        let number = Character(String(choice.rawValue))
        return Button { pick(choice) } label: {
            VStack(spacing: Spacing.xs) {
                Image(systemName: choice.symbol)
                    .font(.title2)
                    .frame(height: 28)
                    .accessibilityHidden(true)
                Text(localizer.t(popover.titleKey(for: choice)))
                    .font(.callout.weight(.medium))
                Text(localizer.t(choice.detailKey))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Text(String(number))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Spacing.sm)
                    .overlay(Capsule().strokeBorder(.tertiary))
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 116)
            .padding(.vertical, Spacing.md)
            .padding(.horizontal, Spacing.sm)
            .contentShape(.rect)
        }
        .buttonStyle(AddChoiceButtonStyle())
        // Number keys would type into the link field while it is being edited.
        .keyboardShortcut(linkFieldFocused ? nil : KeyboardShortcut(KeyEquivalent(number), modifiers: []))
        .disabled(!popover.isImportingFiles && popover.links.isEmpty)
        .help(localizer.t(L.Add.choiceShortcut, choice.rawValue))
        .accessibilityHint(localizer.t(L.Add.choiceShortcut, choice.rawValue))
    }

    private func pick(_ choice: AddChoice) {
        // A run reads the saved keys too; the check must see what it will see.
        model.hydrateCredentials()
        switch popover.pick(choice, settings: model.settings) {
        case .start(let links, let configuration):
            adds.add(links, configuration: configuration)
            close()
        case .importFiles(let files, let configuration):
            close()
            importFiles(files, configuration)
        case .needsTranslationSetup, .needsRecognitionSetup:
            break
        case .unavailable, .noLinks:
            NSSound.beep()
        }
    }

    // MARK: Translation not set up

    private var translationNotice: some View {
        HStack(spacing: Spacing.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(localizer.t(L.Add.translationNotReady))
                .font(.callout)
            Spacer(minLength: Spacing.md)
            Button(localizer.t(L.Download.actionTranslationSettings)) {
                model.openSettings(paneID: "aiServices")
                close()
            }
        }
    }

    // MARK: Recognition not set up

    private var recognitionNotice: some View {
        HStack(spacing: Spacing.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(localizer.t(L.Import.recognitionNotReady))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Spacing.md)
            Button(localizer.t(L.Import.openRecognitionSettings)) {
                model.openLocalASRSettings()
                close()
            }
        }
    }

    // MARK: Language and quality

    /// Pickers on one row, the checkboxes on their own row under them: next
    /// to the pickers there was no room, so a title wrapped ("画面 / 翻译"),
    /// and the English titles are longer still.
    private var secondaryOptions: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            pickerRow
            if popover.options.offersScreenText || popover.options.offersGlosses {
                toggleRow
            }
        }
        .controlSize(.small)
        .font(.callout)
        .foregroundStyle(.secondary)
        .alert(
            localizer.t(L.ScreenText.consentTitle),
            isPresented: $popover.isAskingScreenTextConsent
        ) {
            Button(localizer.t(L.ScreenText.consentAllow)) { answerScreenTextConsent(.allowScreenshots) }
            Button(localizer.t(L.ScreenText.consentTextOnly)) { answerScreenTextConsent(.textOnly) }
            Button(localizer.t(L.ScreenText.consentCancel), role: .cancel) {}
        } message: {
            Text(localizer.t(L.ScreenText.consentMessage))
        }
    }

    private var pickerRow: some View {
        HStack(spacing: Spacing.xl) {
            Picker(localizer.t(L.Add.translateInto), selection: $popover.options.targetLanguage) {
                ForEach(
                    TranslationTargetLanguages.choices(including: popover.options.targetLanguage), id: \.self
                ) { code in
                    Text(TranslationTargetLanguages.name(for: code, localizer: localizer)).tag(Optional(code))
                }
                Divider()
                Text(localizer.t(L.Add.noTranslation)).tag(String?.none)
            }
            .fixedSize()
            if popover.showsQualityPicker {
                Picker(localizer.t(L.Download.quality), selection: $popover.options.resolution) {
                    ForEach(DownloadResolution.allCases) { resolution in
                        Text(localizer.t(resolution.localizationKey)).tag(resolution)
                    }
                }
                .fixedSize()
            }
            Spacer(minLength: 0)
        }
    }

    private var toggleRow: some View {
        HStack(spacing: Spacing.xl) {
            if popover.options.offersScreenText {
                Toggle(localizer.t(L.ScreenText.optionTitle), isOn: screenTextBinding)
                    .toggleStyle(.checkbox)
                    .lineLimit(1)
                    .fixedSize()
                    .help(localizer.t(L.ScreenText.optionHelp))
            }
            if popover.options.offersGlosses {
                let availability = GlossAvailability.of(model.settings)
                Toggle(localizer.t(L.Glosses.optionTitle), isOn: glossesBinding(availability))
                    .toggleStyle(.checkbox)
                    .lineLimit(1)
                    .fixedSize()
                    .disabled(!availability.isAvailable)
                    .help(localizer.t(availability.isAvailable ? L.Glosses.optionHelp : L.Glosses.unavailableHelp))
            }
            Spacer(minLength: 0)
        }
    }

    /// Switching on asks first when screenshots would be uploaded and the
    /// person has not agreed yet; the toggle only moves once they answered.
    private var screenTextBinding: Binding<Bool> {
        Binding(
            get: { popover.options.screenText },
            set: { popover.setScreenText($0, settings: model.settings) }
        )
    }

    /// Off and disabled while the translation service cannot look things up;
    /// what the person chose before is kept for when it can.
    private func glossesBinding(_ availability: GlossAvailability) -> Binding<Bool> {
        Binding(
            get: { popover.options.glosses && availability.isAvailable },
            set: { popover.options.glosses = $0 }
        )
    }

    private func answerScreenTextConsent(_ answer: AddPopoverModel.ScreenTextConsentAnswer) {
        model.storeScreenTextConsent(popover.answerScreenTextConsent(answer, settings: model.settings))
    }
}

/// A plain tile: the popover is the glass, the choices sit on it.
/// Under Increase Contrast each tile also gets a visible edge.
private struct AddChoiceButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .fill(fill(isPressed: configuration.isPressed))
            )
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                }
            }
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { isHovered = $0 }
    }

    private func fill(isPressed: Bool) -> Color {
        if isPressed { return Color.primary.opacity(0.16) }
        if isHovered, isEnabled { return Color.primary.opacity(0.1) }
        return Color.primary.opacity(0.05)
    }
}
