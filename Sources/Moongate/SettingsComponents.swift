import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 状态标签

/// 一行状态：图标 + 文字。颜色只是辅助，含义由图标和文字共同表达。
struct SettingsStatusLabel: View {
    enum Tone {
        case positive
        case neutral
        case warning
    }

    let text: String
    let tone: Tone

    var body: some View {
        Label {
            Text(text)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbolName)
                .foregroundStyle(tint)
        }
    }

    private var symbolName: String {
        switch tone {
        case .positive: return "checkmark.circle.fill"
        case .neutral: return "circle.dashed"
        case .warning: return "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch tone {
        case .positive: return Color.green
        case .neutral: return Color.secondary
        case .warning: return Color.orange
        }
    }
}

/// 一行说明，前面一个橙色三角：出了问题、要你动手。颜色只上图标，文字用默认色
/// （系统橙在白底上对比度不够正文用）。
struct SettingsWarningLine: View {
    let text: String

    var body: some View {
        Label {
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .imageScale(.small)
        }
    }
}

// MARK: - 识别模型的特点

/// 一个内置模型的特点，用记号代替说明文字：语言（地球 = 多语言，EN = 只支持英语）、
/// 速度（亮几个闪电）、准确度（亮几个圆点）、大小，推荐的那个带一颗星。
/// 读屏读的是原来那句话（`accessibilityText`），记号本身不读。
struct RecognitionModelTraitsLine: View {
    let isEnglishOnly: Bool
    let languageName: String
    let speed: Int
    let accuracy: Int
    let sizeText: String
    let isRecommended: Bool
    let speedName: String
    let accuracyName: String
    let recommendedName: String
    let accessibilityText: String

    static let scale = 4

