import AVFoundation
import Foundation
import MoongateCore

enum UploadVideoCheck {
    /// Do not let an extension alone admit an image, audio file or playlist.
    /// Probe only local containers, with a real video stream (not cover art).
    static func accepts(_ file: URL, extension ext: String) async -> Bool {
        guard PipelineRunner.videoExtensions.contains(ext) else { return false }
        let format: String
        switch ext {
        case "mov", "mp4", "m4v": format = "mov"
        case "mkv", "webm": format = "matroska"
        case "avi", "flv": format = ext
        case "ts": format = "mpegts"
        default: return false
        }
        guard let tool = ComponentLocator.standard.locate(.ffprobe) else {
            return await nativeVideo(file, format: format)
        }
        let args = ["-v", "error", "-protocol_whitelist", "file",
                    "-format_whitelist", "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,avi,flv",
                    "-select_streams", "V:0", "-show_entries", "stream=width,height:format=format_name",
                    "-of", "json", file.path]
        guard let result = try? await ProcessRunner().run(
            ProcessSpec(executable: URL(fileURLWithPath: tool.path), arguments: args),
            options: ProcessRunOptions(lineStreams: [], collectStdout: true, timeout: 20, stopPolicy: .killTree)
        ), result.endReason == .exited, result.status == 0, let data = result.stdout,
           let probe = try? JSONDecoder().decode(Probe.self, from: data),
           probe.format.format_name.split(separator: ",").contains(Substring(format)),
           let track = probe.streams.first, track.width > 0, track.height > 0 else { return false }
        return true
    }

    private struct Probe: Decodable {
        struct Format: Decodable { let format_name: String }
        struct Track: Decodable { let width: Int; let height: Int }
        let format: Format
        let streams: [Track]
    }

    private static func nativeVideo(_ file: URL, format: String) async -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 512), header.count >= 12 else { return false }
        switch format {
        case "mov":
            guard ["ftyp", "moov", "mdat", "wide", "free"].contains(String(decoding: header[4..<8], as: UTF8.self)) else { return false }
        case "matroska": guard header.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) else { return false }
        case "avi": guard header.starts(with: "RIFF".utf8), header[8..<12].elementsEqual("AVI ".utf8) else { return false }
        case "flv": guard header.starts(with: "FLV".utf8) else { return false }
        case "mpegts": guard header.count > 376, header[0] == 0x47, header[188] == 0x47, header[376] == 0x47 else { return false }
        default: return false
        }
        let asset = AVURLAsset(url: file, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        return (try? await asset.loadTracks(withMediaType: .video).isEmpty) == false
    }
}
