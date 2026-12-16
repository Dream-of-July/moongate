import SwiftUI

/// A video's details as a sheet: opened from a card's menu, or by tapping a
/// video that cannot play yet. It has its own stack and a close button, so
/// it never pushes onto a tab's pages and the browse screens stay one level
/// deep.
struct ItemInfoSheet: View {
    let itemID: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ItemDetailView(itemID: itemID)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .close) { dismiss() }
                    }
                }
        }
    }
}
