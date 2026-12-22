import Foundation
import MoongateRemoteCore
import MoongateSubtitleTranslation

enum ImportedSubtitleTranslation {
    static func run(_ transcript: RemoteSubtitles, choice: StreamTranslation, api: PhoneImportTranslation?,
                    runtime: SubtitleTranslationRuntime, progress: @MainActor @Sendable (Double) -> Void) async throws -> RemoteSubtitles {
        guard let preference = choice.preference else { return transcript }
        let target = TranslationPackInstallState.targetLanguage
        let pair = transcript.originalLanguage.flatMap { SubtitleTranslationPair(from: $0, to: target) }
        var rows = transcript.cues.map { LiveCue(start: $0.start, end: $0.end, original: $0.original) }
        var index = 0
        var requests = 0
        while index < rows.count {
            try Task.checkCancellation()
            var upper = index, characters = 0
            while upper < rows.count, upper - index < 32, characters < 2800 {
                characters += rows[upper].original.count
                upper += 1
            }
            let range = index..<upper
            let values: [String]
            if choice.isCloud {
                guard let api, api.endpoint.service == choice, requests < 600 else {
                    throw PhoneImportError.message("无法继续 API 翻译，已保留原文。")
                }
                requests += 1
                do {
                    let output = try await api.translate(CaptionTrack.prompt(rows, range: range))
                    values = try CaptionTrack.decode(output, range: range)
                } catch {
                    try Task.checkCancellation()
                    throw PhoneImportError.message((error as? SubtitleEndpoint.Problem)?.errorDescription ?? "API 翻译中断，已保留原文。")
                }
            } else {
                guard let pair else { throw PhoneImportError.message(SubtitleRouteLanguage.zhHans.unknownPair) }
                let input = range.map { SubtitleTranslationCue(id: String($0), text: rows[$0].original) }
                do {
                    let translated = try await runtime.translate(input, pair: pair, preference: preference)
                    values = try CaptionTrack.appleBatch(range: range, responses: translated.map { ($0.id, $0.text) })
                } catch {
                    try Task.checkCancellation()
                    throw PhoneImportError.message(SubtitleRouteLanguage.zhHans.failure(error))
                }
            }
            for (i, text) in zip(range, values) { rows[i].translation = text }
            index = upper
            await progress(Double(upper) / Double(rows.count))
        }
        var result = transcript
        for index in rows.indices { result.cues[index].translation = rows[index].translation }
        result.targetLanguage = target
        return result
    }
}
