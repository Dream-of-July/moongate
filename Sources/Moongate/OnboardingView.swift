import AppKit
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 首次打开时的欢迎页：一句话说明用途、下载保存位置、一个字幕默认选择，然后开始使用。
///
/// 只在点「开始使用」时落盘，而且只写用户在这里改过的那一项。下载组件缺失时给出入口，
/// 由用户自己决定是否安装；这里不会自动安装或下载任何东西。
struct DownloadFirstOnboardingView: View {
    @ObservedObject var model: ViewModel
    @EnvironmentObject private var localizer: Localizer
    @State private var subtitleOutcome: DownloadSubtitleOutcome
    @State private var componentsMissing = false

    private let initialSubtitleOutcome: DownloadSubtitleOutcome

    init(model: ViewModel) {
        self.model = model
        let outcome: DownloadSubtitleOutcome = DownloadOptionsDraft.defaults(from: model.settings).subtitleOutcome
        self.initialSubtitleOutcome = outcome
        self._subtitleOutcome = State(initialValue: outcome)
    }

    var body: some View {
        VStack(spacing: 0) {
            hero
                .padding(.top, Spacing.xxxl)
                .padding(.horizontal, Spacing.xxxl)

            Form {
                saveLocationSection
                subtitleSection
                if componentsMissing {
                    componentsSection
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            footer
                .padding(.horizontal, Spacing.xxl)
                .padding(.bottom, Spacing.xxl)
        }
        .frame(width: 460)
        .task { await checkComponents() }
    }

    // MARK: - 内容

    private var hero: some View {
        VStack(spacing: Spacing.md) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
                .accessibilityHidden(true)
            Text(localizer.t(L.Onboarding.welcomeTitle))
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(localizer.t(L.Onboarding.welcomeSubtitle))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private var saveLocationSection: some View {
        Section {
            LabeledContent(localizer.t(L.Onboarding.saveLocation)) {
                HStack(spacing: Spacing.md) {
                    Text(saveLocationText)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button(localizer.t(L.Onboarding.showSaveLocation)) {
                        revealSaveLocation()
                    }
                }
            }
        }
    }

    private var subtitleSection: some View {
        Section {
            Picker(localizer.t(L.Download.subtitleResult), selection: $subtitleOutcome) {
                ForEach(DownloadSubtitleOutcome.allCases) { outcome in
                    Text(localizer.t(outcome.localizationKey)).tag(outcome)
                }
            }
        } footer: {
            Text(localizer.t(L.Onboarding.subtitleFooter))
        }
    }

    private var componentsSection: some View {
        Section {
            LabeledContent {
                Button(localizer.t(L.Onboarding.componentsSetUp)) {
                    finish(openComponentSetup: true)
                }
            } label: {
                Label {
                    Text(localizer.t(L.Onboarding.componentsMissing))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: Spacing.md) {
            if let notice = model.settingsNotice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                finish(openComponentSetup: false)
            } label: {
                Text(localizer.t(L.Onboarding.start))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: - 保存位置

    /// 用访达里看到的名字拼出位置（例如「下载 › Moongate」），不露出完整路径。
    private var saveLocationText: String {
        let directory: URL = ViewModel.appDownloadsDirectory
        let parent: URL = directory.deletingLastPathComponent()
        let parentName: String = FileManager.default.displayName(atPath: parent.path)
        return parentName + " › " + directory.lastPathComponent
    }

    private func revealSaveLocation() {
        let directory: URL = ViewModel.appDownloadsDirectory
        if FileManager.default.fileExists(atPath: directory.path) {
            NSWorkspace.shared.activateFileViewerSelecting([directory])
        } else {
            // 还没下载过任何东西时文件夹尚未创建，打开它的上一级。
            NSWorkspace.shared.open(directory.deletingLastPathComponent())
        }
    }

    // MARK: - 组件

    /// 只做本机检查（放到后台线程），不安装、不联网。
    private func checkComponents() async {
        let missing: Bool = await Task.detached(priority: .utility) { () -> Bool in
            let components: [DependencySetup.Component] = DependencySetup.check()
            return !DependencySetup.missingRequired(from: components).isEmpty
        }.value
        componentsMissing = missing
    }

    // MARK: - 完成

    private func finish(openComponentSetup: Bool) {
        let saved: Bool
        if subtitleOutcome == initialSubtitleOutcome {
            // 什么都没改：只记下已看过欢迎页，其余设置原样保留。
            saved = model.acknowledgeOnboardingKeepingCurrentDefaults()
        } else {
            saved = model.commitOnboardingDefaultEdits(
                appLanguage: AppLanguage(rawValue: model.settings.appLanguage) ?? .auto,
                subtitleMode: subtitleMode(for: subtitleOutcome),
                translationTargetLanguage: nil,
                useSystemTranslation: systemTranslationDefault
            )
        }
        guard saved, openComponentSetup else { return }
        // 欢迎页收起后，根视图会接着呈现组件安装窗；安装本身仍需用户在那里点按钮。
        model.showDependencySetup = true
    }

    /// 第一次使用且选了翻译字幕、而当前翻译方式还需要先填服务信息时，默认用系统翻译，
    /// 这样不用任何配置就能得到译文。重看欢迎页时不改动已有的翻译设置。
    /// 系统翻译只在 macOS 26 起可用（与设置里的翻译面板同口径）；更早的系统保留原来的翻译方式。
    private var systemTranslationDefault: Bool? {
        let needsTranslation = subtitleOutcome == .translatedFile || subtitleOutcome == .embeddedTranslation
        guard needsTranslation,
              !model.settings.onboardingCompleted,
              model.settings.translationEngine.requiresCloudConfiguration,
              Self.systemTranslationRuns else {
            return nil
        }
        return true
    }

    private static var systemTranslationRuns: Bool {
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }

    private func subtitleMode(for outcome: DownloadSubtitleOutcome) -> ChineseSubtitleMode {
        switch outcome {
        case .none:
            return .off
        case .original:
            return .burnOriginal
        case .translatedFile:
            return .srtOnly
        case .embeddedTranslation:
            return .burnIn
        }
    }
}
