import Foundation
import MoongateCore

/// Which soft subtitle the player draws over the clean video.
enum SubtitleDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case original
    case translation
    case bilingual
    case off

    var id: String { rawValue }

    /// What a subtitle document can show. A translation-only file still lists
    /// the originals of the cues the translator kept; that alone does not make
    /// "original" a real choice.
    struct Availability: Equatable, Sendable {
        var hasOriginal = false
        var hasTranslation = false

        static let none = Availability()

        init(hasOriginal: Bool = false, hasTranslation: Bool = false) {
            self.hasOriginal = hasOriginal
            self.hasTranslation = hasTranslation
        }

        init(_ document: SubtitleDocument?) {
            guard let document else { return }
            hasTranslation = document.cues.contains { $0.translation != nil }
            hasOriginal = hasTranslation
                ? document.cues.contains { $0.translation != nil && !$0.original.isEmpty }
                : document.cues.contains { !$0.original.isEmpty }
        }

        func allows(_ mode: SubtitleDisplayMode) -> Bool {
            switch mode {
            case .original: return hasOriginal
            case .translation: return hasTranslation
            case .bilingual: return hasOriginal && hasTranslation
            case .off: return true
            }
        }

        /// Both when there are both, else what there is, else nothing.
        var preferred: SubtitleDisplayMode {
            if hasOriginal && hasTranslation { return .bilingual }
            if hasTranslation { return .translation }
            if hasOriginal { return .original }
            return .off
        }
    }

    /// The mode a newly opened video starts in. A picture that already
    /// carries subtitles starts with soft subtitles off, so they never stack.
    /// Otherwise the remembered choice wins when this video has it.
    static func initial(
        remembered: SubtitleDisplayMode?,
        availability: Availability,
        videoHasBurnedSubtitles: Bool
    ) -> SubtitleDisplayMode {
        if videoHasBurnedSubtitles { return .off }
        if let remembered, availability.allows(remembered) { return remembered }
        return availability.preferred
    }

    /// Term glosses belong to the translation, so only the modes that show
    /// one can carry them.
    var showsGlosses: Bool { self == .translation || self == .bilingual }

    /// The text of one cue in this mode: translation above the original. A cue
    /// the translator kept in the original shows its original where the
    /// translation would be, as the translated SRT does. Corrections show in
    /// place of what was produced.
    func text(for cue: SubtitleDocument.Cue) -> (translation: String?, original: String?) {
        let shownOriginal = cue.shownOriginal
        let original = shownOriginal.isEmpty ? nil : shownOriginal
        let translation = cue.shownTranslation
        switch self {
        case .off:
            return (nil, nil)
        case .original:
            return (nil, original)
        case .translation:
            return translation.map { ($0, nil) } ?? (nil, original)
        case .bilingual:
            return (translation, original)
        }
    }
}
