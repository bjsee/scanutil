import AppKit
import ArchiveKit
import ScannerKit
import ScanutilUI
import SwiftUI

/// Macht aus der Binärdatei ein reguläres Programm mit Tastaturfokus. Ohne das bekommt eine nicht gebündelte
/// App keine Tasteneingaben, sie landen im Terminal, aus dem sie gestartet wurde.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Für die Oberflächentests: im Hintergrund bleiben. Ohne Dock-Symbol, ohne Fokus, das Fenster erscheint hinter der
        // aktiven App. Sonst würde jeder Testlauf dem Nutzer Tastatur und Maus wegnehmen.
        if ProcessInfo.processInfo.environment["SCANUTIL_NO_ACTIVATE"] != nil {
            NSApp.setActivationPolicy(.accessory)
            return
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Schließt vor dem Beenden die Scanner-Sitzung, damit die Schärfe im Gerät wieder auf den Standardwert kommt.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        Task {
            await model.disconnect()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct ScanutilApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel

    init() {
        // Archiv standardmäßig unter Bilder; für Versuche per Umgebungsvariable umlenkbar.
        let path = ProcessInfo.processInfo.environment["SCANUTIL_ARCHIVE"]
            ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("Scanutil-Archiv").path
        let scanner = Self.makeScanner(ProcessInfo.processInfo.environment["SCANUTIL_MOCK"])
        // Die Oberflächentests laufen stumm und lassen die Einstellungen des Nutzers unberührt.
        let silent = ProcessInfo.processInfo.environment["SCANUTIL_NO_SOUND"] != nil
        let reset: @Sendable () -> ScannerResetOutcome
        if let mock = scanner as? MockScanner {
            reset = { mock.setGarbled(false); return .requested }
        } else {
            reset = { ScannerReset.reenumerate() }
        }
        let appModel = AppModel(
            scanner: scanner, store: ArchiveStore(root: URL(fileURLWithPath: path, isDirectory: true)),
            // Das Modell ist von sich aus stumm und speichert nichts: erst die App schaltet Ton und Einstellung ein.
            // Die KI auf dem Mac schlägt Namen vor; die Oberflächentests laufen ohne sie, damit ihr Ergebnis nicht vom Rechner abhängt.
            describer: silent ? NoDescriber() : AppleIntelligenceDescriber(),
            sound: silent ? SilentSound() : BeepSound(), defaults: silent ? nil : .standard,
            // Gelöschte Scans kommen in den Papierkorb und lassen sich zurücklegen. Die Oberflächentests löschen endgültig,
            // sonst landeten ihre Scans im Papierkorb des Entwicklers.
            scanDisposal: ProcessInfo.processInfo.environment["SCANUTIL_NO_TRASH"] != nil ? .permanent : .trash,
            // Beim Mock heilt das Zurücksetzen den vorgetäuschten Bildsalat; sonst wird der echte Scanner am USB neu angemeldet.
            scannerReset: reset
        )
        // Für die Oberflächentests: die Zielordner der Schnellablage, `Bezeichner=Pfad` getrennt durch `|`, oder nur ein Pfad.
        if let list = ProcessInfo.processInfo.environment["SCANUTIL_INBOX_DIRS"] ?? ProcessInfo.processInfo.environment["SCANUTIL_INBOX_DIR"] {
            for entry in list.split(separator: "|") {
                let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2 { appModel.addInboxTarget(path: parts[1], label: parts[0]) } else { appModel.addInboxTarget(path: String(entry)) }
            }
        }
        _model = State(initialValue: appModel)
    }

    /// `SCANUTIL_MOCK`: nicht gesetzt = echter Scanner, `document` = schiefe Textseite, `document-still` = dieselbe Seite mit
    /// stehender Vorschau (die Auto-Auslösung sieht Ruhe), `document-late` = Scanner erscheint erst nach 4 Sekunden, `document-hands` = Seite mit Daumen und Finger im Bild,
    /// `document-garbled` = liefert Bildsalat, bis „Scanner zurücksetzen“ gedrückt wird, `document-unplug` = wird 5 Sekunden nach dem Verbinden abgezogen und kommt 3 Sekunden später wieder, `noise` = Rauschen (Automatik unsicher),
    /// jeder andere Wert = Graustufenverlauf. Für Entwicklung und die Oberflächentests.
    private static func makeScanner(_ mode: String?) -> any ScannerPort {
        switch mode {
        case nil: ET24Scanner()
        case "document": SyntheticPage.scanner(delivering: SyntheticPage.textPage(width: 1600, height: 1600, tiltCounterClockwise: 6, background: 10, raggedEdges: 30))
        case "document-still": SyntheticPage.scanner(delivering: SyntheticPage.textPage(width: 1600, height: 1600, tiltCounterClockwise: 6, background: 10, raggedEdges: 30), stillPreview: true)
        case "document-late": SyntheticPage.scanner(delivering: SyntheticPage.textPage(width: 1600, height: 1600, tiltCounterClockwise: 6, background: 10, raggedEdges: 30), appearsAfter: 4)
        case "document-unplug": SyntheticPage.scanner(delivering: SyntheticPage.textPage(width: 1600, height: 1600, tiltCounterClockwise: 6, background: 10, raggedEdges: 30), scheduledUnplug: (after: 5, returnsAfter: 3))
        case "document-hands": SyntheticPage.scanner(delivering: SyntheticPage.pageWithThumb())
        case "document-garbled": SyntheticPage.scanner(delivering: SyntheticPage.textPage(width: 1600, height: 1600, tiltCounterClockwise: 6, background: 10, raggedEdges: 30), garbled: true)
        case "noise": SyntheticPage.scanner(delivering: SyntheticPage.noise(width: 1200, height: 1200))
        default: MockScanner()
        }
    }

    var body: some Scene {
        WindowGroup("Chronik-Scanner") {
            ContentView(model: model)
                .onAppear { delegate.model = model }
        }
    }
}
