import Foundation
import MoongateCore

/// The result a person wants from subtitles. This deliberately avoids exposing
/// recognizer names or pipeline stages in the normal download flow.
enum DownloadSubtitleOutcome: String, CaseIterable, Identifiable, Sendable {
    case none
    case original
    case translatedFile
    case embeddedTranslation

    var id: String { rawValue }

    /// The same label the inspector and the options sheet show for this
    /// outcome, so Settings, onboarding and the library use one wording.
    var localizationKey: String {
        BrowseWording.subtitleOutcomeKey(subtitleMode)
    }

    /// The one mapping from a subtitle outcome to the processing mode the
    /// pipeline runs. Every case has exactly one mode and back, so stored
    /// modes round-trip unchanged.
    var subtitleMode: ChineseSubtitleMode {
        switch self {
        case .none: .off
        case .original: .burnOriginal
        case .translatedFile: .srtOnly
        case .embeddedTranslation: .burnIn
        }
    }

    init(subtitleMode: ChineseSubtitleMode) {
        switch subtitleMode {
        case .off: self = .none
        case .srtOnly: self = .translatedFile
        case .burnIn: self = .embeddedTranslation
        case .burnOriginal: self = .original
        }
    }
}

/// A deliberately small, human-facing choice. Exact models remain an
/// advanced option and are only carried through when a person asks for one.
enum DownloadRecognitionChoice: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case local
    case cloud

    var id: String { rawValue }

    /// The choice a saved subtitle source stands for: only an explicit
    /// on-device or cloud source is more than "automatic".
    init(subtitleSource source: String?) {
        if source == SubtitleSourceKind.localASR.rawValue {
            self = .local
        } else if source == SubtitleSourceKind.cloudASR.rawValue {
            self = .cloud
        } else {
            self = .automatic
        }
    }

    var localizationKey: String {
        switch self {
        case .automatic: L.Download.recognitionAutomatic
        case .local: L.Download.recognitionLocal
        case .cloud: L.Download.recognitionCloud
        }
    }
}

/// Presentation-layer draft for a new download. It translates concise outcome
/// choices into the stable, queue-owned configuration without changing the
/// existing processing contract.
struct DownloadOptionsDraft: Equatable, Sendable {
    var quality: String
    var outputFormat: OutputFormat
    var subtitleOutcome: DownloadSubtitleOutcome
    var recognitionChoice: DownloadRecognitionChoice {
        didSet {
            subtitleSourcePolicy = Self.policy(for: recognitionChoice)
        }
    }
    var targetLanguage: String
    var subtitleStyle: SubtitleStyle
    var localModelID: String?
    var translationModel: String?
    /// 画面翻译. Off unless the person switches it on for this download.
    var screenText: Bool
    /// 名词注释. Off unless the person switches it on for this download.
    var glosses: Bool

    /// Keeps the exact queue-level policy until a person explicitly changes
    /// the advanced recognition choice. This preserves distinctions such as
    /// prefer-local versus force-local when reopening a queued task.
    private var subtitleSourcePolicy: SubtitleSourcePolicy

    init(configuration: QueuedProcessingConfiguration) {
        quality = configuration.quality
        outputFormat = configuration.outputFormat
        subtitleOutcome = DownloadSubtitleOutcome(subtitleMode: configuration.subtitleMode)
        subtitleSourcePolicy = configuration.subtitleSourcePolicy
        recognitionChoice = Self.recognitionChoice(for: configuration.subtitleSourcePolicy)
        targetLanguage = configuration.targetLanguage
        subtitleStyle = configuration.subtitleStyle
        localModelID = configuration.transcriptionModel
        translationModel = configuration.translationModel
        screenText = configuration.screenText
        glosses = configuration.glosses
    }

    static func defaults(from settings: AppSettings) -> Self {
        Self(configuration: .defaults(from: settings))
    }

    var resolution: DownloadResolution {
        get { DownloadResolution(identifier: quality) ?? .best }
        set { quality = newValue.identifier(preferring: format.preferredCodecs) }
    }

    var format: DownloadFormatChoice {
        get { DownloadFormatChoice(outputFormat: outputFormat, quality: quality) }
        set {
            quality = resolution.identifier(preferring: newValue.preferredCodecs)
            outputFormat = newValue.outputFormat
        }
    }

    var showsTranslationOptions: Bool {
        subtitleOutcome == .translatedFile || subtitleOutcome == .embeddedTranslation
    }

    /// `true` only after the person explicitly moves beyond automatic subtitle
    /// selection. The normal flow never needs to explain ASR runtimes/models.
    var showsRecognitionOptions: Bool {
        showsTranslationOptions && recognitionChoice != .automatic
    }

    mutating func useAutomaticRecognition() {
        recognitionChoice = .automatic
    }

    func queuedConfiguration() -> QueuedProcessingConfiguration {
        QueuedProcessingConfiguration(
            quality: quality,
            outputFormat: outputFormat,
            subtitleMode: subtitleOutcome.subtitleMode,
            subtitleSourcePolicy: subtitleSourcePolicy,
            targetLanguage: targetLanguage,
            transcriptionModel: showsRecognitionOptions && recognitionChoice == .local ? localModelID : nil,
            translationModel: showsTranslationOptions ? translationModel : nil,
            subtitleStyle: subtitleStyle,
            screenText: showsTranslationOptions && screenText,
            glosses: showsTranslationOptions && glosses
        )
    }

    private static func recognitionChoice(for policy: SubtitleSourcePolicy) -> DownloadRecognitionChoice {
        switch policy {
        case .forceLocalASR, .preferLocalASR, .compareLocalASR: .local
        case .cloudASR: .cloud
        case .autoBest, .preferPlatform, .forcePlatform, .importedFile: .automatic
        }
    }

    private static func policy(for recognitionChoice: DownloadRecognitionChoice) -> SubtitleSourcePolicy {
        switch recognitionChoice {
        case .automatic: .autoBest
        case .local: .forceLocalASR
        case .cloud: .cloudASR
        }
    }
}
