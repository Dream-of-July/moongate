@testable import Moongate
@testable import MoongateMobileCore
import XCTest

final class LocalizerTests: XCTestCase {
    func testAllLanguageTablesHaveIdenticalKeySets() {
        let en = Set(LocalizationTables.en.keys)
        let hans = Set(LocalizationTables.zhHans.keys)
        let hant = Set(LocalizationTables.zhHant.keys)
        XCTAssertEqual(en, hans, "en 与 zh-Hans 键集不一致：\(en.symmetricDifference(hans))")
        XCTAssertEqual(en, hant, "en 与 zh-Hant 键集不一致：\(en.symmetricDifference(hant))")
        XCTAssertFalse(en.isEmpty)
    }

    func testNoTableValueIsEmpty() {
        for (lang, table) in [("en", LocalizationTables.en),
                              ("zh-Hans", LocalizationTables.zhHans),
                              ("zh-Hant", LocalizationTables.zhHant)] {
            for (key, value) in table {
                XCTAssertFalse(
                    value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "\(lang) 的 \(key) 文案为空"
                )
            }
        }
    }

    func testMissingKeyFallsBackToKeyItself() {
        XCTAssertEqual(LocalizedStrings.string("L.Nonexistent.Key", language: .en), "L.Nonexistent.Key")
    }

    func testLookupReturnsLocalizedValue() {
        XCTAssertEqual(LocalizedStrings.string(L.Common.done, language: .en), "Done")
        XCTAssertEqual(LocalizedStrings.string(L.Common.done, language: .zhHans), "完成")
        XCTAssertEqual(LocalizedStrings.string(L.App.title, language: .zhHant), "月之門")
    }

    func testDownloadComponentsAndNewDownloadStringsAreLocalizedInEverySupportedLanguage() {
        let keys = [
            L.Components.preparing,
            L.Components.updating,
            L.Components.preparationFailed,
            L.Components.sectionTitle,
            L.Components.checkNow,
            L.Components.rollBack,
            L.Components.sourceManaged,
            L.Components.sourceHomebrew,
            L.Components.sourceEnvironment,
            L.Components.notInstalled,
            L.Download.linkPlaceholder,
            L.Download.multipleLinksHint,
            L.Download.linkCount,
            L.Download.quality,
            L.Download.subtitleResult,
            L.Download.outputFormat,
            L.Download.advancedOptions,
            L.Download.transcriptionModel,
            L.Download.useDefaultTranscriptionModel,
            L.Download.customTranscriptionModel,
            L.Download.transcriptionModelReadinessHint,
            L.Download.resolvingLinks,
            L.Download.resolvingProgress,
            L.Download.noUsableLinks,
            L.Download.download,
            L.Download.moreOptions,
            L.Download.actionLogin,
            L.Download.actionCheckComponents,
            L.Download.failureNetwork,
            L.Download.failureUnsupported,
            L.Download.failureComponentOutdated,
        ]

        for language in ResolvedLanguage.allCases {
            for key in keys {
                XCTAssertNotEqual(
                    LocalizedStrings.string(key, language: language),
                    key,
                    "\(key) must be translated for \(language.rawValue)"
                )
            }
        }

        XCTAssertEqual(LocalizedStrings.format(L.Download.linkCount, language: .zhHans, [3]), "3 个链接")
        XCTAssertEqual(LocalizedStrings.string(L.Download.subtitleResult, language: .zhHans), "字幕")
        // Settings > Download, onboarding, the inspector and the options
        // sheet all name a subtitle outcome the same way.
        XCTAssertEqual(
            DownloadSubtitleOutcome.allCases.map { LocalizedStrings.string($0.localizationKey, language: .zhHans) },
            ["无", "原文字幕压进画面", "翻译字幕文件", "翻译字幕压进画面"]
        )
        XCTAssertEqual(
            DownloadSubtitleOutcome.allCases.map(\.localizationKey),
            DownloadSubtitleOutcome.allCases.map { BrowseWording.subtitleOutcomeKey($0.subtitleMode) }
        )
        XCTAssertEqual(
            LocalizedStrings.format(L.Download.subtitleHintEmbedded, language: .zhHans, ["简体中文"]),
            "把简体中文字幕嵌入画面。"
        )
    }

