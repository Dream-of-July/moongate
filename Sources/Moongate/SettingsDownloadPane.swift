import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 新下载的默认选择（在「通用」页；与「新建下载」用同一套说法）

/// 并发数、编码方式、「缩放到 1080p」和「始终 H.264」不再单独列出：这台 Mac 按自动值运行，
/// 只有输出格式选 MP4（H.264）时压制才强制 H.264（见 `AppSettings.automaticMediaHandling`）。
/// 存着的旧值不改，Windows 读同一份设置时照旧。
extension SettingsView {
    var downloadDefaultsSection: some View {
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
        DownloadSubtitleOutcome(subtitleMode: rawValue.flatMap { ChineseSubtitleMode(rawValue: $0) } ?? .off)
    }

    static func storedSubtitleMode(for outcome: DownloadSubtitleOutcome) -> ChineseSubtitleMode {
        outcome.subtitleMode
    }
}
