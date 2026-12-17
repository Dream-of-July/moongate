import Foundation
import XCTest
@testable import PhoneWhisper

final class DecoderTests: XCTestCase {
    func testLiveWindowsUseMediaTimeAndFlushTail() {
        for length in [3.0, 6.5] {
            var clock = SpeechWindows()
            let pcm = Array(repeating: Float(0.1), count: Int(16000 * length))
            let head = pcm.withUnsafeBufferPointer { clock.append($0, at: 27) }
            let all = head + [clock.finish()].compactMap { $0 }
            XCTAssertEqual(all.map(\.start), length == 3 ? [27.0] : [27.0,31.0])
            XCTAssertEqual(all.flatMap(\.samples).count, pcm.count)
            XCTAssertNil(clock.finish())
            _ = pcm.withUnsafeBufferPointer { clock.append($0, at: 96) }
            XCTAssertGreaterThanOrEqual(clock.finish()?.start ?? 0, 96)
        }
    }

    func testNativeWorkHasOnlyOneOwner() async {
        let gate = DecoderGate()
        actor Counter {
            var n = 0
            var high = 0
            func add() { n += 1; high = max(high, n) }
            func remove() { n -= 1 }
        }
        let counter = Counter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    await gate.acquire()
                    await counter.add()
                    try? await Task.sleep(for: .milliseconds(20))
                    await counter.remove()
                    await gate.release()
                }
            }
        }
        let peak = await counter.high
        XCTAssertEqual(peak, 1)
    }

    func testModelCatalogue() throws {
        XCTAssertEqual(Set(SpeechModel.allCases.map(\.source)).count, 13)
        for model in SpeechModel.allCases {
            XCTAssertTrue((1...4).contains(model.speed))
            XCTAssertEqual(model.source.scheme, "https")
            XCTAssertEqual(model.source.host, "huggingface.co")
            XCTAssertEqual(model.source.lastPathComponent, model.filename)
            XCTAssertTrue((30_000_000...3_100_000_000).contains(model.bytes))
            XCTAssertThrowsError(try model.verify(URL(fileURLWithPath: #filePath)))
        }
    }

    func testLocalSpeech() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["QA_ASR_DIR"] else { throw XCTSkip("Supply checked audio and public weights") }
        let folder = URL(fileURLWithPath: path)
        let model = SpeechModel(rawValue: env["QA_ASR_MODEL"] ?? "base")!
        let pcm = try Data(contentsOf: folder.appendingPathComponent("test.f32")).withUnsafeBytes {
            Array($0.bindMemory(to: Float.self))
        }
        let decoder = try await SpeechDecoder.load(model, file: folder.appendingPathComponent(model.filename), language: "en-US")
        let silence = try await decoder.recognize(Array(repeating: 0, count: 16000))
        XCTAssertTrue(silence.isEmpty)
        for live in [false,true] {
            let start = Date()
            let parts = try await decoder.recognize(pcm, live: live)
            print("bench \(model.rawValue) \(live) audio \(Double(pcm.count) / 16000) seconds \(-start.timeIntervalSinceNow) segments \(parts.count)")
            XCTAssertFalse(parts.isEmpty)
            for part in parts {
                XCTAssertGreaterThan(part.end, part.start)
                XCTAssertLessThanOrEqual(part.end, Double(pcm.count) / 16000)
                XCTAssertFalse(part.text.isEmpty)
            }
        }
    }
}
