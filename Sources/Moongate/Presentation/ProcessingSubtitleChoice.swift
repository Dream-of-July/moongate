import Foundation
import MoongateCore

/// The options sheet's subtitle controls, in the add popover's terms: one of
/// the three choices and a "translate into" language, nil for no translation.
/// Both go through `AddChoice.subtitleOutcome`, so the sheet and the popover
/// can never name the same result two ways.
struct ProcessingSubtitleChoice: Equatable {
    var choice: AddChoice
    /// The translation language, or nil for none.
    var language: String?

    init(choice: AddChoice, language: String?) {
        self.choice = choice
        self.language = language
    }

    /// What saved options stand for. A subtitle file without translation is
    /// recorded as no subtitle processing that still has a subtitle source.
    /// `defaultLanguage` fills in a translation that left its language open.
    init(reading configuration: LibraryProcessingConfiguration, defaultLanguage: String) {
        let language = configuration.targetLanguage ?? defaultLanguage
        switch ChineseSubtitleMode(rawValue: configuration.subtitleMode ?? "") ?? .off {
        case .off:
            if Self.keepsSourceSubtitle(configuration) {
                self.init(choice: .subtitleFile, language: nil)
            } else {
                // Shown in the menu once a choice with subtitles is picked.
                self.init(choice: .videoOnly, language: language)
            }
        case .burnOriginal: self.init(choice: .burnIn, language: nil)
        case .srtOnly: self.init(choice: .subtitleFile, language: language)
        case .burnIn: self.init(choice: .burnIn, language: language)
        }
    }

    /// No subtitle processing, yet a subtitle source: the original-language subtitle file.
    static func keepsSourceSubtitle(_ configuration: LibraryProcessingConfiguration) -> Bool {
        configuration.subtitleMode == ChineseSubtitleMode.off.rawValue
            && configuration.subtitleSource?.isEmpty == false
    }

    var outcome: DownloadSubtitleOutcome {
        choice.subtitleOutcome(translatingTo: language) ?? DownloadSubtitleOutcome.none
    }

    var subtitleMode: ChineseSubtitleMode { outcome.subtitleMode }

    /// "Subtitle file" without translation: the subtitle is kept in its own language.
    var keepsSourceSubtitle: Bool { choice.keepsSourceSubtitle(translatingTo: language) }

    /// Whether "no translation" can go with a subtitle file here. A task not
    /// started yet can keep the subtitle it already has a source for. A new
    /// pass over a finished video cannot make one (the pass only recognizes
    /// speech for a translation or for burning), so there only a version that
    /// already is one keeps the choice.
    static func offersUntranslatedFile(isQueued: Bool, original: LibraryProcessingConfiguration) -> Bool {
        if keepsSourceSubtitle(original) { return true }
        return isQueued && original.subtitleSource?.isEmpty == false
    }

    /// The options with this choice written into them. A language that is the
    /// one the options already meant is written back as it was, so going back
    /// to the original choice leaves nothing changed.
    func applied(
        to draft: LibraryProcessingConfiguration,
        original: LibraryProcessingConfiguration,
        defaultLanguage: String
    ) -> LibraryProcessingConfiguration {
        var updated = draft
        updated.subtitleMode = subtitleMode.rawValue
        if let language {
            updated.targetLanguage = language == (original.targetLanguage ?? defaultLanguage)
                ? original.targetLanguage : language
        } else {
            updated.targetLanguage = original.targetLanguage
        }
        return updated
    }

    /// A pick the menu cannot show: a subtitle file without translation where
    /// that cannot run becomes a translation into the default language.
    func allowed(offersUntranslatedFile: Bool, defaultLanguage: String) -> ProcessingSubtitleChoice {
        guard choice == .subtitleFile, language == nil, !offersUntranslatedFile else { return self }
        return ProcessingSubtitleChoice(choice: .subtitleFile, language: defaultLanguage)
    }
}
