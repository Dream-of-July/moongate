import SwiftUI

/// A system spinner without words that shows only when the wait is long enough to
/// notice: a short load shows nothing, so nothing flashes.
struct DelayedProgressView: View {
    /// The library waits 0.5 s, the player 2 s.
    let delay: Duration
    @State private var isShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let library: Duration = .milliseconds(500)
    static let player: Duration = .seconds(2)

    var body: some View {
        ProgressView()
            .opacity(isShown ? 1 : 0)
            .accessibilityHidden(!isShown)
            .task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeIn(duration: 0.25)) { isShown = true }
            }
    }
}
