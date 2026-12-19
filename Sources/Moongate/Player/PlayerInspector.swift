import AppKit
import MoongateCore
import SwiftUI

enum PlayerInspectorTab: String, CaseIterable {
    case transcript
    /// The on-screen translations and term glosses, for a video that has them.
    case screenText
    case info

    /// The tabs to offer. Without screen text the inspector is what it
    /// always was: the transcript and the information.
    static func available(hasScreenText: Bool) -> [PlayerInspectorTab] {
        hasScreenText ? [.transcript, .screenText, .info] : [.transcript, .info]
    }

    /// The tab to show for the remembered one: a video without screen text
    /// shows its transcript instead.
    func shown(hasScreenText: Bool) -> PlayerInspectorTab {
        self == .screenText && !hasScreenText ? .transcript : self
    }

    var titleKey: String {
        switch self {
        case .transcript: return L.Subtitles.transcriptTab
        case .screenText: return L.ScreenText.listTab
        case .info: return L.Subtitles.infoTab
        }
    }

    /// The tab as a symbol, as Finder's and Xcode's inspectors show theirs; its title
    /// is the tooltip and what screen readers say. The transcript is the same symbol
    /// as the toolbar button that opens it.
    var systemImage: String {
        switch self {
        case .transcript: return "text.quote"
        case .screenText: return "text.viewfinder"
        case .info: return "info.circle"
        }
    }
}

/// What the transcript may do to the subtitle (M3c): whether it can be
/// corrected now, and how a correction is saved.
struct TranscriptEditing {
    var canEdit: Bool
    /// Why it cannot be corrected now, when waiting would help: said at the
    /// top of the context menu, whose items are greyed out.
    var lockHelp: String? = nil
    var draftScope: TranscriptFileReads.DraftScope? = nil
    var keepsDraftWhileReading = false
    var ownsRead: @MainActor () -> Bool = { false }
    var save: (SubtitleRevisionChange) -> Void

    @MainActor var canAct: Bool { canEdit && ownsRead() }

    static let readOnly = TranscriptEditing(canEdit: false, save: { _ in })

    /// `lockHelp` as a string table key: what is worth waiting for. The clock
    /// repair holds corrections for as long as it takes, so it says so too.
    static func lockHelpKey(canEdit: Bool, lock: ScreenTextEditing.Lock?) -> String? {
        guard !canEdit else { return nil }
        switch lock {
        case .busy: return L.Revisions.busy
        case .retiming: return L.Revisions.retiming
        case .unavailable, nil: return nil
        }
    }
}

/// The player page's inspector: the transcript, or the video's information.
struct PlayerInspector<Info: View>: View {
    let session: PlaybackSession
    var editing: TranscriptEditing = .readOnly
    var screenTextEditing: ScreenTextEditing = .readOnly
    /// The task still making the subtitles, if one runs.
    var subtitlesInProgress: TranscriptProgress? = nil
    /// Opens Reprocess for a video without subtitles; nil when it cannot be reprocessed.
    var reprocess: (() -> Void)? = nil
    /// From the inspector toggle, Find or Show Info: show a tab, perhaps
    /// search the transcript.
    var request: InspectorRequest?
    var consumeRequest: (UUID) -> Void = { _ in }
    @ViewBuilder let info: () -> Info
    @AppStorage("player.inspectorTab") private var tab: PlayerInspectorTab = .transcript
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        let hasScreenText = ScreenTextList.isAvailable(session.screenText)
        VStack(spacing: 0) {
            Picker(localizer.t(L.Subtitles.inspectorPicker), selection: Binding(
                get: { tab.shown(hasScreenText: hasScreenText) },
                set: { tab = $0 }
            )) {
                ForEach(PlayerInspectorTab.available(hasScreenText: hasScreenText), id: \.self) { tab in
                    Image(systemName: tab.systemImage)
                        .help(localizer.t(tab.titleKey))
                        .accessibilityLabel(localizer.t(tab.titleKey))
                        .tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, Spacing.sm)

            switch tab.shown(hasScreenText: hasScreenText) {
            case .transcript:
                TranscriptList(
                    session: session, editing: editing, inProgress: subtitlesInProgress, reprocess: reprocess,
                    searchRequest: request.flatMap { $0.tab == .transcript && $0.focusesSearch ? $0 : nil },
                    consumeSearchRequest: consumeRequest
                )
            case .screenText:
                ScreenTextListView(session: session, editing: screenTextEditing)
            case .info:
                info()
            }
        }
        // Also when the request is what opened the inspector.
        .onChange(of: request, initial: true) { _, request in
            guard let request else { return }
            tab = request.tab
            // A search request is taken by the search field once it has focus.
            if !request.focusesSearch { consumeRequest(request.id) }
        }
    }
}

