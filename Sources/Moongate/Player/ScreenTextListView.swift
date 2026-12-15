import AppKit
import MoongateCore
import SwiftUI

/// The on-screen translations and the term glosses of the open video, for
/// review: a click plays from the row's moment, the switch shows or hides a
/// translation, a double-click (or Return) edits it.
struct ScreenTextListView: View {
    let session: PlaybackSession
    var editing: ScreenTextEditing = .readOnly
    /// Also list what was recognised but is not shown.
    @State private var showsAll = false
    @State private var selection: ScreenTextRowID?
    /// The row whose translation is being edited. Its text lives in the
    /// editor, so typing does not rebuild the list.
    @State private var draft: ScreenTextEditDraft?
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        let list = ScreenTextList.make(
            document: session.screenText, planned: session.plannedScreenItems, showsAll: showsAll
        )
        List(selection: $selection) {
            if !list.items.isEmpty {
                Section(localizer.t(L.ScreenText.listItemsSection)) {
                    ForEach(list.items) { row in
                        itemContent(row)
                            .tag(row.id)
                            .contentShape(Rectangle())
                            // Selection alone misses a click on the selected
                            // row. Not while the row's text is being edited.
                            .simultaneousGesture(TapGesture().onEnded {
                                if TranscriptInteraction.clickPlays(modifiers: NSEvent.modifierFlags) { play(row.start) }
                            }, including: draft?.row == row.id ? .subviews : .all)
                    }
                }
            }
            if !list.glosses.isEmpty {
                Section(localizer.t(L.ScreenText.listGlossesSection)) {
                    ForEach(list.glosses) { row in
                        ScreenTextGlossRowView(
                            row: row,
                            canEdit: editing.canEdit,
                            lockHelp: lockHelp,
                            onOpenSource: { open(row.source) },
                            onSetRemoved: { setRemoved(row, $0) }
                        )
                        .tag(row.id)
                        .contentShape(Rectangle())
                        .simultaneousGesture(TapGesture().onEnded {
                            if TranscriptInteraction.clickPlays(modifiers: NSEvent.modifierFlags) { play(row.start) }
                        })
                    }
                }
            }
        }
        .contextMenu(forSelectionType: ScreenTextRowID.self) { ids in
            // A menu has no tooltips: why the items are grey goes first.
            if !editing.canEdit, let lockHelp {
                Text(lockHelp)
                Divider()
            }
            if ids.count == 1, let id = ids.first {
                if let row = list.items.first(where: { $0.id == id }) {
                    Button(localizer.t(row.isOn ? L.ScreenText.itemHide : L.ScreenText.itemShow)) { setShown(row, !row.isOn) }
                        .disabled(!editing.canEdit)
                    Button(localizer.t(L.ScreenText.itemEdit)) { beginEditing(row) }
                        .disabled(!editing.canEdit)
                } else if let row = list.glosses.first(where: { $0.id == id }) {
                    Button(localizer.t(L.ScreenText.glossOpenSource)) { open(row.source) }
                        .disabled(row.source == nil)
                    if row.state != .unverified {
                        Button(localizer.t(row.state == .removed ? L.ScreenText.glossRestore : L.ScreenText.glossRemove)) {
                            setRemoved(row, row.state != .removed)
                        }
                        .disabled(!editing.canEdit)
                    }
                }
            }
        } primaryAction: { ids in
            // Double-click or Return edits the translation; the click has
            // already played from the row.
            guard let id = ids.first else { return }
            if let row = list.items.first(where: { $0.id == id }) {
                if editing.canEdit { beginEditing(row) } else { play(row.start) }
            } else if let row = list.glosses.first(where: { $0.id == id }) {
                play(row.start)
            }
        }
        .onChange(of: selection) { _, id in
            // Moving to another row closes the open editor, which keeps what
            // was typed. Only the person changes the selection.
            if let open = draft, open.row != id { draft = nil }
            guard let id else { return }
            if let row = list.items.first(where: { $0.id == id }) {
                play(row.start)
            } else if let row = list.glosses.first(where: { $0.id == id }) {
                play(row.start)
            }
        }
        .onChange(of: editing.canEdit) { _, canEdit in
            // A task started on this video: its files are in use.
            if !canEdit { draft = nil }
        }
        .overlay {
            if list.isEmpty {
                ContentUnavailableView {
                    Label(localizer.t(L.ScreenText.listEmpty), systemImage: "text.viewfinder")
                } actions: {
                    // What was recognised but is not shown is one click away;
                    // offered only when it would show something.
                    if !showsAll, !ScreenTextList.make(
                        document: session.screenText, planned: session.plannedScreenItems, showsAll: true
                    ).isEmpty {
                        Button(localizer.t(L.ScreenText.listShowAll)) { showsAll = true }
                    }
                }
            }
        }
        .safeAreaBar(edge: .top) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Toggle(localizer.t(L.ScreenText.listShowAll), isOn: $showsAll)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help(localizer.t(L.ScreenText.listShowAllHelp))
                // A row may read as shown while its whole layer is off.
                ForEach(layerNotices, id: \.self) { notice in
                    let name = localizer.t(notice.nameKey)
                    HStack(spacing: Spacing.sm) {
                        Text(localizer.t(L.ScreenText.layerOff, name))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button(localizer.t(L.ScreenText.layerTurnOn)) { turnOn(notice) }
                            .buttonStyle(.link)
                            .controlSize(.small)
                            .accessibilityLabel(localizer.t(L.ScreenText.layerTurnOnLabel, name))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Spacing.lg)
            .padding(.bottom, Spacing.sm)
        }
    }

    private var layerNotices: [ScreenTextLayerNotice] {
        ScreenTextLayerNotice.notices(
            hasScreenText: session.hasScreenText, showsScreenText: session.showsScreenText,
            hasGlosses: session.hasGlosses, showsGlosses: session.showsGlosses
        )
    }

    private func turnOn(_ notice: ScreenTextLayerNotice) {
        switch notice {
        case .screenText: session.setShowsScreenText(true)
        case .glosses: session.setShowsGlosses(true)
        }
    }

    @ViewBuilder
    private func itemContent(_ row: ScreenTextItemRow) -> some View {
        if let open = draft, open.row == row.id {
            ScreenTextRowEditor(
                draft: open,
                time: row.time,
                original: row.original,
                onEnd: { edit in
                    // Only this row's editor: a late call from a row just
                    // closed must not end the one opened after it.
                    if draft?.row == row.id { draft = nil }
                    if let edit { apply(edit) }
                },
                onCancel: { if draft?.row == row.id { draft = nil } }
            )
        } else {
            ScreenTextItemRowView(
                row: row,
                canEdit: editing.canEdit,
                lockHelp: lockHelp,
                onSetShown: { setShown(row, $0) },
                onEdit: { beginEditing(row) }
            )
        }
    }

    /// What a disabled control says about itself; nothing when waiting
    /// would not help.
    private var lockHelp: String? {
        editing.lock?.helpKey.map { localizer.t($0) }
    }

    private func beginEditing(_ row: ScreenTextItemRow, showsAfterSave: Bool = false) {
        guard editing.canEdit else { return }
        selection = row.id
        draft = ScreenTextEditDraft(
            row: row.id,
            itemID: row.itemID,
            translation: ScreenTextEdit.normalisedTranslation(row.translation),
            showsAfterSave: showsAfterSave
        )
    }

    private func setShown(_ row: ScreenTextItemRow, _ shown: Bool) {
        guard editing.canEdit else { return }
        // Nothing to show yet: ask for the translation first.
        if shown, row.translation.isEmpty { return beginEditing(row, showsAfterSave: true) }
        apply(.setItemShown(id: row.itemID, shown: shown))
    }

    private func setRemoved(_ row: ScreenTextGlossRow, _ removed: Bool) {
        apply(.setGlossRemoved(id: row.glossID, removed: removed))
    }

    private func apply(_ edit: ScreenTextEdit) {
        guard editing.canEdit else { return }
        editing.apply(edit)
    }

    private func play(_ seconds: Double) {
        session.seek(to: seconds)
    }

    /// Opens a gloss's source in the default browser. Only a web address:
    /// the sources come from a model's answer.
    private func open(_ source: URL?) {
        guard let source, let url = ScreenTextEdit.webURL(source.absoluteString) else { return }
        openURL(url)
    }
}

