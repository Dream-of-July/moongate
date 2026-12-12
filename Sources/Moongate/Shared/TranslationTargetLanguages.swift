import MoongateCore

/// The languages a subtitle can be translated into, and what each is called. The add
/// popover, the processing options sheet and Settings all list these, so a language added
/// here shows up in all three. The codes are the stored values and must not change.
enum TranslationTargetLanguages {
    static let listed = ["zh-Hans", "zh-Hant", "en"]

    /// The listed languages, then `current` when it is one the list does not have (set by
    /// hand or by another version), so a picker can always show what is stored.
    static func choices(including current: String?) -> [String] {
        guard let current, !listed.contains(current) else { return listed }
        return listed + [current]
    }

    /// The name's string key, or nil for a language that is not listed.
    static func nameKey(for code: String) -> String? {
        switch code {
        case "zh-Hans": L.Download.languageChineseSimplified
        case "zh-Hant": L.Download.languageChineseTraditional
        case "en": L.Download.languageEnglish
        default: nil
        }
    }

    /// The language's name in the app's language; an unlisted one shows its code.
    @MainActor
    static func name(for code: String, localizer: Localizer) -> String {
        nameKey(for: code).map { localizer.t($0) } ?? code
    }
}
