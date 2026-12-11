import Foundation
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

/// App 菜单与资料库工作台之间的轻量命令桥。
///
/// 命令不依赖某个具体视图实例：添加浮层（`AddRequests`）监听新建下载与粘贴链接，资料库监听查找与全部开始。
enum AppWorkspaceCommand {
    static let newDownloadRequested = Notification.Name("com.moongate.workspace.newDownloadRequested")
    static let startAllRequested = Notification.Name("com.moongate.workspace.startAllRequested")
    static let searchRequested = Notification.Name("com.moongate.workspace.searchRequested")
    /// ⇧⌘V：把剪贴板里的链接带进添加浮层。
    static let pasteLinksRequested = Notification.Name("com.moongate.workspace.pasteLinksRequested")
    /// ⌘N / ⇧⌘V 发出时主窗口可能还没建好、收不到通知；先记下请求，
    /// 主窗口出现时（`AddRequests` 的 onAppear）补上。收到通知或补上后清掉。
    @MainActor static var pendingNewDownloadRequest = false
    /// 点了完成通知：在资料库里选中 `pendingLibraryItemID`。
    static let showLibraryItemRequested = Notification.Name("com.moongate.workspace.showLibraryItemRequested")
    /// 通知可能是在 App 没运行时点的；资料库读完后再选中。
    @MainActor static var pendingLibraryItemID: UUID?
}