    func testLibraryWorkspaceCoreStringsAreLocalizedForEnglishAndTraditionalChinese() {
        let keys = [
            L.Library.title,
            L.Library.allVideos,
            L.Library.active,
            L.Library.needsAttention,
            L.Library.completed,
            L.Library.pinned,
            L.Library.searchVideos,
            L.Library.startAll,
            L.Library.newDownload,
            L.Library.noVideos,
            L.Library.chooseVideoOrNewDownload,
            L.Library.videoMoved,
            L.Library.revealInFinder,
            L.Library.changeOptions,
            L.Library.reprocess,
            L.Library.fileInformation,
            L.Library.artifacts,
            L.Library.localRecognitionUnavailable,
            L.Library.cloudRecognitionUnavailable,
            L.Library.loginRequiredGeneric,
            L.Library.loginRequiredDetail,
            L.Library.localRecognitionUnavailableDetail,
            L.Library.cloudRecognitionUnavailableDetail,
            L.Library.interruptedDetail,
            L.Library.processingFailedDetail,
            L.Library.needsReviewDetail,
            L.Library.queued,
            L.Library.transcribing,
            L.Library.interrupted,
            L.Library.savedWithFormat,
            L.Library.reprocessNoOverwrite,
            L.Library.locateFileTitle,
            L.Library.updateFailed,
            L.Library.findOnDiskMenu,
            L.Library.findOnDiskNothingNew,
            L.Library.findOnDiskWait,
            L.Library.findOnDiskPaused,
            L.Library.restoreFromBackupMenu,
            L.Library.backupTitle,
            L.Library.backupDetail,
            L.Library.backupNone,
            L.Library.backupDamaged,
            L.Library.backupNewer,
            L.Library.backupRestored,
            L.Library.backupNothingNew,
            L.Library.backupRestoredUnreadable,
            L.Library.backupNothingNewUnreadable,
            L.Library.backupFailed,
            L.Library.cannotOpen,
            L.Library.cannotOpenNewer,
            L.Library.cannotOpenUnreadable,
            L.Library.notSaving,
            L.Library.damagedSetAside,
            L.Library.unreadableItems,
            L.Library.allUnreadable,
        ]

        for key in keys {
            let english = LocalizedStrings.string(key, language: .en)
            let traditional = LocalizedStrings.string(key, language: .zhHant)
            XCTAssertNotEqual(english, key, "\(key) must have an English workspace string")
            XCTAssertNotEqual(traditional, key, "\(key) must have a Traditional Chinese workspace string")
            XCTAssertFalse(
                english.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) },
                "English workspace copy must not fall back to a hard-coded Chinese literal: \(key)"
            )
        }

        XCTAssertEqual(LocalizedStrings.string(L.Library.allVideos, language: .en), "All Videos")
        XCTAssertEqual(LocalizedStrings.string(L.Library.allVideos, language: .zhHant), "全部影片")
        XCTAssertEqual(LocalizedStrings.string(L.Library.localRecognitionUnavailable, language: .zhHant), "本機辨識尚未準備好")
        XCTAssertEqual(LocalizedStrings.format(L.Library.savedWithFormat, language: .en, ["MP4"]), "Saved · MP4")
        XCTAssertEqual(LocalizedStrings.format(L.Library.recoveryFound, language: .zhHant, [2]), "發現 2 支已有影片")
    }

    func testReadyPageFormatAndSubtitleStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Ready.subtitleModeOff, language: .en), "Save source subtitle only")
        XCTAssertEqual(LocalizedStrings.string(L.Ready.subtitleModeOff, language: .zhHans), "仅保存源字幕")
        XCTAssertEqual(LocalizedStrings.string(L.Ready.subtitleModeOff, language: .zhHant), "僅儲存源字幕")
        XCTAssertEqual(
            LocalizedStrings.format(L.Ready.importedSubtitleFileLabel, language: .zhHans, ["demo.srt"]),
            "导入字幕：demo.srt"
        )
        XCTAssertEqual(
            LocalizedStrings.string(L.Ready.importedSubtitleUnsupported, language: .en),
            "Only SRT or VTT subtitle files are supported"
        )
    }

    func testQueueStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Queue.title, language: .en), "Download queue")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.title, language: .zhHans), "下载队列")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.title, language: .zhHant), "下載佇列")
        XCTAssertEqual(LocalizedStrings.format(L.Queue.taskCount, language: .en, [3]), "3 tasks")
        XCTAssertEqual(LocalizedStrings.format(L.Queue.taskCount, language: .zhHant, [3]), "3 個任務")
        XCTAssertEqual(LocalizedStrings.format(L.Queue.downloadingPercent, language: .en, [42]), "Downloading 42%")
        XCTAssertEqual(LocalizedStrings.format(L.Queue.failedWithReason, language: .zhHant, ["網路中斷"]), "失敗：網路中斷")
        XCTAssertEqual(LocalizedStrings.format(L.Queue.openQueueWithLabel, language: .en, ["2 in progress"]), "Open download queue: 2 in progress")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.removeHint, language: .zhHant), "只從佇列移除這個任務，不會刪除已下載檔案")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.remainingEstimating, language: .en), "Estimating time...")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.remainingEstimating, language: .zhHans), "正在估算时间")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.remainingEstimating, language: .zhHant), "正在估算時間")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.localASRGeneratedSubtitleReady, language: .zhHans), "已生成 AI 增强字幕")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.retryWithLocalASRConfigureHint, language: .en), "Configure AI-enhanced subtitles first. The downloaded video will be reused after setup.")
        XCTAssertEqual(LocalizedStrings.format(L.Queue.subtitleSourceActual, language: .zhHans, ["AI 增强字幕", "ja"]), "字幕：AI 增强字幕（ja）")
        XCTAssertEqual(LocalizedStrings.format(L.Queue.subtitleSourceQuality, language: .en, ["usable"]), "Quality: usable")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.subtitleSourceQualityExcellent, language: .zhHans), "优秀")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.subtitleSourceQualityGood, language: .en), "good")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.subtitleSourceQualityUnusable, language: .zhHant), "不可用")
        XCTAssertEqual(
            LocalizedStrings.string(L.Queue.subtitleSourceLowConfidenceSuggestion, language: .zhHans),
            "字幕可信度偏低；如结果不理想，可用 AI 增强或导入字幕重试。"
        )
        XCTAssertEqual(LocalizedStrings.format(L.Queue.subtitleSourceReason, language: .zhHant, ["平台字幕覆蓋不全"]), "原因：平台字幕覆蓋不全")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.subtitleSourceCandidates, language: .en), "Candidates")
        XCTAssertEqual(
            LocalizedStrings.string(L.Ready.cloudASRSetupRequired, language: .en),
            "Configure cloud precise recognition before using it."
        )
        XCTAssertEqual(
            LocalizedStrings.string(L.Queue.subtitleSourceCompareLocalASRUnavailable, language: .zhHant),
            "本機識別尚未設定，無法比較；已保留平台字幕。"
        )
    }

    func testSettingsPrimaryConfigurationStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Settings.languageSection, language: .en), "Language")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.languageSection, language: .zhHans), "语言")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.languageSection, language: .zhHant), "語言")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.followSystem, language: .en), "Follow system")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.langHans, language: .zhHant), "简体中文")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.langHant, language: .en), "繁體中文")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.smartTranslationPrompts, language: .zhHant), "AI 翻譯規劃")
        XCTAssertEqual(LocalizedStrings.format(L.Settings.connectionFailed, language: .zhHant, ["逾時"]), "連線失敗：逾時")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.appleActionOpenLanguageSettingsHelp, language: .zhHans), "打开系统设置，由你在系统里下载语言包；App 不会自动下载")
    }

    /// The welcome page and its "run initial setup again" item are retired, with their copy.
    func testRetiredWelcomeCopyIsGone() {
        for key in [
            "L.Settings.InitialSetupSection", "L.Settings.RestartInitialSetup",
            "L.Onboarding.WelcomeTitle", "L.Onboarding.Start",
        ] {
            for language in ResolvedLanguage.allCases {
                XCTAssertEqual(LocalizedStrings.string(key, language: language), key, "\(key) should be removed")
            }
        }
    }

    /// The agreed term is 下载组件 / 下載元件, and the line the queue fails with when
    /// preparation fails must still be recognised as "components missing" in every language.
    func testComponentCopyUsesTheAgreedTermAndKeepsTheMissingMarker() {
        XCTAssertEqual(LocalizedStrings.string(L.Components.preparing, language: .zhHans), "正在准备下载组件…")
        XCTAssertEqual(LocalizedStrings.string(L.Components.updating, language: .zhHans), "正在更新下载组件…")
        XCTAssertEqual(LocalizedStrings.string(L.Components.sectionTitle, language: .zhHant), "下載元件")
        for language in ResolvedLanguage.allCases {
            let failure = LocalizedStrings.string(L.Components.preparationFailed, language: language)
            XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: failure), .componentMissing, failure)
        }
    }

    func testSettingsSecondarySectionsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneGeneral, language: .en), "General")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneSubtitles, language: .en), "Subtitles & Translation")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneSubtitles, language: .zhHans), "字幕与翻译")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneLocalSpeech, language: .en), "Subtitle Recognition")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneLocalSpeech, language: .zhHant), "字幕識別")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneAIServices, language: .en), "AI Services")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneVideoOutput, language: .en), "Video & Output")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneSiteLogin, language: .en), "Site Login")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneComponents, language: .en), "Components & Storage")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.paneUpdates, language: .en), "Updates & About")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.performanceSection, language: .en), "Performance")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.notificationsSection, language: .zhHans), "完成提醒")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.completionSound, language: .zhHant), "佇列完成時播放提示音")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.localASRSection, language: .en), "Subtitle Recognition")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.subtitleRecognitionAutomatic, language: .zhHans), "自动（推荐）")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.componentStatusOptional, language: .zhHant), "可稍後")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.localASRRepairSetup, language: .zhHans), "修复/配置")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASRSection, language: .en), "Cloud Recognition")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASREnabled, language: .zhHans), "允许使用云端精准识别")
        XCTAssertEqual(
            LocalizedStrings.string(L.Settings.cloudASRExperimentalHelp, language: .zhHans),
            "实验功能。只有当你明确选择云端识别时，才会把音频发送到你配置的服务商。"
        )
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASRConsentAccepted, language: .zhHant), "我理解會上傳音訊並可能產生 API 費用")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASRModel, language: .en), "Transcription model")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASRReady, language: .zhHans), "云端精准识别已就绪")
        XCTAssertEqual(
            LocalizedStrings.string(L.Settings.cloudASRModelNeedsAlignment, language: .en),
            "This model needs a timed guide before it can produce subtitles. Configure local recognition, or use whisper-1."
        )
        XCTAssertEqual(
            LocalizedStrings.string(L.Settings.cloudASRUsesLocalTimingGuide, language: .zhHans),
            "这个模型会先用本地识别生成时间轴参考，再把云端文本对齐到这条时间轴。"
        )
        XCTAssertEqual(LocalizedStrings.string(L.Settings.storageSection, language: .zhHans), "存储")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.storageVADPackage, language: .zhHans), "减少空白与重复检测包")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.storageDependencyComponents, language: .en), "Dependency components")
        XCTAssertEqual(
            LocalizedStrings.format(L.Settings.storageUninstallDependencyConfirm, language: .zhHans, ["yt-dlp"]),
            "卸载 yt-dlp？这会影响视频下载、合并或字幕烧录。之后可以通过“安装依赖组件”重新安装。"
        )
        XCTAssertEqual(LocalizedStrings.string(L.Settings.styleSection, language: .zhHans), "字幕样式")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.subtitleStyle, language: .en), "Translated subtitle style")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.subtitleStyleBilingual, language: .zhHant), "雙語（原文 + 譯文）")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.subtitleStyleChineseOnly, language: .zhHans), "仅译文")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.burnSection, language: .zhHant), "嵌入字幕與轉換格式")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.loginSection, language: .zhHant), "站點登入")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.clearLoginAction, language: .en), "Clear login info")
    }

    func testAppAndSummaryStringsAreLocalized() {
        XCTAssertEqual(
            LocalizedStrings.format(L.App.abortRunningTasks, language: .en, [2]),
            "Downloads are still in progress (2)."
        )
        XCTAssertEqual(
            LocalizedStrings.format(L.App.abortPausedTasks, language: .zhHant, [3, 1]),
            "仍有 3 個下載未完成（含 1 個已暫停）。"
        )
        XCTAssertEqual(LocalizedStrings.string(L.App.keepTasks, language: .en), "Keep Downloading")
        XCTAssertEqual(LocalizedStrings.string(L.App.abortTasks, language: .zhHant), "停止下載")
    }

    func testLoginStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.format(L.Login.title, language: .en, ["YouTube"]), "Sign In to YouTube")
        XCTAssertEqual(LocalizedStrings.format(L.Login.title, language: .zhHant, ["YouTube"]), "登入 YouTube")
        XCTAssertEqual(LocalizedStrings.format(L.Login.verifyTitle, language: .zhHans, ["example.com"]), "验证 example.com")
        // 状态指示只说「是否已登录」，不再出现「检测到 Cookie」这种实现细节。
        XCTAssertEqual(LocalizedStrings.string(L.Login.statusSignedIn, language: .zhHans), "已登录，可以继续")
        XCTAssertEqual(LocalizedStrings.string(L.Login.statusSignedOut, language: .zhHans), "尚未登录")
        XCTAssertEqual(LocalizedStrings.string(L.Login.statusSignedOut, language: .en), "Not signed in yet")
        XCTAssertEqual(LocalizedStrings.string(L.Login.loadFailed, language: .zhHant), "頁面載入失敗，請檢查網路後重試")
    }

    func testDependencySetupStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.title, language: .en), "Set Up Download Components")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.title, language: .zhHans), "安装下载组件")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.title, language: .zhHant), "安裝下載元件")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.openBrew, language: .en), "Open brew.sh")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.statusInstalled, language: .zhHant), "已安裝")
        XCTAssertEqual(
            LocalizedStrings.format(L.Dependency.installIncomplete, language: .en, [7]),
            "Installation did not finish (exit code 7). Check the log."
        )
        XCTAssertEqual(
            LocalizedStrings.format(L.Dependency.uninstallIncomplete, language: .zhHans, [9]),
            "卸载未完成（退出码 9），请查看日志。"
        )
        XCTAssertEqual(
            LocalizedStrings.format(L.Dependency.componentAccessibilityLabel, language: .zhHant, ["ffmpeg", "字幕燒錄"]),
            "ffmpeg，字幕燒錄"
        )
    }

    func testDependencyUpdateStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.updateComponents, language: .en), "Update Components")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.updateComponents, language: .zhHans), "更新组件")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.updateComponents, language: .zhHant), "更新元件")
        XCTAssertEqual(
            LocalizedStrings.string(L.Dependency.updateDescription, language: .zhHans),
            "视频网站最近有改动，需要更新下载组件才能继续解析这个链接。"
        )
        XCTAssertEqual(
            LocalizedStrings.format(L.Dependency.updateIncomplete, language: .en, [1]),
            "The update did not finish (exit code 1). Check the details."
        )
        XCTAssertEqual(
            LocalizedStrings.format(L.Dependency.manualUpdateOther, language: .zhHant, ["node"]),
            "node：請用當初安裝它的方式更新。"
        )
    }

    func testUpdateStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Update.sectionTitle, language: .en), "Updates")
        XCTAssertEqual(LocalizedStrings.string(L.Update.sectionTitle, language: .zhHans), "更新")
        XCTAssertEqual(LocalizedStrings.string(L.Update.upToDate, language: .zhHant), "已是最新版本")
        XCTAssertEqual(
            LocalizedStrings.format(L.Update.available, language: .en, ["0.7.0"]),
            "New version v0.7.0 available"
        )
        XCTAssertEqual(LocalizedStrings.string(L.Update.updateAvailableStatus, language: .en), "Update available")
        XCTAssertEqual(LocalizedStrings.string(L.Update.updateAvailableStatus, language: .zhHans), "有可用更新")
        XCTAssertEqual(LocalizedStrings.string(L.Update.updateAvailableStatus, language: .zhHant), "有可用更新")
        XCTAssertEqual(
            LocalizedStrings.format(L.Update.downloadingPercent, language: .zhHant, [42]),
            "正在下載更新…42%"
        )
        XCTAssertEqual(
            LocalizedStrings.format(L.Update.installDirectoryNotWritable, language: .en, ["/Applications"]),
            "Moongate cannot write to /Applications, so automatic installation cannot continue. Run as an administrator or download manually from GitHub."
        )
    }

    func testAutoResolvesByPreferredLanguage() {
        XCTAssertEqual(AppLanguage.auto.resolved(preferredLanguages: ["en-US"]), .en)
        XCTAssertEqual(AppLanguage.auto.resolved(preferredLanguages: ["zh-Hans-CN"]), .zhHans)
        XCTAssertEqual(AppLanguage.auto.resolved(preferredLanguages: ["zh-Hant-TW"]), .zhHant)
        XCTAssertEqual(AppLanguage.auto.resolved(preferredLanguages: ["zh-TW"]), .zhHant)
        XCTAssertEqual(AppLanguage.auto.resolved(preferredLanguages: ["fr-FR"]), .en)
        // 显式选择优先于系统语言。
        XCTAssertEqual(AppLanguage.zhHant.resolved(preferredLanguages: ["en-US"]), .zhHant)
    }
}
