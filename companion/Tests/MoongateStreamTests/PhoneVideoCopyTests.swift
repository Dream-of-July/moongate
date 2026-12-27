import AVFoundation
import MoongateRemoteCore
import XCTest
@testable import MoongateStream

final class PhoneVideoCopyTests: XCTestCase {
    func testMidCopyCancellationNeverCommitsOrRemovesAnotherTransfersFolder() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("test.mp4")
        let original = Data(repeating: 42, count: 600_000)
        try original.write(to: source)
        let work = Task {
            try await PhoneVideoCopy.run(source, root: root, available: .max, progress: { value in
                guard case .copying(let fraction) = value else { return XCTFail() }
                XCTAssertGreaterThan(fraction, 0)
                XCTAssertLessThan(fraction, 1)
                withUnsafeCurrentTask { $0?.cancel() }
            }, keep: { _, _, _ in XCTFail(); return source })
        }
        do { _ = try await work.value; XCTFail() }
        catch is CancellationError {}
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["test.mp4"])
        let interrupted = root.appendingPathComponent(".phone-import-" + UUID().uuidString)
        let other = root.appendingPathComponent(".partial-" + UUID().uuidString)
        for folder in [interrupted, other] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        PhoneVideoCopy.cleanInterrupted(in: root)
        XCTAssertFalse(fm.fileExists(atPath: interrupted.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testPlayableMovieSurvivesCommitAndFailedCommitCleansUp() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("tiny.mp4")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var frame: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &frame), kCVReturnSuccess)
        let buffer = try XCTUnwrap(frame)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 0, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for index in 0..<2 {
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        let cover = try await PhoneVideoCopy.cover(source, width: 32)
        let picture = try XCTUnwrap(CGImageSourceCreateWithData(cover as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        XCTAssertEqual(picture.width, 32)
        let original = try Data(contentsOf: source)
        do {
            _ = try await PhoneVideoCopy.run(source, root: root, available: .max, progress: { _ in }) { _, _, _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }
            XCTFail()
        } catch { XCTAssertEqual(error as? PhoneImportError, .space) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["tiny.mp4"])
        let video = try await PhoneVideoCopy.run(source, root: root, available: .max, progress: { _ in }) { item, file, folder in
            XCTAssertEqual(item.files, [file])
            XCTAssertEqual(file.size, Int64(original.count))
            XCTAssertTrue(PlaybackChoice.canPlay(file, decoders: []))
            let kept = root.appendingPathComponent(item.id)
            try FileManager.default.moveItem(at: folder, to: kept)
            return kept.appendingPathComponent(file.name)
        }
        XCTAssertTrue(video.isCurrent)
        XCTAssertEqual(try Data(contentsOf: video.url), original)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let image = try await AVAssetImageGenerator(asset: AVURLAsset(url: video.url)).image(at: .zero)
        XCTAssertEqual(image.image.width, 64)
        try original.write(to: video.url, options: .atomic)
        XCTAssertFalse(video.isCurrent)
    }

    func testInsufficientSpaceAndInvalidVideoLeaveOnlyTheUnmodifiedSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("test.mp4")
        let original = Data(repeating: 19, count: 300_000)
        try original.write(to: source)
        for (space, expected) in [(Int64(0), PhoneImportError.space), (Int64.max, .invalidVideo)] {
            do {
                _ = try await PhoneVideoCopy.run(source, root: root, available: space, progress: { _ in }) { _, _, _ in
                    XCTFail("An incomplete video reached the library")
                    return source
                }
                XCTFail("Unexpected admission")
            } catch {
                XCTAssertEqual(error as? PhoneImportError, expected)
            }
            XCTAssertEqual(try Data(contentsOf: source), original)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["test.mp4"])
        }
    }
}