/// Where a task that is still making a video's subtitles is, in the card's words.
struct TranscriptProgress: Equatable {
    /// The status: "正在识别字幕", "排队中", "已暂停"…
    let step: String
    /// How far it is, as the task popover says it; empty when there is nothing to add.
    let detail: String
    /// Working now, so a spinner turns; not while paused or waiting.
    let isWorking: Bool
}

/// Every cue, the current one marked, searchable; a click plays from there.
struct TranscriptList: View {
    let session: PlaybackSession
    var editing: TranscriptEditing = .readOnly
    /// The video has no subtitles yet because its task is still making them.
    var inProgress: TranscriptProgress? = nil
    var reprocess: (() -> Void)? = nil
    /// Find on the player page: the search field takes focus, then gives it back.
    var searchRequest: InspectorRequest?
    var consumeSearchRequest: (UUID) -> Void = { _ in }
    /// The cue being corrected, with its fields.
    @State private var draft: TranscriptEditDraft?
    @State private var query = ""
    @State private var follow = TranscriptFollow()
    @State private var selection: Set<Int> = []
    @State private var confirmingRestoreAll = false
    @State private var restoreAllEditing: TranscriptEditing?
    /// The rows the list has on screen, to point "Back to Current Line" the
    /// right way. Not observed: it changes at every scroll.
    @State private var shownRows = TranscriptShownRows()
    @State private var currentIsAbove = false
    @State private var searchFocusRequest: UUID?
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var localizer: Localizer

    private var rows: [TranscriptRow] { Transcript.rows(session.document, mode: session.mode) }

    var body: some View {
        switch session.subtitleState {
        case .loading:
            ProgressView()
                .accessibilityLabel(localizer.t(L.Subtitles.loadingTranscript))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .none:
            if let inProgress {
                // Not "no subtitles": they are on their way.
                ContentUnavailableView {
                    VStack(spacing: Spacing.md) {
                        if inProgress.isWorking { ProgressView().controlSize(.small) }
                        Text(inProgress.step)
                    }
                } description: {
                    if !inProgress.detail.isEmpty {
                        Text(inProgress.detail).monospacedDigit()
                    }
                }
                .accessibilityElement(children: .combine)
            } else {
                ContentUnavailableView {
                    Label(localizer.t(L.Subtitles.noSubtitlesTitle), systemImage: "captions.bubble")
                } actions: {
                    if let reprocess {
                        Button(localizer.t(L.Library.reprocess), action: reprocess)
                    }
                }
            }
        case .loaded:
            list(Transcript.filter(rows, query: query))
        }
    }

