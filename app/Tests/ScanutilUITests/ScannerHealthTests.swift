import ArchiveKit
import Foundation
import ScannerKit
import Testing
@testable import ScanutilUI

/// Bildsalat und Zurücksetzen des Scanners im Modell. Die Tests rufen nie das echte Zurücksetzen auf: Ein angeschlossener Scanner
/// würde sonst mitten im Test neu angemeldet. Sie geben dem Modell eine eigene Aktion.
@MainActor
@Suite("Scanner: Bildsalat und Zurücksetzen")
struct ScannerHealthTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func hit() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    private func makeModel(garbled: Bool, outcome: ScannerResetOutcome = .requested, counter: Counter = Counter()) async -> (AppModel, MockScanner, URL, Counter) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scanutil-health-\(UUID().uuidString)")
        let mock = MockScanner(formats: [ScanFormat(width: 640, height: 480)])
        mock.setGarbled(garbled)
        let model = AppModel(scanner: mock, store: ArchiveStore(root: dir), thumbnailSize: 64, retryInterval: .milliseconds(50),
                             sound: SilentSound(), defaults: nil,
                             scannerReset: { counter.hit(); if outcome == .requested { mock.setGarbled(false) }; return outcome })
        await model.connect()
        return (model, mock, dir, counter)
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }

    @Test func aGarbledPreviewIsReportedAndClearsWhenTheFramesAreGoodAgain() async throws {
        let (model, mock, dir, _) = await makeModel(garbled: true); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(await eventually { model.previewGarbled }, "Die Vorschau meldet Bildsalat")
        #expect(model.log.contains { $0.text.contains("zerstörte Bilder") }, "Einmal im Protokoll")
        mock.setGarbled(false)
        #expect(await eventually { !model.previewGarbled }, "Gute Bilder nehmen die Warnung zurück")
        await model.disconnect()
    }

    @Test func aGarbledCaptureIsNotStoredAndTheScannerStaysUsable() async throws {
        let (model, mock, dir, _) = await makeModel(garbled: true); defer { try? FileManager.default.removeItem(at: dir) }
        await model.scan()
        #expect(model.scans.isEmpty, "Kein zerstörtes Bild im Archiv")
        #expect(try ArchiveStore(root: dir).allRecords().isEmpty)
        #expect(model.status == .ready, "Der Scanner bleibt bedienbar")
        #expect(model.message?.contains("zerstört") == true, "\(String(describing: model.message))")
        #expect(model.previewGarbled)

        mock.setGarbled(false)
        await model.scan()
        #expect(model.scans.count == 1, "Nach der Besserung geht die Aufnahme")
        await model.disconnect()
    }

    @Test func resettingClosesTheSessionRunsTheResetAndReconnectsByItself() async throws {
        let counter = Counter()
        let (model, mock, dir, _) = await makeModel(garbled: true, counter: counter); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(await eventually { model.previewGarbled })
        await model.resetScanner()
        #expect(counter.value == 1, "Das Zurücksetzen lief genau einmal")
        #expect(await eventually { model.status == .ready }, "Die App verbindet sich von selbst wieder: \(model.status)")
        #expect(mock.closedSessions == 1 && mock.openedSessions == 2, "Die alte Sitzung zu, eine neue auf: \(mock.closedSessions)/\(mock.openedSessions)")
        #expect(await eventually { !model.previewGarbled }, "Nach dem Zurücksetzen kommen gute Bilder")
        await model.scan()
        #expect(model.scans.count == 1)
        #expect(!model.isResettingScanner)
        await model.disconnect()
    }

    @Test func aFailedResetSaysSoAndKeepsLookingForTheScanner() async throws {
        for outcome in [ScannerResetOutcome.notFound, .failed(code: -536870203)] {
            let (model, mock, dir, counter) = await makeModel(garbled: true, outcome: outcome); defer { try? FileManager.default.removeItem(at: dir) }
            #expect(await eventually { model.previewGarbled })
            await model.resetScanner()
            #expect(counter.value == 1)
            #expect(model.log.contains { $0.text == outcome.message }, "Das Ergebnis steht im Protokoll: \(outcome.message)")
            // Der Mock bleibt zerstört (das Zurücksetzen half nicht), die Suche verbindet trotzdem wieder.
            #expect(await eventually { model.status == .ready }, "Die Suche läuft weiter und verbindet wieder")
            _ = mock
            await model.disconnect()
        }
    }

    @Test func resettingTwiceAtOnceRunsOnlyOnce() async throws {
        let counter = Counter()
        let (model, _, dir, _) = await makeModel(garbled: true, counter: counter); defer { try? FileManager.default.removeItem(at: dir) }
        async let a: Void = model.resetScanner()
        async let b: Void = model.resetScanner()
        _ = await (a, b)
        #expect(counter.value == 1, "Der zweite Aufruf während des ersten tut nichts")
        await model.disconnect()
    }

    @Test func theFrameCheckSettingIsStoredAndSwitchesTheGlobalCheck() async throws {
        let suite = UserDefaults(suiteName: "scanutil-test-\(UUID().uuidString)")!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scanutil-health-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir); FrameHealth.isEnabled = true }
        let model = AppModel(scanner: MockScanner(), store: ArchiveStore(root: dir), sound: SilentSound(), defaults: suite)
        #expect(model.frameCheckEnabled, "Voreinstellung: an")
        model.frameCheckEnabled = false
        #expect(!FrameHealth.isEnabled, "Ausgeschaltet gilt für die Erkennung im Scanner")
        #expect(suite.object(forKey: AppModel.frameCheckKey) as? Bool == false, "Gespeichert")
        model.frameCheckEnabled = true
        #expect(FrameHealth.isEnabled)
    }
}
