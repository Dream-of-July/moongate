import AppKit
import MoongateCore
import SwiftUI

/// The trailing inspector: the selected video under its own title, where it
/// stands, its files, tags and a note. Deleting it is the menus' job.
///
/// The host gives this view the item's id as its identity, so the note and
/// tag fields start fresh for every item. A note is saved a moment after
/// typing stops and when the inspector goes away. Merely showing an item
/// never writes anything.
struct LibraryInspector: View {
    let item: MoongateCore.LibraryItem
    let processing: ProcessingSummary?
    @ObservedObject var workspace: LibraryWorkspaceModel
    /// Runs the video's fix the way its card would (`BrowseModel.perform`).
    let perform: (LibraryWorkspaceModel.ItemAction) -> Void
    @State private var note: NoteDraft
    @State private var tagInput = ""
    /// The export or older version waiting for the Trash confirmation.
    @State private var pendingRemoval: PendingRemoval?
    /// What the subtitle document records about the song lyrics this version used.
    @State private var lyricsReference: SubtitleDocument.LyricsReference?
    @EnvironmentObject private var localizer: Localizer

    struct PendingRemoval: Equatable {
        let removal: LibraryFileList.Removal
        /// All files of an older version, not one export.
        let isWholeVersion: Bool
    }

    init(
        item: MoongateCore.LibraryItem,
        processing: ProcessingSummary?,
        workspace: LibraryWorkspaceModel,
        perform: @escaping (LibraryWorkspaceModel.ItemAction) -> Void
    ) {
        self.item = item
        self.processing = processing
        self.workspace = workspace
        self.perform = perform
        self._note = State(initialValue: NoteDraft(saved: item.note))
    }

    var body: some View {
        Form {
            informationSection
            filesSection
            tagsSection
            noteSection
        }
        .formStyle(.grouped)
        .confirmationDialog(
            confirmationTitle(pendingRemoval),
            isPresented: removalConfirmation,
            presenting: pendingRemoval
        ) { pending in
            Button(localizer.t(L.Library.moveToTrash), role: .destructive) {
                workspace.removeFiles(pending.removal, itemID: item.id)
            }
            Button(localizer.t(L.Common.cancel), role: .cancel) {}
        } message: { _ in
            Text(localizer.t(L.Files.confirmDetail))
        }
        .task(id: note.text) {
            await saveNoteAfterPause()
        }
        .onChange(of: item.note) { _, saved in
            note.savedNoteChanged(to: saved)
        }
        .task(id: lyricsReferenceKey) {
            lyricsReference = lyricsReferenceKey == nil ? nil : await workspace.lyricsReferenceRecord(itemID: item.id)
        }
        .onDisappear {
            flushNote()
        }
        .accessibilityLabel(localizer.t(L.Library.inspectorAccessibility))
    }

    // MARK: Information

