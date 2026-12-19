import Foundation
import ImageIO

/// A single, atomic sidecar, including the locally captured frames.
public struct IllustratedSummary: Codable, Equatable, Sendable {
    public enum Failure: Error { case frameUnavailable, invalidFile, destinationExists }
    /// Both the local sheet and paired clients must claim the same subtitle
    /// path before a model request, until the completed file is visible.
    private final class Reservations: @unchecked Sendable {
        private let lock = NSLock()
        private var active = Set<URL>()

        func insert(_ path: URL) -> Bool { lock.withLock { active.insert(path).inserted } }
        func remove(_ path: URL) { lock.withLock { _ = active.remove(path) } }
    }
    private static let reservations = Reservations()

    public static func claim(_ subtitle: URL) -> Bool {
        reservations.insert(subtitle.resolvingSymlinksInPath().standardizedFileURL)
    }

    public static func release(_ subtitle: URL) {
        reservations.remove(subtitle.resolvingSymlinksInPath().standardizedFileURL)
    }

    public let summary: VideoSummary
    public let frames: [Data]

    public static func url(beside subtitle: URL) -> URL {
        subtitle.appendingPathExtension("summary.json")
    }

    public static func load(beside subtitle: URL, document: SubtitleDocument) throws -> Self? {
        let file = url(beside: subtitle)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size <= maxSize else { throw Failure.invalidFile }
        let result = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        try result.validate(document)
        return result
    }

