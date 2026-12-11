import MoongateCore
import SwiftUI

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
