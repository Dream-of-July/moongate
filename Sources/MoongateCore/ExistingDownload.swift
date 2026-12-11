import Foundation

/// yt-dlp skips a download when a file with the target name is already there,
/// whatever that file holds. Downloading the same video again in another format
/// or size would then silently hand back the old file.
struct ExistingDownload {
    /// What yt-dlp would download. A nil value means the site does not say.
    struct Choice: Equatable {
        var path: String
        var codec: String?
        var width: Int?
        var height: Int?

        static let template = "MGC|%(vcodec)s|%(width)s|%(height)s|%(filename)s"

        init(path: String, codec: String?, width: Int?, height: Int?) {
            self.path = path
            self.codec = codec
            self.width = width
            self.height = height
        }

        init?(line: String) {
            let parts = line.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 5, parts[0] == "MGC", !parts[4].isEmpty else { return nil }
            self.init(path: parts[4], codec: Self.family(parts[1]), width: Int(parts[2]), height: Int(parts[3]))
        }

        private static func family(_ name: String?) -> String? {
            let family = FFmpegBurner.normalizedVideoCodec(name)
            return ["none", "na", "unknown"].contains(family) ? nil : family
        }

        /// Whether a file on disk holds this choice. What the site does not
        /// say never counts as a difference; sizes may be a few pixels off what the site states.
        func matches(codec otherCodec: String?, width otherWidth: Int?, height otherHeight: Int?) -> Bool {
            // A file whose picture cannot be read is not worth keeping.
            if let codec, codec != Self.family(otherCodec) { return false }
            if let width, let height, let otherWidth, let otherHeight {
                let wanted = Double(width * height), found = Double(otherWidth * otherHeight)
                guard wanted > 0, found > 0 else { return true }
                return abs(found - wanted) / wanted < 0.05
            }
            // Some sites state only the height. It may mean the short side of a
            // portrait video, or "1080p" for a 1920x800 film.
            if let height, height > 0, let otherWidth, let otherHeight {
                return [otherHeight, min(otherWidth, otherHeight), max(otherWidth, otherHeight) * 9 / 16].contains {
                    abs(Double($0 - height)) / Double(height) < 0.05
                }
            }
            return true
        }
    }

    /// The number to add to the file name: nil keeps the plain name, either
    /// because it is free or because the file there is what was asked for.
    static func suffix(
        for choice: Choice,
        mergeContainer: String,
        fileExists: (URL) -> Bool,
        holdsChoice: (URL) async -> Bool
    ) async -> Int? {
        let target = URL(fileURLWithPath: choice.path)
        let folder = target.deletingLastPathComponent()
        let stem = target.deletingPathExtension().lastPathComponent
        let extensions = Set([mergeContainer, target.pathExtension])
        var number = 1
        while number < 1000 {
            let name = number == 1 ? stem : "\(stem) \(number)"
            let present = extensions
                .map { folder.appendingPathComponent("\(name).\($0)") }
                .filter(fileExists)
            var usable = true
            for file in present where usable { usable = await holdsChoice(file) }
            if usable { return number == 1 ? nil : number }
            number += 1
        }
        return number
    }
}
