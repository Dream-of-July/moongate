import XCTest
@testable import MoongateRemoteCore

final class FramingTests: XCTestCase {
    func testFramesSplitAcrossChunksAndKeepRemainder() throws {
        var wire = Frame.encode(Data("first".utf8))
        wire.append(Frame.encode(Data("second".utf8)))
        wire.append(Data([1, 2, 3]))
        var buffer = FrameBuffer()
        var frames: [String] = []
        for byte in wire {
            buffer.append(Data([byte]))
            while let f = try buffer.next() { frames.append(String(decoding: f, as: UTF8.self)) }
        }
        XCTAssertEqual(frames, ["first", "second"])
        XCTAssertEqual(buffer.takeRemainder(), Data([1, 2, 3]))
        XCTAssertTrue(buffer.isEmpty)
    }

    func testOversizedFrameIsRefused() {
        var buffer = FrameBuffer(limit: 10)
        buffer.append(Frame.encode(Data(count: 11)))
        XCTAssertThrowsError(try buffer.next())
    }

    func testRequestsRoundTrip() throws {
        let requests: [RemoteRequest] = [
            .hello(Hello(appVersion: "1", deviceName: "iPhone", deviceModel: "iPhone18,4", decoders: [.hevc, .av1])),
            .pair(PairRequest(code: "ABC", deviceName: "n", deviceModel: "m")),
            .library, .subscribe, .unpair,
            .read(fileID: "f", offset: 10, length: 20),
            .cover(itemID: "i", maxPixelWidth: 800),
            .control(ControlRequest(taskID: "t", action: .confirmPaid)),
            .add(AddRequest(links: ["https://a"], output: .burnIn, targetLanguage: "zh-Hans")),
        ]
        for r in requests {
            let data = try RemoteJSON.encoder.encode(r)
            XCTAssertEqual(try RemoteJSON.decoder.decode(RemoteRequest.self, from: data), r)
        }
    }
}

