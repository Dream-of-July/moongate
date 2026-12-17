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
