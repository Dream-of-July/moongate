import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

enum LocalRecognitionCapabilityPresentation: Equatable {
    case runtimeMissing
    case modelRequired(sizeBytes: Int64)
    case downloading(progress: Double?)
    case cancelling
    case failed
    case enabled
}

/// 说明「在这台 Mac 上识别字幕」现在能不能用，以及下一步做什么。
/// 每个状态只有一个主要动作；其余出路收在「其他方式」里。
/// 这里只讲结果和可选的出路，不出现内部组件名或安装诊断。
struct LocalRecognitionCapabilitySheet: View {
    let presentation: LocalRecognitionCapabilityPresentation
    let canDismiss: Bool
    let onRecheck: () -> Void
    let onInstall: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onUseAutomatic: () -> Void
    let onUseCloud: () -> Void
    let onContinueDownloadOnly: () -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var localizer: Localizer

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xl) {
            header
            progress
            footer
        }
        .padding(Spacing.xxl)
        .frame(width: 440)
        .interactiveDismissDisabled(!canDismiss)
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
        case .modelRequired(let sizeBytes):
            capabilityHeader(
                title: localizer.t(L.Settings.localRecognitionModelRequiredTitle),
                detail: localizer.t(
                    L.Settings.localRecognitionModelRequiredDetail,
                    ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
                ),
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
                detail: localizer.t(L.Settings.localRecognitionCancellingDetail),
                image: "xmark.circle"
            )
        case .failed:
            capabilityHeader(
                title: localizer.t(L.Settings.localRecognitionDownloadFailedTitle),
                detail: localizer.t(L.Settings.localRecognitionDownloadFailedDetail),
                image: "exclamationmark.triangle"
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

    /// 还不能用的时候，总有不依赖本机识别的出路。
    private var showsOtherWays: Bool {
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
                onInstall()
            }
            .keyboardShortcut(.defaultAction)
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

    private func capabilityHeader(title: String, detail: String, image: String) -> some View {
        HStack(alignment: .top, spacing: Spacing.lg) {
            Image(systemName: image)
                .font(.title)
                .foregroundStyle(Color.accentColor)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
