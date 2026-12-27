import AppKit
import MoongateCore
import SwiftUI

/// The popover under ＋: the link field (or ⬇︎ for a video on this Mac), and
/// one row with what 添加 will make on the left ("简体中文字幕") and 添加 on
/// the right; Return adds too. The line names only what differs from the
/// usual (burned in, a lower quality, the two extras), and it is a menu for
/// the rare time something else is wanted; what it is set to is remembered.
/// HIG: a popover holds a small amount of functionality, and good defaults
/// mean people need not adjust anything before they start.
/// 1, 2 and 3 still start the video only, separate subtitles or burned-in
/// subtitles straight away, as before.
struct AddPopover: View {
    @Bindable var popover: AddPopoverModel
    let adds: AddQueue
    @ObservedObject var model: ViewModel
    /// Imports the chosen video files with the picked configuration.
    var importFiles: ([URL], QueuedProcessingConfiguration?) -> Void = { _, _ in }
    /// Hides the popover and asks for videos on this Mac instead of a link
    /// (File > Import Videos…). Nil leaves the button out.
    var chooseFiles: (() -> Void)?
    var addOnline: (([String]) async throws -> Void)?
    let receiveLinks: (String?) -> Void
    @State private var savingLink = false
    @State private var failed = false
    let close: () -> Void
    @EnvironmentObject private var localizer: Localizer
    @FocusState private var linkFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            linkSection
            if !popover.isImportingFiles, addOnline != nil {
                Toggle(localizer.t(L.Add.saveOnMac), isOn: $popover.saveVideo)
                    .toggleStyle(.switch)
                if !popover.saveVideo {
                    Text(localizer.t(L.Add.streamOnly))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if failed {
                    Text(localizer.t(L.Add.streamFailed))
                        .foregroundStyle(.orange)
                }
            }
            if popover.saveVideo && popover.recognitionProblem {
                recognitionNotice
            }
            if popover.saveVideo && popover.translationProblem != nil {
                translationNotice
            }
            buttons
        }
        .padding(Spacing.xl)
        .frame(width: 420)
        .disabled(savingLink)
        .background { if popover.saveVideo { numberShortcuts } }
        .onChange(of: popover.saveVideo) { failed = false }
        .onExitCommand(perform: close)
        .onAppear { linkFieldFocused = popover.isEditingLinks }
        .onChange(of: popover.options) { popover.clearTranslationProblem() }
        .onPasteCommand(of: [.url, .utf8PlainText, .plainText]) { _ in
            // The link field pastes for itself; this is for the rest.
            if let links = model.clipboardLinksForNewDownload() { receiveLinks(links) }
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
                    // Return adds, as the 添加 button does.
                    .onSubmit { if !popover.links.isEmpty { start() } }
                    .accessibilityLabel(localizer.t(L.Main.urlInputAccessibility))
                if let chooseFiles {
                    // A video already on this Mac instead of a link: the same
                    // choices follow once it is picked.
                    Button(action: chooseFiles) {
                        Image(systemName: "square.and.arrow.down")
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

    // MARK: What will be made

    /// What 添加 will make; it opens the choices.
    private var summaryMenu: some View {
        Menu {
            subtitlePicker
            if popover.options.subtitles {
                Picker(localizer.t(L.Add.subtitleDisplay), selection: $popover.options.burnsIn) {
                    Text(localizer.t(L.Add.switchable)).tag(false)
                    Text(localizer.t(L.Add.burned)).tag(true)
                }
                .pickerStyle(.inline)
            }
            if popover.showsQualityPicker {
                Picker(localizer.t(L.Download.quality), selection: $popover.options.resolution) {
                    ForEach(DownloadResolution.allCases) { resolution in
                        Text(localizer.t(resolution.localizationKey)).tag(resolution)
                    }
                }
            }
            if offersMore {
                Section { toggleRow }
            }
        } label: {
            Text(summary)
        }
        .menuStyle(.borderlessButton)
        .foregroundStyle(.secondary)
        .help(summary)
        .accessibilityLabel(localizer.t(L.Add.summaryAccessibility, summary))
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

    /// "简体中文字幕", "原文字幕 · 压进画面 · 720p画质 · 画面翻译": the
    /// subtitles always, the rest only when it is not the usual.
    private var summary: String {
        let options = popover.options
        var parts: [String] = []
        if options.subtitles {
            let language = options.targetLanguage.map { TranslationTargetLanguages.name(for: $0, localizer: localizer) }
                ?? localizer.t(L.Add.originalLanguage)
            parts.append(localizer.t(L.Add.summarySubtitles, language))
            if options.burnsIn { parts.append(localizer.t(L.Add.burned)) }
        } else {
            parts.append(localizer.t(popover.isImportingFiles ? L.Import.videoOnly : L.Add.videoOnly))
        }
        if popover.showsQualityPicker, options.resolution != .best {
            parts.append(localizer.t(L.Add.summaryQuality, localizer.t(options.resolution.localizationKey)))
        }
        if offersMore {
            if options.screenText { parts.append(localizer.t(L.ScreenText.optionTitle)) }
            if options.glosses, GlossAvailability.of(model.settings).isAvailable {
                parts.append(localizer.t(L.Glosses.optionTitle))
            }
        }
        return parts.joined(separator: " · ")
    }

    /// One menu for whether there are subtitles and in which language:
    /// the translations first, then the original, then none.
    private var subtitlePicker: some View {
        Picker(localizer.t(L.Add.subtitles), selection: subtitleSelection) {
            ForEach(TranslationTargetLanguages.choices(including: popover.options.targetLanguage), id: \.self) { code in
                Text(TranslationTargetLanguages.name(for: code, localizer: localizer))
                    .tag(SubtitleSelection.translated(code))
            }
            Divider()
            Text(localizer.t(L.Add.originalSubtitles)).tag(SubtitleSelection.original)
            Text(localizer.t(popover.isImportingFiles ? L.Import.videoOnly : L.Add.noSubtitles))
                .tag(SubtitleSelection.none)
        }
        .pickerStyle(.inline)
    }

    private enum SubtitleSelection: Hashable {
        case translated(String)
        case original
        case none
    }

    private var subtitleSelection: Binding<SubtitleSelection> {
        Binding(
            get: {
                guard popover.options.subtitles else { return .none }
                return popover.options.targetLanguage.map(SubtitleSelection.translated) ?? .original
            },
            set: { selection in
                switch selection {
                case .translated(let code):
                    popover.options.subtitles = true
                    popover.options.targetLanguage = code
                case .original:
                    popover.options.subtitles = true
                    popover.options.targetLanguage = nil
                case .none:
                    popover.options.subtitles = false
                }
            }
        )
    }

    // MARK: Buttons

    private var buttons: some View {
        HStack(spacing: Spacing.md) {
            if popover.saveVideo { summaryMenu }
            Spacer(minLength: Spacing.md)
            Button(localizer.t(popover.isImportingFiles ? L.Add.importButton : L.Add.addButton), action: start)
                .keyboardShortcut(.defaultAction)
                .disabled(!popover.isImportingFiles && popover.links.isEmpty)
        }
    }

    /// The two switches go with translated subtitles only.
    private var offersMore: Bool {
        popover.options.subtitles && (popover.options.offersScreenText || popover.options.offersGlosses)
    }

    /// 1, 2 and 3 start a choice at once, as before; not while the link
    /// field takes the keys.
    private var numberShortcuts: some View {
        ZStack {
            ForEach(AddChoice.allCases) { choice in
                Button(localizer.t(popover.titleKey(for: choice))) { pick(choice) }
                    .keyboardShortcut(
                        linkFieldFocused ? nil : KeyboardShortcut(KeyEquivalent(Character(String(choice.rawValue))), modifiers: [])
                    )
            }
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func start() {
        guard !savingLink else { return }
        if !popover.saveVideo, !popover.isImportingFiles, let addOnline {
            savingLink = true
            let links = popover.links
            Task {
                defer { savingLink = false }
                do { try await addOnline(links); close() }
                catch { failed = true }
            }
            return
        }
        model.hydrateCredentials()
        handle(popover.start(settings: model.settings))
    }

    private func pick(_ choice: AddChoice) {
        // A run reads the saved keys too; the check must see what it will see.
        model.hydrateCredentials()
        handle(popover.pick(choice, settings: model.settings))
    }

    private func handle(_ result: AddPopoverModel.Pick) {
        switch result {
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

    // MARK: 更多

    /// Menu items: a menu shows a switch as a checkmark.
    private var toggleRow: some View {
        Group {
            if popover.options.offersScreenText {
                Toggle(localizer.t(L.ScreenText.optionTitle), isOn: screenTextBinding)
                    .help(localizer.t(L.ScreenText.optionHelp))
            }
            if popover.options.offersGlosses {
                let availability = GlossAvailability.of(model.settings)
                Toggle(localizer.t(L.Glosses.optionTitle), isOn: glossesBinding(availability))
                    .disabled(!availability.isAvailable)
                    .help(localizer.t(availability.isAvailable ? L.Glosses.optionHelp : L.Glosses.unavailableHelp))
            }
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
