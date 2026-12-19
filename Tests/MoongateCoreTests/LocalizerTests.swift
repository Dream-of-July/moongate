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

    func testRetiredLibraryAndSettingsCopyIsNotShipped() {
        let retired = [
            "L.Library.ArtifactPending",
            "L.Library.ReprocessNoOverwrite",
            "L.Library.ReprocessNoPlan",
            "L.Settings.NotificationsSection",
            "L.Settings.LanguageSection",
            "L.Settings.DownloadDefaultsFooter",
            "L.Settings.LoginSection",
        ]
        for (language, table) in [("en", LocalizationTables.en),
                                  ("zh-Hans", LocalizationTables.zhHans),
                                  ("zh-Hant", LocalizationTables.zhHant)] {
            for key in retired {
                XCTAssertNil(table[key], "\(language): \(key)")
            }
        }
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

    /// The batch summary joins these with " · ", so none of them may end like a sentence.
    func testBatchSummaryFragmentsCarryNoSentencePunctuation() {
        for language in ResolvedLanguage.allCases {
            for key in [L.Main.batchAdded, L.Main.batchDuplicateCount, L.Main.batchFailedCount] {
                let value = LocalizedStrings.string(key, language: language)
                XCTAssertFalse(value.hasSuffix("。") || value.hasSuffix("."), "\(language) \(key): \(value)")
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
            L.Download.linkCount,
            L.Download.quality,
            L.Download.subtitleResult,
            L.Download.outputFormat,
            L.Download.noUsableLinks,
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
        XCTAssertEqual(LocalizedStrings.string(L.Library.localRecognitionUnavailable, language: .zhHant), "本機辨識還沒準備好")
        XCTAssertEqual(LocalizedStrings.format(L.Library.recoveryFound, language: .zhHant, [2]), "找到 2 支以前下載的影片")
    }

    func testReadyPageFormatAndSubtitleStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Ready.subtitleModeOff, language: .en), "Save original subtitles only")
        XCTAssertEqual(LocalizedStrings.string(L.Ready.subtitleModeOff, language: .zhHans), "只保存原文字幕")
        XCTAssertEqual(LocalizedStrings.string(L.Ready.subtitleModeOff, language: .zhHant), "只儲存原文字幕")
        XCTAssertEqual(
            LocalizedStrings.string(L.Ready.importedSubtitleUnsupported, language: .en),
            "Only SRT or VTT subtitle files are supported"
        )
    }

    func testQueueStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.format(L.Queue.failedWithReason, language: .zhHant, ["網路中斷"]), "失敗：網路中斷")
        XCTAssertEqual(LocalizedStrings.string(L.Queue.localASRGeneratedSubtitleReady, language: .zhHans), "已生成 AI 增强字幕")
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
        XCTAssertEqual(LocalizedStrings.string(L.Settings.followSystem, language: .en), "Follow system")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.langHans, language: .zhHant), "简体中文")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.langHant, language: .en), "繁體中文")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.smartTranslationPrompts, language: .zhHant), "先通讀全文再翻譯")
        XCTAssertEqual(LocalizedStrings.format(L.Settings.connectionFailed, language: .zhHant, ["逾時"]), "連線失敗：逾時")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.appleActionOpenLanguageSettingsHelp, language: .zhHans), "在系统设置里下载语言")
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

    /// Remove from Library went: Move to Trash is the one way to delete a
    /// video, so its copy, its Undo and its dead-end notices went with it.
    func testRetiredRemoveFromLibraryCopyIsGone() {
        for key in [
            "L.Library.RemoveFromLibrary", "L.Library.RemoveHint", "L.Library.Removed", "L.Library.RemovedCount",
            "L.Library.RemoveSkippedBusy", "L.Library.Undo", "L.Library.NoFileToTrash",
            "L.Library.FileMissingRemoveOnly", "L.Library.TrashSkippedNoFileCount",
        ] {
            for language in ResolvedLanguage.allCases {
                XCTAssertEqual(LocalizedStrings.string(key, language: language), key, "\(key) should be removed")
            }
        }
        for language in ResolvedLanguage.allCases {
            for (key, value) in LocalizedStrings.table(for: language) {
                XCTAssertFalse(value.contains("移出资料库") || value.contains("移出資料庫") || value.contains("Remove from Library"),
                               "\(language.rawValue) \(key) still mentions the retired action: \(value)")
            }
        }
    }

    /// One word per idea in the Chinese tables: 字幕压进画面, 本机识别, 云端识别, 下载组件,
    /// 字幕文件 (and the Traditional equivalents). Sentences stored in the library (queue
    /// status lines, the cloud setup line, the burn failure reason) keep their old wording,
    /// because older records are read back and matched.
    func testChineseCopyUsesTheAgreedTerms() {
        let stored: (String) -> Bool = { key in
            key.hasPrefix("L.Queue.") || key == L.Ready.cloudASRSetupRequired || key == L.Core.errorBurnFailed
        }
        let retired: [ResolvedLanguage: [String]] = [
            .zhHans: ["烧录", "嵌入", "压制", "精准识别", "本地识别", "本机字幕识别", "依赖组件", "本地 ASR", "离线"],
            .zhHant: ["燒錄", "嵌入", "壓製", "精準", "識別", "本地辨識", "本機字幕辨識", "依賴元件"],
        ]
        for (language, words) in retired {
            for (key, value) in LocalizedStrings.table(for: language) where !stored(key) {
                for word in words {
                    XCTAssertFalse(value.contains(word), "\(language.rawValue) \(key) still says \(word): \(value)")
                }
                if language == .zhHant, value.contains("字幕檔") {
                    XCTAssertTrue(value.contains("字幕檔案"), "\(key) should say 字幕檔案: \(value)")
                }
            }
        }
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASRSection, language: .zhHans), "云端识别")
        // Spec §3: the row's label says 本機辨識, so the status is the state alone.
        XCTAssertEqual(LocalizedStrings.string(L.Settings.localRecognitionStatusOff, language: .zhHant), "未啟用")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.checking, language: .zhHans), "正在检查下载组件…")
        // Stored wording stays as it was.
        XCTAssertEqual(LocalizedStrings.string(L.Queue.phaseBurn, language: .zhHans), "压进画面")
        XCTAssertEqual(LocalizedStrings.string(L.Ready.cloudASRSetupRequired, language: .zhHans), "使用前请先配置云端精准识别。")
    }

    /// The controls M5 hid (concurrency, encoder, 1080p cap, always H.264, the advanced
    /// translation services, the fixed save-location text) took their copy with them.
    func testRetiredSettingsCopyIsGone() {
        for key in [
            "L.Settings.PerformanceSection", "L.Settings.PerformanceFooter", "L.Settings.BurnSection",
            "L.Settings.EncodingFooter", "L.Settings.EncodeBackendAuto", "L.Settings.EncodeBackendHardware",
            "L.Settings.EncodeBackendSoftware", "L.Settings.ConcurrentDownloadsCount", "L.Settings.ConcurrentBurnsCount",
            "L.Settings.ScaleHD1080", "L.Settings.AlwaysH264Toggle", "L.Settings.SaveLocationValue",
            "L.Settings.ShowAdvancedTranslation", "L.Settings.SeparateTranslationService",
            "L.Settings.SeparateTranslationFooter", "L.Settings.SeparateSummaryService",
            "L.Settings.SeparateSummaryFooter", "L.Settings.ServiceInterface", "L.Settings.SummaryNeedsService",
            "L.Settings.PaneStorage", "L.Settings.PaneDownloads", "L.Settings.PaneSubtitleOptions",
            "L.Settings.PaneTranslation",
        ] {
            for language in ResolvedLanguage.allCases {
                XCTAssertEqual(LocalizedStrings.string(key, language: language), key, "\(key) should be removed")
            }
        }
    }

    /// The four translation engines removed on 2026-12-12 took their readiness copy with
    /// them: no remaining engine can report these states, so no screen can show them.
    func testRetiredTranslationEngineCopyIsGone() {
        for key in [
            "L.Core.ReadinessAppleIntelligenceUnavailable", "L.Core.ReadinessModelUnavailable",
            "L.Core.ReadinessNeedsExecutionAdapter", "L.Core.ReadinessPCCUnavailable",
            "L.Settings.AppleActionOpenAppleIntelligenceSettings",
            "L.Settings.AppleActionOpenAppleIntelligenceSettingsHelp",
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
        XCTAssertEqual(LocalizedStrings.string(L.Settings.completionSound, language: .zhHant), "全部完成時播放提示音")
        // Named like the picker inside it.
        XCTAssertEqual(LocalizedStrings.string(L.Settings.localASRSection, language: .en), "Subtitle Source")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.subtitleRecognitionAutomatic, language: .zhHans), "自动（推荐）")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASRSection, language: .en), "Cloud Recognition")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASREnabled, language: .zhHans), "使用云端识别")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASRConsentAccepted, language: .zhHant), "我知道聲音會上傳，可能產生費用")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASRModel, language: .en), "Recognition model")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.cloudASRReady, language: .zhHans), "云端识别已就绪")
        XCTAssertEqual(
            LocalizedStrings.string(L.Settings.cloudASRModelNeedsAlignment, language: .en),
            "This model doesn’t give timings for each line, so it needs recognition on this Mac. Turn that on first, or use whisper-1."
        )
        XCTAssertEqual(
            LocalizedStrings.string(L.Settings.cloudASRUsesLocalTimingGuide, language: .zhHans),
            "会先用本机识别定好每句的时间，再填入云端识别的文字。"
        )
        XCTAssertEqual(LocalizedStrings.string(L.Settings.storageSection, language: .zhHans), "存储")
        // The section is used for playback too; only the style row is about burning in.
        XCTAssertEqual(LocalizedStrings.string(L.Settings.styleSection, language: .zhHans), "字幕外观")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.subtitleStyle, language: .en), "Burned-in subtitles")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.subtitleStyleBilingual, language: .zhHant), "雙語")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.subtitleStyleChineseOnly, language: .zhHans), "只有译文")
        // The confirmation button repeats the row it confirms, without the ellipsis.
        XCTAssertEqual(LocalizedStrings.string(L.Settings.clearLoginAction, language: .en), "Clear All Sign-Ins")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.clearLoginAction, language: .zhHans), "清除所有登录")
        XCTAssertEqual(LocalizedStrings.string(L.Settings.clearLoginAction, language: .zhHant), "清除所有登入")
    }

    /// The recovery sheet lists 12 names and then the rest, which can be one.
    func testTheRecoveryRemainderReadsRightForOneVideo() {
        XCTAssertEqual(LocalizedStrings.format(L.Library.recoveryAdditional, language: .en, [1]), "And 1 more")
        XCTAssertEqual(LocalizedStrings.format(L.Library.recoveryAdditional, language: .zhHans, [1]), "还有 1 个视频")
        XCTAssertEqual(LocalizedStrings.format(L.Library.recoveryAdditional, language: .zhHant, [1]), "還有 1 支影片")
    }

    func testAppAndSummaryStringsAreLocalized() {
        XCTAssertEqual(
            LocalizedStrings.format(L.App.abortRunningTasks, language: .en, [2]),
            "Quit with unfinished tasks (2)?"
        )
        // The paused count is still passed but no longer said: it does not help decide.
        XCTAssertEqual(
            LocalizedStrings.format(L.App.abortPausedTasks, language: .zhHant, [3, 1]),
            "還有 3 個任務沒完成，要結束嗎？"
        )
        XCTAssertEqual(
            LocalizedStrings.format(L.App.abortPausedTasks, language: .zhHans, [3, 1]),
            LocalizedStrings.format(L.App.abortRunningTasks, language: .zhHans, [3])
        )
        XCTAssertEqual(LocalizedStrings.string(L.App.abortTasks, language: .en), "Quit")
        XCTAssertEqual(LocalizedStrings.string(L.App.abortTasks, language: .zhHans), "退出")
        XCTAssertEqual(LocalizedStrings.string(L.App.abortTasks, language: .zhHant), "結束")
    }

    func testLoginStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.format(L.Login.title, language: .en, ["YouTube"]), "Sign In to YouTube")
        XCTAssertEqual(LocalizedStrings.format(L.Login.title, language: .zhHant, ["YouTube"]), "登入 YouTube")
        XCTAssertEqual(LocalizedStrings.format(L.Login.verifyTitle, language: .zhHans, ["example.com"]), "验证 example.com")
        // 状态指示只说「是否已登录」，不再出现「检测到 Cookie」这种实现细节。
        XCTAssertEqual(LocalizedStrings.string(L.Login.statusSignedIn, language: .zhHans), "已登录")
        XCTAssertEqual(LocalizedStrings.string(L.Login.statusSignedIn, language: .en), "Signed in")
        // Names the button that helps.
        XCTAssertEqual(LocalizedStrings.string(L.Login.loadFailed, language: .zhHans), "页面打不开。检查网络后点重新载入。")
        XCTAssertEqual(LocalizedStrings.string(L.Login.loadFailed, language: .zhHant), "頁面打不開。檢查網路後按重新載入。")
    }

    func testDependencySetupStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.title, language: .en), "Set Up Download Components")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.title, language: .zhHans), "安装下载组件")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.title, language: .zhHant), "安裝下載元件")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.openBrew, language: .en), "Open brew.sh")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.statusInstalled, language: .zhHant), "已安裝")
        // The exit status goes to the log, not into the sentence.
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.installIncomplete, language: .en), "The installation didn’t finish.")
        XCTAssertEqual(LocalizedStrings.string(L.Dependency.installIncomplete, language: .zhHans), "安装没有完成。")
        XCTAssertEqual(
            LocalizedStrings.format(L.Dependency.componentAccessibilityLabel, language: .zhHant, ["ffmpeg", "字幕燒錄"]),
            "ffmpeg，字幕燒錄"
        )
    }

    func testUpdateStringsAreLocalized() {
        XCTAssertEqual(LocalizedStrings.string(L.Update.sectionTitle, language: .en), "Updates")
        XCTAssertEqual(LocalizedStrings.string(L.Update.sectionTitle, language: .zhHans), "更新")
        XCTAssertEqual(LocalizedStrings.string(L.Update.upToDate, language: .zhHant), "已是最新版本")
        XCTAssertEqual(LocalizedStrings.string(L.Update.updateAvailableStatus, language: .en), "Update available")
        XCTAssertEqual(LocalizedStrings.string(L.Update.updateAvailableStatus, language: .zhHans), "有可用更新")
        XCTAssertEqual(LocalizedStrings.string(L.Update.updateAvailableStatus, language: .zhHant), "有可用更新")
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