final class PairingTests: XCTestCase {
    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000_000)
    }

    func testInviteURLRoundTrip() {
        let invite = PairingInvite(ticket: "endpointabc", code: "K7M2", hostName: "七月的 MacBook Pro", expiresAt: Date(timeIntervalSince1970: 1_000_600))
        XCTAssertTrue(invite.url.hasPrefix("moongate://pair?d="))
        XCTAssertEqual(PairingInvite(url: invite.url), invite)
        XCTAssertNil(PairingInvite(url: "moongate-m0://pair?d=xyz"))
        XCTAssertNil(PairingInvite(url: "https://example.com"))
    }

    func testCodeWorksOnceAndOnlyForThatWindow() {
        let clock = Clock()
        let store = MemoryDeviceStore()
        let gate = PairingGate(store: store, now: { clock.now })
        XCTAssertEqual(gate.pair(code: "X", deviceID: "d1", name: "n", model: "m").failureCode, .pairingClosed)

        let code = gate.openWindow().code
        XCTAssertEqual(code.count, 12)
        XCTAssertEqual(gate.pair(code: code, deviceID: "d1", name: "Phone", model: "iPhone").failureCode, nil)
        XCTAssertTrue(gate.isPaired("d1"))
        XCTAssertEqual(store.load().map(\.id), ["d1"])
        // Used: a second phone with the same code is refused.
        XCTAssertEqual(gate.pair(code: code, deviceID: "d2", name: "n", model: "m").failureCode, .pairingClosed)
        XCTAssertFalse(gate.isPaired("d2"))
    }

    func testCodeExpires() {
        let clock = Clock()
        let gate = PairingGate(store: MemoryDeviceStore(), now: { clock.now })
        let code = gate.openWindow().code
        clock.now += PairingGate.codeLifetime + 1
        XCTAssertEqual(gate.pair(code: code, deviceID: "d", name: "n", model: "m").failureCode, .pairingClosed)
    }

    func testWrongGuessesCloseTheWindow() {
        let gate = PairingGate(store: MemoryDeviceStore())
        let code = gate.openWindow().code
        for _ in 0..<PairingGate.maxWrongAttempts {
            XCTAssertEqual(gate.pair(code: "WRONGWRONG22", deviceID: "x", name: "n", model: "m").failureCode, .pairingCodeWrong)
        }
        XCTAssertEqual(gate.pair(code: code, deviceID: "x", name: "n", model: "m").failureCode, .pairingClosed)
    }

    func testTheHostHearsWhenTheWindowClosesByItself() {
        final class Heard: @unchecked Sendable {
            let lock = NSLock()
            var events: [PairingGate.WindowClosed] = []
            func add(_ event: PairingGate.WindowClosed) { lock.lock(); events.append(event); lock.unlock() }
        }
        let heard = Heard()
        let store = MemoryDeviceStore([PairedDevice(id: "d1", name: "Old", model: "iPhone", pairedAt: .distantPast)])
        let gate = PairingGate(store: store)
        gate.observeWindowClosed { heard.add($0) }

        // A phone paired before pairs again: the window is used all the same.
        _ = gate.pair(code: gate.openWindow().code, deviceID: "d1", name: "Phone", model: "iPhone")
        XCTAssertEqual(heard.events.map { if case .paired(let d) = $0 { d.id } else { "?" } }, ["d1"])

        _ = gate.openWindow()
        for _ in 0..<PairingGate.maxWrongAttempts - 1 {
            _ = gate.pair(code: "WRONGWRONG22", deviceID: "x", name: "n", model: "m")
        }
        XCTAssertEqual(heard.events.count, 1, "the window is still open")
        _ = gate.pair(code: "WRONGWRONG22", deviceID: "x", name: "n", model: "m")
        XCTAssertEqual(heard.events.last, .tooManyWrongCodes)

        // Closing it on purpose is not news.
        _ = gate.openWindow()
        gate.closeWindow()
        XCTAssertEqual(heard.events.count, 2)
    }

    func testForgetAndPersistence() {
        let store = MemoryDeviceStore()
        let gate = PairingGate(store: store)
        _ = gate.pair(code: gate.openWindow().code, deviceID: "d1", name: "n", model: "m")
        XCTAssertTrue(PairingGate(store: store).isPaired("d1"))
        gate.forget("d1")
        XCTAssertFalse(PairingGate(store: store).isPaired("d1"))
    }
}

final class PlaybackChoiceTests: XCTestCase {
    func file(_ id: String, _ role: RemoteFile.Role, _ container: String = "mp4", _ codec: VideoCodec? = .hevc) -> RemoteFile {
        RemoteFile(id: id, name: id, role: role, size: 1, container: container, video: codec.map { VideoTrackInfo(codec: $0, width: 3840, height: 2160) })
    }

    func testOriginalFirstWhenDecodable() {
        let files = [file("burned", .burned), file("orig", .original, "mp4", .av1), file("copy", .playbackCopy)]
        XCTAssertEqual(PlaybackChoice.choose(files: files, decoders: [.av1, .hevc, .h264]), .play(files[1], softSubtitles: true))
    }

    func testFallsBackToPlaybackCopyWithoutAV1() {
        let files = [file("orig", .original, "mp4", .av1), file("copy", .playbackCopy)]
        XCTAssertEqual(PlaybackChoice.choose(files: files, decoders: [.hevc, .h264]), .play(files[1], softSubtitles: true))
    }

    func testMkvOriginalUsesCopyOrBurned() {
        let files = [file("orig", .original, "mkv", .av1), file("burned", .burned)]
        XCTAssertEqual(PlaybackChoice.choose(files: files, decoders: [.av1, .hevc]), .play(files[1], softSubtitles: false))
    }

    func testExplainsWhyNothingPlays() {
        XCTAssertEqual(PlaybackChoice.choose(files: [], decoders: [.hevc]), .unplayable(.noVideo))
        XCTAssertEqual(PlaybackChoice.choose(files: [file("o", .original, "mp4", .av1)], decoders: [.hevc]), .unplayable(.codec(.av1)))
        XCTAssertEqual(PlaybackChoice.choose(files: [file("o", .original, "webm", .vp9)], decoders: [.hevc]), .unplayable(.container("webm")))
    }

