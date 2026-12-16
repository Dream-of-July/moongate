import AppKit
import CoreGraphics
import SwiftUI
import XCTest
@testable import Moongate

/// What the large picture shows while its frame loads, without one, and for
/// a portrait video (12-16): never black where a cover is known, never a
/// small cover stretched to the window, never black bars.
@MainActor
final class HeroPictureTests: XCTestCase {
    // MARK: Pictures to draw

    private func solid(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, width: Int, height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// A 640 × 360 cover, as the sites give them, and its blurred copy.
    private func cover() throws -> HeroCover {
        let image = solid(1, 0, 0, width: 640, height: 360)
        let backdrop = try XCTUnwrap(HeroBackdrop.blurred(image))
        return HeroCover(image: NSImage(cgImage: image, size: .zero), backdrop: NSImage(cgImage: backdrop, size: .zero))
    }

    /// The red, green and blue of each point, 0…255, as drawn at 1×.
    private func pixels<V: View>(_ view: V, size: CGSize, at points: [CGPoint]) throws -> [[Int]] {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        let width = image.width, height = image.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // The bitmap's rows run from the top, as the view's points do.
        return points.map { point in
            let offset = (Int(point.y) * width + Int(point.x)) * 4
            return [Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2])]
        }
    }

    // MARK: States

    func testTheBlurredCopyIsTinyAndKeepsTheColours() throws {
        let blurred = try XCTUnwrap(HeroBackdrop.blurred(solid(1, 0, 0, width: 640, height: 360)))
        XCTAssertEqual(max(blurred.width, blurred.height), Int(HeroBackdrop.pixelSize))
        XCTAssertEqual(blurred.width, 96)
        XCTAssertEqual(blurred.height, 54)
        let portrait = try XCTUnwrap(HeroBackdrop.blurred(solid(0, 0, 1, width: 360, height: 640)))
        XCTAssertEqual(portrait.height, 96)
        XCTAssertNotNil(HeroBackdrop.blurred(solid(0, 1, 0, width: 40, height: 20)), "A small picture is not enlarged")
    }

    func testWhileTheFrameLoadsTheCoverShowsBlurredNotBlack() throws {
        let size = CGSize(width: 400, height: 300)
        let loading = try pixels(
            HeroPictureLayers(frame: nil, cover: cover(), showsCover: false), size: size,
            at: [CGPoint(x: 200, y: 150), CGPoint(x: 10, y: 10)]
        )
        for pixel in loading {
            XCTAssertGreaterThan(pixel[0], 100, "The cover's colour, quieter: \(pixel)")
            XCTAssertLessThan(pixel[0], 235, "Not the sharp cover yet: \(pixel)")
            XCTAssertLessThan(pixel[1], 30)
        }
        // Nothing known about the video yet: black, as before.
        let nothing = try pixels(
            HeroPictureLayers(frame: nil, cover: nil, showsCover: false), size: size, at: [CGPoint(x: 200, y: 150)]
        )
        XCTAssertLessThan(nothing[0].max() ?? 255, 20)
    }

    func testWithoutAFrameTheCoverStandsAtItsOwnSizeOnItsBlurredCopy() throws {
        // A large window: the 640-point cover stays 640 points, centred above the words.
        let size = CGSize(width: 1600, height: 1000)
        let shown = try pixels(
            HeroPictureLayers(frame: nil, cover: cover(), showsCover: true, bottomInset: 200), size: size,
            at: [CGPoint(x: 800, y: 412), CGPoint(x: 300, y: 412), CGPoint(x: 800, y: 950)]
        )
        XCTAssertGreaterThan(shown[0][0], 240, "The cover itself, sharp: \(shown[0])")
        XCTAssertLessThan(shown[1][0], 235, "Left of the cover is its blurred copy, not the cover stretched: \(shown[1])")
        XCTAssertGreaterThan(shown[1][0], 60, "and not black: \(shown[1])")
        XCTAssertLessThan(shown[2][0], 235, "The room kept for the words is clear of the cover: \(shown[2])")
    }

    func testAPortraitFrameStandsWholeOnABlurredCopyOfItself() throws {
        let image = solid(0, 0, 1, width: 200, height: 400)
        let backdrop = try XCTUnwrap(HeroBackdrop.blurred(image))
        let frame = HeroFrame(
            image: NSImage(cgImage: image, size: .zero), isPortrait: true,
            backdrop: NSImage(cgImage: backdrop, size: .zero)
        )
        let size = CGSize(width: 400, height: 300)
        let shown = try pixels(
            HeroPictureLayers(frame: frame, cover: nil, showsCover: false), size: size,
            at: [CGPoint(x: 200, y: 150), CGPoint(x: 20, y: 150), CGPoint(x: 380, y: 150)]
        )
        XCTAssertGreaterThan(shown[0][2], 240, "The frame, whole and sharp: \(shown[0])")
        for side in shown.dropFirst() {
            XCTAssertGreaterThan(side[2], 60, "No black bars beside it: \(side)")
            XCTAssertLessThan(side[2], 235, "Its blurred copy, quieter than the frame: \(side)")
        }
    }

    func testALandscapeFrameFillsThePicture() throws {
        let frame = HeroFrame(image: NSImage(cgImage: solid(0, 1, 0, width: 640, height: 360), size: .zero), isPortrait: false)
        let shown = try pixels(
            HeroPictureLayers(frame: frame, cover: cover(), showsCover: false), size: CGSize(width: 400, height: 400),
            at: [CGPoint(x: 5, y: 5), CGPoint(x: 395, y: 395)]
        )
        for pixel in shown {
            XCTAssertGreaterThan(pixel[1], 240, "Edge to edge, over the cover's blurred copy: \(pixel)")
        }
    }

    // MARK: Wiring

    func testThePictureNeverStretchesTheGridsCover() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let picture = try String(
            contentsOf: root.appendingPathComponent("Sources/Moongate/Detail/HeroPicture.swift"), encoding: .utf8
        )
        XCTAssertFalse(picture.contains("VideoThumbnail("), "The grid's cell fills its area; the picture's cover does not")
        XCTAssertTrue(picture.contains("HeroPictureLayers("))
        XCTAssertTrue(picture.contains("Task.detached"), "Blurring and decoding stay off the main thread")
    }
}