private struct ScreenTextItemRowView: View {
    let row: ScreenTextItemRow
    let canEdit: Bool
    /// Why the controls are disabled, when there is something to say.
    var lockHelp: String?
    let onSetShown: (Bool) -> Void
    let onEdit: () -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.time)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if row.isEdited {
                        Text(localizer.t(L.Revisions.edited))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minWidth: Layout.timeColumnWidth, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.translation.isEmpty ? localizer.t(L.ScreenText.itemUntranslated) : row.translation)
                        .foregroundStyle(row.isDrawn ? .primary : .secondary)
                    Text(row.original)
                        .font(.callout)
                        .foregroundStyle(row.isDrawn ? .secondary : .tertiary)
                    if let why = row.whyKey {
                        Text(localizer.t(why))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(value)
            .accessibilityAction(named: Text(localizer.t(L.ScreenText.itemEdit))) { if canEdit { onEdit() } }

            Toggle(toggleLabel, isOn: Binding(get: { row.isOn }, set: onSetShown))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!canEdit)
                .help(canEdit ? toggleLabel : lockHelp ?? "")
                .accessibilityLabel(toggleLabel)
        }
        .padding(.vertical, 2)
    }

    private var toggleLabel: String {
        localizer.t(L.ScreenText.itemToggle, row.original)
    }

    private var value: String {
        [
            row.isDrawn ? localizer.t(L.ScreenText.itemShownValue) : nil,
            row.isEdited ? localizer.t(L.Revisions.edited) : nil,
        ].compactMap { $0 }.joined(separator: ", ")
    }
}

