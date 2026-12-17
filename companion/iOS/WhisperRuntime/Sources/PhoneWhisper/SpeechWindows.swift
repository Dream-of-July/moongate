/// Produces bounded windows on the source clock, including the last partial
/// window. Drop continuity on a seek or an audio tap discontinuity.
public struct SpeechWindows: Sendable {
    public struct Window: Sendable {
        public let start: Double
        public let samples: [Float]
    }
    private var samples = [Float]()
    private var origin = 0.0

    public init() {}

    public mutating func append(_ block: UnsafeBufferPointer<Float>, at time: Double) -> [Window] {
        var ready: [Window] = []
        if time.isFinite, abs(time - origin - Double(samples.count) / 16000) > 0.1,
           let tail = finish() { ready.append(tail) }
        if samples.isEmpty, time.isFinite { origin = max(0, time) }
        samples.append(contentsOf: block)
        while samples.count >= 64000 {
            ready.append(Window(start: origin, samples: Array(samples.prefix(64000))))
            samples.removeFirst(64000)
            origin += 4
        }
        return ready
    }

    public mutating func finish() -> Window? {
        defer { samples.removeAll() }
        guard !samples.isEmpty else { return nil }
        return Window(start: origin, samples: samples)
    }
}
