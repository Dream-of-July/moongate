#if canImport(AVFoundation) && canImport(Darwin)
import AVFoundation
import Foundation
import Darwin
import XCTest
@testable import MoongateRemoteCore

final class KeptSpeechSourceTests: XCTestCase {
    private struct Fixture {
        let base: URL
        let file: URL
        let scratch: URL
    }

    private static func fixture() throws -> Fixture {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let kept = base.appendingPathComponent("example-item", isDirectory: true)
        let scratch = base.appendingPathComponent("scratch", isDirectory: true)
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for folder in [kept, scratch] {
                try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let leaf = kept.appendingPathComponent("source.wav")
            try wave(8192).write(to: leaf)
            return Fixture(base: base, file: leaf, scratch: scratch)
        } catch {
            try? fm.removeItem(at: base)
            throw error
        }
    }

    private static func pin(_ fixture: Fixture) throws -> KeptSpeechSource {
        try KeptSpeechSource(url: fixture.file, directoryName: "example-item",
                              fileName: "source.wav", declaredSize: Int64(wave(8192).count))
    }

    private static func wave(_ value: Int16) -> Data {
        var data = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        let count = 640
        put(UInt32(36 + count * 2))
        data.append(Data("WAVEfmt ".utf8))
        put(UInt32(16))
        put(UInt16(1))
        put(UInt16(1))
        put(UInt32(8000))
        put(UInt32(16000))
        put(UInt16(2))
        put(UInt16(16))
        data.append(Data("data".utf8))
        put(UInt32(count * 2))
        for _ in 0..<count { put(value) }
        return data
    }