    var body: some View {
        HStack(spacing: Spacing.md) {
            Group {
                if isEnglishOnly {
                    Text(verbatim: "EN")
                        .font(.caption2.weight(.semibold))
                } else {
                    Image(systemName: "globe")
                }
            }
            .help(languageName)
            RecognitionModelRating(level: speed, filled: "bolt.fill", empty: "bolt")
                .help(speedName)
            RecognitionModelRating(level: accuracy, filled: "circle.fill", empty: "circle")
                .help(accuracyName)
            Text(sizeText)
                .monospacedDigit()
            if isRecommended {
                Image(systemName: "star.fill")
                    .foregroundStyle(.yellow)
                    .help(recommendedName)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }
}

/// 1–4 级：亮的用实心符号，其余用空心、更淡。
struct RecognitionModelRating: View {
    let level: Int
    let filled: String
    let empty: String

    var body: some View {
        HStack(spacing: 1) {
            ForEach(0..<RecognitionModelTraitsLine.scale, id: \.self) { index in
                Image(systemName: index < level ? filled : empty)
                    .foregroundStyle(index < level ? AnyShapeStyle(.secondary) : AnyShapeStyle(.quaternary))
            }
        }
        .imageScale(.small)
    }
}

// MARK: - 翻译服务编辑器

enum SettingsServiceCheckState: Equatable {
    case idle
    case checking
    case connected
    /// 服务可以连接，但还没有选模型。
    case needsModel
    /// 一句照着做就行的话，和服务器原话（只进悬停提示）。
    case failure(ServiceConnectionFailure, detail: String)
}

/// 检查连接失败时说的三种话。按状态码分：密钥、地址或模型、连不上；原话只放进悬停提示。
enum ServiceConnectionFailure: Equatable {
    case badKey
    case badAddressOrModel
    case unreachable

    /// 引擎把失败的请求写成「HTTP 401：…」；没有状态码的（断网、超时、看不懂的回复）算连不上。
    static func classify(_ detail: String) -> ServiceConnectionFailure {
        guard let status = httpStatus(in: detail) else { return .unreachable }
        switch status {
        case 401, 403: return .badKey
        case 400, 404, 405, 410, 422: return .badAddressOrModel
        default: return .unreachable
        }
    }

    static func httpStatus(in detail: String) -> Int? {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("HTTP ") else { return nil }
        let digits = trimmed.dropFirst(5).prefix { $0.isNumber }
        guard digits.count == 3 else { return nil }
        return Int(digits)
    }

    var messageKey: String {
        switch self {
        case .badKey: return L.Settings.connectionBadKey
        case .badAddressOrModel: return L.Settings.connectionBadAddress
        case .unreachable: return L.Settings.connectionUnreachable
        }
    }
}

/// 一个 API 翻译服务的地址、密钥和模型。主服务与「高级」里的单独服务共用它。
/// 只有点「检查连接」才会联网；密钥只进安全输入框，从不以明文显示。
struct SettingsServiceEditor: View {
    @Binding var baseURL: String
    @Binding var modelName: String
    @Binding var authToken: String
    /// 已保存的密钥：只用来判断输入框里有没有未保存的修改，从不显示。
    let savedAuthToken: String
    let baseURLPrompt: String
    /// 换了接口类型或换了一组字段时变化：上一次的检查结果和模型列表随之作废。
    let resetToken: String
    /// 把编辑中的字段组装成一份可直接调用的设置（用于检查连接）。
    let settingsForRequest: () -> AppSettings
    /// 保存密钥、检查连接都是明确的提交边界；由设置窗口统一完成持久化。
    let commitDraft: () -> Bool
    let commitDraftOnFocusLoss: () -> Void

    @State private var checkState: SettingsServiceCheckState = .idle
    @State private var checkTask: Task<Void, Never>?
    @State private var fetchedModels: [String] = []
    @State private var usesCustomModel = false
    @FocusState private var authTokenFocused: Bool
    @EnvironmentObject private var localizer: Localizer

    private static let noModelTag = ""
    private static let customModelTag = "moongate.settings.custom-model"

    var body: some View {
        TextField(localizer.t(L.Settings.serviceURL), text: $baseURL, prompt: Text(baseURLPrompt))
            .autocorrectionDisabled()
            .onChange(of: baseURL) { resetCheck(forgetModels: true) }
            .onChange(of: resetToken) {
                resetCheck(forgetModels: true)
                usesCustomModel = false
            }
        keyRow
        modelRows
        checkRow
            .onDisappear { checkTask?.cancel() }
    }

    // MARK: 密钥

    private var keyRow: some View {
        LabeledContent(localizer.t(L.Settings.apiKey)) {
            HStack(spacing: Spacing.md) {
                SecureField(localizer.t(L.Settings.apiKey), text: $authToken)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 160)
                    .focused($authTokenFocused)
                    .onSubmit { saveKey() }
                keyStatus
            }
        }
        .onChange(of: authTokenFocused) { wasFocused, isFocused in
            guard wasFocused, !isFocused, authToken != savedAuthToken else { return }
            commitDraftOnFocusLoss()
        }
        .onChange(of: authToken) { resetCheck(forgetModels: true) }
    }

    @ViewBuilder
    private var keyStatus: some View {
        if authToken != savedAuthToken {
            Button(localizer.t(L.Settings.saveKey)) { saveKey() }
        } else if !authToken.isEmpty {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityLabel(localizer.t(L.Settings.keySaved))
                .help(localizer.t(L.Settings.keySaved))
        }
    }

    private func saveKey() {
        guard authToken != savedAuthToken else { return }
        _ = commitDraft()
    }

    // MARK: 模型

    @ViewBuilder
    private var modelRows: some View {
        if fetchedModels.isEmpty {
            TextField(
                localizer.t(L.Settings.modelLabel),
                text: $modelName,
                prompt: Text(localizer.t(L.Settings.modelPromptAfterCheck))
            )
            .autocorrectionDisabled()
            .onChange(of: modelName) { resetCheck(forgetModels: false) }
        } else {
            Picker(localizer.t(L.Settings.modelLabel), selection: modelSelection) {
                Text(localizer.t(L.Settings.pleaseSelect)).tag(Self.noModelTag)
                ForEach(fetchedModels, id: \.self) { name in
                    Text(name).tag(name)
                }
                Divider()
                Text(localizer.t(L.Settings.modelOther)).tag(Self.customModelTag)
            }
            .onChange(of: modelName) { resetCheck(forgetModels: false) }
            if showsCustomModelField {
                TextField(
                    localizer.t(L.Settings.modelCustomName),
                    text: $modelName,
                    prompt: Text(localizer.t(L.Settings.modelCustomName))
                )
                .autocorrectionDisabled()
            }
        }
    }

    /// 当前模型不在列表里时，一律当作「其他」，不清空用户已经填好的名字。
    private var showsCustomModelField: Bool {
        if usesCustomModel { return true }
        return !modelName.isEmpty && !fetchedModels.contains(modelName)
    }

    private var modelSelection: Binding<String> {
        Binding(
            get: {
                if showsCustomModelField { return Self.customModelTag }
                return modelName
            },
            set: { value in
                if value == Self.customModelTag {
                    usesCustomModel = true
                    if fetchedModels.contains(modelName) { modelName = "" }
                } else {
                    usesCustomModel = false
                    modelName = value
                }
            }
        )
    }

    // MARK: 检查连接

    /// 没检查过时只有按钮（填好地址和密钥前它本来就是灰的，不用再写一句提示）。
    @ViewBuilder
    private var checkRow: some View {
        if checkState == .idle {
            HStack {
                Spacer(minLength: 0)
                checkButton
            }
        } else {
            LabeledContent {
                checkButton
            } label: {
                checkStatus
            }
        }
    }

    private var checkButton: some View {
        Button(localizer.t(L.Settings.checkConnection)) { checkConnection() }
            .disabled(!canCheck)
    }

    private var canCheck: Bool {
        if checkState == .checking { return false }
        return !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !authToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder
    private var checkStatus: some View {
        switch checkState {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: Spacing.md) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(localizer.t(L.Settings.testingConnection))
                Text(localizer.t(L.Settings.testingConnection))
                    .foregroundStyle(.secondary)
            }
        case .connected:
            SettingsStatusLabel(text: localizer.t(L.Settings.connectionOK), tone: .positive)
        case .needsModel:
            SettingsStatusLabel(text: localizer.t(L.Settings.connectionNeedsModel), tone: .neutral)
        case .failure(let failure, let detail):
            SettingsStatusLabel(text: localizer.t(failure.messageKey), tone: .warning)
                .help(detail)
        }
    }