    /// Headed by the video's title, so it is clear which video this is about.
    private var informationSection: some View {
        Section {
            statusRows
            // An imported video has no site; a row saying "unknown" would read as a fault.
            if let site = LibraryDisplay.sourceSite(item) {
                LabeledContent(localizer.t(L.Library.fieldSource), value: site)
            }
            LabeledContent(
                localizer.t(L.Library.fieldAdded),
                value: item.createdAt.formatted(date: .abbreviated, time: .shortened)
            )
            subtitleRow
            if let recognitionModel = recognitionModelName {
                LabeledContent(localizer.t(L.Models.inspectorRecognition), value: recognitionModel)
            }
            platformSubtitleQuestionRow
            lyricsReferenceRows
            if workspace.burnedVideoLacksRevisions(itemID: item.id) {
                LabeledContent {
                    Button(localizer.t(L.Revisions.regenerate)) { workspace.exportBurnedVideo(itemID: item.id) }
                        .disabled(workspace.exportOptions(for: item.id)?.canBurn != true)
                } label: {
                    Text(localizer.t(L.Revisions.staleBurn))
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(item.title)
                .lineLimit(2)
        }
    }

    // MARK: Status

    /// Nothing for a finished video, unless it still has something to say. A
    /// video that needs the person says why, with the one button that helps.
    @ViewBuilder
    private var statusRows: some View {
        switch InspectorStatusRow.make(
            card: statusCard,
            action: workspace.primaryAction(for: item.id),
            asksForSubtitleChoice: workspace.platformSubtitleQuestion(for: item.id) != nil
        ) {
        case .hidden:
            EmptyView()
        case .note(let text):
            Text(text)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .progress(let status, let text):
            LibraryStatusLabel(status: status, text: text, lineLimit: 2)
        case .problem(let status, let message, let fix):
            VStack(alignment: .leading, spacing: Spacing.md) {
                // The reason is read, so it is in the primary colour; only the symbol is orange.
                Label {
                    Text(message)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: status.symbol)
                        .foregroundStyle(status.tone == .warning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                        .accessibilityHidden(true)
                }
                if let fix {
                    Button(LibraryDisplay.actionTitle(
                        fix, componentsOutdated: workspace.componentsAreOutdated(for: item.id), localizer: localizer
                    )) { perform(fix) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    /// The video as its card sees it: the same status, failure and note.
    private var statusCard: ItemCard {
        BrowseModel.card(
            for: item,
            processing: processing,
            details: workspace.queueDetails(for: item.id),
            exporting: BrowseModel.exportingActivity(for: item.id, in: workspace, localizer: localizer),
            localizer: localizer
        )
    }

    // MARK: Subtitles

    /// What the subtitles came out as. When the translation is the video's own
    /// subtitle, the way to translate with AI instead sits on the same row.
    @ViewBuilder
    private var subtitleRow: some View {
        if let subtitles = BrowseWording.subtitleOutcome(
            processing?.configuration, namesLyrics: lyricsReferenceKey == nil, localizer: localizer
        ) {
            if workspace.platformSubtitleQuestion(for: item.id) == nil, workspace.canRetranslateWithAI(itemID: item.id) {
                LabeledContent {
                    Button(localizer.t(L.PlatformSubtitles.retranslateWithAI)) {
                        workspace.retranslateWithAI(itemID: item.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } label: {
                    Text(localizer.t(L.Library.fieldSubtitles))
                    Text(subtitles)
                }
            } else {
                LabeledContent(localizer.t(L.Library.fieldSubtitles), value: subtitles)
            }
        }
    }

    /// The model that made the subtitles: the one that ran, or for a version that reused
    /// them, the one that made them. Shown only under a name the person knows.
    private var recognitionModelName: String? {
        RecognitionModelPresentation.displayName(
            forModelID: processing?.actualModels.transcription ?? processing?.configuration.transcriptionModel,
            custom: AddedRecognitionModels.shared.current(),
            { localizer.t($0) }
        )
    }

    /// The video has its own subtitle in the translation language, and its task
    /// waits to be told whether to use it. It asks here without stopping the download.
    @ViewBuilder
    private var platformSubtitleQuestionRow: some View {
        if let language = workspace.platformSubtitleQuestion(for: item.id) {
            VStack(alignment: .leading, spacing: Spacing.md) {
                Text(PlatformSubtitleWording.question(language, localizer: localizer))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Spacing.sm) {
                    Button(localizer.t(L.PlatformSubtitles.useOwn)) {
                        workspace.choosePlatformSubtitle(.platform, itemID: item.id)
                    }
                    Button(localizer.t(L.PlatformSubtitles.useAI)) {
                        workspace.choosePlatformSubtitle(.ai, itemID: item.id)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    /// Which version's lyrics record to read: nil when the latest version used none.
    private var lyricsReferenceKey: String? {
        guard let version = item.latestVersion, version.processing.configuration.usedLyricsReference else { return nil }
        return [version.id.uuidString, version.processing.configuration.lyricsReference ?? ""].joined(separator: "|")
    }

    /// The translation was checked against a song's public lyrics: how many lines that
    /// changed, and a way to translate again without them.
    @ViewBuilder
    private var lyricsReferenceRows: some View {
        if lyricsReferenceKey != nil {
            LabeledContent {
                if workspace.canRetranslateWithoutLyrics(itemID: item.id) {
                    Button(localizer.t(L.Lyrics.retranslateWithout)) {
                        workspace.retranslateWithoutLyrics(itemID: item.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } label: {
                Text(LyricsReferenceWording.inspectorLine(lyricsReference, localizer: localizer))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var pinnedBinding: Binding<Bool> {
        Binding(
            get: { item.isPinned },
            set: { pinned in workspace.setPinned(pinned, itemID: item.id) }
        )
    }

    // MARK: Files

    /// Every version with its size; the current version first. Only what a
    /// person can use is listed: the video, the video with burned subtitles and
    /// subtitle files. The app's own files still count in the total. An export,
    /// or an older version's files, can go to the Trash after a confirmation;
    /// the current version's video never can. Without files there is no group.
    @ViewBuilder
    private var filesSection: some View {
        let list = workspace.fileList(for: item.id)
        let versions = list?.versions.filter { !$0.files.isEmpty } ?? []
        ForEach(versions) { version in
            Section {
                ForEach(version.files.filter(\.isListedInInspector)) { file in
                    fileRow(file)
                }
                if version.isCurrent {
                    Button(localizer.t(L.Library.revealInFinder)) {
                        workspace.revealInFinder(itemID: item.id)
                    }
                    // Also beside the player, whose video need not be the selected one.
                    .disabled(workspace.fileStatus(for: item.id).revealURL == nil)
                } else if let removal = version.removal {
                    Button(localizer.t(L.Files.moveVersionToTrash), role: .destructive) {
                        pendingRemoval = PendingRemoval(removal: removal, isWholeVersion: true)
                    }
                }
            } header: {
                versionHeader(version, isOnly: versions.count == 1)
            }
        }
    }

    private func versionHeader(_ version: LibraryFileList.Version, isOnly: Bool) -> some View {
        HStack(spacing: Spacing.sm) {
            // Versions are told apart by when they were made; the current one
            // says so, and a video with one version keeps the plain title.
            if isOnly {
                Text(localizer.t(L.Library.artifacts))
            } else if version.isCurrent {
                Text(localizer.t(L.Files.current))
            } else {
                Text(localizer.t(
                    L.Files.version,
                    version.createdAt.formatted(date: .abbreviated, time: .shortened)
                ))
            }
            Spacer(minLength: Spacing.md)
            if let total = LibraryDisplay.fileSize(version.totalSize), version.totalSize > 0 {
                Text(localizer.t(L.Files.total, total))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func fileRow(_ file: LibraryFileList.File) -> some View {
        LabeledContent {
            HStack(spacing: Spacing.sm) {
                Text(LibraryDisplay.fileSize(file.size) ?? "")
                    .monospacedDigit()
                if let removal = file.removal {
                    Button {
                        pendingRemoval = PendingRemoval(removal: removal, isWholeVersion: false)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help(localizer.t(L.Files.moveExportToTrash))
                    .accessibilityLabel(localizer.t(L.Files.moveExportToTrash))
                }
            }
        } label: {
            Label(
                LibraryDisplay.artifactLabel(file, localizer: localizer),
                systemImage: LibraryDisplay.artifactSymbol(file.role)
            )
            .help(file.name)
        }
    }

    private var removalConfirmation: Binding<Bool> {
        Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
    }

    private func confirmationTitle(_ pending: PendingRemoval?) -> String {
        localizer.t(pending?.isWholeVersion == true ? L.Files.confirmVersionTitle : L.Files.confirmExportTitle)
    }

    // MARK: Tags

    /// Pinning first: like tags, it is how a person files the video. Return adds
    /// a tag; there is no separate button for it.
    private var tagsSection: some View {
        Section(localizer.t(L.Library.tags)) {
            Toggle(localizer.t(L.Library.pinVideo), isOn: pinnedBinding)
            ForEach(item.tags, id: \.self) { tag in
                HStack {
                    Label(tag, systemImage: "tag")
                    Spacer(minLength: Spacing.md)
                    Button {
                        workspace.removeTag(tag, itemID: item.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(localizer.t(L.Library.removeTag, tag))
                    .accessibilityLabel(localizer.t(L.Library.removeTag, tag))
                }
            }
            TextField("", text: $tagInput, prompt: Text(localizer.t(L.Library.addTag)))
                .labelsHidden()
                .onSubmit { addTag() }
                .accessibilityLabel(localizer.t(L.Library.addTag))
        }
    }

    private func addTag() {
        workspace.addTag(tagInput, itemID: item.id)
        tagInput = ""
    }

    // MARK: Note

    private var noteSection: some View {
        Section(localizer.t(L.Library.note)) {
            TextEditor(text: $note.text)
                .font(.body)
                .frame(minHeight: 88)
                .scrollContentBackground(.hidden)
                .accessibilityLabel(localizer.t(L.Library.note))
        }
    }

    /// Runs again for every edit; only the last one, after a short pause, is
    /// written. An unchanged note returns before waiting.
    private func saveNoteAfterPause() async {
        guard note.isEdited else { return }
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard !Task.isCancelled else { return }
        flushNote()
    }

    private func flushNote() {
        guard let submission = note.takeEdit() else { return }
        workspace.updateNote(submission.text, itemID: item.id) { saved, succeeded in
            note.saveFinished(submission, saved: saved, succeeded: succeeded)
        }
    }
}

/// The text being typed and the saved note it started from. The same note can
/// be open in two inspectors; one that nobody typed in follows the saved note
/// and never writes its old text back.
struct NoteDraft: Equatable {
    struct Submission: Equatable {
        let id = UUID()
        let text: String
    }

    var text: String
    private var saved: String
    private var submitted: Submission?

    init(saved: String?) {
        text = saved ?? ""
        self.saved = saved ?? ""
    }

    private var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isEdited: Bool {
        trimmedText != (submitted?.text ?? saved.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The last requested write is the baseline while its result is pending.
    /// Returning to the original saved text can therefore require a new write.
    mutating func takeEdit() -> Submission? {
        guard isEdited else { return nil }
        let submission = Submission(text: trimmedText)
        submitted = submission
        return submission
    }

    mutating func savedNoteChanged(to note: String?) {
        let preserveTyping = submitted != nil || isEdited
        saved = note ?? ""
        if !preserveTyping { showSaved() }
    }

    mutating func saveFinished(_ submission: Submission, saved note: String?, succeeded: Bool) {
        guard submitted == submission else { return }
        let wasEdited = isEdited
        submitted = nil
        guard succeeded else { return }
        saved = note ?? ""
        if !wasEdited { showSaved() }
    }

    /// Notes are saved trimmed. A line break or space just typed at the end
    /// stays: the next words go after it.
    private mutating func showSaved() {
        if trimmedText != saved.trimmingCharacters(in: .whitespacesAndNewlines) { text = saved }
    }
}

/// Saves from the inspectors are requested on the main actor. Serialize them
/// through both the store write and reload, including saves on disappearance.
@MainActor
final class NoteSaveQueue {
    private var tail: Task<Void, Never>?
    private var pendingCount = 0

    var hasPending: Bool { pendingCount > 0 }

    @discardableResult
    func enqueue(_ save: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        pendingCount += 1
        let task = Task {
            await previous?.value
            await save()
            pendingCount -= 1
        }
        tail = task
        return task
    }
}
