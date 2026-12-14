import MoongateRemoteCore
import SwiftUI

/// What the Mac is working on. Placeholder until the task screens land in
/// this round.
struct ActivityView: View {
    var body: some View {
        Text("正在处理")
    }
}

/// Inline controls for one task (pause, continue, cancel, confirm payment),
/// used by the detail page.
struct TaskControls: View {
    let task: RemoteTask

    var body: some View {
        EmptyView()
    }
}

extension View {
    /// The live task bar above the tab bar.
    func activityAccessory() -> some View {
        self
    }
}