    private func list(_ visible: [TranscriptRow]) -> some View {
        let current = session.currentCueIndex
        return ScrollViewReader { proxy in
            List(selection: $selection) {
                ForEach(visible) { row in
                    rowContent(row, isCurrent: row.id == current)
                        .tag(row.id)
                        .id(row.id)
                        .contentShape(Rectangle())
                        // Selection alone misses a click on the row that is
                        // already selected; replaying a line is that click.
                        // Not while the row's text is being edited.
                        .simultaneousGesture(TapGesture().onEnded {
                            if TranscriptInteraction.clickPlays(modifiers: NSEvent.modifierFlags) { play(row.id) }
                        }, including: draft?.row == row.id ? .subviews : .all)
                        // A neutral mark, so it is not read as the selection.
                        .listRowBackground(
                            row.id == current
                                ? RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                    .fill(.quaternary)
                                    .padding(.horizontal, Spacing.sm)
                                : nil
                        )
                        .onAppear { shownRows.appeared(row.id) }
                        .onDisappear { shownRows.disappeared(row.id) }
                }
            }
            .contextMenu(forSelectionType: Int.self) { ids in
                let single = ids.count == 1 ? visible.first { ids.contains($0.id) } : nil
                // A menu has no tooltips: why the items are grey goes first.
                if !editing.canEdit, let lockHelp = editing.lockHelp {
                    Text(lockHelp)
                    Divider()
                }
                Button(localizer.t(L.Revisions.edit)) { if let single { beginEditing(single.id) } }
                    .disabled(single == nil || !editing.canEdit)
                Button(localizer.t(L.Revisions.restore)) { if let single { restore(single.id) } }
                    .disabled(single?.hasRevision != true || !editing.canEdit)
                if single?.isFromLyrics == true {
                    Button(localizer.t(L.Lyrics.restorePreCorrection)) { if let single { restorePreCorrection(single.id) } }
                        .disabled(!editing.canEdit)
                }
                Button(localizer.t(L.Revisions.restoreAll)) {
                    guard editing.canAct else { return }
                    restoreAllEditing = editing
                    confirmingRestoreAll = true
                }
                    .disabled(session.document?.hasRevisions != true || !editing.canEdit)
                Divider()
                Button(localizer.t(L.Subtitles.copyCue)) { copy(visible.filter { ids.contains($0.id) }) }
                    .disabled(ids.isEmpty)
                Button(localizer.t(L.Subtitles.copyAllCues)) { copy(visible) }
                    .disabled(visible.isEmpty)
            } primaryAction: { ids in
                // Double-click or Return corrects the line; the click has
                // already played from it.
                guard let first = visible.first(where: { ids.contains($0.id) }) else { return }
                if editing.canEdit { beginEditing(first.id) } else { play(first.id) }
            }
            .onCopyCommand {
                let chosen = visible.filter { selection.contains($0.id) }
                guard !chosen.isEmpty else { return [] }
                return [NSItemProvider(object: Transcript.copyText(chosen) as NSString)]
            }
            .onChange(of: selection) { _, ids in
                // Moving to another row keeps what was typed in the open one.
                if let open = draft, !ids.contains(open.row) { endEditing(.leave) }
                updateReturnDirection(current: current)
                // Only the person changes the selection: by clicking or with the
                // arrow keys. A single row plays from its start.
                if ids.count == 1, let id = ids.first { play(id) }
            }
            .onChange(of: editing.canEdit) { _, canEdit in
                // A task started on this video: its files are in use. A
                // same-edition reread only suspends the editor.
                if !canEdit && !editing.keepsDraftWhileReading { draft = nil }
            }
            .onChange(of: editing.draftScope) { _, scope in
                if draft?.scope != scope { draft = nil }
                confirmingRestoreAll = false
                restoreAllEditing = nil
            }
            .onChange(of: current) { _, index in
                updateReturnDirection(current: index)
                guard let target = follow.scrollTarget(current: index, visible: visible, isEditing: draft != nil) else {
                    return
                }
                scroll(proxy, to: target)
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { follow.userScrolled() }
                if phase == .idle { updateReturnDirection(current: current) }
            }
            .onAppear {
                if let index = current { proxy.scrollTo(index, anchor: .center) }
            }
            .overlay {
                if visible.isEmpty, !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .overlay(alignment: .bottom) {
                if follow.showsReturnButton(current: current, visible: visible), let index = current {
                    Button(
                        localizer.t(L.Subtitles.backToCurrent),
                        systemImage: currentIsAbove ? "arrow.up.to.line" : "arrow.down.to.line"
                    ) {
                        follow.resume()
                        scroll(proxy, to: index)
                    }
                    .buttonStyle(.glass)
                    .padding(.bottom, Spacing.lg)
                }
            }
            .safeAreaBar(edge: .top) { searchField }
            .confirmationDialog(
                localizer.t(L.Revisions.restoreAllTitle, String(revisionCount)),
                isPresented: $confirmingRestoreAll
            ) {
                Button(localizer.t(L.Revisions.restoreAllConfirm), role: .destructive) {
                    if let opened = restoreAllEditing, opened.canAct { opened.save(.restoreAll) }
                    restoreAllEditing = nil
                }
                // Named, so it is in the app's language rather than the system's.
                Button(localizer.t(L.Common.cancel), role: .cancel) { restoreAllEditing = nil }
            } message: {
                Text(localizer.t(L.Revisions.restoreAllMessage))
            }
        }
    }

    private var revisionCount: Int {
        session.document?.cues.reduce(0) { $0 + ($1.revision == nil ? 0 : 1) } ?? 0
    }

    private var searchField: some View {
        TranscriptSearchField(
            text: $query,
            prompt: localizer.t(L.Subtitles.searchTranscript),
            focusRequest: searchFocusRequest
        )
        .padding(.horizontal, Spacing.lg)
        .padding(.bottom, Spacing.sm)
        // The field exists once the transcript has loaded; a request made
        // before then waits for it.
        .task(id: searchRequest?.id) {
            guard let request = searchRequest else { return }
            // The inspector may still be sliding in.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            searchFocusRequest = request.id
            consumeSearchRequest(request.id)
        }
    }

    private func updateReturnDirection(current: Int?) {
        let above = TranscriptFollow.currentIsAbove(current: current, shown: shownRows.ids)
        if above != currentIsAbove { currentIsAbove = above }
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int) {
        if let animation = TranscriptInteraction.scrollAnimation(reduceMotion: reduceMotion) {
            withAnimation(animation) { proxy.scrollTo(index, anchor: .center) }
        } else {
            proxy.scrollTo(index, anchor: .center)
        }
    }

    @ViewBuilder
    private func rowContent(_ row: TranscriptRow, isCurrent: Bool) -> some View {
        if let current = draft, current.row == row.id, current.isCurrent(in: session.document, scope: editing.draftScope) {
            TranscriptRowEditor(
                draft: Binding(
                    get: { draft.flatMap { $0.id == current.id ? $0 : nil } ?? current },
                    set: { if draft?.id == current.id && editing.canAct { draft = $0 } }
                ),
                time: row.time,
                onSave: { endEditing(.submit, editor: current.id) },
                // An editor from an earlier rendition of the same row is
                // not the editor that is on screen now.
                onLeave: { endEditing(.leave, editor: current.id) },
                onCancel: { if draft?.id == current.id { draft = nil } }
            )
            .disabled(!editing.canEdit)
        } else {
            TranscriptRowView(
                row: row,
                isCurrent: isCurrent,
                nowPlaying: localizer.t(L.Subtitles.nowPlaying),
                edited: localizer.t(L.Revisions.edited),
                fromLyrics: localizer.t(L.Lyrics.transcriptMark)
            )
        }
    }

    private func beginEditing(_ index: Int) {
        guard editing.canAct else { return }
        let opened = TranscriptEditorEnd.opening(row: index, in: session.document, over: draft, scope: editing.draftScope)
        if case .save(let change) = opened.ended { saveCorrection(change) }
        draft = opened.draft
    }

    /// A line corrected in its editor; Undo (⌘Z) puts back what it read
    /// before, as a rename in Finder can be undone.
    private func saveCorrection(_ change: SubtitleRevisionChange) {
        guard editing.canAct else { return }
        let undo = Transcript.undoing(change, in: session.document)
        save(change)
        guard let undo else { return }
        let save = editing.save
        undoManager?.registerUndo(withTarget: session) { _ in save(undo) }
        undoManager?.setActionName(localizer.t(L.Revisions.undoEditName))
    }

    private func endEditing(_ end: TranscriptEditorEnd, editor: UUID? = nil) {
        guard editing.canAct, let current = draft, current.isCurrent(in: session.document, scope: editing.draftScope),
              editor == nil || current.id == editor else { return }
        switch end.outcome(for: current) {
        case .save(let change):
            draft = nil
            saveCorrection(change)
        case .keepOpen(let kept):
            draft = kept
        case .discard:
            draft = nil
        }
    }

    /// Puts back the line as it read before the lyrics correction, keeping any
    /// translation edit. Saved as a correction, so a burned video says it lacks it;
    /// Undo (⌘Z) goes back to the lyric text. The translation stays the one made
    /// from the lyric text: translating again without lyrics is the inspector's.
    private func restorePreCorrection(_ index: Int) {
        guard editing.canAct, let document = session.document, let key = document.key(at: index) else { return }
        let cue = document.cues[index]
        guard let recognized = cue.recognized, cue.isFromLyrics else { return }
        let previous = cue.revision
        save(.edit(key, original: recognized, translation: cue.shownTranslation))
        let save = editing.save
        undoManager?.registerUndo(withTarget: session) { _ in
            if let previous {
                save(.edit(key, original: previous.original ?? cue.original, translation: previous.translation ?? cue.translation))
            } else {
                save(.restore(key))
            }
        }
        undoManager?.setActionName(localizer.t(L.Lyrics.restorePreCorrection))
    }

    /// Reverts one line; Undo (⌘Z) puts the correction back.
    private func restore(_ index: Int) {
        guard editing.canAct, let document = session.document, let key = document.key(at: index),
              let revision = document.cues[index].revision else { return }
        save(.restore(key))
        let save = editing.save
        undoManager?.registerUndo(withTarget: session) { _ in
            save(.edit(key, original: revision.original, translation: revision.translation))
        }
        undoManager?.setActionName(localizer.t(L.Revisions.restore))
    }

    private func save(_ change: SubtitleRevisionChange) {
        guard editing.canAct else { return }
        editing.save(change)
    }

    private func play(_ index: Int) {
        follow.resume()
        session.seek(toCue: index)
    }

    private func copy(_ rows: [TranscriptRow]) {
        guard !rows.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Transcript.copyText(rows), forType: .string)
    }
}