/// One translation in a field. Return saves, Esc cancels, leaving the field
/// keeps what was typed.
private struct ScreenTextRowEditor: View {
    let draft: ScreenTextEditDraft
    let time: String
    let original: String
    /// The editor is done; the edit to make, if any.
    let onEnd: (ScreenTextEdit?) -> Void
    let onCancel: () -> Void
    @State private var text: String
    @State private var ended = false
    @FocusState private var focused: Bool
    @EnvironmentObject private var localizer: Localizer

    init(
        draft: ScreenTextEditDraft, time: String, original: String,
        onEnd: @escaping (ScreenTextEdit?) -> Void, onCancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.time = time
        self.original = original
        self.onEnd = onEnd
        self.onCancel = onCancel
        _text = State(initialValue: draft.translation)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            Text(time)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: Layout.timeColumnWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                TextField(localizer.t(L.Revisions.translationField), text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .accessibilityLabel(localizer.t(L.Revisions.translationField))
                    .onSubmit { finish(.submit) }
                    .onExitCommand {
                        ended = true
                        onCancel()
                    }
                    .onChange(of: text) { _, typed in
                        // As long as a translation may be; more is not stored.
                        if typed.count > ScreenTextEdit.maximumTranslationLength {
                            text = String(typed.prefix(ScreenTextEdit.maximumTranslationLength))
                        }
                    }
                Text(original)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, Spacing.xxs)
        .onAppear { focused = true }
        .onChange(of: focused) { old, new in
            guard old, !new else { return }
            // Only a focus that stays away ends the editing.
            DispatchQueue.main.async { if !focused { finish(.leave) } }
        }
        .onDisappear { finish(.leave) }
    }

    private func finish(_ end: ScreenTextEditorEnd) {
        guard !ended else { return }
        ended = true
        onEnd(end.edit(for: draft, text: text))
    }
}

private struct ScreenTextGlossRowView: View {
    let row: ScreenTextGlossRow
    let canEdit: Bool
    /// Why the controls are disabled, when there is something to say.
    var lockHelp: String?
    let onOpenSource: () -> Void
    let onSetRemoved: (Bool) -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
                Text(row.time)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: Layout.timeColumnWidth, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.term)
                        .foregroundStyle(row.state == .shown ? .primary : .secondary)
                    Text(row.gloss)
                        .font(.callout)
                        .foregroundStyle(row.state == .shown ? .secondary : .tertiary)
                    if let status {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)

            if row.source != nil {
                Button(localizer.t(L.ScreenText.glossOpenSource), systemImage: "arrow.up.forward.square", action: onOpenSource)
                    .help(sourceHelp)
                    .accessibilityLabel(localizer.t(L.ScreenText.glossOpenSourceLabel, row.term))
            }
            if row.state != .unverified {
                let removed = row.state == .removed
                Button(
                    localizer.t(removed ? L.ScreenText.glossRestore : L.ScreenText.glossRemove),
                    systemImage: removed ? "arrow.uturn.backward.circle" : "minus.circle"
                ) { onSetRemoved(!removed) }
                    .disabled(!canEdit)
                    .help(canEdit
                        ? localizer.t(removed ? L.ScreenText.glossRestore : L.ScreenText.glossRemove)
                        : lockHelp ?? "")
                    .accessibilityLabel(localizer.t(
                        removed ? L.ScreenText.glossRestoreLabel : L.ScreenText.glossRemoveLabel, row.term
                    ))
            }
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .padding(.vertical, 2)
    }

    private var status: String? {
        switch row.state {
        case .shown: return nil
        case .removed: return localizer.t(L.ScreenText.glossRemoved)
        case .unverified: return localizer.t(L.ScreenText.glossUnverified)
        }
    }

    /// The button says where it goes before it is clicked.
    private var sourceHelp: String {
        let title = localizer.t(L.ScreenText.glossOpenSource)
        guard let host = row.source?.host(percentEncoded: false), !host.isEmpty else { return title }
        return "\(title) · \(host)"
    }
}
