import SwiftUI

// Moongate 设计令牌：间距 / 圆角 / 尺寸 / 线宽的唯一来源。
// 用 enum 命名空间 + 静态常量（SwiftUI 惯用写法，零运行时开销）。
//
// 取值贴合 macOS HIG：4pt 基准的间距刻度、16–20pt 内容边距、6–14pt 圆角。
// 字号尽量用系统文本样式（.headline / .body / .caption 等）；只有系统样式给不了的
// 几档（macOS 最大的 .largeTitle 才 26pt）放在 `FontSize` 里。颜色用系统语义色，
// 动画时长也不在此层。

/// 间距刻度（水平 / 垂直留白、行内间距、内容边距）。
enum Spacing {
    static let xxs: CGFloat = 2         // 微距：贴近元素的顶部留白（展开区、提示行）
    static let xs: CGFloat = 4          // 紧凑：展开信息的行距
    static let sm: CGFloat = 6          // 小间距：图标按钮组
    static let md: CGFloat = 8          // 行内元素默认节奏
    static let lg: CGFloat = 12         // 卡片内边距 / 主要行内间距
    static let xl: CGFloat = 16         // 内容区水平边距（HIG 标准，供后续布局使用）
    static let xxl: CGFloat = 20        // 内容区水平边距上限（HIG 标准，供后续布局使用）
    static let xxxl: CGFloat = 32       // 空状态大留白（水平边距）
}

/// 圆角刻度。按实际承载的 UI 元素语义命名。
enum Radius {
    static let thumbnailRow: CGFloat = 5  // off-grid：队列行缩略图，明确保留 5（不并到 6）
    static let thumbnailCard: CGFloat = 8 // 信息卡缩略图
    static let card: CGFloat = 10         // 卡片背景
    static let control: CGFloat = 6       // 小控件 / 行内标签
    static let panel: CGFloat = 14        // 面板 / 大容器
    static let cover: CGFloat = 12        // 网格封面（以后首页货架卡片、详情页版本卡同用这一组）
    static let coverRing: CGFloat = 16    // 选择环 / 焦点框外角 = cover + 环距（Spacing.xs）
    static let toast: CGFloat = 18        // 轻提示
}

/// 缩略图尺寸。
enum Thumbnail {
    static let cardWidth: CGFloat = 160  // 信息卡缩略图（16:9）
    static let cardHeight: CGFloat = 90
    static let rowWidth: CGFloat = 64     // 队列行缩略图（16:9）
    static let rowHeight: CGFloat = 36
}

/// 系统文本样式之外的字号（2026-12-16 界面大改）。
enum FontSize {
    static let heroTitle: CGFloat = 40    // 首页和详情页主视觉的标题，粗体，最多两行
    static let shelfTitle: CGFloat = 20   // 首页货架标题，粗体
}

/// 极细描边线宽（缩略图 / 卡片从背景「浮起」用）。
enum Stroke {
    static let hairline: CGFloat = 0.5
    static let selection: CGFloat = 3     // 封面选择环线宽
}

/// 布局约束。承载与「间距 / 圆角」无关的结构性尺寸。
enum Layout {
    // 网格（以后首页货架）左右下边距；顶部用 Spacing.xxl。
    static let contentInset: CGFloat = 24
    // 任务浮层：空闲和有任务时同宽，浮层不跳宽度。
    static let activityPopoverWidth: CGFloat = 380
    // 设置窗口：宽度固定，高度在这两个值之间可拉；每页在最矮时滚动，不截断。
    // 宽度是左边的页面栏（约 200）加上页面本身（680，和以前没有侧边栏时一样宽）。
    static let settingsWidth: CGFloat = 880
    static let settingsMinHeight: CGFloat = 480
    static let settingsIdealHeight: CGFloat = 600
    static let settingsMaxHeight: CGFloat = 720
    // 设置里进度条的宽度（下载识别模型、下载组件）。
    static let settingsProgressWidth: CGFloat = 120
    // 检查器宽度：资料库页、详情页和播放页同一组，切换时不跳。
    static let inspectorMinWidth: CGFloat = 260
    static let inspectorIdealWidth: CGFloat = 300
    static let inspectorMaxWidth: CGFloat = 420
    // 字幕稿和画面翻译的时间列。
    static let timeColumnWidth: CGFloat = 36
}
