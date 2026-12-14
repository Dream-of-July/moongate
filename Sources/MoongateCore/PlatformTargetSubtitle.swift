import Foundation

/// What the person wants when a video already carries an uploaded subtitle in the
/// translation target language (macOS only; Windows never writes the setting).
public enum PlatformTargetSubtitlePreference: String, Codable, Sendable, Equatable, CaseIterable {
    /// Ask on the item (non-blocking until the translation step).
    case ask
    /// Use the video's own subtitle as the translation; no AI translation.
    case usePlatform
    /// Translate with AI as before; the platform subtitle is not downloaded.
    case aiTranslate
}

/// The choice one task carries for its platform target-language subtitle. It lives in the
/// target track's `SubtitleChoice.metadata`, so it survives a force quit through the job
/// record without a new record field.
public enum PlatformTargetSubtitleUse: String, Sendable, Equatable, CaseIterable {
    case ask
    case platform
    case ai
}

/// Finding a platform subtitle that already is the translation, and marking it on a request.
public enum PlatformTargetSubtitle {
    /// `SubtitleChoice.metadata` keys. Prefixed so they never collide with yt-dlp's.
    public static let roleKey = "moongate.role"
    public static let roleValue = "platformTargetSubtitle"
    public static let useKey = "moongate.use"
    /// "false": the task may not fall back to an AI translation when the platform file is
    /// missing (the CLI without `--allow-paid`). Absent: it may.
    public static let aiFallbackKey = "moongate.aiFallback"
    /// The label stored as the task's executed translation "model".
    public static let executedLabel = "platform subtitles"
    /// `LibraryProcessingConfiguration.translationSource` for a version whose translation
    /// is the platform's own subtitle.
    public static let librarySourceValue = "platformSubtitles"

    /// The uploaded subtitle in exactly the target language, when translating is needed at
    /// all (source ≠ target). Platform machine tracks never count: YouTube's automatic
    /// captions (`.platformAuto`, which include its auto-translations) and Bilibili's AI
    /// subtitles (raw code `ai-…`, checked before `LanguageCatalog.normalize` strips the
    /// prefix). zh-Hans and zh-Hant are different languages here. A bare `zh` counts as
    /// zh-Hans only after its downloaded text is checked (`needsScriptCheck`).
    public static func targetLanguageTrack(
        choices: [SubtitleChoice],
        sourceLanguageCode: String?,
        targetLanguageCode: String?
    ) -> SubtitleChoice? {
        let target = LanguageCatalog.normalize(targetLanguageCode)
        guard !target.isEmpty else { return nil }
        if let source = sourceLanguageCode.map({ LanguageCatalog.normalize($0) }), !source.isEmpty,
           TranslationLanguage.matches(source: source, target: target) {
            return nil
        }
        return choices.first { track in
            guard track.sourceKind == .manual || track.sourceKind == .hlsManifest else { return false }
            let raw = track.languageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !raw.hasPrefix("ai-") else { return false }
            if track.metadata["ytDlpKind"] == "automatic" { return false }
            return LanguageCatalog.normalize(raw) == target
        }
    }

    /// The string key of a target language's name in the subtitle sentences
    /// ("视频自带简体中文字幕"); nil for one without its own name there.
    public static func languageNameKey(for code: String) -> String? {
        switch TranslationLanguage.normalizedScript(code) {
        case "zh-Hans": return L.PlatformSubtitles.languageZhHans
        case "zh-Hant": return L.PlatformSubtitles.languageZhHant
        case "en": return L.PlatformSubtitles.languageEnglish
        default: return nil
        }
    }

    /// The target language's name in the app's language.
    public static func languageName(for code: String) -> String {
        languageNameKey(for: code).map { CoreL10n.t($0) } ?? LanguageCatalog.displayName(for: code)
    }

    /// Whether the downloaded text must be checked for its script before it is used:
    /// a bare `zh` (or `cmn`) says nothing about Simplified or Traditional.
    public static func needsScriptCheck(rawLanguageCode: String) -> Bool {
        let raw = rawLanguageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return raw == "zh" || raw == "cmn" || raw == "chi" || raw == "zho"
    }

    /// The track marked as a platform target subtitle, with this use.
    public static func marked(_ track: SubtitleChoice, use: PlatformTargetSubtitleUse, aiFallbackAllowed: Bool = true) -> SubtitleChoice {
        var metadata = track.metadata
        metadata[roleKey] = roleValue
        metadata[useKey] = use.rawValue
        if aiFallbackAllowed {
            metadata.removeValue(forKey: aiFallbackKey)
        } else {
            metadata[aiFallbackKey] = "false"
        }
        return SubtitleChoice(
            languageCode: track.languageCode,
            label: track.label,
            sourceKind: track.sourceKind,
            provider: track.provider,
            variant: track.variant,
            qualityHint: track.qualityHint,
            metadata: metadata
        )
    }

    /// The use a new task starts with for its preference.
    public static func initialUse(for preference: PlatformTargetSubtitlePreference) -> PlatformTargetSubtitleUse? {
        switch preference {
        case .ask: return .ask
        case .usePlatform: return .platform
        case .aiTranslate: return nil
        }
    }