    /// Use the same AVURLAsset + AVAssetReader handoff as FileSpeech, with
    /// one tiny artificial audio track and no model weights or microphone.
    private static func readFirstSample(_ url: URL) async throws -> Int16 {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        XCTAssertTrue(reader.canAdd(output))
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        defer { reader.cancelReading() }
        let sample = try XCTUnwrap(output.copyNextSampleBuffer())
        let data = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
        var value: Int16 = 0
        let status = withUnsafeMutableBytes(of: &value) {
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: 2, destination: $0.baseAddress!)
        }
        XCTAssertEqual(status, kCMBlockBufferNoErr)
        return Int16(littleEndian: value)
    }

    func testRejectsWrongLeafSizeSymlinkAndRemoteSourceBeforeDecoderStarts() throws {
        let f = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let size = Int64(Self.wave(8192).count)
        XCTAssertThrowsError(try KeptSpeechSource(url: f.file, directoryName: "different-item", fileName: "source.wav", declaredSize: size))
        XCTAssertThrowsError(try KeptSpeechSource(url: f.file, directoryName: "example-item", fileName: "../source.wav", declaredSize: size))
        XCTAssertThrowsError(try KeptSpeechSource(url: f.file, directoryName: "example-item", fileName: "source.wav", declaredSize: size + 1))
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/source.wav"))
        XCTAssertThrowsError(try KeptSpeechSource(url: remote, directoryName: "example-item", fileName: "source.wav", declaredSize: size))
        let symlink = f.file.deletingLastPathComponent().appendingPathComponent("alias.wav")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: f.file)
        XCTAssertThrowsError(try KeptSpeechSource(url: symlink, directoryName: "example-item", fileName: "alias.wav", declaredSize: size))
    }

    func testSamePathSizeAndOLDMTimeReplacementNeverOpensDecoder() async throws {
        let f = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let admitted = try Self.pin(f)
        XCTAssertTrue(admitted.matches(f.file))
        let oldDate = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: f.file.path)[.modificationDate] as? Date)
        try Self.wave(-8192).write(to: f.file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: f.file.path)
        XCTAssertFalse(admitted.matches(f.file))
        do {
            _ = try await admitted.withSnapshot(in: f.scratch) { _ in
                XCTFail("A replaced source must not start a decoder")
                return 0
            }
            XCTFail("The original selection was revoked")
        } catch let rejected as KeptSpeechSource.Failure {
            XCTAssertEqual(rejected, .changed)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.scratch.path), [])
    }

    func testOnlyCloneCapabilityErrorsCanEnterTheUnprovenFallback() {
        for code in [EXDEV, ENOTSUP, EOPNOTSUPP, ENOSYS] {
            XCTAssertEqual(KeptSpeechSource.cloneFailure(code), .unsupportedVolume)
        }
        for code in [EACCES, EPERM, ELOOP, EIO, ENOSPC] {
            XCTAssertEqual(KeptSpeechSource.cloneFailure(code), .snapshotUnavailable)
        }
    }

    func testPrivateSnapshotCanDecodeTheExactStableGeneration() async throws {
        let f = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let admitted = try Self.pin(f)
        do {
            let read = try await admitted.withSnapshot(in: f.scratch) { snapshot in
                XCTAssertNotEqual(snapshot, f.file)
                return try await Self.readFirstSample(snapshot)
            }
            XCTAssertEqual(read, 8192)
        } catch KeptSpeechSource.Failure.unsupportedVolume {
            throw XCTSkip("The test volume does not support a private descriptor clone; no native proof on this volume")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.scratch.path), [])
    }

    func testReplacingOriginalDuringReadDoesNotReplaceDecoderInputOrPublish() async throws {
        let f = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let admitted = try Self.pin(f)
        do {
            _ = try await admitted.withSnapshot(in: f.scratch) { snapshot in
                try Self.wave(-8192).write(to: f.file, options: .atomic)
                let originalSample = try await Self.readFirstSample(snapshot)
                let replacementSample = try await Self.readFirstSample(f.file)
                XCTAssertEqual(originalSample, 8192)
                XCTAssertEqual(replacementSample, -8192)
                return originalSample
            }
            XCTFail("No result may be returned after the selected media changes")
        } catch KeptSpeechSource.Failure.unsupportedVolume {
            throw XCTSkip("The test volume does not support a private descriptor clone; no native proof on this volume")
        } catch let rejected as KeptSpeechSource.Failure {
            XCTAssertEqual(rejected, .changed)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.scratch.path), [])
    }

    func testRefusesToUnlinkASubstitutedScratchFile() async throws {
        let f = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let admitted = try Self.pin(f)
        let changed = Self.wave(-4096)
        do {
            _ = try await admitted.withSnapshot(in: f.scratch) { snapshot in
                // A different writer replaces our clone with its own inode.
                try changed.write(to: snapshot, options: .atomic)
                return 0
            }
            XCTFail("No result may survive a changed scratch file")
        } catch KeptSpeechSource.Failure.unsupportedVolume {
            throw XCTSkip("The test volume does not support a private descriptor clone")
        } catch let rejected as KeptSpeechSource.Failure {
            XCTAssertEqual(rejected, .snapshotUnavailable)
        }
        let folders = try FileManager.default.contentsOfDirectory(at: f.scratch, includingPropertiesForKeys: nil)
        XCTAssertEqual(folders.count, 1)
        let folder = try XCTUnwrap(folders.first)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("audio.wav")), changed)
        XCTAssertEqual(try Data(contentsOf: f.file), Self.wave(8192))
    }

    func testRefusesToRemoveAnEmptySubstitutedScratchDirectory() async throws {
        let f = try Self.fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let admitted = try Self.pin(f)
        let moved = f.base.appendingPathComponent("moved-by-another-writer", isDirectory: true)
        do {
            _ = try await admitted.withSnapshot(in: f.scratch) { snapshot in
                let staged = snapshot.deletingLastPathComponent()
                try FileManager.default.moveItem(at: staged, to: moved)
                try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                return 0
            }
            XCTFail("No result may survive a changed scratch directory")
        } catch KeptSpeechSource.Failure.unsupportedVolume {
            throw XCTSkip("The test volume does not support a private descriptor clone")
        } catch let rejected as KeptSpeechSource.Failure {
            XCTAssertEqual(rejected, .snapshotUnavailable)
        }
        let folders = try FileManager.default.contentsOfDirectory(at: f.scratch, includingPropertiesForKeys: nil)
        XCTAssertEqual(folders.count, 1)
        let replacement = try XCTUnwrap(folders.first)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: replacement.path), [])
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("audio.wav")), Self.wave(8192))
    }

}
#endif
