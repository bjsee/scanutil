import CoreGraphics
import Foundation

/// Protokolldatei für Ereignisse am Scanner (`~/Library/Logs/Chronik-Scanner/scanner.log`): Sitzungen, Formate der Bilder, verworfene und
/// gestörte Bilder, Pausen, Verluste, Zurücksetzen. Wenn der Scanner Bildsalat liefert oder hängt, steht hier, was davor geschah.
/// Die Datei wird bei 512 KB abgelöst (`scanner.log.1`), es bleiben also höchstens etwa 1 MB.
public enum ScannerLog {
    private static let lock = NSLock()
    static let maximumBytes = 512 * 1024

    /// Standardort; mit `SCANUTIL_LOG_FILE` für Untersuchungen und Tests umlenkbar.
    public static var url: URL {
        if let path = ProcessInfo.processInfo.environment["SCANUTIL_LOG_FILE"] { return URL(fileURLWithPath: path) }
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Chronik-Scanner/scanner.log")
    }

    /// Hängt eine Zeile mit Zeitstempel an. Fehler beim Schreiben bleiben still: Das Protokoll darf nie die Aufnahme stören.
    public static func write(_ text: String, to file: URL? = nil) {
        let target = file ?? url
        lock.withLock {
            let fm = FileManager.default
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? Int, size > maximumBytes {
                let old = target.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: target, to: old)
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            let line = Data("\(formatter.string(from: Date())) \(text)\n".utf8)
            if let handle = try? FileHandle(forWritingTo: target) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: target)
            }
        }
    }

    /// Legt eine Probe eines verworfenen Bildes neben das Protokoll (`proben/gestoert-<Zeit>.png`), damit sich die Erkennung an echten
    /// Fällen prüfen lässt. Es bleiben die letzten fünf.
    public static func saveSample(_ image: CGImage, to file: URL? = nil) {
        guard let png = try? PNGEncoding.data(from: image) else { return }
        let folder = (file ?? url).deletingLastPathComponent().appendingPathComponent("proben")
        lock.withLock {
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            try? png.write(to: folder.appendingPathComponent("gestoert-\(formatter.string(from: Date())).png"))
            let old = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix("gestoert-") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for extra in old.dropLast(5) { try? fm.removeItem(at: extra) }
        }
    }
}
