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
        .environment(\.infoSheetSizing, InfoSheetSizing(measured: fit))
        .presentationDetents(detents, selection: $detent)
        // The page paints its own picture-coloured ground; this only shows
        // for a moment before it does.
        .presentationBackground(Color.black)
    }

    /// The fitted height (`.medium` until it is known), so the details
    /// never sit in a sheet that is mostly empty. The transcript comes up
    /// in a sheet of its own, at full height.
    private var detents: Set<PresentationDetent> { [fitted] }

    private var fitted: PresentationDetent {
        fittedHeight.map { .height($0) } ?? .medium
    }

    private func fit(_ height: CGFloat) {
        // Whole points, so a sub-point wobble never moves the sheet.
        let height = height.rounded(.up)
        guard height > 120, height != fittedHeight else { return }
        // It once opened at full height with the details half as tall; the
        // connection log keeps what it measured, for the next time.
        PlaybackLog.note("信息页高度 \(Int(height))（之前 \(fittedHeight.map { String(Int($0)) } ?? "无")）")
        fittedHeight = height
        // Follow the details' height.
        detent = fitted
    }
}

/// How a page inside `ItemInfoSheet` sizes the sheet. nil on a pushed page.
struct InfoSheetSizing {
    /// The height the details need, without the bottom safe area.
    let measured: (CGFloat) -> Void
}

extension EnvironmentValues {
    @Entry var infoSheetSizing: InfoSheetSizing? = nil
}