private struct TranscriptRowView: View {
    let row: TranscriptRow
    let isCurrent: Bool
    let nowPlaying: String
    let edited: String
    let fromLyrics: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.time)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                // Both marks on one line, as "已修改 · 歌词".
                if !marks.isEmpty {
                    Text(marks)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: Layout.timeColumnWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.primary)
                    .fontWeight(isCurrent ? .semibold : .regular)
                if let secondary = row.secondary {
                    Text(secondary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(
            [isCurrent ? nowPlaying : nil, row.isRevised ? edited : nil, row.isFromLyrics ? fromLyrics : nil]
                .compactMap { $0 }
                .joined(separator: ", ")
        )
    }

    private var marks: String {
        Transcript.marks(edited: row.isRevised ? edited : nil, fromLyrics: row.isFromLyrics ? fromLyrics : nil)
    }
}

/// One cue's text in fields, the translation above the original as listed.
/// Return saves, Esc cancels, as a rename in Finder; no tooltip says so.
private struct TranscriptRowEditor: View {
    @Binding var draft: TranscriptEditDraft
    let time: String
    let onSave: () -> Void
    /// Focus left the fields: keep what was typed.
    let onLeave: () -> Void
    let onCancel: () -> Void
    @FocusState private var focused: Field?
    @EnvironmentObject private var localizer: Localizer