    private func resetCheck(forgetModels: Bool) {
        checkTask?.cancel()
        if checkState != .idle { checkState = .idle }
        if forgetModels, !fetchedModels.isEmpty { fetchedModels = [] }
    }

    private func checkConnection() {
        guard commitDraft() else { return }
        checkTask?.cancel()
        checkState = .checking
        let settings: AppSettings = settingsForRequest()
        let hasModel: Bool = !modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        checkTask = Task {
            var models: [String] = []
            var listFailure: String?
            do {
                models = try await listTranslationModels(settings: settings)
            } catch {
                listFailure = Self.reason(error)
            }
            guard !Task.isCancelled else { return }
            fetchedModels = models
            guard hasModel else {
                if let listFailure {
                    checkState = .failure(ServiceConnectionFailure.classify(listFailure), detail: listFailure)
                } else {
                    checkState = .needsModel
                }
                return
            }
            do {
                _ = try await testTranslationConnection(settings: settings)
                guard !Task.isCancelled else { return }
                checkState = .connected
            } catch {
                guard !Task.isCancelled else { return }
                let detail = Self.reason(error)
                checkState = .failure(ServiceConnectionFailure.classify(detail), detail: detail)
            }
        }
    }

    private static func reason(_ error: Error) -> String {
        if case MoongateError.translateFailed(let detail) = error { return detail }
        return error.localizedDescription
    }
}

