import Foundation

/// An immutable source timeline. Keep times outside of model output.
enum CaptionTrack {
    static func parse(_ json: String) -> [LiveCue] {
        guard json.utf8.count <= 6_000_000,
              let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String:Any],
              let events = root["events"] as? [[String:Any]], events.count <= 20000 else { return [] }
        var rows = [LiveCue]()
        for event in events {
            guard let ms = event["tStartMs"] as? Double, let length = event["dDurationMs"] as? Double,
                  ms.isFinite, ms >= 0, length.isFinite, length > 0,
                  let segments = event["segs"] as? [[String:Any]] else { continue }
            let source = segments.compactMap { $0["utf8"] as? String }.joined()
                .split(whereSeparator: \.isWhitespace).joined(separator:" ")
            guard !source.isEmpty, source.count <= 600 else { continue }
            let start = ms/1000
            if let last = rows.last {
                if last.start > start { return [] }
                if last.start == start {
                    if last.original != source { return [] }
                    continue
                }
                rows[rows.count-1].end = min(start, last.end)
            }
            rows.append(LiveCue(start:start,end:start+length/1000,original:source))
        }
        return rows
    }

    static func shouldKeepVisible(_ visible: [LiveCue], reloading: Bool, alreadyStaged: Bool) -> Bool {
        alreadyStaged || (reloading && visible.contains { $0.translation?.isEmpty == false })
    }

    /// Start a requested replacement from that service's own validated
    /// prefix, never from the translations that are still visible.
    static func replacementRows(_ original: [LiveCue], prefix: [String]) -> [LiveCue]? {
        guard !original.isEmpty, prefix.count <= original.count,
              prefix.allSatisfy({ !$0.isEmpty && $0.count <= 1200 }) else { return nil }
        var rows = original
        for index in rows.indices { rows[index].translation = index < prefix.count ? prefix[index] : nil }
        return rows
    }

    /// A cancelled, partial, or foreign track cannot replace the display.
    /// Check the actual source text and timing as well as its binding.
    static func completeReplacement(_ staged: [LiveCue], visible: [LiveCue],
                                    issuedFor source: UUID, current: UUID) -> [LiveCue]? {
        guard source == current, !staged.isEmpty, staged.count == visible.count,
              zip(staged, visible).allSatisfy({ pair in
                  let (new, old) = pair
                  return new.start == old.start && new.end == old.end && new.original == old.original
                      && new.translation?.isEmpty == false
              }) else { return nil }
        return staged
    }

    /// Apple echoes our absolute decimal row IDs. Validate the whole batch
    /// before the caller writes any translation to staged or visible rows.
    static func appleBatch(range: Range<Int>, responses: [(id: String?, text: String)]) throws -> [String] {
        guard responses.count == range.count else { throw SubtitleEndpoint.Problem.format }
        var byID: [String: String] = [:]
        for (id, text) in responses {
            guard let id, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  byID.updateValue(text, forKey: id) == nil else { throw SubtitleEndpoint.Problem.format }
        }
        return try range.map { index in
            guard let text = byID[String(index)] else { throw SubtitleEndpoint.Problem.format }
            return text
        }
    }

    static func prompt(_ rows: [LiveCue], range: Range<Int>) throws -> String {
        let before = rows[max(0, range.lowerBound-4)..<range.lowerBound].map { [$0.original, $0.translation ?? ""] }
        let after = rows[range.upperBound...].prefix(3).map(\.original)
        let lines = range.map { ["id": String($0), "text": rows[$0].original] }
        return String(decoding: try JSONSerialization.data(withJSONObject: ["before":before, "lines":lines, "after":after] as [String:Any]),as:UTF8.self)
    }

    static func decode(_ output: String, range: Range<Int>) throws -> [String] {
        let cleaned = output.trimmingCharacters(in:.whitespacesAndNewlines)
        let body = cleaned.hasPrefix("```json") && cleaned.hasSuffix("```") ? String(cleaned.dropFirst(7).dropLast(3)) : cleaned
        guard let lines = try? JSONDecoder().decode([[String:String]].self, from: Data(body.utf8)),
              lines.count == range.count else { throw SubtitleEndpoint.Problem.format }
        return try zip(range,lines).map { id, row in
            guard row["id"] == String(id), let text = row["text"]?.trimmingCharacters(in:.whitespacesAndNewlines),
                  !text.isEmpty, text.count <= 1200 else { throw SubtitleEndpoint.Problem.format }
            return text
        }
    }
}
