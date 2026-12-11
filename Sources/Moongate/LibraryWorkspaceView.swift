import AppKit
import MoongateCore
import SwiftUI

/// The main window: sidebar, video list and detail in a system
/// NavigationSplitView, with the system inspector on the trailing edge.
///
/// Column visibility belongs to the person using the window; nothing here
/// forces it when the window is resized. Sheets that belong to the whole app
/// (New Download, sign-in, component setup) stay with the root view and are
/// requested through `AppWorkspaceCommand` or the view model.
struct LibraryWorkspaceView: View {
    @ObservedObject var model: ViewModel
    @ObservedObject var workspace: LibraryWorkspaceModel
    @EnvironmentObject private var localizer: Localizer
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var trashItemID: UUID?
    @State private var isDropTargeted = false

    init(model: ViewModel, workspace: LibraryWorkspaceModel) {
        self.model = model
        self.workspace = workspace
    }

    var body: some View {
        splitView
            .inspector(isPresented: $workspace.showInspector) {
                inspectorContent
                    .inspectorColumnWidth(min: 240, ideal: 280, max: 360)
            }
            .searchable(
                text: $workspace.searchText,
                isPresented: $workspace.searchPresented,
                placement: .toolbar,
                prompt: Text(localizer.t(L.Library.searchVideos))
            )
            .overlay { dropHighlight }
            .overlay(alignment: .bottom) { toastOverlay }
            .dropDestination(for: String.self) { items, _ in
                workspace.offerNewDownload(from: items.joined(separator: "\n"))
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }
            .onAppear { forwardNotice(model.enqueueNotice) }
            .onChange(of: model.enqueueNotice) { _, notice in
                forwardNotice(notice)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                workspace.refreshSelectedFiles()
            }
            .sheet(isPresented: $workspace.showRecoverySheet) {
                LibraryRecoverySheet(workspace: workspace)
            }
            .sheet(isPresented: $workspace.showBackupSheet) {
                LibraryBackupSheet(
                    backups: workspace.backups,
                    restore: { workspace.restore(from: $0) },
                    cancel: { workspace.showBackupSheet = false }
                )
            }
            .sheet(item: $workspace.processingSheet) { sheet in
                processingSheet(sheet)
            }
            .confirmationDialog(
                localizer.t(L.Library.moveToTrashConfirmation),
                isPresented: trashConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button(localizer.t(L.Library.moveToTrash), role: .destructive) {
                    // Never fall back to the selection: only the item the
                    // dialog was opened for may go to the Trash.
                    guard let itemID = trashItemID else { return }
                    trashItemID = nil
                    workspace.moveArtifactsToTrash(itemID: itemID)
                }
                Button(localizer.t(L.Common.cancel), role: .cancel) {
                    trashItemID = nil
                }
            } message: {
                Text(localizer.t(L.Library.moveToTrashDetail))
            }
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            LibrarySidebar(workspace: workspace)
                .navigationSplitViewColumnWidth(min: 160, ideal: 200, max: 280)
        } content: {
            LibraryListColumn(
                workspace: workspace,
                pasteLinks: pasteLinks,
                requestTrash: requestTrash
            )
            .safeAreaInset(edge: .bottom, spacing: 0) {
                LibraryNotices(
                    notSavingProblem: workspace.isLibraryEmpty ? nil : workspace.accessProblem,
                    updater: workspace.updater,
                    checkForUpdates: { workspace.checkForUpdates() },
                    retry: { workspace.retryOpeningLibrary() },
                    hasDamagedFile: workspace.damagedFileURL != nil,
                    unreadableItemCount: workspace.unreadableItemCount,
                    restoreFromBackup: { workspace.presentBackups() },
                    dismissDamagedFile: { workspace.dismissDamagedFileNotice() }
                )
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 440)
        } detail: {
            // 详情列也要有下限：边栏 160 + 列表 260 + 详情 320 + 检查器 240 = 窗口最小宽度 980。
            LibraryDetailColumn(
                workspace: workspace,
                requestTrash: requestTrash
            )
            .navigationSplitViewColumnWidth(min: 320, ideal: 560)
        }
    }

    @ViewBuilder
    private var inspectorContent: some View {
        if let item = workspace.selectedItem {
            LibraryInspector(
                item: item,
                processing: workspace.selectedProcessing,
                workspace: workspace,
                requestTrash: requestTrash
            )
            .id(item.id)
        } else {
            // A quiet placeholder, as Finder's and Pages' inspectors use; the
            // detail column already explains what to do.
            Text(localizer.t(L.Library.noSelectedVideo))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Feedback

    @ViewBuilder
    private var toastOverlay: some View {
        ZStack {
            if let toast = workspace.toast {
                LibraryToastView(
                    toast: toast,
                    performAction: { action in workspace.performToastAction(action) },
                    dismiss: { workspace.closeToast() }
                )
                .id(toast.id)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 16)
        .padding(.horizontal, 20)
        .animation(.easeOut(duration: 0.2), value: workspace.toast)
    }

    /// Notices produced outside the workspace (a restart that could not
    /// begin, a new task that was added) join the same toast.
    private func forwardNotice(_ notice: String?) {
        guard let notice else { return }
        workspace.showToast(notice)
        model.enqueueNotice = nil
    }

    // MARK: Paste and drop

    @ViewBuilder
    private var dropHighlight: some View {
        if isDropTargeted {
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                Label(localizer.t(L.Library.dropToDownload), systemImage: "arrow.down.circle")
                    .font(.title2.weight(.semibold))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
            }
            .overlay(
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 3)
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// Command-V on the list: links on the clipboard open New Download with
    /// them filled in. Nothing starts until the person confirms there.
    private func pasteLinks() {
        guard let links = model.clipboardLinksForNewDownload() else {
            workspace.showToast(localizer.t(L.Library.clipboardHasNoLinks), style: .warning)
            return
        }
        workspace.offerNewDownload(from: links)
    }

    // MARK: Sheets and confirmation

    private func requestTrash(_ itemID: UUID) {
        trashItemID = itemID
    }

    private var trashConfirmationPresented: Binding<Bool> {
        Binding(
            get: { trashItemID != nil },
            set: { presented in
                if !presented { trashItemID = nil }
            }
        )
    }

    @ViewBuilder
    private func processingSheet(_ sheet: LibraryWorkspaceModel.ProcessingSheet) -> some View {
        if let item = workspace.item(for: sheet.itemID) {
            ProcessingOptionsSheet(
                item: item,
                mode: sheet,
                configuration: workspace.configuration(for: sheet.itemID),
                workspace: workspace
            )
        } else {
            VStack(spacing: 16) {
                ContentUnavailableView(
                    localizer.t(L.Library.missingVideoRecord),
                    systemImage: "exclamationmark.triangle",
                    description: Text(localizer.t(L.Library.missingVideoRecordDetail))
                )
                Button(localizer.t(L.Common.close)) {
                    workspace.dismissProcessingSheet()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(32)
        }
    }
}

/// Offered once when videos from an earlier version are found in the
/// download folder, and again whenever the File menu asks for it. It only adds
/// records; files stay where they are.
struct LibraryRecoverySheet: View {
    @ObservedObject var workspace: LibraryWorkspaceModel
    @EnvironmentObject private var localizer: Localizer

    init(workspace: LibraryWorkspaceModel) {
        self.workspace = workspace
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(
                localizer.t(L.Library.recoveryFound, workspace.recoveryCandidates.count),
                systemImage: "clock.arrow.circlepath"
            )
            .font(.headline)
            Text(localizer.t(L.Library.recoveryDetail))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            candidateList

            HStack {
                Spacer()
                Button(localizer.t(L.Library.notNow)) { workspace.dismissRecovery() }
                    .keyboardShortcut(.cancelAction)
                Button(localizer.t(L.Library.recoverToLibrary)) { workspace.importRecoveredVideos() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    private var candidateList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(workspace.recoveryCandidates.prefix(12)) { candidate in
                    Label(
                        URL(fileURLWithPath: candidate.relativePath).lastPathComponent,
                        systemImage: "film"
                    )
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                if workspace.recoveryCandidates.count > 12 {
                    Text(localizer.t(L.Library.recoveryAdditional, workspace.recoveryCandidates.count - 12))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 180)
    }
}