    private enum Field { case translation, original }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            Text(time)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: Layout.timeColumnWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if draft.translation != nil {
                    field(localizer.t(L.Revisions.translationField), text: Binding(
                        get: { draft.translation ?? "" }, set: { draft.translation = $0 }
                    ), focus: .translation)
                }
                if draft.original != nil {
                    field(localizer.t(L.Revisions.originalField), text: Binding(
                        get: { draft.original ?? "" }, set: { draft.original = $0 }
                    ), focus: .original)
                    .font(.callout)
                }
                if draft.showsBlankHint, draft.hasBlankField {
                    Text(localizer.t(L.Revisions.blankField))
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, Spacing.xxs)
        .onAppear { focused = draft.translation != nil ? .translation : .original }
        .onChange(of: focused) { old, new in
            // Moving between the two fields passes through no focus for a
            // moment; only a focus that stays away ends the editing.
            guard old != nil, new == nil else { return }
            DispatchQueue.main.async { if focused == nil { onLeave() } }
        }
        .onDisappear(perform: onLeave)
    }

    private func field(_ label: String, text: Binding<String>, focus: Field) -> some View {
        TextField(label, text: text, axis: .vertical)
            .textFieldStyle(.roundedBorder)
            .lineLimit(1...4)
            .focused($focused, equals: focus)
            .accessibilityLabel(label)
            .onSubmit(onSave)
            .onExitCommand(perform: onCancel)
    }
}
