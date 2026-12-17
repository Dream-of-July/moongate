import ActivityKit
import SwiftUI
import WidgetKit

@main
struct DownloadWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadAttributes.self) { context in
            IslandRows(state:context.state,stale:context.isStale)
                .padding().activityBackgroundTint(.black)
        } dynamicIsland: { context in
            let primary = context.state.visible.first
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    IslandRows(state:context.state,stale:context.isStale)
                        .padding(.horizontal,6).padding(.bottom,4)
                }
            } compactLeading: {
                if let primary { Image(systemName:primary.device).foregroundStyle(.white) }
            } compactTrailing: {
                HStack(spacing:4) {
                    if context.state.count > 1 { Text("\(context.state.count)").font(.caption2.bold()) }
                    ActivityRing(percent:context.isStale ? nil : primary?.percent,step:context.state.step,size:20)
                }
            } minimal: {
                ActivityRing(percent:context.isStale ? nil : primary?.percent,step:context.state.step,size:20)
            }
        }
    }
}
