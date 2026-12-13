import Foundation
import XCTest
@testable import MoongateCore

/// A local timing of the on-screen text scan on a real clip: frames, Vision and the
/// sampler only, with no cache and nothing sent anywhere. Skipped unless
/// `MOONGATE_OCR_BENCH_CLIP` names a video.
///
/// - `MOONGATE_OCR_BENCH_RUNS`: runs (default 3).
/// - `MOONGATE_OCR_BENCH_CONTROL=0`: scan without a task token (no cancellation watcher).
/// - `MOONGATE_OCR_BENCH_CONCURRENCY`: readings at once (default: the standard setting).
/// - `MOONGATE_OCR_BENCH_DECODE_ONLY=1`: time decoding the sampled frames only.
/// - `MOONGATE_OCR_BENCH_OUT`: a file each run's line is appended to.
final class ScreenTextRecognitionBenchmarkTests: XCTestCase {
    func testScanTimingOnALocalClip() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["MOONGATE_OCR_BENCH_CLIP"], !path.isEmpty else {
            throw XCTSkip("Set MOONGATE_OCR_BENCH_CLIP to a local video to time the scan")
        }
        let video = URL(fileURLWithPath: path)
        let runs = max(1, Int(environment["MOONGATE_OCR_BENCH_RUNS"] ?? "") ?? 3)
        let withControl = environment["MOONGATE_OCR_BENCH_CONTROL"] != "0"
        let decodeOnly = environment["MOONGATE_OCR_BENCH_DECODE_ONLY"] == "1"
        let label = environment["MOONGATE_OCR_BENCH_LABEL"] ?? "bench"
        var settings = ScreenTextRecognitionSettings.standard
        if let value = environment["MOONGATE_OCR_BENCH_CONCURRENCY"], let concurrency = Int(value) {
            settings.concurrentRecognitions = concurrency
        }
        let recogniser = ScreenTextRecogniser(settings: settings, cache: nil, decoder: .systemOnly)

        for run in 1...runs {
            let load = Self.loadAverage()
            let clock = ContinuousClock()
            let start = clock.now
            var line: String
            if decodeOnly {
                guard let reader = await ScreenTextSystemFrameReader.make(video: video, settings: settings) else {
                    XCTFail("The system cannot decode \(path)")
                    return
                }
                var frames = 0
                while let frame = try await reader.next() {
                    _ = ScreenTextRecogniser.brightnessGrid(of: frame.image, settings: settings)
                    frames += 1
                }
                reader.close()
                let wall = Self.seconds(clock.now - start)
                line = String(format: "%@ run=%d decodeOnly frames=%d wall=%.2fs load1=%.2f", label, run, frames, wall, load)
            } else {
                let firstProgress = FirstEventClock()
                let scan = try await recogniser.observations(
                    in: video,
                    sourceLanguage: "en",
                    control: withControl ? TaskControlToken() : nil
                ) { event in
                    if case .progress = event { firstProgress.mark() }
                }
                let wall = Self.seconds(clock.now - start)
                let first = firstProgress.at.map { Self.seconds($0 - start) } ?? -1
                line = String(
                    format: "%@ run=%d control=%@ concurrency=%d readings=%d observations=%d firstProgress=%.2fs wall=%.2fs load1=%.2f",
                    label, run, withControl ? "yes" : "no", settings.concurrentRecognitions,
                    scan.recognitionCount, scan.observations.count, first, wall, load
                )
            }
            print("OCRBENCH " + line)
            if let out = environment["MOONGATE_OCR_BENCH_OUT"] {
                Self.append(line + "\n", to: URL(fileURLWithPath: out))
            }
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func loadAverage() -> Double {
        var values = [Double](repeating: 0, count: 3)
        return getloadavg(&values, 3) > 0 ? values[0] : -1
    }

    private static func append(_ text: String, to url: URL) {
        let data = Data(text.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

/// The first time an event came, from any thread.
private final class FirstEventClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: ContinuousClock.Instant?

    func mark() {
        lock.withLock { if instant == nil { instant = ContinuousClock.now } }
    }

    var at: ContinuousClock.Instant? { lock.withLock { instant } }
}
