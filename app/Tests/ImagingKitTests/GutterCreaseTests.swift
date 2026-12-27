import CoreGraphics
import Testing
@testable import ImagingKit

@Suite("Falz eines gehefteten Hefts")
struct GutterCreaseTests {
    /// Flach liegendes Heft: kein breiter Schatten, nur eine feine Linie im Falz. Daneben liegen dunkle Fotoflächen,
    /// die in vielen Höhen viel tiefere „Täler“ bilden als der Falz selbst.
    private func booklet(creaseX: Double, slope: Double) throws -> CGImage {
        let width = 1000, height = 700
        var pixels = [UInt8](repeating: 232, count: width * height)
        let photos = [(x: 390, y: 40, h: 150), (x: 560, y: 200, h: 160), (x: 420, y: 380, h: 120), (x: 580, y: 520, h: 130)]
        for p in photos {
            for y in p.y..<(p.y + p.h) { for x in p.x..<(p.x + 34) { pixels[y * width + x] = 90 } }
        }
        for y in 0..<height {
            let xg = Int(((creaseX + slope * (Double(y) / Double(height) - 0.5)) * Double(width)).rounded())
            for x in (xg - 1)...(xg + 1) { pixels[y * width + x] = x == xg ? 205 : 218 }
        }
        let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        return try #require(context.makeImage())
    }

    @Test func aFaintContinuousCreaseBeatsDarkPictures() throws {
        let gutter = try #require(GutterDetector.detect(in: booklet(creaseX: 0.5, slope: 0)))
        #expect(abs(gutter.x(atY: 0.5) - 0.5) < 0.005, "Falz bei \(gutter.x(atY: 0.5))")
        #expect(abs(gutter.slope) < 0.01, "Neigung \(gutter.slope)")
        #expect(gutter.confidence > 0.8, "Sicherheit \(gutter.confidence)")
    }

    @Test func aSlightlyTiltedCreaseIsFollowed() throws {
        let gutter = try #require(GutterDetector.detect(in: booklet(creaseX: 0.49, slope: 0.02)))
        #expect(abs(gutter.x(atY: 0.5) - 0.49) < 0.005, "Falz bei \(gutter.x(atY: 0.5))")
        #expect(abs(gutter.slope - 0.02) < 0.008, "Neigung \(gutter.slope)")
    }

    @Test func aWeakOrTiltedFindGivesWayToTheMiddle() {
        func check(_ found: Gutter) -> Gutter { GutterDetector.plausible(found, expectedSlope: 0, center: 0.5, middle: 0.5) }
        let middle = Gutter(xTop: 0.5, xBottom: 0.5, confidence: 0)
        #expect(check(Gutter(xTop: 0.54, xBottom: 0.54, confidence: 0.4)) == middle, "schwach und daneben")
        #expect(check(Gutter(xTop: 0.45, xBottom: 0.55, confidence: 1)) == middle, "quer zu den Außenkanten")
        let offCenter = Gutter(xTop: 0.46, xBottom: 0.46, confidence: 0.9)
        #expect(check(offCenter) == offCenter, "deutlicher Falz abseits der Mitte bleibt")
        let weakCentered = Gutter(xTop: 0.505, xBottom: 0.505, confidence: 0.3)
        #expect(check(weakCentered) == weakCentered)
    }
}