    func testUnknownCodecIsTried() {
        let f = file("o", .original, "mov", nil)
        XCTAssertEqual(PlaybackChoice.choose(files: [f], decoders: []), .play(f, softSubtitles: true))
    }

    func testFourCC() {
        XCTAssertEqual(VideoCodec(fourCC: "hvc1"), .hevc)
        XCTAssertEqual(VideoCodec(fourCC: "av01"), .av1)
        XCTAssertEqual(VideoCodec(fourCC: "avc1"), .h264)
        XCTAssertEqual(VideoCodec(fourCC: "apcn"), .prores)
        XCTAssertEqual(VideoCodec(fourCC: "xyz1"), .other)
    }
}

final class SubtitleTests: XCTestCase {
    let subs = RemoteSubtitles(originalLanguage: "ja", targetLanguage: "zh-Hans", cues: [
        RemoteCue(start: 5, end: 8, original: "二", translation: "二"),
        RemoteCue(start: 1, end: 4, original: "一", translation: "yi"),
        RemoteCue(start: 10, end: 12, original: "三", translation: nil),
    ])

    func testLookup() {
        XCTAssertEqual(subs.cue(at: 0.5), nil)
        XCTAssertEqual(subs.cue(at: 1)?.original, "一")
        XCTAssertEqual(subs.cue(at: 4.5), nil)
        XCTAssertEqual(subs.cue(at: 7.9)?.original, "二")
        XCTAssertEqual(subs.cue(at: 11)?.original, "三")
        XCTAssertEqual(subs.cue(at: 99), nil)
    }

    func testLines() {
        XCTAssertEqual(SubtitleMode.bilingual.lines(for: subs.cues[0]), [SubtitleLine(role: .main, text: "yi"), SubtitleLine(role: .secondary, text: "一")])
        // Same text twice shows once.
        XCTAssertEqual(SubtitleMode.bilingual.lines(for: subs.cues[1]), [SubtitleLine(role: .main, text: "二")])
        XCTAssertEqual(SubtitleMode.translation.lines(for: subs.cues[2]), [SubtitleLine(role: .main, text: "三")])
        XCTAssertEqual(SubtitleMode.original.lines(for: subs.cues[0]), [SubtitleLine(role: .main, text: "一")])
        XCTAssertEqual(SubtitleMode.off.lines(for: subs.cues[0]), [])
        XCTAssertEqual(SubtitleLine.fontSize(role: .main, pictureHeight: 288), 13)
        XCTAssertEqual(SubtitleLine.fontSize(role: .secondary, pictureHeight: 288), 10.4, accuracy: 0.001)
    }

    func testAvailableModes() {
        XCTAssertEqual(SubtitleMode.available(for: nil), [.off])
        XCTAssertEqual(SubtitleMode.available(for: subs), [.bilingual, .original, .translation, .off])
        let untranslated = RemoteSubtitles(originalLanguage: "en", targetLanguage: nil, cues: [RemoteCue(start: 0, end: 1, original: "a")])
        XCTAssertEqual(SubtitleMode.available(for: untranslated), [.original, .off])
        XCTAssertEqual(SubtitleMode.bilingual.resolved(for: untranslated), .original)
    }
}

final class ResumeTests: XCTestCase {
    func testRules() {
        XCTAssertEqual(ResumePolicy.onStop(seconds: 5, duration: 600), .keep)
        XCTAssertEqual(ResumePolicy.onStop(seconds: 120, duration: 600), .save)
        XCTAssertEqual(ResumePolicy.onStop(seconds: 590, duration: 600), .forget)
        let p = ResumePosition(seconds: 120, duration: 600, savedAt: Date())
        XCTAssertEqual(ResumePolicy.startTime(stored: p, duration: 601), 120)
        XCTAssertNil(ResumePolicy.startTime(stored: p, duration: 700))
        XCTAssertNil(ResumePolicy.startTime(stored: nil, duration: 600))
    }
}

extension Result where Failure == RemoteFailure {
    var failureCode: RemoteFailure.Code? {
        if case let .failure(f) = self { return f.code }
        return nil
    }
}
