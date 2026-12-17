import XCTest
@testable import MoongateRemoteCore

final class AmbienceTests: XCTestCase {
    func testTheGridAveragesEachCellTopRowFirst() {
        // 3×3 bitmap: red on top, green in the middle, blue at the bottom.
        var rgba: [UInt8] = []
        for row in 0..<3 {
            for _ in 0..<3 {
                rgba += row == 0 ? [255, 0, 0, 255] : row == 1 ? [0, 255, 0, 255] : [0, 0, 255, 255]
            }
        }
        let grid = Ambience.grid(rgba: rgba, width: 3, height: 3)
        XCTAssertEqual(grid.count, 9)
        XCTAssertEqual(grid[0], .init(r: 1, g: 0, b: 0))
        XCTAssertEqual(grid[4], .init(r: 0, g: 1, b: 0))
        XCTAssertEqual(grid[8], .init(r: 0, g: 0, b: 1))
        XCTAssertEqual(Ambience.grid(rgba: [], width: 3, height: 3).count, 9, "A bad bitmap still gives a full grid")
    }

    func testColoursAreRicherButNeverTooBrightOrTooDark() {
        let white = Ambience.shaped(.init(r: 1, g: 1, b: 1))
        XCTAssertLessThanOrEqual(white.r, 0.62, "White text stays readable over it")
        XCTAssertEqual(white.r, white.g, accuracy: 0.0001, "Greys stay grey")
        let black = Ambience.shaped(.init(r: 0, g: 0, b: 0))
        XCTAssertGreaterThanOrEqual(black.r, 0.22)
        let dullRed = Ambience.shaped(.init(r: 0.5, g: 0.3, b: 0.3))
        XCTAssertGreaterThan(dullRed.r - dullRed.g, 0.5 - 0.3, "More colour than the picture had")
        XCTAssertGreaterThan(dullRed.r, dullRed.b, "The hue stays red")
    }

    func testColoursChangeSmoothly() {
        let a = [Ambience.RGB(r: 0, g: 0, b: 0)], b = [Ambience.RGB(r: 1, g: 1, b: 1)]
        XCTAssertEqual(Ambience.blend(a, b, elapsed: 0), a)
        XCTAssertEqual(Ambience.blend(a, b, elapsed: 0.8)[0].r, 0.5, accuracy: 0.0001)
        XCTAssertEqual(Ambience.blend(a, b, elapsed: 5), b)
    }

    func testLoudnessBreathesInsteadOfFlickering() {
        XCTAssertEqual(Ambience.loudness(rms: 0), 0)
        XCTAssertEqual(Ambience.loudness(rms: 0.001), 0, accuracy: 0.05, "-60 dB is quiet")
        XCTAssertEqual(Ambience.loudness(rms: 0.5), 1, "-6 dB is full")
        // A syllable's jump barely moves it; held for a second, it gets there.
        let syllable = Ambience.envelope(previous: 0.2, input: 0.9, elapsed: 0.02)
        XCTAssertGreaterThan(syllable, 0.2)
        XCTAssertLessThan(syllable, 0.3)
        XCTAssertGreaterThan(Ambience.envelope(previous: 0.2, input: 0.9, elapsed: 1), 0.8)
        // The gap between two words leaves it nearly where it was.
        let gap = Ambience.envelope(previous: 0.9, input: 0, elapsed: 0.1)
        XCTAssertGreaterThan(gap, 0.75)
        XCTAssertLessThan(gap, 0.9)
        XCTAssertLessThan(Ambience.envelope(previous: 0.9, input: 0, elapsed: 4), 0.02)
    }

    func testTheCornersStayAndTheRestFlowsInside() {
        for time in stride(from: 0.0, through: 120, by: 7.3) {
            let points = Ambience.meshPoints(at: time, swing: 0.15)
            XCTAssertEqual(points.count, 9)
            for corner in [0, 2, 6, 8] {
                let p = points[corner]
                XCTAssertTrue([0.0, 1.0].contains(p.x) && [0.0, 1.0].contains(p.y))
            }
            XCTAssertEqual(points[1].y, 0, "The top edge point stays on the top edge")
            XCTAssertEqual(points[3].x, 0, "The left edge point stays on the left edge")
            for p in points {
                XCTAssertTrue((0...1).contains(p.x) && (0...1).contains(p.y))
            }
        }
        let still = Ambience.meshPoints(at: 42, swing: 0)
        XCTAssertEqual(still[4].x, 0.5)
        XCTAssertEqual(still[4].y, 0.5)
    }
}
