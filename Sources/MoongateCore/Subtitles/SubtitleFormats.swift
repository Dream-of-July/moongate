import Foundation

/// Public entry points to the engine's own subtitle parsers and time helpers.
/// Each one forwards to the internal function the pipeline already uses, so the
/// app and exports read subtitles exactly the way translation and burning do.
public enum SubtitleFormats {
    /// Parses SRT text (BOM, CRLF, missing indices and blank lines inside a cue are tolerated).
    public static func parseSRT(_ raw: String) -> [SubtitleCue] {
        MoongateCore.parseSRT(raw)
    }

    /// Parses WebVTT text, keeping word-level timestamps as source fragments.
    public static func parseVTT(_ raw: String) -> [SubtitleCue] {
        MoongateCore.parseVTT(raw)
    }

    /// Picks the parser by file name: `.vtt` reads as WebVTT, anything else as SRT.
    public static func parse(_ raw: String, fileName: String) -> [SubtitleCue] {
        parseSubtitleCues(raw, fileName: fileName)
    }

    /// Serialises cues to SRT exactly as the translator writes them.
    public static func serializeSRT(_ cues: [SubtitleCue]) -> String {
        MoongateCore.serializeSRT(cues)
    }

    /// "HH:MM:SS,mmm" (or with ".") to seconds; nil when it cannot be read.
    public static func seconds(fromSRTTime value: String) -> Double? {
        srtTimeToSeconds(value)
    }

    /// Seconds to "HH:MM:SS,mmm"; negative values clamp to zero.
    public static func srtTime(fromSeconds seconds: Double) -> String {
        secondsToSRTTime(seconds)
    }
}
