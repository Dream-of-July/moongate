import AVFoundation
import MoongateRemoteCore
import XCTest
@testable import MoongateStream

/// Small synthetic audio with an exact sample count. No microphone, network
/// or saved service is involved.
func phoneAudio(seconds: Double = 0.25) throws -> URL {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
    let frames = AVAudioFrameCount(16000 * seconds)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    buffer.floatChannelData![0].initialize(repeating: 0.1, count: Int(frames))
    let output = try AVAudioFile(forWriting: file, settings: format.settings)
    try output.write(from: buffer)
    return file
}

actor SpeechStub {
    var calls = [URLRequest]()
    var status = 200
    var pause = false
    func configure(status: Int, pause: Bool = false) { self.status = status; self.pause = pause }
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        calls.append(request)
        if pause { try await Task.sleep(for: .seconds(10)) }
        return (Data(#"{"text":"synthetic audio"}"#.utf8), status)
    }
    nonisolated func service() throws -> PhoneCloudSpeech {
        .init(endpoint: try .init(address: "https://speech.invalid", model: "test-model"),
              revision: UUID(), send: { try await self.send($0) })
    }
}

final class PhoneCloudSpeechTests: XCTestCase {
    func testHTTPSBaseAndFullRouteValidation() throws {
        for base in ["https://speech.invalid", "https://speech.invalid/v1/", "https://speech.invalid/v1/audio/transcriptions"] {
            let endpoint = try PhoneSpeechEndpoint(address: base, model: " whisper-1 ")
            XCTAssertEqual(endpoint.url.absoluteString, "https://speech.invalid/v1/audio/transcriptions")
            XCTAssertEqual(endpoint.model, "whisper-1")
        }
        for invalid in ["http://speech.invalid", "https://speech.invalid?query", "https://speech.invalid/#fragment",
                        "https://speech.invalid/../outside", "https://speech.invalid/v1/chat/completions"] {
            XCTAssertThrowsError(try PhoneSpeechEndpoint(address: invalid, model: "test"))
        }
        XCTAssertThrowsError(try PhoneSpeechEndpoint(address: "https://speech.invalid", model: ""))
    }

    func testActualPCMExtractionSendsOnlyBoundedWAVAndOffsetsTheFinalShortChunk() async throws {
        let url = try phoneAudio(seconds: 8.25)
        defer { try? FileManager.default.removeItem(at: url) }
        let stub = SpeechStub()
        let size = Int64(try Data(contentsOf: url).count)
        let transcript = try await stub.service().transcribe(.init(id: "private", url: url, duration: 8.25, size: size)) { _ in }
        let calls = await stub.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(transcript.cues.map(\.start), [0, 8])
        XCTAssertEqual(transcript.cues.map(\.end), [8, 8.25])
        for (request, expected) in zip(calls, [256000, 8000]) {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/audio/transcriptions")
            let data = try XCTUnwrap(request.httpBody)
            XCTAssertNil(data.range(of: Data(url.lastPathComponent.utf8)))
            XCTAssertNotNil(data.range(of: Data("filename=\"audio.wav\"".utf8)))
            let start = try XCTUnwrap(data.range(of: Data("RIFF".utf8))).lowerBound
            XCTAssertEqual(data.subdata(in: (start + 8)..<(start + 16)), Data("WAVEfmt ".utf8))
            let length = data.subdata(in: (start + 40)..<(start + 44)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            XCTAssertEqual(Int(length), expected)
        }
    }

    func testTimedSegmentsUsePresentationOffsetAndClipAtActualEnd() async throws {
        let endpoint = try PhoneSpeechEndpoint(address: "https://speech.invalid", model: "whisper-1")
        let service = PhoneCloudSpeech(endpoint: endpoint, revision: UUID()) { request in
            XCTAssertNotNil(request.httpBody?.range(of: Data("verbose_json".utf8)))
            return (Data(#"{"segments":[{"start":0.25,"end":1.3,"text":"a"},{"start":1.2,"end":3,"text":"b"}]}"#.utf8), 200)
        }
        let rows = try await service.recognize(Data(), offset: 62, duration: 2, end: 63.9)
        XCTAssertEqual(rows, [.init(start: 62.25, end: 63.3, original: "a"), .init(start: 63.3, end: 63.9, original: "b")])
    }

    func testUnusableSegmentsAreSkippedAndKeepTheRest() async throws {
        let endpoint = try PhoneSpeechEndpoint(address: "https://speech.invalid", model: "whisper-1")
        let service = PhoneCloudSpeech(endpoint: endpoint, revision: UUID()) { _ in
            (Data(#"{"text":"a","segments":[{"start":0,"end":1,"text":"a"},{"start":1,"end":1,"text":"b"},{"start":1,"end":1.5,"text":" "},{"start":5,"end":6,"text":"c"}]}"#.utf8), 200)
        }
        let rows = try await service.recognize(Data(), offset: 0, duration: 2, end: 2)
        XCTAssertEqual(rows, [.init(start: 0, end: 1, original: "a")])
    }

    func testHeardWindowsAreNotSentAgain() async throws {
        let url = try phoneAudio(seconds: 8.25)
        defer { try? FileManager.default.removeItem(at: url) }
        let stub = SpeechStub()
        let size = Int64(try Data(contentsOf: url).count)
        let ready = [RemoteCue(start: 0, end: 8, original: "heard")]
        let transcript = try await stub.service().transcribe(
            .init(id: "private", url: url, duration: 8.25, size: size), heard: [0: ready]) { _ in }
        let calls = await stub.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(transcript.cues.map(\.original), ["heard", "synthetic audio"])
    }

    func testErrorCategoriesDoNotExposeResponseBodies() async throws {
        let endpoint = try PhoneSpeechEndpoint(address: "https://speech.invalid", model: "whisper-1")
        for (status, expected) in [(401, PhoneImportError.authorization), (403, .authorization), (413, .tooLarge),
                                   (500, .network), (0, .network), (400, .format), (200, .format)] {
            let service = PhoneCloudSpeech(endpoint: endpoint, revision: UUID()) { _ in
                if status == 0 { throw URLError(.notConnectedToInternet) }
                return (Data(#"{"segments":[{"start":3,"end":1,"text":"invalid"}]}"#.utf8), status)
            }
            do {
                _ = try await service.recognize(Data(), offset: 0, duration: 2, end: 2)
                XCTFail()
            } catch { XCTAssertEqual(error as? PhoneImportError, expected) }
        }
    }
}
