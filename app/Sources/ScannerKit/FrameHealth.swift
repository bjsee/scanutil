import CoreGraphics
import Foundation

/// Erkennt „Bildsalat“: Bilder, die der Scanner liefert, wenn er hängt oder nach einem Druck auf die Gerätetaste: grüne und violette
/// Streifen mit starkem Farbrauschen, in derselben Form wie gute Bilder (die Formwache sieht sie deshalb nicht).
///
/// Gemessen wird der *Farbsprung zwischen Nachbarpunkten*: Bei Papier, Schrift, Zeichnungen, Haut und flächigen Farben ändert sich die
/// Farbe (R−G und B−G) von einem Punkt zum nächsten kaum; bei zerstörten Daten springt sie wild. Mittlerer Betrag der Änderung, 0 bis 255.
public enum FrameHealth {
    /// Ab diesem mittleren Farbsprung gilt ein Bild als zerstört. Ein gutes Bild liegt bei 0 bis 6, Rauschen mit Streuung 25 bei etwa 40.
    /// Die Schwelle ist an künstlichen Bildern gewählt und an echtem Bildsalat noch nicht geeicht; darum landen verworfene Bilder
    /// als Probe neben dem Protokoll (siehe `ScannerLog`).
    public static let garbledThreshold = 25.0
    /// So viele Prüfungen in Folge müssen schlecht sein, bevor die Vorschau warnt.
    public static let warnAfter = 8
    /// Größe des mittleren Ausschnitts, der geprüft wird (in Bildpunkten des Bildes, ohne Verkleinern).
    static let cropWidth = 512, cropHeight = 384

    private static let lock = NSLock()
    nonisolated(unsafe) private static var enabled: Bool = ProcessInfo.processInfo.environment["SCANUTIL_NO_FRAME_CHECK"] == nil

    /// Ob gestörte Bilder erkannt werden. Abschaltbar, falls die Erkennung bei einer Vorlage (etwa farbige Druckraster) fälschlich anschlägt.
    public static var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }

    /// Mittlerer Farbsprung zwischen waagerechten Nachbarpunkten.
    /// - Parameters:
    ///   - rgba: Bildpunkte als R, G, B, (A oder nichts), zeilenweise, je `bytesPerPixel` Bytes.
    public static func chromaJitter(pixels: [UInt8], width: Int, height: Int, bytesPerRow: Int, bytesPerPixel: Int = 4) -> Double {
        guard width > 1, height > 0, pixels.count >= (height - 1) * bytesPerRow + width * bytesPerPixel else { return 0 }
        var total = 0, pairs = 0
        for y in 0..<height {
            var i = y * bytesPerRow
            var previousRG = Int(pixels[i]) - Int(pixels[i + 1]), previousBG = Int(pixels[i + 2]) - Int(pixels[i + 1])
            for _ in 1..<width {
                i += bytesPerPixel
                let rg = Int(pixels[i]) - Int(pixels[i + 1]), bg = Int(pixels[i + 2]) - Int(pixels[i + 1])
                total += abs(rg - previousRG) + abs(bg - previousBG)
                previousRG = rg; previousBG = bg
                pairs += 1
            }
        }
        return Double(total) / Double(2 * max(pairs, 1))
    }

    /// Mittlerer Farbsprung im mittleren Ausschnitt eines Bildes (in Originalauflösung, höchstens 512 × 384).
    public static func chromaJitter(of image: CGImage) -> Double? {
        let w = min(cropWidth, image.width), h = min(cropHeight, image.height)
        guard w > 1, h > 0,
              let crop = image.cropping(to: CGRect(x: (image.width - w) / 2, y: (image.height - h) / 2, width: w, height: h)) else { return nil }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? chromaJitter(pixels: data, width: w, height: h, bytesPerRow: w * 4) : nil
    }

    public static func isGarbled(jitter: Double) -> Bool { jitter >= garbledThreshold }

    /// Ob das Bild zerstört ist. `false`, wenn die Erkennung ausgeschaltet ist oder sich nichts messen lässt.
    public static func isGarbled(_ image: CGImage) -> Bool {
        guard isEnabled, let jitter = chromaJitter(of: image) else { return false }
        return isGarbled(jitter: jitter)
    }
}
