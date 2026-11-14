import CoreGraphics
import Foundation
import Testing
@testable import ScannerKit

@Suite("Bildsalat erkennen", .serialized)   // ein Test schaltet die globale Prüfung kurz aus
struct FrameHealthTests {
    /// Ein Bild aus einer Funktion (x, y) → (R, G, B).
    private func image(_ w: Int = 640, _ h: Int = 480, _ color: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CGImage {
        var data = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w { let c = color(x, y); let i = (y * w + x) * 4; data[i] = c.0; data[i + 1] = c.1; data[i + 2] = c.2 } }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: Data(data) as CFData)!,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    /// Reproduzierbares Rauschen (Zahl zu Zahl), unabhängig vom Zufallsgenerator der Laufzeit.
    private func noise(_ x: Int, _ y: Int, _ channel: Int) -> Double {
        var v = UInt64(truncatingIfNeeded: x &* 73856093 ^ y &* 19349663 ^ channel &* 83492791) &+ 0x9E3779B97F4A7C15
        v = (v ^ (v >> 30)) &* 0xBF58476D1CE4E5B9; v = (v ^ (v >> 27)) &* 0x94D049BB133111EB; v ^= v >> 31
        return Double(v % 10_000) / 10_000          // 0 … 1
    }

    private func clamp(_ v: Double) -> UInt8 { UInt8(max(0, min(255, v.rounded()))) }

    @Test func aPageWithTextOnClothIsHealthy() throws {
        // Dunkler Untergrund, Papier, Schriftzeilen (neutral dunkel), leichtes Sensorrauschen.
        let page = image { x, y in
            let onPaper = x > 60 && x < 580 && y > 40 && y < 440
            let ink = onPaper && y % 24 > 9 && y % 24 < 14 && (x / 7 + y / 24) % 3 != 0
            let base: Double = ink ? 40 : (onPaper ? 205 : 12)
            let n = (noise(x, y, 0) - 0.5) * 6
            return (clamp(base + n + 4), clamp(base + n), clamp(base + n - 6))
        }
        let jitter = try #require(FrameHealth.chromaJitter(of: page))
        #expect(jitter < 8, "Ein gutes Bild hat kaum Farbsprünge: \(jitter)")
        #expect(!FrameHealth.isGarbled(page))
    }

    @Test func flatColorsSkinAndSmoothGradientsAreHealthy() {
        let colored = image { x, y in
            if x < 160 { return (230, 40, 90) }                                  // rosa Mauerwerk eines Plans
            if x < 320 { return (205, 150, 125) }                                // Haut
            if x < 480 { return (250, 232, 40) }                                 // gelber Marker
            return (UInt8(x % 256), UInt8(y % 256), UInt8((x + y) % 256))        // glatter Farbverlauf
        }
        #expect(!FrameHealth.isGarbled(colored), "Flächige Farben und Verläufe sind kein Salat: \(FrameHealth.chromaJitter(of: colored) ?? -1)")
    }

    @Test func randomColorNoiseIsGarbled() throws {
        let salad = image { x, y in (clamp(noise(x, y, 0) * 255), clamp(noise(x, y, 1) * 255), clamp(noise(x, y, 2) * 255)) }
        let jitter = try #require(FrameHealth.chromaJitter(of: salad))
        #expect(jitter > 60, "Reines Farbrauschen: \(jitter)")
        #expect(FrameHealth.isGarbled(salad))
    }

    @Test func grainyMagentaAndGreenBandsLikeTheRealThingAreGarbled() {
        // Wie auf dem Bild: große violette und grüne Bänder, darauf kräftiges Korn (Streuung etwa 25 je Kanal).
        let bands = image { x, y in
            let base: (Double, Double, Double) = (y / 60) % 2 == 0 ? (190, 90, 200) : (110, 190, 60)
            func grain(_ c: Int) -> Double { (noise(x, y, c) - 0.5) * 86 }
            return (clamp(base.0 + grain(0)), clamp(base.1 + grain(1)), clamp(base.2 + grain(2)))
        }
        #expect(FrameHealth.isGarbled(bands), "Körnige Bänder: \(FrameHealth.chromaJitter(of: bands) ?? -1)")
    }

    @Test func mildSensorNoiseOnAColorPhotoStaysBelowTheThreshold() {
        let photo = image { x, y in
            let r = 120 + 80 * sin(Double(x) / 40), g = 110 + 70 * cos(Double(y) / 35), b = 100 + 60 * sin(Double(x + y) / 50)
            func grain(_ c: Int) -> Double { (noise(x, y, c) - 0.5) * 10 }                     // ±5: Sensorrauschen
            return (clamp(r + grain(0)), clamp(g + grain(1)), clamp(b + grain(2)))
        }
        #expect(!FrameHealth.isGarbled(photo), "Ein Farbfoto mit etwas Rauschen: \(FrameHealth.chromaJitter(of: photo) ?? -1)")
    }

    @Test func theCheckCanBeSwitchedOffAndSmallOrEmptyInputsAreSafe() {
        let salad = image { x, y in (clamp(noise(x, y, 0) * 255), clamp(noise(x, y, 1) * 255), clamp(noise(x, y, 2) * 255)) }
        FrameHealth.isEnabled = false
        #expect(!FrameHealth.isGarbled(salad), "Ausgeschaltet gilt jedes Bild")
        FrameHealth.isEnabled = true
        #expect(FrameHealth.isGarbled(salad))
        #expect(FrameHealth.chromaJitter(pixels: [], width: 4, height: 4, bytesPerRow: 16) == 0, "Zu wenig Daten: nichts messen")
        #expect(FrameHealth.chromaJitter(pixels: [1, 2, 3, 4], width: 1, height: 1, bytesPerRow: 4) == 0, "Ein Punkt hat keinen Nachbarn")
        #expect(FrameHealth.chromaJitter(of: image(1, 1) { _, _ in (1, 2, 3) }) == nil, "Ein Bild mit einer Spalte lässt sich nicht messen")
    }

    @Test func theThresholdSitsBetweenGoodAndGarbledWithAMargin() {
        #expect(FrameHealth.garbledThreshold > 10 && FrameHealth.garbledThreshold < 40)
        #expect(!FrameHealth.isGarbled(jitter: 6) && FrameHealth.isGarbled(jitter: 40))
    }
}
