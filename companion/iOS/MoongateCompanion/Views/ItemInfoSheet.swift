import SwiftUI

/// A video's details as a sheet: opened from a card's menu, or by tapping a
/// video that cannot play yet. It has its own stack and a close button, so
/// it never pushes onto a tab's pages and the browse screens stay one level
/// deep. It opens just tall enough for the details, and grows to full height
/// only for the transcript.
struct ItemInfoSheet: View {
    let itemID: String
    @Environment(\.dismiss) private var dismiss
    /// The details' own height, as the page measured it; nil until then.
    @State private var fittedHeight: CGFloat?
    @State private var detent: PresentationDetent = .medium
    /// The transcript is open: full height is offered too.
    @State private var expanded = false

    var body: some View {
        NavigationStack {
            ItemDetailView(itemID: itemID)
                .toolbar {
                    // A card that only shows things closes at the top right,
                    // as the task list does; sheets that send something keep
                    // the close button on the left of their confirm button.
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .close) { dismiss() }
                    }
                }
        }
        .environment(\.infoSheetSizing, InfoSheetSizing(measured: fit, full: setFull))
        .presentationDetents(detents, selection: $detent)
        // The page paints its own picture-coloured ground; this only shows
        // for a moment before it does.
        .presentationBackground(Color.black)
    }

    /// The fitted height (`.medium` until it is known); full height only
    /// while the transcript is open, so the details never sit in a sheet
    /// that is mostly empty.
    private var detents: Set<PresentationDetent> {
        expanded ? [fitted, .large] : [fitted]
    }

    private var fitted: PresentationDetent {
        fittedHeight.map { .height($0) } ?? .medium
    }

    private func fit(_ height: CGFloat) {
        // Whole points, so a sub-point wobble never moves the sheet.
        let height = height.rounded(.up)
        guard height > 120, height != fittedHeight else { return }
        let wasFitted = detent == fitted
        fittedHeight = height
        // Follow the details while the sheet sits at their height; a sheet
        // at full height for the transcript stays there.
        if wasFitted { detent = fitted }
    }

    private func setFull(_ full: Bool) {
        if full {
            expanded = true
            detent = .large
        } else {
            detent = fitted
            expanded = false
        }
    }
}

/// How a page inside `ItemInfoSheet` sizes the sheet. nil on a pushed page.
struct InfoSheetSizing {
    /// The height the details need, without the bottom safe area.
    let measured: (CGFloat) -> Void
    /// Full height for the transcript; false goes back to the details' height.
    let full: (Bool) -> Void
}

extension EnvironmentValues {
    @Entry var infoSheetSizing: InfoSheetSizing? = nil
}
