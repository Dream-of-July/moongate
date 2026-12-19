import Foundation

/// One local export of the ready reader. Cues are validated only against the
/// currently selected complete track, never guessed from a saved timestamp.
public struct SummaryMarkdown: Sendable {
    public enum Failure: Error, Equatable { case editionChanged, tooLarge }

    public let markdown: String
    /// 1-based chapter numbers map to fixed, generated package paths.
    public let frames: [Int: Data]

    public init(title: String, summary: RemoteSummary, selectedTrack: RemoteSubtitles?) throws {
        let evidence = summary.evidence(in: selectedTrack)
        if selectedTrack != nil, summary.sourceRevision != nil, evidence == nil { throw Failure.editionChanged }
        func cite(_ ref: RemoteSummary.CueReference?, at start: Double? = nil) -> String? {
            guard let cue = evidence?.verified(ref, reportedStart: start),
                  cue.start < 3_155_760_000, cue.end < 3_155_760_000 else { return nil }
            return "字幕 \(cue.index + 1) · \(Self.clock(cue.start))–\(Self.clock(cue.end))"
        }
        func relations(_ edges: [RemoteSummary.Relation]) -> String? {
            guard !edges.isEmpty else { return nil }
            return "### 关系图\n\n" + edges.map { edge in
                let anchor = cite(edge.evidence).map { "（\($0)）" } ?? ""
                let label = edge.label.isEmpty ? "" : " \(Self.plain(edge.label))"
                return "- \(Self.plain(edge.from))\(label) → \(Self.plain(edge.to))\(anchor)"
            }.joined(separator: "\n")
        }

        var lines = ["# " + Self.plain(title), "基于 \(summary.cueCount) 条字幕"]
        if evidence == nil { lines.append("未核对字幕版本，本文件不标注字幕位置。") }
        if !summary.overview.isEmpty { lines.append(Self.prose(summary.overview)) }
        if let graph = relations(summary.relations) { lines.append(graph) }
        var frames: [Int: Data] = [:]
        var sizeRemaining = 64 * 1024 * 1024
        for (index, chapter) in summary.chapters.enumerated() {
            lines.append("## " + Self.plain(chapter.title))
            if let anchor = cite(chapter.evidence, at: chapter.seconds) { lines.append(anchor) }
            if !chapter.lead.isEmpty { lines.append(Self.prose(chapter.lead)) }

            if !chapter.jpeg.isEmpty {
                guard chapter.jpeg.count <= sizeRemaining else { throw Failure.tooLarge }
                sizeRemaining -= chapter.jpeg.count
                let number = index + 1
                frames[number] = chapter.jpeg
                lines.append("![章节截图 \(number)](images/frame-\(number).jpg)")
                // frameSeconds has no common provenance across saved and
                // paired editions. Show a verified subtitle anchor, not PTS.
                lines.append(cite(chapter.pictureCue).map { "截图参考：\($0)（不是取帧时间）" }
                             ?? "存档截图，取帧时间未核实。")
            }

            for paragraph in chapter.paragraphs {
                let code = ["代码", "code"].contains(paragraph.kind)
                let heading = cite(paragraph.evidence, at: paragraph.seconds)
                if let heading { lines.append("**\(heading)**") }
                if code {
                    lines.append(Self.fencedCode(paragraph.text))
                } else {
                    lines.append(Self.prose(paragraph.text))
                }
            }
            if let graph = relations(chapter.relations) { lines.append(graph) }
        }
        let document = lines.joined(separator: "\n\n") + "\n"
        guard document.utf8.count <= sizeRemaining else { throw Failure.tooLarge }
        markdown = document
        self.frames = frames
    }

    private static func clock(_ seconds: Double) -> String {
        let milliseconds = Int64((seconds * 1_000).rounded())
        let full = milliseconds / 1_000
        return String(format: "%02lld:%02lld:%02lld.%03lld", full / 3600, full / 60 % 60, full % 60, milliseconds % 1_000)
    }

    private static func plain(_ value: String) -> String {
        escape(value.split(whereSeparator: \.isNewline).joined(separator: " "))
    }

    private static func prose(_ value: String) -> String {
        value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { escape(String($0)) }.joined(separator: "  \n")
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: #"([\\\x60*_{}\[\]()#+.!|~$-])"#, with: #"\\$1"#, options: .regularExpression)
            .replacingOccurrences(of: ":", with: "&#58;")
    }

    private static func fencedCode(_ value: String) -> String {
        let tick = Character("\u{60}")
        var run = 0
        var longest = 0
        for char in value {
            run = char == tick ? run + 1 : 0
            longest = max(longest, run)
        }
        let fence = String(repeating: String(tick), count: max(3, longest + 1))
        return fence + "\n" + value + "\n" + fence
    }

    /// Standard ZIP32 with stored entries. There are no user-provided member
    /// names, paths, archive reads, temporary files, or compression dependency.
    public func zipBytes() throws -> Data {
        let files = [("summary.md", Data(markdown.utf8))]
            + frames.keys.sorted().compactMap { index in frames[index].map { ("images/frame-\(index).jpg", $0) } }
        guard let count = UInt16(exactly: files.count) else { throw Failure.tooLarge }
        var data = Data()
        var directory = Data()
        for (name, contents) in files {
            let name = Data(name.utf8)
            guard let size = UInt32(exactly: contents.count), let offset = UInt32(exactly: data.count),
                  let length = UInt16(exactly: name.count) else { throw Failure.tooLarge }
            let crc = Self.archiveCRC(contents)
            func entryInfo(_ bytes: inout Data) {
                bytes.zipAppend(UInt16(20)) // ZIP specification version 2.0
                bytes.zipAppend(UInt16(0))  // no flags; all names are ASCII
                bytes.zipAppend(UInt16(0))  // stored (not compressed)
                bytes.zipAppend(UInt16(0))  // deterministic DOS time
                bytes.zipAppend(UInt16(33)) // 1980-01-01, valid DOS date
                bytes.zipAppend(crc)
                bytes.zipAppend(size)
                bytes.zipAppend(size)
                bytes.zipAppend(length)
                bytes.zipAppend(UInt16(0))  // no extra fields
            }
            data.zipAppend(UInt32(0x04034B50))
            entryInfo(&data)
            data.append(name)
            data.append(contents)

            directory.zipAppend(UInt32(0x02014B50))
            directory.zipAppend(UInt16(20)) // created by ZIP 2.0
            entryInfo(&directory)
            directory.zipAppend(UInt16(0)) // comment length
            directory.zipAppend(UInt16(0)) // single disk
            directory.zipAppend(UInt16(0)) // internal attributes
            directory.zipAppend(UInt32(0)) // regular data, not a link
            directory.zipAppend(offset)
            directory.append(name)
        }
        guard let directoryOffset = UInt32(exactly: data.count),
              let directorySize = UInt32(exactly: directory.count) else { throw Failure.tooLarge }
        data.append(directory)
        data.zipAppend(UInt32(0x06054B50))
        data.zipAppend(UInt16(0))
        data.zipAppend(UInt16(0))
        data.zipAppend(count)
        data.zipAppend(count)
        data.zipAppend(directorySize)
        data.zipAppend(directoryOffset)
        data.zipAppend(UInt16(0))
        return data
    }

    private static let crcTable: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 0 ? 0 : 0xEDB88320) }
        return crc
    }

    private static func archiveCRC(_ data: Data) -> UInt32 {
        var crc = UInt32.max
        for byte in data { crc = Self.crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return ~crc
    }
}

private extension Data {
    mutating func zipAppend<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
