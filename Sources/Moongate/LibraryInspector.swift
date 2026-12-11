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
    @EnvironmentObject private var localizer: Localizer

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

    private var isActive: Bool { processing?.state.isActive == true }

    var body: some View {
        Form {
            informationSection
            filesSection
            tagsSection
            noteSection
            removalSection
        }
        .formStyle(.grouped)
        .task(id: note.text) {
            await saveNoteAfterPause()
        }
        .onChange(of: item.note) { _, saved in
            note.savedNoteChanged(to: saved)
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
            if let subtitles = LibraryDisplay.subtitleOutcome(processing?.configuration, localizer: localizer) {
                LabeledContent(localizer.t(L.Library.fieldSubtitles), value: subtitles)
            }
            Toggle(localizer.t(L.Library.pinVideo), isOn: pinnedBinding)
        }
    }

    private var pinnedBinding: Binding<Bool> {
        Binding(
            get: { item.isPinned },
            set: { pinned in workspace.setPinned(pinned, itemID: item.id) }
        )
    }

    // MARK: Files

    private var filesSection: some View {
        Section(localizer.t(L.Library.artifacts)) {
            let artifacts = item.latestVersion?.artifacts ?? []
            if artifacts.isEmpty {
                Text(localizer.t(L.Library.artifactPending))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(artifacts) { artifact in
                    LabeledContent {
                        Text(LibraryDisplay.fileSize(artifact.size) ?? "")
                            .monospacedDigit()
                    } label: {
                        Label(
                            LibraryDisplay.artifactLabel(artifact.role, localizer: localizer),
                            systemImage: LibraryDisplay.artifactSymbol(artifact.role)
                        )
                    }
                }
                Button(localizer.t(L.Library.revealInFinder)) {
                    workspace.revealInFinder(itemID: item.id)
                }
                .disabled(workspace.selectedFiles.revealURL == nil)
            }
        }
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

    private var removalSection: some View {
        Section {
            Button(localizer.t(L.Library.removeFromLibrary)) {
                workspace.removeFromLibrary(itemID: item.id)
            }
            .disabled(!workspace.canRemoveFromLibrary(itemID: item.id))
            .help(localizer.t(L.Library.removeHint))
            .accessibilityHint(localizer.t(L.Library.removeHint))

            // Files a running task still writes to cannot go to the Trash.
            Button(localizer.t(L.Library.moveToTrashEllipsis), role: .destructive) {
                requestTrash(item.id)
            }
            .disabled(isActive)
            .help(localizer.t(L.Library.trashHint))
            .accessibilityHint(localizer.t(L.Library.trashHint))
        } footer: {
            Text(localizer.t(L.Library.removeHint))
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