    public func save(beside subtitle: URL, document: SubtitleDocument, replacing: Bool = true) throws {
        try validate(document)
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maxSize else { throw Failure.invalidFile }
        let file = Self.url(beside: subtitle)
        if replacing {
            try data.write(to: file, options: .atomic)
        } else {
            // A local summary may have appeared while the phone was offline.
            // Publish a complete file without ever replacing that edition.
            let temp = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try data.write(to: temp, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: temp) }
            do { try FileManager.default.linkItem(at: temp, to: file) }
            catch CocoaError.fileWriteFileExists { throw Failure.destinationExists }
        }
        let draft = file.appendingPathExtension("draft")
        if Self.readDraft(at: draft, document: document) == summary {
            try? FileManager.default.removeItem(at: draft)
        }
    }

    private static func readDraft(at draft: URL, document: SubtitleDocument) -> VideoSummary? {
        if let info = try? draft.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]),
           info.isSymbolicLink == false, info.isRegularFile == true, (info.fileSize ?? Int.max) <= maxSize,
           let data = try? Data(contentsOf: draft), let saved = try? VideoSummary.validated(data, against: document) {
            return saved
        }
        return nil
    }

    static let maxSize = 32 * 1024 * 1024

    private func validate(_ document: SubtitleDocument) throws {
        _ = try VideoSummary.validated(JSONEncoder().encode(summary), against: document)
        guard frames.count == summary.sections.compactMap(\.chapter).count,
              frames.allSatisfy(Self.isJPEG) else { throw Failure.invalidFile }
    }

    private static func isJPEG(_ data: Data) -> Bool {
        guard data.count <= 2_000_000, data.starts(with: [0xff, 0xd8]), data.suffix(2) == Data([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int else { return false }
        return (1...1280).contains(width) && (1...1280).contains(height)
    }

    public static func illustrate(
        _ summary: VideoSummary, document: SubtitleDocument, video: URL, locator: ComponentLocator = .standard
    ) async throws -> Self {
        try await illustrate(summary, document: document) { time in
            try await capture(video: video, at: time, locator: locator)
        }
    }

    /// Only invoked after confirmation. Probe a frame before sending text.
    /// Checkpoint the validated response so a local image or export failure
    /// cannot cause another model call for the same subtitle revision.
    public static func prepareText(
        beside subtitle: URL, document: SubtitleDocument, video: URL,
        locator: ComponentLocator = .standard, generate: () async throws -> VideoSummary
    ) async throws -> VideoSummary {
        let draft = url(beside: subtitle).appendingPathExtension("draft")
        if let saved = readDraft(at: draft, document: document) { return saved }
        guard let cue = document.cues.first else { throw VideoSummary.Failure.noSubtitles }
        let probe = try await capture(video: video, at: max(0, cue.start), locator: locator)
        guard isJPEG(probe) else { throw Failure.frameUnavailable }
        try Task.checkCancellation()
        let text = try await generate()
        let data = try JSONEncoder().encode(text)
        let validated = try VideoSummary.validated(data, against: document)
        try data.write(to: draft, options: .atomic)
        return validated
    }

    private static func capture(video: URL, at time: Double, locator: ComponentLocator) async throws -> Data {
        guard video.isFileURL, FileManager.default.isReadableFile(atPath: video.path),
              let tool = locator.locate(.ffmpeg) else { throw Failure.frameUnavailable }
        let arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-protocol_whitelist", "file,pipe",
            "-ss", String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), time),
            "-i", video.standardizedFileURL.path, "-map", "0:v:0", "-frames:v", "1",
            "-vf", "scale=w='min(1280,iw)':h='min(1280,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2",
            "-f", "image2pipe", "-c:v", "mjpeg", "-q:v", "4", "-"
        ]
        let result = try await ProcessRunner().run(
            ProcessSpec(executable: URL(fileURLWithPath: tool.path), arguments: arguments),
            options: ProcessRunOptions(lineStreams: [], collectStdout: true, timeout: 30, stopPolicy: .killTree)
        )
        try Task.checkCancellation()
        guard result.endReason == .exited, result.status == 0, let data = result.stdout else {
            throw Failure.frameUnavailable
        }
        return data
    }

    static func illustrate(
        _ summary: VideoSummary, document: SubtitleDocument, capture: (Double) async throws -> Data
    ) async throws -> Self {
        _ = try VideoSummary.validated(JSONEncoder().encode(summary), against: document)
        var frames: [Data] = []
        var size = 0
        for chapter in summary.sections.compactMap(\.chapter) {
            try Task.checkCancellation()
            guard let start = VideoSummary.timestamp(for: chapter.frameCue, in: document) else {
                throw Failure.frameUnavailable
            }
            let end = document.cues[chapter.frameCue - 1].end
            let data = try await capture(start + min(0.5, max(0, end - start) / 2))
            size += data.count
            guard isJPEG(data), size <= maxSize * 3 / 4 else { throw Failure.frameUnavailable }
            frames.append(data)
        }
        return Self(summary: summary, frames: frames)
    }

    /// Write a new folder without replacing earlier exports. Model text
    /// cannot supply a file path, an HTML tag or an image reference.
    public func export(
        to folder: URL, title: String, sourceNote: String, document: SubtitleDocument,
        subtitleCueLabel: String = "Subtitle cue",
        label: (VideoSummary.Paragraph.Kind) -> String
    ) throws {
        try validate(document)
        let fm = FileManager.default
        guard folder.isFileURL, !fm.fileExists(atPath: folder.path) else { throw Failure.destinationExists }
        let staging = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let images = staging.appendingPathComponent("images", isDirectory: true)
        try fm.createDirectory(at: images, withIntermediateDirectories: false)
        let chapters = summary.sections.filter { $0.chapter != nil }
        let cueLabel = Self.plain(subtitleCueLabel)
        func cite(_ number: Int) -> String {
            "\(cueLabel) #\(number) · \(clock(number, document))"
        }
        var lines = ["# " + Self.plain(title), Self.plain(sourceNote), Self.prose(summary.overview)]
        for section in chapters {
            guard let chapter = section.chapter else { continue }
            lines.append("**\(cite(section.first))  \(Self.plain(chapter.title))**\n\n\(Self.prose(chapter.lead))")
        }
        lines.append(Self.relations(summary.diagram, cite: cite))
        for (index, section) in chapters.enumerated() {
            guard let chapter = section.chapter else { continue }
            let name = "frame-\(index + 1).jpg"
            try frames[index].write(to: images.appendingPathComponent(name))
            lines.append("## \(cite(section.first))  \(Self.plain(chapter.title))")
            // v1 stores the chosen cue but not the decoded presentation time.
            // Keep the image and label its caption anchor, never a made-up PTS.
            let frameAnchor = cite(chapter.frameCue)
            lines.append("![\(frameAnchor)](images/\(name))\n\n_\(frameAnchor)_")
            for paragraph in chapter.paragraphs {
                lines.append("**\(cite(paragraph.cue)) · \(Self.plain(label(paragraph.kind)))**\n\n\(Self.prose(paragraph.text))")
            }
            if let diagram = chapter.diagram { lines.append(Self.relations(diagram, cite: cite)) }
        }
        try lines.joined(separator: "\n\n").write(to: staging.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        try fm.moveItem(at: staging, to: folder)
    }

    private static func plain(_ value: String) -> String {
        escape(value.split(whereSeparator: \.isNewline).joined(separator: " "))
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            // Keep meaningful URL/math text, not bare autolinks or TeX.
            .replacingOccurrences(of: #"([\\\x60*_{}\[\]()#+.!|~$-])"#, with: #"\\$1"#, options: .regularExpression)
            .replacingOccurrences(of: ":", with: "&#58;")
    }

    /// Preserve line breaks and balanced fenced code, without treating saved
    /// prose as arbitrary Markdown. Math remains readable literal text.
    private static func prose(_ value: String) -> String {
        let input = value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let tick = Character("\u{60}")
        func marker(_ line: String) -> (length: Int, language: String) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let length = trimmed.prefix { $0 == tick }.count
            return (length, String(trimmed.dropFirst(length)).trimmingCharacters(in: .whitespaces))
        }
        var output: [String] = []
        var text: [String] = []
        func flush() {
            guard !text.isEmpty else { return }
            output.append(text.map(escape).joined(separator: "  \n"))
            text.removeAll(keepingCapacity: true)
        }
        var index = 0
        while index < input.count {
            let open = marker(input[index])
            let cleanLanguage = open.language.utf8.count <= 24 && open.language.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [43, 45, 95].contains($0)
            }
            guard open.length >= 3, cleanLanguage, let end = input.indices.dropFirst(index + 1).first(where: {
                let shut = marker(input[$0]); return shut.length >= open.length && shut.language.isEmpty
            }) else {
                text.append(input[index]); index += 1; continue
            }
            flush()
            let code = input[(index + 1)..<end].joined(separator: "\n")
            var longest = 0
            var run = 0
            for char in code {
                run = char == tick ? run + 1 : 0
                longest = max(longest, run)
            }
            let fence = String(repeating: String(tick), count: max(3, longest + 1))
            output.append(fence + open.language + "\n" + code + "\n" + fence)
            index = end + 1
        }
        flush()
        return output.joined(separator: "\n\n")
    }

    private static func relations(_ diagram: VideoSummary.Diagram, cite: (Int) -> String) -> String {
        diagram.edges.map { edge in
            let evidence = edge.cue.map { " (\(cite($0)))" } ?? ""
            return "- \(plain(diagram.nodes[edge.from - 1])) → \(plain(edge.label)) → \(plain(diagram.nodes[edge.to - 1]))\(evidence)"
        }.joined(separator: "\n")
    }

    private func clock(_ number: Int, _ document: SubtitleDocument) -> String {
        guard let seconds = VideoSummary.timestamp(for: number, in: document), seconds < 3_155_760_000
        else { return "–" }
        let ms = Int64((seconds * 1_000).rounded())
        let t = ms / 1_000
        return String(format: "%02lld:%02lld:%02lld.%03lld", t / 3600, t / 60 % 60, t % 60, ms % 1_000)
    }
}
