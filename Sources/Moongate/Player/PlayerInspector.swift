import AppKit
import MoongateCore
import SwiftUI

enum PlayerInspectorTab: String, CaseIterable {
    case transcript
    case info
}

/// The player page's inspector: the transcript, or the video's information.
struct PlayerInspector<Info: View>: View {
    let session: PlaybackSession
    @ViewBuilder let info: () -> Info
    @AppStorage("player.inspectorTab") private var tab: PlayerInspectorTab = .transcript
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        VStack(spacing: 0) {
            Picker(localizer.t(L.Subtitles.inspectorPicker), selection: $tab) {
                Text(localizer.t(L.Subtitles.transcriptTab)).tag(PlayerInspectorTab.transcript)
                Text(localizer.t(L.Subtitles.infoTab)).tag(PlayerInspectorTab.info)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, Spacing.lg)
            .padding(.vertical, Spacing.sm)

            switch tab {
            case .transcript:
                TranscriptList(session: session)
            case .info:
                info()
            }
        }
    }
}

/// Every cue, the current one marked, searchable; a click plays from there.
struct TranscriptList: View {
    let session: PlaybackSession
    @State private var query = ""
    @State private var follow = TranscriptFollow()
    @State private var selection: Set<Int> = []
    @FocusState private var searchFocused: Bool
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
            Text(localizer.t(L.Subtitles.noSubtitleHelp))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            list(Transcript.filter(rows, query: query))
        }
    }

    private func list(_ visible: [TranscriptRow]) -> some View {
        let current = session.currentCueIndex
        return ScrollViewReader { proxy in
            List(selection: $selection) {
                ForEach(visible) { row in
                    TranscriptRowView(row: row, isCurrent: row.id == current, nowPlaying: localizer.t(L.Subtitles.nowPlaying))
                        .tag(row.id)
                        .id(row.id)
                        .contentShape(Rectangle())
                        // Selection alone misses a click on the row that is
                        // already selected; replaying a line is that click.
                        .simultaneousGesture(TapGesture().onEnded {
                            if TranscriptInteraction.clickPlays(modifiers: NSEvent.modifierFlags) { play(row.id) }
                        })
                        .listRowBackground(
                            row.id == current
                                ? RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.22))
                                    .padding(.horizontal, Spacing.sm)
                                : nil
                        )
                }
            }
            .contextMenu(forSelectionType: Int.self) { ids in
                Button(localizer.t(L.Subtitles.copyCue)) { copy(visible.filter { ids.contains($0.id) }) }
                    .disabled(ids.isEmpty)
                Button(localizer.t(L.Subtitles.copyAllCues)) { copy(visible) }
                    .disabled(visible.isEmpty)
            } primaryAction: { ids in
                if let first = visible.first(where: { ids.contains($0.id) }) { play(first.id) }
            }
            .onCopyCommand {
                let chosen = visible.filter { selection.contains($0.id) }
                guard !chosen.isEmpty else { return [] }
                return [NSItemProvider(object: Transcript.copyText(chosen) as NSString)]
            }
            .onChange(of: selection) { _, ids in
                // Only the person changes the selection: by clicking or with the
                // arrow keys. A single row plays from its start.
                if ids.count == 1, let id = ids.first { play(id) }
            }
            .onChange(of: current) { _, index in
                guard let target = follow.scrollTarget(current: index, visible: visible) else { return }
                scroll(proxy, to: target)
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { follow.userScrolled() }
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
                    Button(localizer.t(L.Subtitles.backToCurrent), systemImage: "arrow.down.to.line") {
                        follow.resume()
                        scroll(proxy, to: index)
                    }
                    .buttonStyle(.glass)
                    .padding(.bottom, Spacing.lg)
                }
            }
            .safeAreaBar(edge: .top) { searchField }
        }
    }

    private var searchField: some View {
        HStack(spacing: Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(localizer.t(L.Subtitles.searchTranscript), text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onExitCommand {
                    switch TranscriptInteraction.escape(query: query) {
                    case .clearQuery: query = ""
                    case .leaveField: searchFocused = false
                    }
                }
            if !query.isEmpty {
                Button(localizer.t(L.Subtitles.clearSearch), systemImage: "xmark.circle.fill") { query = "" }
                    .buttonStyle(.plain)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .help(localizer.t(L.Subtitles.clearSearch))
            }
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .background(.quaternary.opacity(0.6), in: Capsule())
        .padding(.horizontal, Spacing.lg)
        .padding(.bottom, Spacing.sm)
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int) {
        if let animation = TranscriptInteraction.scrollAnimation(reduceMotion: reduceMotion) {
            withAnimation(animation) { proxy.scrollTo(index, anchor: .center) }
        } else {
            proxy.scrollTo(index, anchor: .center)
        }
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

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.md) {
            Text(row.time)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 36, alignment: .leading)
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
        .accessibilityValue(isCurrent ? nowPlaying : "")
    }
}
