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
///
/// 默认字幕不在这里：添加浮层每次都会覆盖它，而字幕形态本来就不预填。它的存储键
/// `lastSubtitleMode` 还在，续跑旧任务时拿它兜底。目标语言只在「字幕与翻译」里。
extension SettingsView {
    var downloadDefaultsSection: some View {
        Section {
            Picker(selection: $draft.defaultDownloadFormat) {
                ForEach(DownloadFormatChoice.allCases) { format in
                    Text(localizer.t(format.localizationKey)).tag(format)
                }
            } label: {
                Label(localizer.t(L.Download.outputFormat), systemImage: "film")
                if let note = defaultFormatNote {
                    Text(note)
                }
            }
            Picker(selection: $draft.defaultDownloadResolution) {
                ForEach(DownloadResolution.allCases) { resolution in
                    Text(localizer.t(resolution.localizationKey)).tag(resolution)
                }
            } label: {
                Label(localizer.t(L.Download.quality), systemImage: "sparkles.tv")
            }
        } header: {
            Text(localizer.t(L.Settings.downloadDefaultsSection))
        }
    }

    /// 翻译目标语言，只在「字幕与翻译」的翻译那一段。
    var targetLanguagePicker: some View {
        Picker(selection: $draft.translationTargetLanguage) {
            ForEach(
                TranslationTargetLanguages.choices(including: draft.translationTargetLanguage), id: \.self
            ) { code in
                Text(TranslationTargetLanguages.name(for: code, localizer: localizer)).tag(code)
            }
        } label: {
            Label(localizer.t(L.Download.targetLanguage), systemImage: "globe")
        }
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
