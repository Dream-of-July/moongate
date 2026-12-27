import Foundation

/// An explicitly requested snapshot of the transcript the reader is displaying.
public enum TranscriptSRT {
    public enum Failure: Error, Equatable { case noText, invalidTime }

    public static func data(subtitles: RemoteSubtitles, mode: SubtitleMode) throws -> Data {
        var text = "", number = 0
        for cue in subtitles.cues {
            // Same track, ordering, translation fallback and speaker-label policy as the reader.
            let lines = mode.lines(for: cue).flatMap { line in
                line.text.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            guard !lines.isEmpty else { continue }
            // Never silently drop a visible cue, shift it, or fabricate an end time.
            guard let start = millis(cue.start), let end = millis(cue.end), end > start else {
                throw Failure.invalidTime
            }
            number += 1
            text += "\(number)\r\n\(clock(start)) --> \(clock(end))\r\n"
            text += lines.joined(separator: "\r\n") + "\r\n\r\n"
        }
        guard number > 0 else { throw Failure.noText }
        return Data(text.utf8)
    }

    private static func millis(_ seconds: Double) -> Int64? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        return Int64(exactly: (seconds * 1_000).rounded())
    }

    private static func clock(_ ms: Int64) -> String {
        String(format: "%02lld:%02lld:%02lld,%03lld", ms / 3_600_000, ms / 60_000 % 60, ms / 1_000 % 60, ms % 1_000)
    }

    /// Keep a single visible leaf, including for very long multilingual titles.
    static func filename(_ title: String) -> String {
        let unsafe = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters).union(.newlines)
        let clean = title.components(separatedBy: unsafe).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        var base = "", bytes = 0
        for character in clean {
            let size = String(character).utf8.count
            guard bytes + size <= 190 else { break }
            base.append(character)
            bytes += size
        }
        return (base.isEmpty ? "字幕" : base) + ".srt"
    }

    /// Hand the native activity sheet a file URL (not a text snippet or video).
    /// The sheet retains this object until the activity releases the file.
    public final class File: Identifiable, Sendable {
        public let url: URL
        private let directory: URL

        public init(subtitles: RemoteSubtitles, mode: SubtitleMode, title: String) throws {
            let bytes = try TranscriptSRT.data(subtitles: subtitles, mode: mode)
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("Moongate-SRT-" + UUID().uuidString, isDirectory: true)
            let file = dir.appendingPathComponent(TranscriptSRT.filename(title))
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            do {
                try bytes.write(to: file, options: .atomic)
            } catch {
                try? FileManager.default.removeItem(at: dir)
                throw error
            }
            directory = dir
            url = file
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }
}
