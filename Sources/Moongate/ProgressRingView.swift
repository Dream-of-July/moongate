import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 圆形进度环；到终态后换成对勾。
struct ProgressRingView: View {
    let progress: Double
    let finished: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        ZStack {
            if finished {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.green)
            } else {
                Circle()
                    .stroke(.quaternary, lineWidth: 3)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: progress)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(localizer.t(L.Queue.overallProgress))
        .accessibilityValue(progressAccessibilityValue)
    }

    private var progressAccessibilityValue: String {
        if finished { return localizer.t(L.Queue.allEnded) }
        let percent = Int((min(1, max(0, progress)) * 100).rounded())
        return "\(percent)%"
    }
}