// MARK: - 字幕样式实时预览

/// 字幕样式预览卡：模拟一块 16:9 视频画面，按当前三项烧录设置渲染示例双语字幕。
/// 纯视觉模拟——不调用任何烧录逻辑，只读传入的三个枚举值。
/// 字号为「相对示意」：真实烧录按视频分辨率用 ASS 单位换算，这里只体现四档字号（小/标准/大/特大）
/// 与双语两级、位置差异的相对关系，不追求像素级还原。
struct SubtitleStylePreview: View {
    let style: SubtitleStyle
    let fontScale: SubtitleFontScale
    let position: SubtitlePosition
    /// 译文颜色（原文继承同色 + 80% 不透明度）。白=现状默认，黄=深色画面更醒目。
    /// 由父视图在 UI 层把 Core 的 SubtitleColor 映射为 SwiftUI.Color 传入（Core 不 import SwiftUI）。
    let textColor: Color
    let sampleTranslated: String
    let sampleSource: String
    /// 无障碍标签：预览是纯视觉示意，VoiceOver 应把整块念作单一「预览」元素，
    /// 而非逐字读装饰性示例字幕（那是噪音）。文案由父视图传入（已本地化）。
    let accessibilityLabelText: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // 预览专有常量（仅用于视觉示意，与烧录像素无关）。
    private let previewBaseFontSize: CGFloat = 15   // 译文行基准字号
    private let sourceScaleRatio: CGFloat = 0.8     // 原文相对译文 80%（与烧录一致的相对关系）
    private let previewMaxWidth: CGFloat = 360       // 预览区最大宽度

    /// 译文行字号 = 基准 × 档位倍率。
    private var translatedFontSize: CGFloat {
        previewBaseFontSize * CGFloat(fontScale.multiplier)
    }

    /// 原文行字号 = 译文行 × 80%。
    private var sourceFontSize: CGFloat {
        translatedFontSize * sourceScaleRatio
    }

    /// 字幕在预览区内的垂直对齐（底部 / 顶部）。
    private var verticalAlignment: Alignment {
        position == .bottom ? .bottom : .top
    }

    var body: some View {
        ZStack(alignment: verticalAlignment) {
            videoBackdrop
            subtitleStack
                .padding(.horizontal, Spacing.lg)
                .padding(.vertical, Spacing.xl)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .frame(maxWidth: previewMaxWidth)
        .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: Stroke.hairline)
        )
        // 切换字号 / 位置 / 样式时轻微过渡；尊重「减弱动态效果」。
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: fontScale)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: position)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: style)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: textColor)
        // 纯视觉预览：合并为单一无障碍元素并给出「预览」标签，避免 VoiceOver 把示例字幕当内容念。
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
    }

    /// 模拟视频画面：中性深色渐变。
    private var videoBackdrop: some View {
        LinearGradient(
            colors: [Color(white: 0.22), Color(white: 0.12)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 字幕文本堆叠：双语两行 / 仅中文一行。译文在上、原文在下（与烧录顺序一致）。
    private var subtitleStack: some View {
        VStack(spacing: Spacing.xxs) {
            Text(sampleTranslated)
                .font(.system(size: translatedFontSize, weight: .semibold))
                .foregroundStyle(textColor)
                .subtitleLegibility()
            if style == .bilingual {
                Text(sampleSource)
                    .font(.system(size: sourceFontSize, weight: .regular))
                    .foregroundStyle(textColor.opacity(0.8))  // 原文 80% 不透明度，与烧录一致
                    .subtitleLegibility()
            }
        }
        .multilineTextAlignment(.center)
    }
}

private extension View {
    /// 深色背景上的字幕可读性：轻微黑色阴影模拟烧录的黑边描边。
    func subtitleLegibility() -> some View {
        self.shadow(color: .black.opacity(0.6), radius: 1, x: 0, y: 0)
    }
}
