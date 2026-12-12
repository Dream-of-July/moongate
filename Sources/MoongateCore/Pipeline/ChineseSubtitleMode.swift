import Foundation

/// 字幕处理方式（ready 页「字幕处理」分组的选项）
public enum ChineseSubtitleMode: String, CaseIterable, Codable, Sendable {
    case off
    case srtOnly
    case burnIn
    case burnOriginal

    public var localizationKey: String {
        switch self {
        case .off: return L.Ready.subtitleModeOff
        case .srtOnly: return L.Ready.subtitleModeSrtOnly
        case .burnIn: return L.Ready.subtitleModeBurnIn
        case .burnOriginal: return L.Ready.subtitleModeBurnOriginal
        }
    }

    public var requiresTranslation: Bool {
        self == .srtOnly || self == .burnIn
    }

    public var requiresBurner: Bool {
        self == .burnIn || self == .burnOriginal
    }
}
