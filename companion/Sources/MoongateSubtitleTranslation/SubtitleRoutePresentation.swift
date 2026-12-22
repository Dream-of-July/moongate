import Foundation

public struct SubtitleRoutePresentation: Identifiable, Equatable, Sendable {
    public let id: SubtitleTranslationPreference
    public let name: String
    public let status: String
    public let isSelectable: Bool
    public let reason: String
}

public enum SubtitleRouteLanguage: Sendable {
    case en, zhHans, zhHant

    private func text(_ en: String, _ hans: String, _ hant: String) -> String {
        switch self {
        case .en: en
        case .zhHans: hans
        case .zhHant: hant
        }
    }

    private func name(_ preference: SubtitleTranslationPreference) -> String {
        switch preference {
        case .automatic: text("Automatic", "自动", "自動")
        case .system: text("System Translation", "系统翻译", "系統翻譯")
        case .appleIntelligence: text("On-device Apple Intelligence", "本机 Apple Intelligence", "本機 Apple Intelligence")
        case .configuredAPI: text("Configured API", "配置的 API", "設定的 API")
        }
    }

    private func detail(_ issue: SubtitleTranslationAvailability) -> String {
        switch issue {
        case .ready: text("Ready", "可用", "可用")
        case .unsupportedPlatform: text("Requires macOS 26 or iOS 26 and the system framework.", "需要 macOS 26 或 iOS 26 及相应系统框架。", "需要 macOS 26 或 iOS 26 及對應的系統框架。")
        case .deviceIneligible: text("This device is not eligible.", "这台设备不支持。", "這台裝置不支援。")
        case .needsLanguageDownload: text("Download the translation languages first.", "请先下载翻译语言包。", "請先下載翻譯語言包。")
        case .unsupportedPair: text("This language direction is unsupported.", "不支持这个翻译方向。", "不支援此翻譯方向。")
        case .modelDisabled: text("Turn on Apple Intelligence in Settings.", "请在设置中打开 Apple Intelligence。", "請在設定中開啟 Apple Intelligence。")
        case .modelNotReady: text("The on-device model is not ready.", "本机模型尚未就绪。", "本機模型尚未就緒。")
        case .unconfirmed: text("Availability is unconfirmed.", "尚未确认可用性。", "尚未確認可用性。")
        }
    }

    public func failure(_ error: Error) -> String {
        switch error {
        case let SubtitleTranslationUnavailable.explicit(route, issue):
            return name(route == .system ? .system : .appleIntelligence) + " · " + detail(issue)
        case let SubtitleTranslationUnavailable.automatic(system, model):
            return failure(SubtitleTranslationUnavailable.explicit(.system, system)) + " "
                + failure(SubtitleTranslationUnavailable.explicit(.appleIntelligence, model))
        case SubtitleModelFailure.refused:
            return text("Apple Intelligence declined this batch.", "Apple Intelligence 拒绝翻译这批字幕。", "Apple Intelligence 拒絕翻譯這批字幕。")
        case SubtitleModelFailure.contextLimit:
            return text("A subtitle exceeds the model’s context window.", "单句字幕超出模型的上下文上限。", "單句字幕超出模型的上下文上限。")
        case is SubtitleTranslationLocalEngines.Failure:
            return text("The lines do not match the original subtitles.", "译文无法与原字幕逐句对应。", "譯文無法與原字幕逐句對應。")
        default:
            return text("On-device translation failed.", "本机翻译失败。", "本機翻譯失敗。")
        }
    }

    public var unknownPair: String {
        text("Check the source and target languages.", "请确认原文和译文语言。", "請確認原文和譯文語言。")
    }

    public func rows(pair: SubtitleTranslationPair?, readiness: SubtitleTranslationReadiness?,
                     apiConfigured: Bool, systemUsesAPIPlanning: Bool = false) -> [SubtitleRoutePresentation] {
        SubtitleTranslationPreference.allCases.map { preference in
            func row(_ status: String, _ selectable: Bool, _ reason: String) -> SubtitleRoutePresentation {
                .init(id: preference, name: name(preference), status: status, isSelectable: selectable, reason: reason)
            }
            let unknown = text("Unknown", "未知", "未知")
            if preference == .configuredAPI {
                return apiConfigured
                    ? row(text("Configured", "已配置", "已設定"), true,
                          text("Using this service may incur charges.", "使用此服务可能产生费用。", "使用此服務可能產生費用。"))
                    : row(text("Not configured", "未配置", "未設定"), false,
                          text("Configure an API service first.", "请先配置 API 服务。", "請先設定 API 服務。"))
            }
            guard let pair else { return row(unknown, false, unknownPair) }
            switch SubtitleTranslationPolicy.resolve(preference, pair: pair, readiness: readiness) {
            case .unchanged:
                return row(text("No translation needed", "无需翻译", "無需翻譯"), true,
                           text("The languages match.", "原文和译文语言相同。", "原文和譯文語言相同。"))
            case let .local(route):
                if preference == .system && systemUsesAPIPlanning {
                    return row(detail(.ready), true, text(
                        "Translation runs on this device. Translation planning uses an API and may incur charges.",
                        "系统翻译在本机运行。已开启的翻译规划会调用 API，可能产生费用。",
                        "系統翻譯在本機執行。已開啟的翻譯規劃會呼叫 API，可能產生費用。"))
                }
                let selected = name(route == .system ? .system : .appleIntelligence)
                return row(detail(.ready), true, preference == .automatic
                    ? text("Uses \(selected) without an API.", "自动使用\(selected)，不会调用 API。", "自動使用\(selected)，不會呼叫 API。")
                    : text("Runs on this device.", "仅在本机处理。", "僅在本機處理。"))
            case let .unavailable(issue):
                let unconfirmed: Bool
                switch issue {
                case .explicit(_, let status): unconfirmed = status == .unconfirmed
                case let .automatic(system, model): unconfirmed = system == .unconfirmed || model == .unconfirmed
                }
                return row(unconfirmed ? unknown : text("Unavailable", "不可用", "無法使用"), false, failure(issue))
            case .configuredAPIRequiresAuthorization:
                return row(unknown, false, detail(.unconfirmed))
            }
        }
    }
}
