import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 下载

extension SettingsView {
    @ViewBuilder
    var downloadPane: some View {
        downloadDefaultsSection
        encodingSection
        performanceSection
    }

    // MARK: 新下载的默认选择（与「新建下载」用同一套说法）

    private var downloadDefaultsSection: some View {
        Section {
            Picker(selection: $draft.defaultDownloadFormat) {
                ForEach(DownloadFormatChoice.allCases) { format in
                    Text(localizer.t(format.localizationKey)).tag(format)
                }
            } label: {
                Text(localizer.t(L.Download.outputFormat))
                if let note = defaultFormatNote {
                    Text(note)
                }
            }
            Picker(localizer.t(L.Download.quality), selection: $draft.defaultDownloadResolution) {
                ForEach(DownloadResolution.allCases) { resolution in
                    Text(localizer.t(resolution.localizationKey)).tag(resolution)
                }
            }
            Picker(localizer.t(L.Settings.defaultSubtitles), selection: defaultSubtitleOutcomeBinding) {
                ForEach(DownloadSubtitleOutcome.allCases) { outcome in
                    Text(localizer.t(outcome.localizationKey)).tag(outcome)
                }
            }
            if defaultOutcomeNeedsTranslation {
                targetLanguagePicker
            }
            LabeledContent(localizer.t(L.Settings.saveLocation)) {
                HStack(spacing: Spacing.md) {
                    Text(localizer.t(L.Settings.saveLocationValue))
                    Button(localizer.t(L.Library.revealInFinder)) {
                        revealDownloadsFolder()
                    }
                }
            }
        } header: {
            Text(localizer.t(L.Settings.downloadDefaultsSection))
        } footer: {
            Text(localizer.t(L.Settings.downloadDefaultsFooter))
        }
    }

    /// 翻译目标语言。下载分区和翻译分区显示的是同一项设置。
    var targetLanguagePicker: some View {
        Picker(localizer.t(L.Download.targetLanguage), selection: $draft.translationTargetLanguage) {
            Text(localizer.t(L.Settings.langHans)).tag("zh-Hans")
            Text(localizer.t(L.Settings.langHant)).tag("zh-Hant")
            Text(localizer.t(L.Settings.langEn)).tag("en")
            if !Self.listedTargetLanguages.contains(draft.translationTargetLanguage) {
                Text(draft.translationTargetLanguage).tag(draft.translationTargetLanguage)
            }
        }
    }

    static let listedTargetLanguages: [String] = ["zh-Hans", "zh-Hant", "en"]

    private var defaultOutcomeNeedsTranslation: Bool {
        let outcome: DownloadSubtitleOutcome = Self.subtitleOutcome(forStoredMode: draft.lastSubtitleMode)
        return outcome == .translatedFile || outcome == .embeddedTranslation
    }

    private var defaultSubtitleOutcomeBinding: Binding<DownloadSubtitleOutcome> {
        Binding(
            get: { Self.subtitleOutcome(forStoredMode: draft.lastSubtitleMode) },
            set: { draft.lastSubtitleMode = Self.storedSubtitleMode(for: $0).rawValue }
        )
    }

    private var defaultFormatNote: String? {
        switch draft.defaultDownloadFormat {
        case .automatic: localizer.t(L.Settings.formatNoteAutomatic)
        case .mp4H264, .mp4H265: localizer.t(L.Settings.formatNoteConverts)
        case .original, .mkv: nil
        }
    }

    static func subtitleOutcome(forStoredMode rawValue: String?) -> DownloadSubtitleOutcome {
        let mode: ChineseSubtitleMode = rawValue.flatMap { ChineseSubtitleMode(rawValue: $0) } ?? .off
        switch mode {
        case .off: return .none
        case .srtOnly: return .translatedFile
        case .burnIn: return .embeddedTranslation
        case .burnOriginal: return .original
        }
    }

    static func storedSubtitleMode(for outcome: DownloadSubtitleOutcome) -> ChineseSubtitleMode {
        switch outcome {
        case .none: return .off
        case .original: return .burnOriginal
        case .translatedFile: return .srtOnly
        case .embeddedTranslation: return .burnIn
        }
    }

    private func revealDownloadsFolder() {
        let directory: URL = ViewModel.appDownloadsDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if canImport(AppKit)
        NSWorkspace.shared.activateFileViewerSelecting([directory])
        #endif
    }

    // MARK: 嵌入字幕与转换格式时的画面处理

    private var encodingSection: some View {
        Section {
            Toggle(
                localizer.t(L.Settings.scaleHD1080),
                isOn: Binding(
                    get: { draft.maxBurnHeight != nil },
                    set: { draft.maxBurnHeight = $0 ? 1080 : nil }
                )
            )
            Toggle(localizer.t(L.Settings.alwaysH264Toggle), isOn: $draft.burnAlwaysH264)
            Picker(localizer.t(L.Settings.encodeBackend), selection: $draft.encodeBackend) {
                Text(localizer.t(L.Settings.encodeBackendAuto)).tag(EncodeBackend.auto)
                Text(localizer.t(L.Settings.encodeBackendHardware)).tag(EncodeBackend.hardware)
                Text(localizer.t(L.Settings.encodeBackendSoftware)).tag(EncodeBackend.software)
            }
        } header: {
            Text(localizer.t(L.Settings.burnSection))
        } footer: {
            Text(localizer.t(L.Settings.encodingFooter))
        }
    }

    // MARK: 同时进行的任务数

    private var performanceSection: some View {
        Section {
            Stepper(
                localizer.t(L.Settings.concurrentDownloadsCount, draft.maxConcurrentDownloads),
                value: $draft.maxConcurrentDownloads,
                in: 1...5
            )
            Stepper(
                localizer.t(L.Settings.concurrentBurnsCount, draft.maxConcurrentBurns),
                value: $draft.maxConcurrentBurns,
                in: 1...3
            )
        } header: {
            Text(localizer.t(L.Settings.performanceSection))
        } footer: {
            Text(localizer.t(L.Settings.performanceFooter))
        }
    }
}
