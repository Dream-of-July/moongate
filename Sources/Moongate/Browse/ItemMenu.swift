import MoongateCore
import SwiftUI

/// The context menu of one or several videos in the grid and the list. It
/// shows only what applies; the Video menu shows the same commands in fixed
/// places and disables the rest.
struct BrowseItemMenu: View {
    let actions: BrowseItemActions
    let run: (BrowseItemEntry) -> Void
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        let groups = [actions.task, actions.file, actions.removal].filter { !$0.isEmpty }
        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
            if index > 0 { Divider() }
            ForEach(Array(group.enumerated()), id: \.offset) { _, entry in
                Button(entry.command.title(localizer: localizer), role: entry.command == .moveToTrash ? .destructive : nil) {
                    run(entry)
                }
                .disabled(!entry.isEnabled)
            }
        }
    }
}
