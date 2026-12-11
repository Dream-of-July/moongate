import MoongateCore
import SwiftUI

/// Shown where the empty library would be when the saved library cannot be
/// opened, so it never looks as if there were no videos.
struct LibraryAccessProblemView: View {
    let problem: LibraryWorkspaceModel.AccessProblem
    let retry: () -> Void
    let showInFinder: () -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        ContentUnavailableView {
            Label(localizer.t(L.Library.cannotOpen), systemImage: "exclamationmark.triangle")
        } description: {
            Text(detail)
        } actions: {
            // Updating helps with a newer library; trying again does not.
            if problem == .unreadable {
                Button(localizer.t(L.Common.retry), action: retry)
                    .buttonStyle(.borderedProminent)
            }
            Button(localizer.t(L.Library.revealInFinder), action: showInFinder)
        }
    }

    private var detail: String {
        switch problem {
        case .newerVersion: return localizer.t(L.Library.cannotOpenNewer)
        case .unreadable: return localizer.t(L.Library.cannotOpenUnreadable)
        }
    }
}

/// Lasting facts about the library file, below the list of videos.
struct LibraryNotices: View {
    let isNotSaving: Bool
    let hasDamagedFile: Bool
    let unreadableItemCount: Int
    let restoreFromBackup: () -> Void
    let dismissDamagedFile: () -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        if isNotSaving || hasDamagedFile || unreadableItemCount > 0 {
            VStack(alignment: .leading, spacing: Spacing.lg) {
                if isNotSaving {
                    warning(localizer.t(L.Library.notSaving))
                }
                if hasDamagedFile {
                    damagedFile
                }
                if unreadableItemCount > 0 {
                    Text(localizer.t(L.Library.unreadableItems, unreadableItemCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.lg)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
    }

    private var damagedFile: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(alignment: .top, spacing: Spacing.md) {
                warning(localizer.t(L.Library.damagedSetAside))
                Spacer(minLength: 0)
                Button(action: dismissDamagedFile) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help(localizer.t(L.Library.dismissNotice))
                .accessibilityLabel(localizer.t(L.Library.dismissNotice))
            }
            Button(localizer.t(L.Library.restoreFromBackupMenu), action: restoreFromBackup)
                .controlSize(.small)
        }
    }

    private func warning(_ text: String) -> some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
        .font(.callout)
    }
}

/// Lists the library copies kept next to the library file. Nothing is added
/// before the person picks one and confirms.
struct LibraryBackupSheet: View {
    let backups: [LibraryBackup]
    let restore: (LibraryBackup) -> Void
    let cancel: () -> Void
    @EnvironmentObject private var localizer: Localizer
    @State private var selection: LibraryBackup.ID?

    init(
        backups: [LibraryBackup],
        restore: @escaping (LibraryBackup) -> Void,
        cancel: @escaping () -> Void
    ) {
        self.backups = backups
        self.restore = restore
        self.cancel = cancel
        _selection = State(initialValue: backups.first(where: Self.canRestore)?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xl) {
            Text(localizer.t(L.Library.backupTitle))
                .font(.headline)
            if backups.isEmpty {
                Text(localizer.t(L.Library.backupNone))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                Text(localizer.t(L.Library.backupDetail))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                List(backups, selection: $selection) { backup in
                    row(backup)
                        .selectionDisabled(!Self.canRestore(backup))
                }
                .listStyle(.bordered)
                .frame(height: 180)
            }

            HStack {
                Spacer()
                Button(localizer.t(backups.isEmpty ? L.Common.close : L.Common.cancel), action: cancel)
                    .keyboardShortcut(.cancelAction)
                if !backups.isEmpty {
                    Button(localizer.t(L.Library.recoverToLibrary)) {
                        if let selectedBackup { restore(selectedBackup) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedBackup == nil)
                }
            }
        }
        .padding(24)
        .frame(width: 440)
    }

    private func row(_ backup: LibraryBackup) -> some View {
        HStack {
            Text(backup.date.formatted(date: .abbreviated, time: .shortened))
            Spacer()
            Text(detail(backup))
                .foregroundStyle(.secondary)
        }
        .opacity(Self.canRestore(backup) ? 1 : 0.5)
        .accessibilityElement(children: .combine)
        .help(backup.url.lastPathComponent)
    }

    private func detail(_ backup: LibraryBackup) -> String {
        switch backup.readability {
        case .readable where backup.itemCount == 0 && backup.unreadableItemCount > 0:
            return localizer.t(L.Library.backupDamaged)
        case .readable: return localizer.t(L.Library.itemCount, backup.itemCount)
        case .damaged: return localizer.t(L.Library.backupDamaged)
        case .newerVersion: return localizer.t(L.Library.backupNewer)
        }
    }

    private var selectedBackup: LibraryBackup? {
        backups.first { $0.id == selection && Self.canRestore($0) }
    }

    private static func canRestore(_ backup: LibraryBackup) -> Bool {
        backup.readability == .readable && backup.itemCount > 0
    }
}
