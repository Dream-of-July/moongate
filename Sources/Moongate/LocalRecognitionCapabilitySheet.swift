import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

enum LocalRecognitionCapabilityPresentation: Equatable {
    case runtimeMissing
    /// No model yet: the sheet lists the models to pick one.
    case modelRequired
    case downloading(progress: Double?)
    case cancelling
    case failed(LocalRecognitionModelDownload.FailureKind)
    case enabled
}

/// 说明「在这台 Mac 上识别字幕」现在能不能用，以及下一步做什么。
/// 每个状态只有一个主要动作；其余出路收在「其他方式」里，而且只在为某个任务打开时才有：
/// 没有任务时那几项点了什么都不会发生。
/// 这里只讲结果和可选的出路，不出现内部组件名或安装诊断。
/// 还没有模型时，列出模型让人自己挑一个再下载（推荐的那个先选好）；挑中的就是以后用的。
struct LocalRecognitionCapabilitySheet: View {
    let presentation: LocalRecognitionCapabilityPresentation
    let canDismiss: Bool
    /// 为一个等着识别的任务打开：「其他方式」给这个任务换一种做法。
    var isForTask: Bool = false
    let onRecheck: () -> Void
    /// Downloads the model picked in the list (its id) and makes it the one in use.
    let onInstall: (String) -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onUseAutomatic: () -> Void
    let onUseCloud: () -> Void
    let onContinueDownloadOnly: () -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var localizer: Localizer
    @StateObject private var models = RecognitionModelList()
    @State private var selectedModelID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xl) {
            header
            if presentation == .modelRequired {
                modelPicker
            }
            progress
            footer
        }
        .padding(Spacing.xxl)
        .frame(width: 440)
        .interactiveDismissDisabled(!canDismiss)
        // Read again each time the list is shown: after a cancelled or failed download the
        // half-done file and the free space have changed.
        .task(id: presentation == .modelRequired) {
            guard presentation == .modelRequired else { return }
            models.reload(directoryURL: LocalRecognitionReadiness.modelStoreURL)
        }
        .onChange(of: models.snapshot) { _, _ in
            selectedModelID = RecognitionFirstModel.selection(keeping: selectedModelID, in: pickerRows)
        }
    }

    // MARK: 标题与说明

    @ViewBuilder
    private var header: some View {
        switch presentation {
        case .runtimeMissing:
            capabilityHeader(
                title: localizer.t(L.Settings.localRecognitionRuntimeMissingTitle),
                detail: localizer.t(L.Settings.localRecognitionRuntimeMissingDetail),
                image: "captions.bubble"
            )
        case .modelRequired:
            capabilityHeader(
                title: localizer.t(L.Settings.localRecognitionModelRequiredTitle),
                detail: localizer.t(L.Models.firstModelDetail),
                image: "arrow.down.circle"
            )
        case .downloading:
            capabilityHeader(
                title: localizer.t(L.Settings.localRecognitionDownloadingTitle),
                detail: localizer.t(L.Settings.localRecognitionDownloadingDetail),
                image: "arrow.down.circle"
            )
        case .cancelling:
            capabilityHeader(
                title: localizer.t(L.Settings.localRecognitionCancellingTitle),
                detail: nil,
                image: "xmark.circle"
            )
        case .failed(let kind):
            capabilityHeader(
                title: localizer.t(L.Settings.localRecognitionDownloadFailedTitle),
                detail: localizer.t(Self.failureDetailKey(kind)),
                image: "exclamationmark.triangle",
                isProblem: true
            )
        case .enabled:
            capabilityHeader(
                title: localizer.t(L.Settings.localRecognitionEnabledTitle),
                detail: localizer.t(L.Settings.localRecognitionEnabledDetail),
                image: "checkmark.circle.fill"
            )
        }
    }

    @ViewBuilder
    private var progress: some View {
        switch presentation {
        case .downloading(let fraction):
            ProgressView(value: fraction)
        case .cancelling:
            ProgressView()
                .controlSize(.small)
        case .runtimeMissing, .modelRequired, .failed, .enabled:
            EmptyView()
        }
    }

    // MARK: 动作

    private var footer: some View {
        HStack(spacing: Spacing.lg) {
            if showsOtherWays {
                otherWaysMenu
            }
            Spacer(minLength: Spacing.lg)
            if presentation != .enabled {
                Button(localizer.t(L.Common.close)) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(!canDismiss)
            }
            primaryAction
        }
    }

    /// 还不能用的时候，等着的那个任务总有不依赖本机识别的出路。
    private var showsOtherWays: Bool {
        guard isForTask else { return false }
        switch presentation {
        case .runtimeMissing, .modelRequired, .failed:
            return true
        case .downloading, .cancelling, .enabled:
            return false
        }
    }

    private var otherWaysMenu: some View {
        Menu(localizer.t(L.Settings.localRecognitionOtherWays)) {
            Button(localizer.t(L.Settings.localRecognitionUseAutomatic)) {
                onUseAutomatic()
                dismiss()
            }
            Button(localizer.t(L.Settings.localRecognitionUseCloud)) {
                onUseCloud()
                dismiss()
            }
            Button(localizer.t(L.Settings.localRecognitionContinueVideoOnly)) {
                onContinueDownloadOnly()
                dismiss()
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private var primaryAction: some View {
        switch presentation {
        case .runtimeMissing:
            Button(localizer.t(L.Settings.localRecognitionRecheck)) {
                onRecheck()
            }
            .keyboardShortcut(.defaultAction)
        case .modelRequired:
            Button(localizer.t(L.Settings.localRecognitionDownloadEnable)) {
                if let id = downloadableSelection { onInstall(id) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(downloadableSelection == nil)
        case .downloading:
            Button(localizer.t(L.Settings.localRecognitionCancelDownload)) {
                onCancel()
            }
        case .cancelling:
            EmptyView()
        case .failed:
            Button(localizer.t(L.Common.retry)) {
                onRetry()
            }
            .keyboardShortcut(.defaultAction)
        case .enabled:
            Button(localizer.t(L.Common.done)) {
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: 选模型

    /// 和「语音识别」页同一套记号：名称，下面是语言、速度、准确度、大小，推荐的带星。
    /// 空间不够的那一行选不了，并且说要多少；内存偏小的照样能选，只是说一声。
    /// 双击一行等于选它再点下载。
    @ViewBuilder
    private var modelPicker: some View {
        if models.snapshot == nil {
            HStack {
                Spacer(minLength: 0)
                ProgressView().controlSize(.small)
                Spacer(minLength: 0)
            }
            .frame(height: Self.rowHeight * 3)
        } else {
            let rows = pickerRows
            List(rows, selection: $selectedModelID) { row in
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(row.name)
                    modelSummary(row)
                }
                .padding(.vertical, Spacing.xxs)
                .selectionDisabled(!RecognitionFirstModel.canDownload(row))
            }
            .contextMenu(forSelectionType: String.self, menu: { _ in EmptyView() }) { ids in
                guard let id = ids.first,
                      let row = rows.first(where: { $0.id == id }),
                      RecognitionFirstModel.canDownload(row) else { return }
                onInstall(id)
            }
            .listStyle(.bordered)
            .alternatingRowBackgrounds(.disabled)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(CGFloat(max(rows.count, 1)) * Self.rowHeight, Self.rowHeight * 7))
            .accessibilityLabel(localizer.t(L.Models.sectionTitle))
        }
    }

    private static let rowHeight: CGFloat = 40

    private var pickerRows: [RecognitionModelRow] {
        guard let snapshot = models.snapshot else { return [] }
        return RecognitionModelRow.builtInRows(
            entries: snapshot.entries,
            recommendedID: RecognitionModelPresentation.recommendedModelID(),
            t: { localizer.t($0) },
            formatSize: Self.formatSize
        )
    }

    private var downloadableSelection: String? {
        guard let id = selectedModelID,
              let row = pickerRows.first(where: { $0.id == id }),
              RecognitionFirstModel.canDownload(row) else { return nil }
        return id
    }

    @ViewBuilder
    private func modelSummary(_ row: RecognitionModelRow) -> some View {
        if row.entry.installState == .insufficientDiskSpace {
            SettingsWarningLine(text: localizer.t(
                L.Models.needsSpace,
                Self.formatSize(models.snapshot?.requiredFreeBytes[row.id] ?? row.entry.status.sizeBytes)
            ))
        } else if row.isMemoryTight {
            SettingsWarningLine(text: row.summary)
        } else if let speed = row.speed, let accuracy = row.accuracy {
            let recommended: String = localizer.t(L.Models.recommended)
            RecognitionModelTraitsLine(
                isEnglishOnly: row.isEnglishOnly,
                languageName: localizer.t(row.isEnglishOnly ? L.Models.languageEnglish : L.Models.languageMultilingual),
                speed: speed,
                accuracy: accuracy,
                sizeText: row.sizeText,
                isRecommended: row.isRecommended,
                speedName: localizer.t(L.Models.speedRating),
                accuracyName: localizer.t(L.Models.accuracyRating),
                recommendedName: recommended,
                accessibilityText: row.isRecommended ? row.summary + " · " + recommended : row.summary
            )
        }
    }

    private static func formatSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// 失败按原因说：网络、空间、其他。
    static func failureDetailKey(_ kind: LocalRecognitionModelDownload.FailureKind) -> String {
        switch kind {
        case .network: return L.Settings.localRecognitionFailedNetwork
        case .space: return L.Settings.localRecognitionFailedSpace
        case .other: return L.Settings.localRecognitionFailedOther
        }
    }

    /// 图标平时是中性色；只有出了问题才用橙色（颜色只表达含义）。
    private func capabilityHeader(title: String, detail: String?, image: String, isProblem: Bool = false) -> some View {
        HStack(alignment: .top, spacing: Spacing.lg) {
            Image(systemName: image)
                .font(.title)
                .foregroundStyle(isProblem ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(title)
                    .font(.headline)
                if let detail {
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