    /// The subtitle tracks a new task requests: the source track exactly as the decision
    /// picked it (its language decides whether translating is needed at all), then, when
    /// the preference keeps it, the platform target track, marked. Only uploaded tracks
    /// yt-dlp downloads beside the source (`.manual`) are offered: a subtitle that only an
    /// HLS manifest carries is not fetched by that download.
    public static func requestedTracks(
        source: SubtitleChoice?,
        choices: [SubtitleChoice],
        targetLanguageCode: String?,
        mode: ChineseSubtitleMode,
        preference: PlatformTargetSubtitlePreference,
        aiFallbackAllowed: Bool = true
    ) -> RequestedTracks {
        guard let source else { return RequestedTracks(tracks: [], subtitleLangs: [], autoSubtitleLangs: []) }
        var tracks = [source]
        var subtitleLangs: [String] = []
        var autoSubtitleLangs: [String] = []
        if source.sourceKind == .platformAuto {
            autoSubtitleLangs = [source.languageCode]
        } else if source.sourceKind == .manual {
            subtitleLangs = [source.languageCode]
        }
        let sourceIsPlatform = source.sourceKind == .manual
            || source.sourceKind == .platformAuto
            || source.sourceKind == .hlsManifest
        if mode.requiresTranslation, sourceIsPlatform,
           let use = initialUse(for: preference),
           let target = targetLanguageTrack(
               choices: choices.filter { $0.sourceKind == .manual },
               sourceLanguageCode: source.languageCode,
               targetLanguageCode: targetLanguageCode
           ),
           target.id != source.id {
            tracks.append(marked(target, use: use, aiFallbackAllowed: aiFallbackAllowed))
            subtitleLangs.append(target.languageCode)
        }
        return RequestedTracks(tracks: tracks, subtitleLangs: subtitleLangs, autoSubtitleLangs: autoSubtitleLangs)
    }

    public struct RequestedTracks: Equatable, Sendable {
        public let tracks: [SubtitleChoice]
        public let subtitleLangs: [String]
        public let autoSubtitleLangs: [String]
    }
}

extension DownloadRequest {
    /// The platform subtitle in the target language this task downloaded beside its source.
    public var platformTargetTrack: SubtitleChoice? {
        subtitleTracks.first { $0.metadata[PlatformTargetSubtitle.roleKey] == PlatformTargetSubtitle.roleValue }
    }

    /// What the task does with it; nil without one.
    public var platformTargetUse: PlatformTargetSubtitleUse? {
        guard let track = platformTargetTrack else { return nil }
        return track.metadata[PlatformTargetSubtitle.useKey].flatMap(PlatformTargetSubtitleUse.init(rawValue:)) ?? .ask
    }

    /// False only when the task was told never to pay for a translation instead.
    public var platformTargetAllowsAIFallback: Bool {
        platformTargetTrack?.metadata[PlatformTargetSubtitle.aiFallbackKey] != "false"
    }

    /// The same request with another use for its platform target track.
    public func withPlatformTargetUse(_ use: PlatformTargetSubtitleUse) -> DownloadRequest {
        guard let target = platformTargetTrack else { return self }
        let tracks = subtitleTracks.map { track in
            track.id == target.id
                ? PlatformTargetSubtitle.marked(track, use: use, aiFallbackAllowed: platformTargetAllowsAIFallback)
                : track
        }
        return DownloadRequest(
            url: url,
            videoID: videoID,
            formatID: formatID,
            subtitleLangs: subtitleLangs,
            autoSubtitleLangs: autoSubtitleLangs,
            subtitleTracks: tracks,
            primarySubtitleTrackID: primarySubtitleTrackID,
            preferredSubtitleLanguageCode: preferredSubtitleLanguageCode,
            sourceLanguageIntent: sourceLanguageIntent,
            subtitleSourcePolicy: subtitleSourcePolicy,
            importedSubtitleFileURL: importedSubtitleFileURL,
            destinationDirectory: destinationDirectory,
            preferredTitle: preferredTitle,
            preferHDR: preferHDR,
            outputFormat: outputFormat
        )
    }
}

/// Simplified or Traditional Chinese, read from the text itself.
public enum ChineseScript: Equatable, Sendable {
    case simplified
    case traditional
    /// Too little Chinese text, both scripts mixed, or no way to tell on this platform.
    case unknown

    public static func of(_ text: String) -> ChineseScript {
        #if canImport(Darwin)
        let cjk = text.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
        guard cjk.count >= 10 else { return .unknown }
        let sample = String(String.UnicodeScalarView(cjk))
        guard let asSimplified = sample.applyingTransform(StringTransform("Hant-Hans"), reverse: false),
              let asTraditional = sample.applyingTransform(StringTransform("Hans-Hant"), reverse: false) else {
            return .unknown
        }
        func differences(_ other: String) -> Int {
            zip(sample.unicodeScalars, other.unicodeScalars).filter { $0 != $1 }.count
        }
        let traditionalOnly = Double(differences(asSimplified)) / Double(cjk.count)
        let simplifiedOnly = Double(differences(asTraditional)) / Double(cjk.count)
        if traditionalOnly <= 0.01, simplifiedOnly > 0.01 { return .simplified }
        if simplifiedOnly <= 0.01, traditionalOnly > 0.01 { return .traditional }
        return .unknown
        #else
        return .unknown
        #endif
    }
}
