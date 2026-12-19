#if os(macOS)
import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation
import XCTest

/// Opt-in, headless native admission test. Uses only an owned, tiny synthetic
/// MOV (no app/library, model, network, window, real recording or audible output).
final class SyntheticNativeCaptionClockTests: XCTestCase {
    private struct Scenario {
        let name: String
        let aLead: Int
        let bLead: Int
    }

    private enum Track: Equatable {
        case a, b

        var code: String { self == .a ? "eng" : "jpn" }
        var tag: String { self == .a ? "en" : "ja" }
        var markers: [Int] { self == .a ? [320, 1140, 2460] : [550, 1360, 2110] }

        func accepts(_ language: String?) -> Bool {
            guard let component = language?.lowercased().split(separator: "-").first else { return false }
            return component == Substring(tag) || component == Substring(code)
        }
    }

    private struct AudioProof {
        let firstRaw: Double
        let firstOutput: Double
        let rawMarks: [Double]
        let outputMarks: [Double]
    }

    private enum Admission: Error {
        case timeout(String)
        case malformed(String)
        case childStillRunning
    }

    @MainActor private final class SeekProof {
        var completed: Bool?
    }

    @MainActor
    func testMutedItemAndReaderAgreeOnExplicitAlternateAudioClock() async throws {
        let settings = ProcessInfo.processInfo.environment
        guard settings["MOONGATE_NATIVE_CLOCK_ADMISSION"] == "1" else {
            throw XCTSkip("Opt in with MOONGATE_NATIVE_CLOCK_ADMISSION=1 on a Mac with FFmpeg.")
        }
        let binary = try XCTUnwrap(settings["MOONGATE_FFMPEG_PATH"], "Supply the absolute path to existing FFmpeg.")
        guard binary.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: binary) else {
            throw Admission.malformed("Expected an absolute executable FFmpeg path")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("moongate-native-clock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var canRemoveScratch = true
        defer { if canRemoveScratch { try? FileManager.default.removeItem(at: root) } }
        let permissions = try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? NSNumber
        guard permissions?.intValue == 0o700 else {
            throw Admission.malformed("Expected an exclusive 0700 synthetic work directory")
        }
        do {
            for scenario in [Scenario(name: "zero", aLead: 0, bLead: 0),
                             Scenario(name: "edit-list", aLead: 200, bLead: 650)] {
                let url = root.appendingPathComponent(scenario.name + ".mov")
                try await makeFixture(scenario, at: url, ffmpeg: URL(fileURLWithPath: binary))
                try await inspect(scenario, url: url)
            }
        } catch Admission.childStillRunning {
            // A nonterminal child may still own its output. Leave only the
            // isolated, private fixture directory rather than deleting it.
            canRemoveScratch = false
            throw Admission.childStillRunning
        }
    }

    private func lavfi(_ track: Track) -> String {
        let windows = track.markers.map { start in
            "between(t\\,\(Double(start) / 1000)\\,\(Double(start + 80) / 1000))"
        }.joined(separator: "+")
        let pulse = "0.8*(\(windows))"
        let stereo = track == .a ? "\(pulse)|0" : "0|\(pulse)"
        return "aevalsrc=\(stereo):s=48000:d=3"
    }

    @MainActor
    private func makeFixture(_ scenario: Scenario, at url: URL, ffmpeg: URL) async throws {
        let job = Process()
        job.executableURL = ffmpeg
        job.currentDirectoryURL = url.deletingLastPathComponent()
        job.arguments = [
            "-hide_banner", "-loglevel", "error", "-nostdin", "-n",
            "-f", "lavfi", "-i", "color=c=black:s=64x64:r=25:d=4",
            "-itsoffset", String(Double(scenario.aLead) / 1000), "-f", "lavfi", "-i", lavfi(.a),
            "-itsoffset", String(Double(scenario.bLead) / 1000), "-f", "lavfi", "-i", lavfi(.b),
            "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0",
            "-c:v", "libx264", "-threads", "1", "-bf", "0", "-pix_fmt", "yuv420p", "-c:a", "pcm_s16le",
            "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=jpn",
            "-disposition:a:0", "default", "-disposition:a:1", "0",
            "-avoid_negative_ts", "disabled", "-use_editlist", "1", "-movflags", "+faststart",
            "-f", "mov", url.path
        ]
        job.standardOutput = FileHandle.nullDevice
        job.standardError = FileHandle.nullDevice
        try job.run()
        do {
            try await until("synthetic fixture process") { !job.isRunning }
        } catch {
            if job.isRunning {
                // Signal only the Process launched above, never a name or
                // guessed identifier. Bounded reap; cancellation may skip it.
                job.terminate()
                if !Task.isCancelled {
                    try? await until("fixture process termination", for: .seconds(1)) { !job.isRunning }
                }
                if job.isRunning { throw Admission.childStillRunning }
            }
            throw error
        }
        guard job.terminationStatus == 0 else {
            throw Admission.malformed("FFmpeg fixture creation failed (exit \(job.terminationStatus)); requires libx264")
        }
    }

    @MainActor
    private func inspect(_ scenario: Scenario, url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        let loadedGroup = try await asset.loadMediaSelectionGroup(for: .audible)
        let group = try XCTUnwrap(loadedGroup, "The fixture must have a native alternate-audio group.")
        guard audio.count == 2, video.count == 1, group.options.count == 2 else {
            throw Admission.malformed("Expected two uniquely labelled audio tracks and one picture track")
        }
        let videoEdge = try firstVideoEdge(asset, track: video[0])
        guard abs(videoEdge) <= 0.003 else {
            throw Admission.malformed("Only a measured zero-origin picture is admitted by this fixture")
        }

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer()
        player.isMuted = true
        player.appliesMediaSelectionCriteriaAutomatically = false
        player.replaceCurrentItem(with: item)
        defer {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        try await until("player item ready") { item.status != .unknown }
        guard item.status == .readyToPlay, player.currentItem === item else {
            throw Admission.malformed("Synthetic player item did not become ready")
        }

        for wanted in [Track.a, .b, .a] {
            let options = group.options.filter { wanted.accepts($0.extendedLanguageTag) }
            var candidates: [AVAssetTrack] = []
            for track in audio {
                if wanted.accepts(try await track.load(.languageCode)) { candidates.append(track) }
            }
            guard options.count == 1, candidates.count == 1 else {
                throw Admission.malformed("Selection must be uniquely mapped to a real asset track")
            }
            let option = options[0]
            let selected = candidates[0]
            let other = try XCTUnwrap(audio.first { $0.trackID != selected.trackID })
            item.select(option, in: group)
            try await until("selected player track \(wanted.code)") {
                player.currentItem === item && Self.owns(item, option: option, group: group, trackID: selected.trackID)
            }
            guard !Self.owns(item, option: option, group: group, trackID: other.trackID) else {
                throw Admission.malformed("Alternate track unexpectedly acquired the selected item's authority")
            }

            // Decode the very assetTrack the current item reports as enabled,
            // never the first track or one inferred from prompt/ordinal.
            let proof = try readAudio(asset, track: selected)
            let lead = Double(wanted == .a ? scenario.aLead : scenario.bLead) / 1000
            let expected = wanted.markers.map { Double($0) / 1000 + lead }
            func expectedFirst(_ edge: Double) -> Bool { abs(edge) <= 0.003 || abs(edge - lead) <= 0.003 }
            guard expectedFirst(proof.firstRaw), expectedFirst(proof.firstOutput),
                  proof.rawMarks.count == expected.count, proof.outputMarks.count == expected.count,
                  zip(proof.rawMarks, expected).allSatisfy({ abs($0.0 - $0.1) <= 0.008 }),
                  zip(proof.outputMarks, expected).allSatisfy({ abs($0.0 - $0.1) <= 0.008 }) else {
                throw Admission.malformed("Unproved PCM clock for \(wanted.code): first=\(proof.firstRaw)/\(proof.firstOutput), marks=\(proof.rawMarks)/\(proof.outputMarks), expected=\(expected)")
            }

            let seekTarget = expected[0] + 0.020
            let seek = SeekProof()
            player.seek(to: CMTime(seconds: seekTarget, preferredTimescale: 16000),
                        toleranceBefore: .zero, toleranceAfter: .zero) { completed in
                Task { @MainActor in seek.completed = completed }
            }
            try await until("explicit paused seek") { seek.completed != nil }
            let current = player.currentTime().seconds
            guard seek.completed == true, player.currentItem === item,
                  Self.owns(item, option: option, group: group, trackID: selected.trackID),
                  current.isFinite, abs(current - seekTarget) <= 0.010 else {
                throw Admission.malformed("Paused seek failed on the measured track/clock")
            }
            print("native-clock \(scenario.name) \(wanted.code) trackID=\(selected.trackID) videoPTS=\(videoEdge) firstRaw=\(proof.firstRaw) firstOutput=\(proof.firstOutput) marks=\(proof.outputMarks) seek=\(current)")
        }
    }

    @MainActor
    private static func owns(_ item: AVPlayerItem, option: AVMediaSelectionOption,
                             group: AVMediaSelectionGroup, trackID: CMPersistentTrackID) -> Bool {
        guard item.currentMediaSelection.selectedMediaOption(in: group)?.isEqual(option) == true else { return false }
        let enabled = item.tracks.compactMap { entry -> CMPersistentTrackID? in
            guard entry.isEnabled, let track = entry.assetTrack, track.mediaType == .audio else { return nil }
            return track.trackID
        }
        return enabled == [trackID]
    }

    private func firstVideoEdge(_ asset: AVAsset, track: AVAssetTrack) throws -> Double {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { throw Admission.malformed("Unreadable picture track") }
        reader.add(output)
        guard reader.startReading() else { throw Admission.malformed("Video reader failed to start") }
        defer { reader.cancelReading() }
        let buffer = try XCTUnwrap(output.copyNextSampleBuffer())
        let edge = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        guard edge.isFinite else { throw Admission.malformed("Unproved picture clock") }
        return edge
    }

    private func readAudio(_ asset: AVAsset, track: AVAssetTrack) throws -> AudioProof {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw Admission.malformed("Unreadable selected audio track") }
        reader.add(output)
        guard reader.startReading() else { throw Admission.malformed("Audio reader failed to start") }
        defer { reader.cancelReading() }
        var firstRaw: Double?
        var firstOutput: Double?
        var previousMark: Double?
        var rawMarks: [Double] = []
        var outputMarks: [Double] = []
        var consumed = 0
        while let sample = output.copyNextSampleBuffer() {
            let raw = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let edited = CMSampleBufferGetOutputPresentationTimeStamp(sample).seconds
            let count = CMSampleBufferGetNumSamples(sample)
            guard raw.isFinite, edited.isFinite, count > 0, count <= 16000,
                  consumed + count <= 5 * 16000,
                  let description = CMSampleBufferGetFormatDescription(sample),
                  let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  basic.mSampleRate == 16000, basic.mChannelsPerFrame == 1, basic.mBitsPerChannel == 16,
                  let block = CMSampleBufferGetDataBuffer(sample),
                  CMBlockBufferGetDataLength(block) == count * 2 else {
                throw Admission.malformed("Unexpected or unbounded fixture PCM")
            }
            if firstRaw == nil { firstRaw = raw; firstOutput = edited }
            var samples = [Int16](repeating: 0, count: count)
            let status = samples.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 2, destination: bytes.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { throw Admission.malformed("Could not read fixture PCM") }
            for (index, value) in samples.enumerated() where abs(Int(Int16(littleEndian: value))) > 1500 {
                let offset = Double(index) / 16000
                let time = edited + offset
                if previousMark.map({ time - $0 > 0.0125 }) ?? true {
                    rawMarks.append(raw + offset)
                    outputMarks.append(time)
                }
                previousMark = time
            }
            consumed += count
        }
        guard reader.status == .completed, let firstRaw, let firstOutput else {
            throw Admission.malformed("Selected audio decode did not finish")
        }
        return AudioProof(firstRaw: firstRaw, firstOutput: firstOutput, rawMarks: rawMarks, outputMarks: outputMarks)
    }

    @MainActor
    private func until(_ reason: String, for duration: Duration = .seconds(8),
                       _ satisfied: () -> Bool) async throws {
        let clock = ContinuousClock()
        let expires = clock.now.advanced(by: duration)
        while !satisfied() {
            if clock.now >= expires { throw Admission.timeout(reason) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
#endif
