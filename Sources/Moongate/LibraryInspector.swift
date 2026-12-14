import AppKit
import MoongateCore
import SwiftUI

/// The trailing inspector: facts about the selected video, its files, tags
/// and a note, with the two ways of removing it at the bottom.
///
/// The host gives this view the item's id as its identity, so the note and
/// tag fields start fresh for every item. A note is saved a moment after
/// typing stops and when the inspector goes away. Merely showing an item
/// never writes anything.
struct LibraryInspector: View {
    let item: MoongateCore.LibraryItem
    let processing: ProcessingSummary?
    @ObservedObject var workspace: LibraryWorkspaceModel
    let requestTrash: (UUID) -> Void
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
        requestTrash: @escaping (UUID) -> Void
    ) {
        self.item = item
        self.processing = processing
        self.workspace = workspace
        self.requestTrash = requestTrash
        self._note = State(initialValue: NoteDraft(saved: item.note))
    }

    var body: some View {
        Form {
            informationSection
            filesSection
            tagsSection
            noteSection
            removalSection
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
            if note.isEdited { workspace.updateNote(note.text, itemID: item.id) }
        }
        .accessibilityLabel(localizer.t(L.Library.inspectorAccessibility))
    }

    // MARK: Information

    private var informationSection: some View {
        Section(localizer.t(L.Library.fileInformation)) {
            LabeledContent(
                localizer.t(L.Library.fieldStatus),
                value: LibraryDisplay.status(
                    processing,
                    details: workspace.queueDetails(for: item.id),
                    localizer: localizer
                ).text
            )
            LabeledContent(
                localizer.t(L.Library.fieldSource),
                value: LibraryDisplay.sourceSite(item) ?? localizer.t(L.Library.unknown)
            )
            LabeledContent(
                localizer.t(L.Library.fieldAdded),
                value: item.createdAt.formatted(date: .abbreviated, time: .shortened)
            )
            if let format = LibraryDisplay.videoFormat(item) {
                LabeledContent(localizer.t(L.Library.fieldFormat), value: format)
            }
            if let subtitles = BrowseWording.subtitleOutcome(processing?.configuration, localizer: localizer) {
                LabeledContent(localizer.t(L.Library.fieldSubtitles), value: subtitles)
            }
            if let recognitionModel = recognitionModelName {
                LabeledContent(localizer.t(L.Models.inspectorRecognition), value: recognitionModel)
            }
            platformSubtitleRows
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
            Toggle(localizer.t(L.Library.pinVideo), isOn: pinnedBinding)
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

    /// The video has its own subtitle in the translation language. While the task has not
    /// been told, it asks here without stopping the download; a finished version that used
    /// it can be translated with AI instead.
    @ViewBuilder
    private var platformSubtitleRows: some View {
        if let language = workspace.platformSubtitleQuestion(for: item.id) {
            LabeledContent {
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
            } label: {
                Text(PlatformSubtitleWording.question(language, localizer: localizer))
            }
        } else if workspace.canRetranslateWithAI(itemID: item.id) {
            LabeledContent {
                Button(localizer.t(L.PlatformSubtitles.retranslateWithAI)) {
                    workspace.retranslateWithAI(itemID: item.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } label: {
                Text(localizer.t(L.PlatformSubtitles.sourceLabel))
                    .foregroundStyle(.secondary)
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

    /// Every version and export with its size; the current version first and
    /// marked. An export, or an older version's files, can go to the Trash
    /// after a confirmation; the current version's video never can.
    @ViewBuilder
    private var filesSection: some View {
        let list = workspace.fileList(for: item.id)
        let versions = list?.versions.filter { !$0.files.isEmpty } ?? []
        if versions.isEmpty {
            Section(localizer.t(L.Library.artifacts)) {
                Text(localizer.t(L.Library.artifactPending))
                    .foregroundStyle(.secondary)
            }
        } else {
            ForEach(versions) { version in
                Section {
                    ForEach(version.files) { file in
                        fileRow(file)
                    }
                    if version.isCurrent {
                        Button(localizer.t(L.Library.revealInFinder)) {
                            workspace.revealInFinder(itemID: item.id)
                        }
                        .disabled(workspace.selectedFiles.revealURL == nil)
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
    }

    private func versionHeader(_ version: LibraryFileList.Version, isOnly: Bool) -> some View {
        HStack(spacing: 6) {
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
            Spacer(minLength: 8)
            if let total = LibraryDisplay.fileSize(version.totalSize), version.totalSize > 0 {
                Text(localizer.t(L.Files.total, total))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func fileRow(_ file: LibraryFileList.File) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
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

    private var tagsSection: some View {
        Section(localizer.t(L.Library.tags)) {
            ForEach(item.tags, id: \.self) { tag in
                HStack {
                    Label(tag, systemImage: "tag")
                    Spacer(minLength: 8)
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
            HStack {
                TextField("", text: $tagInput, prompt: Text(localizer.t(L.Library.addTag)))
                    .labelsHidden()
                    .onSubmit { addTag() }
                    .accessibilityLabel(localizer.t(L.Library.addTag))
                Button(localizer.t(L.Library.add)) { addTag() }
                    .disabled(tagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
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
        let draft = note.text
        guard note.isEdited else { return }
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard !Task.isCancelled else { return }
        workspace.updateNote(draft, itemID: item.id)
    }

    // MARK: Removal

    /// The one way to delete the video: its files go to the Trash and its
    /// record leaves the library; without files only the record goes.
    private var removalSection: some View {
        Section {
            // Files a running task still writes to cannot go to the Trash.
            Button(localizer.t(L.Library.moveToTrashEllipsis), role: .destructive) {
                requestTrash(item.id)
            }
            .disabled(!workspace.canMoveToTrash(itemID: item.id))
            .help(localizer.t(L.Library.trashHint))
            .accessibilityHint(localizer.t(L.Library.trashHint))
        }
    }
}

/// The text being typed and the saved note it started from. The same note can
/// be open in two inspectors; one that nobody typed in follows the saved note
/// and never writes its old text back.
struct NoteDraft: Equatable {
    var text: String
    private var saved: String

    init(saved: String?) {
        text = saved ?? ""
        self.saved = saved ?? ""
    }

    var isEdited: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines) != saved }

    mutating func savedNoteChanged(to note: String?) {
        let wasEdited = isEdited
        saved = note ?? ""
        if !wasEdited { text = saved }
    }
}
