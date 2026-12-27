import ArchiveKit
import CoreGraphics
import ExportKit
import Foundation
import ImageIO
import ImagingKit
import Observation
import ScannerKit

/// Ein gespeicherter Scan mit Ansichten und Korrekturen. Das Original auf der Platte bleibt unverändert.
public struct ScanItem: Identifiable, @unchecked Sendable {
    public let record: ScanRecord
    /// Verkleinerte Ansicht des unveränderten Originals.
    public let thumbnail: CGImage?
    public var corrections: Corrections
    /// Verkleinerte Ansicht mit angewandten Korrekturen.
    public var corrected: CGImage?
    public var warnings: [String]
    /// Was die Analyse über den Scan wusste (Sicherheiten, Hände), für die Bewertung der Seite.
    public var analysis: PageAnalysis?
    public var id: UUID { record.id }

    /// Was die Oberfläche zeigt: mit Korrekturen, wenn es welche gibt.
    public var display: CGImage? { corrected ?? thumbnail }
}

/// Ergebnis der automatischen Analyse für die Oberfläche.
public struct AnalysisResult: @unchecked Sendable {
    public let corrections: Corrections
    public let warnings: [String]
    public let analysis: PageAnalysis?

    public init(corrections: Corrections, warnings: [String], analysis: PageAnalysis? = nil) {
        self.corrections = corrections
        self.warnings = warnings
        self.analysis = analysis
    }
}

/// Ergebnis der automatischen Analyse einer Doppelseite: Korrekturen je Seite.
public struct BookAnalysisResult: @unchecked Sendable {
    public let left: Corrections
    public let right: Corrections
    public let warnings: [String]
    /// Rand, Falz und Hände der Doppelseite: beide Seiten tragen dieselbe Zusammenfassung.
    public let analysis: PageAnalysis?

    public init(left: Corrections, right: Corrections, warnings: [String], analysis: PageAnalysis? = nil) {
        self.left = left
        self.right = right
        self.warnings = warnings
        self.analysis = analysis
    }
}

/// Ein Eintrag im Protokoll der App: was geschah, wann und zu welchem Scan.
public struct LogEntry: Identifiable, Equatable, Sendable {
    public enum Level: String, Sendable { case info, warning, error }

    public let id = UUID()
    public let time: Date
    public let level: Level
    public let text: String
    /// Der Scan, auf den sich der Eintrag bezieht, falls einer.
    public let scanID: UUID?
}

/// Zustand und Abläufe der Oberfläche. Kennt weder SwiftUI noch die Hardware, nur `ScannerPort` und `ArchiveStore`.
@MainActor
@Observable
public final class AppModel {
    public enum Status: Equatable {
        case disconnected
        case connecting
        case ready
        case capturing
        case failed(String)
    }

    public private(set) var status: Status = .disconnected
    /// Die App sucht den Scanner im Hintergrund weiter, weil die Verbindung fehlschlug. Sobald er da ist, verbindet sie sich.
    public private(set) var isSearching = false
    public private(set) var device: DeviceInfo?
    public private(set) var previewImage: CGImage?
    public private(set) var scans: [ScanItem] = []
    public internal(set) var message: String?
    /// Alle Meldungen dieser Sitzung, neueste zuerst. Anders als `message` bleiben sie stehen.
    public private(set) var log: [LogEntry] = []
    /// Warnungen und Fehler seit dem letzten Öffnen des Protokolls.
    public private(set) var unseenIssues = 0
    public private(set) var captureFormat: ScanFormat?
    /// Dauer des letzten Scans vom Tastendruck bis zur archivierten Miniatur, ohne den Neustart der Vorschau.
    public private(set) var lastScanDuration: Duration?

    /// Das Dokument der laufenden Serie, sonst `nil`. Jede Aufnahme der Serie wird als Seite angehängt und sofort gespeichert.
    public private(set) var series: ScanDocument?
    /// Das Dokument, das gerade angesehen wird, wenn keine Serie läuft. Es bestimmt, welche Seiten die Scans der Miniaturleiste haben.
    public internal(set) var openedDocument: ScanDocument?
    /// Das Dokument, dessen Seiten angezeigt und bearbeitet werden: die laufende Serie, sonst das geöffnete Dokument.
    public var shownDocument: ScanDocument? { series ?? openedDocument }
    public var isSeriesActive: Bool { series != nil }
    /// Läuft gerade eine Schnellablage (und keine Serie)?
    public var isInboxActive: Bool { series?.isInbox == true }
    /// Wie lange das Bild ruhig sein muss, bis ausgelöst wird, für den Fortschrittsbalken.
    public var seriesCalmDuration: TimeInterval { trigger.configuration.calmDuration }
    /// Zustand der Auto-Auslösung für die Anzeige (Ruhe-Fortschritt).
    public private(set) var seriesPhase: AutoTrigger.Phase = .waitingForMotion
    /// Ob in der Serie automatisch ausgelöst wird. Aus: nur von Hand, die Seiten kommen trotzdem ins Dokument.
    public var autoTriggerEnabled = true
    /// Ob in einer Serie bei jeder Aufnahme ein kurzer Ton kommt. Die Einstellung bleibt erhalten.
    public var soundEnabled: Bool {
        didSet { defaults?.set(soundEnabled, forKey: Self.soundKey) }
    }
    // MARK: Einstellungen der Schnellablage

    static let inboxDirectoryKey = "inboxDirectory", triggerKeyKey = "triggerKeyCode", aiNamingKey = "aiNamingEnabled", frameCheckKey = "frameCheckEnabled"
    static let inboxTargetsKey = "inboxTargets"
    /// Die Zielordner der Schnellablage, in der Reihenfolge des Nutzers, und welcher gewählt ist. Ohne Ziel lässt sich nichts ablegen.
    public private(set) var inboxTargets = InboxTargets() {
        didSet {
            guard inboxTargets != oldValue, let defaults else { return }
            defaults.set(try? JSONEncoder().encode(inboxTargets), forKey: Self.inboxTargetsKey)
        }
    }

    /// Der Ordner des gewählten Ziels. Das Setzen fügt den Ordner der Liste hinzu (falls er fehlt) und wählt ihn; `nil` entfernt
    /// das gewählte Ziel. Für Aufrufer, die nur einen einzigen Ordner kennen.
    public var inboxDirectory: URL? {
        get { inboxTargets.active?.url }
        set {
            if let newValue { inboxTargets.select(id: inboxTargets.add(path: newValue.path).id) }
            else if let id = inboxTargets.activeID { inboxTargets.remove(id: id) }
        }
    }

    /// Fügt einen Zielordner hinten an und wählt ihn, wenn es der erste ist.
    @discardableResult
    public func addInboxTarget(path: String, label: String = "") -> InboxTarget { inboxTargets.add(path: path, label: label) }
    public func removeInboxTarget(id: UUID) { inboxTargets.remove(id: id) }
    /// Schiebt ein Ziel in der Liste hoch (`up`) oder runter.
    public func moveInboxTarget(id: UUID, up: Bool) { inboxTargets.move(id: id, by: up ? -1 : 1) }
    public func setInboxTargetLabel(_ label: String, id: UUID) { inboxTargets.setLabel(label, for: id) }
    /// Wählt das Ziel, in das neue Aufnahmen gehen.
    public func selectInboxTarget(id: UUID) { inboxTargets.select(id: id) }

    /// Die Taste, die eine Aufnahme auslöst (Fußtaster): ein Tastaturcode, standardmäßig die Leertaste (49).
    public var triggerKeyCode: UInt16 {
        didSet { defaults?.set(Int(triggerKeyCode), forKey: Self.triggerKeyKey) }
    }
    static let calmKey = "autoTriggerCalm"
    /// Wie lange das Bild ruhig sein muss, bevor die Auto-Auslösung aufnimmt, in Sekunden. Die Scanner-Software lässt sich mehr Zeit
    /// als die ersten 0,8 s dieser App: Ein Buch, das noch zur Ruhe kommt, gab verschmierten Text. Einstellbar.
    public var autoTriggerCalm: TimeInterval {
        didSet {
            defaults?.set(autoTriggerCalm, forKey: Self.calmKey)
            trigger.configuration.calmDuration = autoTriggerCalm
        }
    }
    /// Die Grenzen der Einstellung.
    public static let calmRange: ClosedRange<TimeInterval> = 0.6...4.0
    public static let defaultCalm: TimeInterval = 1.6

    /// Ob der Name der Dokumente von der KI auf dem Mac vorgeschlagen wird (sonst nach einer einfachen Regel).
    public var aiNamingEnabled: Bool {
        didSet { defaults?.set(aiNamingEnabled, forKey: Self.aiNamingKey) }
    }
    /// Ob zerstörte Bilder des Scanners (Bildsalat) erkannt, in der Vorschau gemeldet und bei der Aufnahme nicht gespeichert werden.
    /// Abschaltbar, falls die Erkennung bei einer Vorlage fälschlich anschlägt.
    public var frameCheckEnabled: Bool {
        didSet {
            defaults?.set(frameCheckEnabled, forKey: Self.frameCheckKey)
            FrameHealth.isEnabled = frameCheckEnabled
        }
    }
    /// Die PDFs, die die Schnellablage zuletzt abgelegt hat, für „Im Finder zeigen“.
    public internal(set) var filedURLs: [URL] = []
    /// Ob gerade Dateien in die Schnellablage übernommen werden.
    public internal(set) var isImporting = false
    /// Ob gerade Namen vorgeschlagen werden.
    public internal(set) var isSuggestingNames = false

    /// Ob die Serie Doppelseiten aufnimmt: jede Aufnahme ergibt eine linke und eine rechte Seite.
    public private(set) var seriesIsBook = false
    /// Verkleinerte Ansicht jeder Buchseite mit ihren Korrekturen, nach Seiten-ID.
    public private(set) var pagePreviews: [UUID: CGImage] = [:]
    /// Alle gespeicherten Dokumente (Serien) des Archivs, neueste zuerst. Auch eine beendete Serie bleibt hier erhalten
    /// und lässt sich exportieren.
    public internal(set) var savedDocuments: [ScanDocument] = []
    /// Fortschritt des laufenden PDF-Exports (fertige Seiten, alle Seiten), sonst `nil`.
    public internal(set) var exportProgress: (done: Int, total: Int)?
    /// Ort des zuletzt geschriebenen PDFs, für „Im Finder zeigen“.
    public private(set) var lastExportURL: URL?
    public private(set) var lastExportReport: ExportReport?

    public var archiveURL: URL { store.root }
    public var lastScan: ScanItem? { scans.first }

    /// Scans, deren automatische Analyse noch läuft.
    public private(set) var analyzing: Set<UUID> = []
    public var selectedID: UUID?
    public var selectedItem: ScanItem? { scans.first { $0.id == selectedID } }

    private let scanner: any ScannerPort
    let store: ArchiveStore
    let thumbnailSize: Int
    private let analyze: @Sendable (CGImage) -> AnalysisResult
    private let analyzeBook: @Sendable (CGImage) -> BookAnalysisResult
    let recognizer: any TextRecognizer
    let describer: any DescriptionSuggesting
    private var session: (any ScanSession)?
    private var previewTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private let retryInterval: Duration?
    private let sound: any CaptureSound
    let defaults: UserDefaults?
    /// Wie gelöschte Scans entsorgt werden. Das Modell ist von sich aus endgültig und damit für Tests sicher: Erst die App
    /// übergibt den Papierkorb.
    private let scanDisposal: ScanDisposal
    static let soundKey = "captureSoundEnabled"
    /// Aus nach `disconnect()`: ein Versuch, der erst danach scheitert, darf die Suche nicht neu starten.
    private var searchAllowed = true
    /// Der Scanner liefert nach einem Druck auf seine eigene Taste oder den Fußtaster am Gerät keine Bilder mehr (siehe `scannerStuck`).
    public private(set) var scannerStuck = false
    /// Die Vorschau zeigt seit einigen Bildern Bildsalat (zerstörte Daten): Der Scanner braucht einen Neustart (`resetScanner`).
    public private(set) var previewGarbled = false
    /// Der Scanner wird gerade zurückgesetzt (am USB neu angemeldet).
    public private(set) var isResettingScanner = false
    @ObservationIgnored private let scannerReset: @Sendable () -> ScannerResetOutcome
    private var lastLossAt: Date?
    private var healthyTask: Task<Void, Never>?
    /// Seit dem letzten Verlust ist ein Verbindungsversuch gescheitert: Das Gerät war weg (abgezogen), es hängt nicht nur.
    private var failedAttemptSinceLoss = false
    /// Ein zweiter Verlust binnen `window` Sekunden ohne zwischenzeitlich gescheiterten Versuch gilt als „hängt“: ein Gerät,
    /// das nach dem Neuverbinden nur ein Bild liefert und dann schweigt. Nach `shortSession` Sekunden ohne Verlust ist es gesund.
    private let stuckThresholds: (shortSession: TimeInterval, window: TimeInterval)
    /// Beobachtet die laufende Sitzung auf Verlust der Verbindung. `sessionGeneration` trennt alte von neuen Sitzungen.
    private var lossTask: Task<Void, Never>?
    private var sessionGeneration = 0
    /// Die Scans werden nur beim ersten Verbinden vom Archiv geladen: ein Wiederverbinden nach einem Verlust darf
    /// Ansichten, Korrekturen und die Auswahl nicht wegwerfen.
    private var hasLoadedScans = false
    private var trigger = AutoTrigger()
    private var lastSignature: FrameSignature?
    /// Zuletzt berechnete Bilder in voller Auflösung. Ein 24-Megapixel-Bild belegt rund 100 MB: höchstens zwei.
    private var fullResolutionCache: [(key: String, corrections: Corrections, image: CGImage)] = []

    public init(
        scanner: any ScannerPort, store: ArchiveStore, thumbnailSize: Int = 1600,
        analyze: @escaping @Sendable (CGImage) -> AnalysisResult = AppModel.defaultAnalysis,
        analyzeBook: @escaping @Sendable (CGImage) -> BookAnalysisResult = AppModel.defaultBookAnalysis,
        recognizer: any TextRecognizer = VisionTextRecognizer(),
        describer: any DescriptionSuggesting = NoDescriber(),
        retryInterval: Duration? = .seconds(2),
        stuckThresholds: (shortSession: TimeInterval, window: TimeInterval) = (30, 90),
        sound: any CaptureSound = SilentSound(),
        defaults: UserDefaults? = nil,
        scanDisposal: ScanDisposal = .permanent,
        scannerReset: @escaping @Sendable () -> ScannerResetOutcome = { ScannerReset.reenumerate() }
    ) {
        self.scannerReset = scannerReset
        self.scanDisposal = scanDisposal
        self.retryInterval = retryInterval
        self.stuckThresholds = stuckThresholds
        self.sound = sound
        self.defaults = defaults
        // Ohne gespeicherte Einstellung ist der Ton an.
        soundEnabled = defaults?.object(forKey: Self.soundKey) as? Bool ?? true
        self.scanner = scanner
        self.store = store
        self.thumbnailSize = thumbnailSize
        self.analyze = analyze
        self.analyzeBook = analyzeBook
        self.recognizer = recognizer
        self.describer = describer
        triggerKeyCode = UInt16(defaults?.integer(forKey: Self.triggerKeyKey) ?? 0).nonZero ?? 49
        aiNamingEnabled = defaults?.object(forKey: Self.aiNamingKey) as? Bool ?? true
        // Ohne gespeicherte Einstellung gilt die Voreinstellung der Erkennung (an, außer `SCANUTIL_NO_FRAME_CHECK`).
        let storedFrameCheck = defaults?.object(forKey: Self.frameCheckKey) as? Bool
        frameCheckEnabled = storedFrameCheck ?? FrameHealth.isEnabled
        if let storedFrameCheck { FrameHealth.isEnabled = storedFrameCheck }
        let savedCalm = defaults?.object(forKey: Self.calmKey) as? Double
        autoTriggerCalm = min(max(savedCalm ?? Self.defaultCalm, Self.calmRange.lowerBound), Self.calmRange.upperBound)
        trigger.configuration.calmDuration = autoTriggerCalm
        // Die Zielordner: gespeicherte Liste, sonst der einzelne Ordner einer früheren Fassung als erstes Ziel.
        if let data = defaults?.data(forKey: Self.inboxTargetsKey), let saved = try? JSONDecoder().decode(InboxTargets.self, from: data) {
            inboxTargets = saved
        } else if let old = defaults?.string(forKey: Self.inboxDirectoryKey), !old.isEmpty {
            inboxTargets.add(path: old)
        }
    }

    /// Standardanalyse: Dokument erkennen, Winkel messen, sichere Ergebnisse anwenden.
    public static let defaultAnalysis: @Sendable (CGImage) -> AnalysisResult = { image in
        let analysis = ImageAnalyzer.analyze(image)
        return AnalysisResult(corrections: ImageAnalyzer.corrections(from: analysis), warnings: analysis.warnings,
                              analysis: ImageAnalyzer.pageAnalysis(from: analysis))
    }

    /// Standardanalyse einer Doppelseite: Rand, Falz und Schräglage je Seite.
    public static let defaultBookAnalysis: @Sendable (CGImage) -> BookAnalysisResult = { image in
        let analysis = BookAnalyzer.analyze(image)
        let pages = BookAnalyzer.corrections(from: analysis)
        return BookAnalysisResult(left: pages.left, right: pages.right, warnings: analysis.warnings,
                                  analysis: BookAnalyzer.pageAnalysis(from: analysis))
    }

    // MARK: Protokoll

    /// Höchstzahl der Einträge; ältere fallen heraus.
    static let logLimit = 500

    /// Trägt eine Meldung ins Protokoll ein. Warnungen und Fehler stehen zusätzlich als rote Zeile in `message`,
    /// außer sie gehören zu einem Scan und stehen dort schon im Hinweis (`asMessage: false`).
    func post(_ level: LogEntry.Level, _ text: String, scanID: UUID? = nil, asMessage: Bool = true) {
        log.insert(LogEntry(time: Date(), level: level, text: text, scanID: scanID), at: 0)
        if log.count > Self.logLimit { log.removeLast(log.count - Self.logLimit) }
        if level != .info {
            unseenIssues += 1
            if asMessage { message = text }
        }
    }

    /// Das Protokoll wurde angesehen.
    public func markLogSeen() { unseenIssues = 0 }

    public func clearLog() {
        log = []
        unseenIssues = 0
    }

    /// Das Protokoll als Text, ältestes zuerst, zum Kopieren und Weitergeben.
    public var logText: String {
        let format = Date.ISO8601FormatStyle(timeZone: .current)
        return log.reversed().map { entry in
            let level = switch entry.level { case .info: "INFO   "; case .warning: "WARNUNG"; case .error: "FEHLER " }
            return "\(entry.time.formatted(format)) \(level) \(entry.text)"
        }.joined(separator: "\n")
    }

    // MARK: Verbinden

    /// Verbindet den Scanner, öffnet die Sitzung im Aufnahmeformat und lädt vorhandene Scans.
    /// Die Vorschau kommt aus derselben Sitzung wie die Aufnahme.
    public func connect() async {
        searchAllowed = true
        _ = await attemptConnect()
    }

    /// Ein Verbindungsversuch. Scheitert er, sucht die App im Hintergrund weiter (`startSearching`), denn der Scanner
    /// wird oft erst nach dem Start der App eingeschaltet. Gibt zurück, ob die Verbindung steht.
    @discardableResult
    private func attemptConnect() async -> Bool {
        guard status != .connecting, status != .capturing, session == nil else { return session != nil }
        let previous = status
        // Während der Suche bleibt die Anzeige ruhig: kein Wechsel zu „Verbinde …“ im Takt der Versuche.
        if !isSearching { status = .connecting }
        message = nil
        do {
            device = try await scanner.connect()
            let formats = try await scanner.availableFormats()
            guard let format = Self.captureFormat(from: formats) else { throw ScannerError.deviceNotFound }
            captureFormat = format
            await loadArchive()
            let opened = try await scanner.openSession(format: format, settings: .archival)
            // Wurde die Suche inzwischen abgebrochen (disconnect), darf keine Sitzung offen bleiben:
            // sie hielte die Schärfe im Gerät verstellt.
            if Task.isCancelled { await opened.close(); return false }
            session = opened
            startPreview(from: opened)
            watchConnection(of: opened)      // zählt die Sitzungsnummer hoch: erst danach darf der Gesundheitstest sie merken
            scheduleHealthCheck()
            searchTask?.cancel()
            searchTask = nil
            isSearching = false
            status = .ready
            // Ein hängender Scanner verbindet sich im Takt der Versuche kurz: Das steht nicht jedes Mal im Protokoll.
            if !scannerStuck { post(.info, "Verbunden mit \(device?.name ?? "Scanner"), Aufnahme \(format.description).") }
            return true
        } catch {
            // Nach disconnect() ist es vorbei: ein Versuch, der erst jetzt scheitert, ändert weder Status noch Protokoll
            // und startet keine neue Suche.
            guard searchAllowed else { return false }
            // Nach einem Verlust ist „Scanner nicht gefunden“ dieselbe Ursache: die Anzeige bleibt beim Verlust,
            // solange die Suche läuft. Ein anderer Fehler (etwa verweigerter Kamerazugriff) ersetzt sie.
            if previous == .failed(Self.connectionLostText), (error as? ScannerError) == .deviceNotFound {
                failedAttemptSinceLoss = true
                startSearching()
                return false
            }
            scannerStuck = false
            failedAttemptSinceLoss = true
            let text = error.localizedDescription
            // Derselbe Fehler wie beim letzten Versuch steht schon im Protokoll: nicht alle paar Sekunden erneut.
            if previous != .failed(text) { post(.error, text, asMessage: false) }
            status = .failed(text)
            startSearching()
            return false
        }
    }

    /// Versucht es regelmäßig erneut, bis der Scanner da ist oder `disconnect()` aufgerufen wird.
    private func startSearching(slow: Bool = false) {
        guard searchTask == nil, var interval = retryInterval else { return }
        if slow { interval = interval * 5 }          // ein hängendes Gerät nicht im Sekundentakt bedrängen
        isSearching = true
        searchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                if await self.attemptConnect() { return }
            }
        }
    }

    static let garbledText = "Der Scanner liefert zerstörte Bilder (grüne und violette Streifen). Bitte den Scanner zurücksetzen; hilft das nicht, das USB-Kabel abziehen und wieder einstecken."

    /// Meldet den Scanner am USB neu an (wie Abziehen und Einstecken des Kabels): Die Sitzung wird geschlossen, das Gerät neu enumeriert,
    /// danach verbindet sich die App von selbst, sobald es wieder da ist. Für einen Scanner, der Bildsalat liefert oder nach einem
    /// Druck auf die Gerätetaste hängt. Eine laufende Serie und alle Scans bleiben.
    public func resetScanner() async {
        guard !isResettingScanner else { return }
        isResettingScanner = true
        defer { isResettingScanner = false }
        post(.info, "Scanner wird zurückgesetzt …", asMessage: false)
        // Sitzung und Suche beenden, damit nichts am Gerät hängt, wenn es sich neu anmeldet.
        searchTask?.cancel()
        searchTask = nil
        sessionGeneration += 1
        lossTask?.cancel(); lossTask = nil
        previewTask?.cancel(); previewTask = nil
        healthyTask?.cancel()
        let closing = session
        session = nil
        await closing?.close()
        previewImage = nil
        previewGarbled = false
        let reset = scannerReset
        let outcome = await Task.detached { reset() }.value
        ScannerLog.write("Scanner zurückgesetzt: \(outcome)")
        post(outcome == .requested ? .info : .error, outcome.message, asMessage: outcome != .requested)
        scannerStuck = false
        lastLossAt = nil
        failedAttemptSinceLoss = true
        status = .failed(outcome == .requested ? "Der Scanner wird zurückgesetzt und meldet sich gleich wieder." : outcome.message)
        // Nach der Neu-Anmeldung braucht das Gerät einen Moment: Die Suche verbindet, sobald es wieder da ist.
        searchAllowed = true
        startSearching()
    }

    static let connectionLostText = "Die Verbindung zum Scanner ging verloren. Ist er noch angeschlossen und eingeschaltet?"

    static let scannerStuckText = "Der Scanner liefert keine Bilder mehr. Das passiert, wenn am Gerät die Taste oder der Fußtaster gedrückt wurde. "
        + "Bitte „Scanner zurücksetzen“ drücken (das meldet ihn am USB neu an); hilft das nicht, das USB-Kabel abziehen und wieder einstecken. "
        + "Aufnehmen geht mit der Leertaste oder der Schaltfläche in der App."

    /// Nach einer Weile ohne Verlust gilt der Scanner wieder als gesund.
    private func scheduleHealthCheck() {
        healthyTask?.cancel()
        let generation = sessionGeneration, wait = stuckThresholds.shortSession
        healthyTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled, self.sessionGeneration == generation, self.session != nil else { return }
            self.scannerStuck = false
            self.lastLossAt = nil
        }
    }

    /// Wartet darauf, dass die Sitzung den Verlust der Verbindung meldet, und reagiert darauf.
    private func watchConnection(of opened: any ScanSession) {
        lossTask?.cancel()
        sessionGeneration += 1
        let generation = sessionGeneration
        lossTask = Task { [weak self] in
            for await reason in opened.connectionLost {
                guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
                await self.handleConnectionLoss(stalled: reason == .timeout)
                return
            }
        }
    }

    /// Der Scanner wurde abgezogen oder ausgeschaltet: Vorschau und Sitzung wegräumen und von vorn suchen,
    /// bis er wieder da ist. Eine laufende Serie und alle Scans bleiben erhalten. Wiederholbar ohne Wirkung.
    private func handleConnectionLoss(stalled: Bool = false) async {
        guard let lost = session else { return }
        session = nil
        sessionGeneration += 1
        previewTask?.cancel()
        previewTask = nil
        lossTask = nil
        previewImage = nil          // ein eingefrorenes Bild wäre schlimmer als keines
        previewGarbled = false
        healthyTask?.cancel()
        await lost.close()
        let now = Date()
        // Zwei Verluste kurz nacheinander, dazwischen kein gescheiterter Verbindungsversuch: Das Gerät war die ganze Zeit da und
        // liefert trotzdem nichts. Nicht an der Dauer der Sitzung festgemacht, die schwankt, wenn der Rechner ausgelastet ist.
        let repeated = stalled && !failedAttemptSinceLoss && (lastLossAt.map { now.timeIntervalSince($0) < stuckThresholds.window } ?? false)
        lastLossAt = now
        failedAttemptSinceLoss = false
        // Wurde inzwischen beendet (disconnect), ist es vorbei. Sonst wird der Zustand in einem Zug veröffentlicht:
        // erst jetzt ist die alte Sitzung zu, der Status „verloren“ gesetzt und die Suche gestartet.
        guard searchAllowed else { return }
        if repeated {
            // Kurze Sitzung, zweiter Verlust kurz danach: Der Scanner hängt, Neuverbinden hilft nicht. Das sagen, statt immer
            // wieder „Verbindung verloren“ zu melden.
            let first = !scannerStuck
            scannerStuck = true
            status = .failed(Self.scannerStuckText)
            if first { post(.error, Self.scannerStuckText, asMessage: false) }
            startSearching(slow: true)
            return
        }
        status = .failed(Self.connectionLostText)
        post(.error, Self.connectionLostText, asMessage: false)
        startSearching()
    }

    /// Beendet die Sitzung und setzt die Geräteeinstellungen zurück. Vor dem Beenden der App aufrufen.
    public func disconnect() async {
        searchAllowed = false
        sessionGeneration += 1
        lossTask?.cancel()
        lossTask = nil
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        previewTask?.cancel()
        previewTask = nil
        let closing = session
        session = nil
        await closing?.close()
        previewImage = nil
        status = .disconnected
    }

    /// Format: Aufnahme in 5696x4272, falls angeboten, sonst das größte. Nicht blind das größte,
    /// weil die Stufen darüber vom Gerät hochgerechnet und nachgeschärft werden (docs/feasibility.adoc).
    static func captureFormat(from formats: [ScanFormat]) -> ScanFormat? {
        formats.first { $0.width == 5696 && $0.height == 4272 }
            ?? formats.max { $0.width * $0.height < $1.width * $1.height }
    }

    // MARK: Vorschau

    private func startPreview(from session: any ScanSession) {
        previewTask?.cancel()
        previewTask = Task {
            for await frame in session.previewFrames {
                if Task.isCancelled { break }
                self.previewImage = frame.image
                if self.previewGarbled != frame.isGarbled {
                    self.previewGarbled = frame.isGarbled
                    if frame.isGarbled { self.post(.error, Self.garbledText, asMessage: false) }
                }
                // Bildsalat löst keine Auto-Aufnahme aus: Er sähe wie lauter Bewegung aus.
                guard !frame.isGarbled else { continue }
                guard self.isSeriesActive, self.status == .ready else { continue }
                let image = frame.image
                let signature = await Task.detached { FrameSignature(image: image) }.value
                if let signature { await self.processSeriesFrame(signature, at: ProcessInfo.processInfo.systemUptime) }
            }
        }
    }

    // MARK: Scannen

    /// Nimmt das nächste Bild der laufenden Sitzung in voller Auflösung auf und archiviert das Original.
    public func scan() async {
        guard status == .ready, let session else { return }
        if series != nil, let lastSignature { trigger.noteManualCapture(of: lastSignature) }
        status = .capturing
        message = nil
        let started = ContinuousClock.now
        do {
            let capture = try await session.capture()
            // Der Ton kommt, sobald das Bild da ist, nicht erst nach dem Speichern: Ab jetzt darf umgeblättert werden.
            // Bei jeder Aufnahme, auch einer einzelnen per Leertaste außerhalb einer Serie.
            if soundEnabled { sound.play() }
            let record = try store.store(capture)
            let store = self.store, size = thumbnailSize
            let thumb = await Task.detached { store.thumbnail(for: record, maxPixelSize: size) }.value
            let item = ScanItem(record: record, thumbnail: thumb, corrections: .none, corrected: nil, warnings: [])
            scans.insert(item, at: 0)
            selectedID = item.id
            lastScanDuration = ContinuousClock.now - started
            appendToSeries(scanID: record.id)
            // Ging die Verbindung während der Aufnahme verloren, bleibt der Status bei „verloren“.
            if self.session != nil { status = .ready }
            analyzeInBackground(id: item.id)
        } catch {
            // „Gerät nicht gefunden“ mitten in einer Aufnahme heißt: der Scanner ist weg.
            if (error as? ScannerError) == .deviceNotFound {
                await handleConnectionLoss()
                if self.session == nil { return }
            }
            if (error as? ScannerError) == .garbledImage { previewGarbled = true }
            post(.error, error.localizedDescription)
            if self.session != nil { status = .ready }
        }
    }

    // MARK: Serie

    /// Beginnt eine Serie: ein neues, sofort gespeichertes Dokument, dem jede Aufnahme als Seite angehängt wird.
    /// Mit `book` ergibt jede Aufnahme zwei Seiten (links und rechts), geteilt am erkannten Falz.
    /// - Parameter profile: Die Art der Vorlage. Ohne Angabe gilt Buch bei `book`, sonst Dokument; die Schnellablage nimmt Dokument.
    public func startSeries(title: String, book: Bool = false, inbox: Bool = false, profile: ScanProfile? = nil) {
        guard status == .ready, series == nil else { return }
        let chosen: ScanProfile = inbox ? .document : (profile ?? (book ? .book : .document))
        let book = chosen.isBook
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let document = ScanDocument(title: trimmed.isEmpty ? (inbox ? Self.defaultInboxTitle() : Self.defaultSeriesTitle()) : trimmed,
                                    inbox: inbox ? InboxInfo() : nil, profile: chosen)
        do {
            try store.saveDocument(document)
            // Wurde gerade eine andere Serie angesehen, zeigt die Miniaturleiste deren Scans: die neue Serie beginnt leer.
            if openedDocument != nil { scans = []; selectedID = nil }
            openedDocument = nil
            series = document
            updateSavedDocuments(with: document)
            seriesIsBook = book
            pagePreviews = [:]
            trigger = AutoTrigger(); trigger.configuration.calmDuration = autoTriggerCalm
            seriesPhase = trigger.phase
            message = nil
            post(.info, (inbox ? "Schnellablage „" : "Serie „") + document.title + "“ begonnen" + (book ? " (Doppelseiten)." : "."))
        } catch {
            post(.error, "Die Serie konnte nicht begonnen werden: \(error.localizedDescription)")
        }
    }

    /// Beendet die Serie. Das Dokument bleibt gespeichert und geöffnet: Seiten und Regler einer Doppelseite bleiben da.
    public func endSeries() {
        if let series { post(.info, "Serie „\(series.title)“ beendet: \(series.pages.count) Seite(n).") }
        openedDocument = series
        series = nil
        seriesIsBook = false
        seriesPhase = .waitingForMotion
    }

    /// Der Titel einer neuen Schnellablage.
    public static func defaultInboxTitle(now: Date = Date()) -> String {
        "Schnellablage " + now.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    /// Ein Name für eine neue Serie, wenn der Nutzer keinen vergibt: das Datum mit Uhrzeit.
    public static func defaultSeriesTitle(now: Date = Date()) -> String {
        "Serie " + now.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    /// Setzt eine gespeicherte Serie fort: Neue Aufnahmen kommen ans Ende desselben Dokuments, im selben Modus (Einzelseiten oder
    /// Doppelseiten, aus den vorhandenen Seiten abgelesen; `book` gilt nur für ein noch leeres Dokument).
    public func resumeSeries(id: UUID, book: Bool = false) async {
        guard status == .ready, series == nil, let document = savedDocuments.first(where: { $0.id == id }) else { return }
        openedDocument = nil
        series = document          // vor dem Laden, damit die Seiten der Scans bekannt sind
        seriesIsBook = document.pages.isEmpty ? book : document.pages.contains { $0.region != .whole }
        await showScans(of: document)
        trigger = AutoTrigger(); trigger.configuration.calmDuration = autoTriggerCalm
        seriesPhase = trigger.phase
        message = nil
        post(.info, "Serie „\(document.title)“ fortgesetzt (\(document.pages.count) Seite(n)" + (seriesIsBook ? ", Doppelseiten)." : ")."))
    }

    /// Öffnet eine gespeicherte Serie zum Ansehen: Die Miniaturleiste zeigt deren Scans, Seiten und Korrekturen lassen sich bearbeiten.
    /// Nicht möglich, solange eine Serie läuft.
    public func openDocument(id: UUID) async {
        guard series == nil, let document = savedDocuments.first(where: { $0.id == id }) else { return }
        openedDocument = document
        await showScans(of: document)
    }

    /// Schließt die angesehene Serie. Die Miniaturleiste zeigt wieder die letzten Scans des Archivs.
    public func closeDocument() async {
        guard series == nil, openedDocument != nil else { return }
        openedDocument = nil
        pagePreviews = [:]
        await loadExistingScans()
    }

    /// Gibt einer Serie einen Namen. Leere Namen werden abgelehnt. Gibt zurück, ob der Name gilt.
    @discardableResult
    public func renameDocument(id: UUID, to title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { post(.warning, "Der Name einer Serie darf nicht leer sein."); return false }
        var candidates: [ScanDocument?] = [series, openedDocument]
        candidates.append(savedDocuments.first { $0.id == id })
        guard var document = candidates.compactMap({ $0 }).first(where: { $0.id == id }) else { return false }
        guard document.title != trimmed else { return true }
        document.title = trimmed
        document.revision += 1
        commit(document)
        return true
    }

    /// Löscht eine Serie, also ihre Seitenliste. Die Scans (Originale) bleiben im Archiv: Sie sind schreibgeschützt und gehören zu
    /// historischen Vorlagen. Läuft die Serie gerade, endet sie.
    /// - Parameter withScans: Löscht auch die Scans der Serie (in den Papierkorb, wenn die App ihn übergeben hat). Sonst bleiben sie.
    public func deleteDocument(id: UUID, withScans: Bool = false) async {
        undoableDeletion = nil
        guard let document = savedDocuments.first(where: { $0.id == id }) else { return }
        var seen = Set<UUID>()
        let scanIDs = document.pages.flatMap(\.scanIDs).filter { seen.insert($0).inserted }
        do { try store.deleteDocument(id: id) } catch {
            post(.error, "Die Serie konnte nicht gelöscht werden: \(error.localizedDescription)")
            return
        }
        if series?.id == id { series = nil; seriesIsBook = false; seriesPhase = .waitingForMotion }
        savedDocuments.removeAll { $0.id == id }
        for page in document.pages { pagePreviews[page.id] = nil }
        if openedDocument?.id == id {
            openedDocument = nil
            await loadExistingScans()
        }
        if withScans {
            post(.info, "Serie „\(document.title)“ gelöscht (\(document.pages.count) Seite(n)).")
            await removeScans(scanIDs)
        } else {
            post(.info, "Serie „\(document.title)“ gelöscht (\(document.pages.count) Seite(n)). Die Scans bleiben im Archiv.")
            undoableDeletion = document
        }
    }

    /// Die zuletzt gelöschte Serie, solange sich das Löschen noch rückgängig machen lässt: nur wenn die Scans geblieben sind.
    /// (Mit den Scans im Papierkorb geht es dort zurück, die Seitenliste wird nicht wiederhergestellt.)
    public var undoableDeletion: ScanDocument?

    /// Legt die zuletzt gelöschte Serie wieder an, mit allen Seiten und Korrekturen. Gibt zurück, ob es geklappt hat.
    @discardableResult
    public func undoDeleteDocument() -> Bool {
        guard let document = undoableDeletion else { return false }
        undoableDeletion = nil
        do { try store.saveDocument(document) } catch {
            post(.error, "Die Serie konnte nicht wiederhergestellt werden: \(error.localizedDescription)")
            return false
        }
        updateSavedDocuments(with: document)
        post(.info, "Serie „\(document.title)“ wiederhergestellt.")
        return true
    }

    /// Ob gelöschte Scans in den Papierkorb kommen und sich zurücklegen lassen.
    public var scansAreRecoverable: Bool { scanDisposal.isRecoverable }

    /// Die Serien, in denen ein Scan vorkommt. Ein gelöschter Scan verschwindet aus allen.
    public func documents(containing scanID: UUID) -> [ScanDocument] {
        savedDocuments.filter { $0.pages.contains { $0.uses(scan: scanID) } }
    }

    /// Löscht einen Scan: Original, Eintrag und Korrekturen (in den Papierkorb, wenn die App ihn übergeben hat). Er verschwindet
    /// auch aus allen Serien, in denen er vorkam, bei einer Doppelseite mit beiden Seiten.
    public func deleteScan(id: UUID) async {
        await removeScans([id])
    }

    /// Entfernt Scans aus dem Archiv und bereinigt alles, was sie kennt: Serien, Miniaturleiste, Auswahl, Zwischenspeicher.
    private func removeScans(_ ids: [UUID]) async {
        var removed: [UUID] = []
        for id in ids {
            do {
                try store.deleteScan(id: id, disposal: scanDisposal)
                removed.append(id)
            } catch {
                post(.error, "Der Scan konnte nicht gelöscht werden: \(error.localizedDescription)")
            }
        }
        guard !removed.isEmpty else { return }
        let gone = Set(removed)

        // Seiten, die auf die gelöschten Scans verweisen, aus allen Serien nehmen. Die aktuellste Fassung zählt: die laufende
        // Serie oder das angesehene Dokument kann neuer sein als die Liste.
        for listed in savedDocuments where listed.pages.contains(where: { $0.scanIDs.contains { gone.contains($0) } }) {
            var document = [series, openedDocument].compactMap { $0 }.first { $0.id == listed.id } ?? listed
            for page in document.pages where page.scanIDs.contains(where: { gone.contains($0) }) { pagePreviews[page.id] = nil }
            document.pages.removeAll { gone.contains($0.scanID) }
            // Fehlt nur der zweite Scan einer verbundenen Seite, bleibt die Seite mit ihrem ersten Teil.
            for index in document.pages.indices where document.pages[index].joined.map({ gone.contains($0.scanID) }) == true {
                document.pages[index].joined = nil
            }
            document.revision += 1
            commit(document)
        }
        scans.removeAll { gone.contains($0.id) }
        if let selected = selectedID, gone.contains(selected) { selectedID = scans.first?.id }
        analyzing.subtract(gone)
        fullResolutionCache.removeAll { cached in gone.contains { cached.key.hasPrefix($0.uuidString) } }

        let count = removed.count
        let noun = count == 1 ? "Scan" : "Scans"
        post(.info, scanDisposal.isRecoverable
            ? "\(count) \(noun) in den Papierkorb gelegt. Mit „Zurücklegen“ im Papierkorb kommen sie an ihren Platz im Archiv zurück."
            : "\(count) \(noun) gelöscht.")
    }

    /// Lädt die Scans eines Dokuments in die Miniaturleiste, in der Reihenfolge der Seiten, den neuesten zuerst. Fehlende Originale
    /// werden übersprungen.
    private func showScans(of document: ScanDocument) async {
        let store = self.store, size = thumbnailSize
        var seen = Set<UUID>()
        var ids: [UUID] = []
        for page in document.pages { for id in page.scanIDs where seen.insert(id).inserted { ids.append(id) } }
        // Einzelseiten tragen ihre Korrekturen im Dokument, Doppelseiten je Seite.
        var wholePageCorrections: [UUID: Corrections] = [:]
        var wholePageAnalysis: [UUID: PageAnalysis] = [:]
        for page in document.pages where page.region == .whole {
            wholePageCorrections[page.scanID] = page.corrections
            if let analysis = page.analysis { wholePageAnalysis[page.scanID] = analysis }
            if let part = page.joined {
                wholePageCorrections[part.scanID] = part.corrections
                if let analysis = part.analysis { wholePageAnalysis[part.scanID] = analysis }
            }
        }
        let corrections = wholePageCorrections, analyses = wholePageAnalysis
        let items: [ScanItem] = await Task.detached {
            ids.reversed().compactMap { id -> ScanItem? in
                guard let record = try? store.load(id: id) else { return nil }
                let thumb = store.thumbnail(for: record, maxPixelSize: size)
                let c = corrections[id] ?? (try? store.corrections(for: id)) ?? .none
                let corrected = thumb.flatMap { CorrectionRenderer.render($0, corrections: c) }
                return ScanItem(record: record, thumbnail: thumb, corrections: c, corrected: corrected, warnings: [], analysis: analyses[id])
            }
        }.value
        scans = items
        selectedID = items.first?.id
        pagePreviews = [:]
        for item in items where isBookScan(item.id) { refreshPagePreviews(scanID: item.id) }
    }

    /// Meldet der Auto-Auslösung ein Vorschaubild. Löst eine Aufnahme aus, wenn die Seite gewechselt hat und Ruhe herrscht.
    func processSeriesFrame(_ signature: FrameSignature, at time: TimeInterval) async {
        lastSignature = signature
        // In der Schnellablage löst nur der Nutzer aus (Fußtaster, Taste, Schaltfläche).
        guard series != nil, !isInboxActive, autoTriggerEnabled, status == .ready else { return }
        let event = trigger.feed(signature, at: time)
        seriesPhase = trigger.phase
        switch event {
        case .none: break
        case .skippedDuplicate: post(.warning, "Die Seite ist unverändert, es wurde nicht aufgenommen.")
        case .fire: await scan()
        }
    }

    /// Schreibt das Dokument der laufenden Serie als PDF. Läuft im Hintergrund; die Serie kann dabei weitergehen,
    /// exportiert wird der Stand beim Aufruf.
    public func exportSeries(to url: URL, options: ExportOptions = .archive) async {
        guard let document = series else { return }
        await exportDocument(document, to: url, options: options)
    }

    /// Schreibt ein gespeichertes Dokument als PDF, auch eine längst beendete Serie. Die Seiten tragen ihre Korrekturen
    /// aus dem Archiv; die Originale bleiben unberührt.
    public func exportDocument(_ document: ScanDocument, to url: URL, options: ExportOptions = .archive) async {
        guard exportProgress == nil else { return }
        guard !document.pages.isEmpty else { post(.warning, "Das Dokument hat noch keine Seiten."); return }
        exportProgress = (0, document.pages.count)
        message = nil
        let exporter = PDFExporter(store: store, recognizer: recognizer)
        do {
            let report = try await Task.detached { () -> ExportReport in
                try exporter.export(document, to: url, options: options) { done, total in
                    Task { @MainActor in self.exportProgress = (done, total) }
                }
            }.value
            lastExportURL = url
            lastExportReport = report
            // Das PDF ist geschrieben; eine fehlgeschlagene Texterkennung wird gemeldet, verwirft es aber nicht.
            post(.info, "PDF geschrieben: \(report.pageCount) Seite(n)"
                 + (options.ocr ? ", \(report.recognizedLines) Zeilen Text" : "") + " – \(url.path)")
            if !report.ocrFailures.isEmpty {
                let pages = report.ocrFailures.prefix(10).map(String.init).joined(separator: ", ")
                post(.warning, "Die Texterkennung schlug bei \(report.ocrFailures.count) Seite(n) fehl (\(pages)); sie stehen ohne Text im PDF.")
            }
        } catch {
            post(.error, "Der Export ist fehlgeschlagen: \(error.localizedDescription)")
        }
        exportProgress = nil
    }

    /// Lädt Scans und Dokumente des Archivs, einmal. Unabhängig vom Scanner: Auch ohne ihn lässt sich ein gespeichertes
    /// Dokument ansehen und als PDF ausgeben. Die Oberfläche ruft es beim Start vor dem Verbinden auf.
    public func loadArchive() async {
        guard !hasLoadedScans else { return }
        hasLoadedScans = true
        await loadExistingScans()
        await loadSavedDocuments()
    }

    /// Liest die gespeicherten Dokumente aus dem Archiv. Ein unlesbares Dokument wird gemeldet und übersprungen.
    private func loadSavedDocuments() async {
        let store = self.store
        let loaded: [ScanDocument] = await Task.detached { (try? store.allDocuments()) ?? [] }.value
        savedDocuments = loaded.sorted { $0.createdAt > $1.createdAt }
    }

    /// Hält die Liste der gespeicherten Dokumente aktuell, wenn die laufende Serie gespeichert wird.
    func updateSavedDocuments(with document: ScanDocument) {
        savedDocuments.removeAll { $0.id == document.id }
        savedDocuments.insert(document, at: 0)
        savedDocuments.sort { $0.createdAt > $1.createdAt }
    }

    private func appendToSeries(scanID: UUID) {
        guard var document = series else { return }
        if seriesIsBook {
            document.append(DocumentPage(scanID: scanID, region: .left))
            document.append(DocumentPage(scanID: scanID, region: .right))
        } else {
            let page = DocumentPage(scanID: scanID)
            document.append(page)
            // Jede Aufnahme der Schnellablage geht in das Ziel, das gerade gewählt ist; im Editor lässt es sich je Dokument ändern.
            if document.isInbox { document.setTarget(inboxTargets.activeID, of: page.id) }
        }
        commit(document)
    }

    /// Übernimmt die Korrekturen eines Scans in die zugehörige Seite der Serie, denn die Seite trägt sie selbst.
    private func mirrorToSeries(_ item: ScanItem) {
        guard var document = shownDocument else { return }
        var changed = false
        for index in document.pages.indices where document.pages[index].scanID == item.id && document.pages[index].region == .whole {
            if document.pages[index].corrections != item.corrections {
                document.updateCorrections(pageID: document.pages[index].id) { $0 = item.corrections }
                changed = true
            }
            // Die Zusammenfassung der Analyse wandert mit, sobald sie da ist.
            if let analysis = item.analysis, document.pages[index].analysis != analysis {
                document.pages[index].analysis = analysis
                document.revision += 1
                changed = true
            }
        }
        if changed { commit(document) }
    }

    /// Speichert ein Dokument und hält die Anzeige aktuell: die laufende Serie, das geöffnete Dokument und die Liste.
    func commit(_ edited: ScanDocument) {
        var document = edited
        document.touch()
        do {
            try store.saveDocument(document)
            if series?.id == document.id { series = document }
            else if openedDocument?.id == document.id { openedDocument = document }
            updateSavedDocuments(with: document)
        } catch {
            post(.error, "Das Dokument konnte nicht gespeichert werden: \(error.localizedDescription)")
        }
    }

    // MARK: Serie bearbeiten

    @ObservationIgnored private var pagePreviewCache: [String: (key: String, image: CGImage)] = [:]

    /// Die aktuellste Fassung einer Serie: die laufende, die angesehene oder die aus der Liste.
    public func latestDocument(id: UUID) -> ScanDocument? {
        [series, openedDocument].compactMap { $0 }.first { $0.id == id } ?? savedDocuments.first { $0.id == id }
    }

    /// Die Bewertung aller Seiten einer Serie: wo die Automatik unsicher war.
    public func review(of document: ScanDocument) -> DocumentReview { DocumentReview(document) }

    /// Ändert die Korrekturen einer Seite einer beliebigen Serie und speichert sie, auch wenn die Serie gerade nicht angezeigt wird.
    /// Bei einer Einzelseite gelten dieselben Korrekturen für den Scan in der Miniaturleiste.
    public func updatePage(documentID: UUID, pageID: UUID, part: PagePart = .first, _ change: (inout Corrections) -> Void) {
        guard var document = latestDocument(id: documentID), document.page(id: pageID) != nil else { return }
        document.updateCorrections(pageID: pageID, part: part, change)
        guard let page = document.page(id: pageID) else { return }
        commit(document)
        if part == .second {
            // Der zweite Teil einer verbundenen Seite trägt seine Korrekturen in der Seite; die Ansichten der Seite rechnen neu.
            if shownDocument?.id == documentID { for id in page.scanIDs { refreshPagePreviews(scanID: id) } }
            return
        }
        if page.region == .whole {
            try? store.saveCorrections(page.corrections, for: page.scanID)
            if let index = scans.firstIndex(where: { $0.id == page.scanID }) {
                scans[index].corrections = page.corrections
                persistAndRender(index: index)
            }
        }
        if shownDocument?.id == documentID { refreshPagePreviews(scanID: page.scanID) }
    }

    /// Ändert die Korrekturen mehrerer Seiten einer Serie in einem Schritt und speichert einmal. `change` bekommt die Seite (für Bildhälfte
    /// oder ganzes Bild) und ihre Korrekturen; wer nichts zu ändern hat, lässt sie unberührt. Gibt zurück, bei wie vielen Seiten sich
    /// etwas geändert hat. Bei einer Einzelseite gelten dieselben Korrekturen für den Scan in der Miniaturleiste (wie `updatePage`).
    @discardableResult
    public func updatePages(documentID: UUID, pageIDs: [UUID], parts: [PagePart] = [.first, .second],
                            _ change: (DocumentPage, inout Corrections) -> Void) -> Int {
        guard var document = latestDocument(id: documentID) else { return 0 }
        var changed: [DocumentPage] = []
        for id in pageIDs {
            guard let page = document.page(id: id) else { continue }
            if parts.contains(.first) { _ = document.updateCorrections(pageID: id) { change(page, &$0) } }
            // Bei einer verbundenen Seite wirkt es auch auf den zweiten Teil, der als ganze Seite gilt.
            if parts.contains(.second), let part = page.joined {
                let pseudo = DocumentPage(id: page.id, scanID: part.scanID, corrections: part.corrections)
                _ = document.updateCorrections(pageID: id, part: .second) { change(pseudo, &$0) }
            }
            // `updateCorrections` zählt immer; geändert ist, was sich im Inhalt unterscheidet (ohne den Zähler der Korrekturen).
            guard let after = document.page(id: id) else { continue }
            func content(_ c: Corrections) -> Corrections { var c = c; c.revision = 0; return c }
            let firstSame = content(after.corrections) == content(page.corrections)
            let secondSame = content(after.joined?.corrections ?? .none) == content(page.joined?.corrections ?? .none)
            if firstSame && secondSame {
                let index = document.pages.firstIndex { $0.id == id }!
                document.pages[index].corrections = page.corrections
                document.pages[index].joined = page.joined
            } else { changed.append(after) }
        }
        guard !changed.isEmpty else { return 0 }
        commit(document)
        for page in changed where page.region == .whole {
            try? store.saveCorrections(page.corrections, for: page.scanID)
            if let index = scans.firstIndex(where: { $0.id == page.scanID }) {
                scans[index].corrections = page.corrections
                persistAndRender(index: index)
            }
        }
        if shownDocument?.id == documentID { for scanID in Set(changed.flatMap(\.scanIDs)) { refreshPagePreviews(scanID: scanID) } }
        return changed.count
    }

    /// Setzt die Drehung mehrerer Seiten auf denselben Winkel (Grad, im Uhrzeigersinn). Ab dann gilt sie als von Hand gesetzt.
    /// Seiten, die schon so stehen, bleiben unberührt. Gibt zurück, bei wie vielen Seiten sich etwas geändert hat.
    @discardableResult
    public func setRotation(degrees: Double, documentID: UUID, pageIDs: [UUID]) -> Int {
        let angle = AngleInput.clamped(degrees)
        return updatePages(documentID: documentID, pageIDs: pageIDs) { _, c in
            if c.rotation.enabled, c.rotation.source == .manual, abs(c.rotation.degrees - angle) < 1e-9 { return }
            c.setRotation(degrees: angle)
        }
    }

    /// Markiert Seiten als geprüft oder nimmt die Markierung zurück. „Geprüft“ gilt für den jetzigen Zustand der Korrekturen:
    /// Ändert sich danach etwas, gilt die Seite wieder als ungeprüft.
    public func setReviewed(_ reviewed: Bool, documentID: UUID, pageIDs: [UUID]) {
        guard var document = latestDocument(id: documentID) else { return }
        var changed = false
        for index in document.pages.indices where pageIDs.contains(document.pages[index].id) {
            let key: String? = reviewed ? document.pages[index].reviewKey : nil
            if document.pages[index].reviewedKey != key { document.pages[index].reviewedKey = key; changed = true }
        }
        guard changed else { return }
        document.revision += 1
        commit(document)
    }

    /// Der Stand einer Serie vor dem letzten Entfernen von Seiten, damit sich das rückgängig machen lässt.
    public var undoablePageRemoval: ScanDocument?
    /// Was die Zeile mit „Rückgängig“ sagt, etwa „2 Seiten wurden entfernt.“ oder „Zwei Seiten wurden verbunden.“
    public var undoNote: String?

    /// Räumt Namen, Ziele und Dateinamen entfernter Dokumente der Schnellablage aus den Angaben (Rückgängig stellt den ganzen Stand her).
    private static func pruneInbox(_ document: inout ScanDocument) {
        guard var inbox = document.inbox else { return }
        let alive = Set(document.groups.map { $0.id.uuidString })
        inbox.names = inbox.names.filter { alive.contains($0.key) }
        inbox.targets = inbox.targets.filter { alive.contains($0.key) }
        inbox.fileNames = inbox.fileNames.filter { alive.contains($0.key) }
        document.inbox = inbox
    }

    /// Nimmt Seiten aus der Serie. Die Originale bleiben im Archiv; die Seiten lassen sich mit `undoPageRemoval` zurückholen.
    /// Gibt zurück, wie viele Seiten entfernt wurden.
    @discardableResult
    public func removePages(documentID: UUID, pageIDs: [UUID]) -> Int {
        guard var document = latestDocument(id: documentID) else { return 0 }
        let before = document
        var count = 0
        for id in pageIDs where document.removePage(id: id) != nil { count += 1 }
        guard count > 0 else { return 0 }
        Self.pruneInbox(&document)
        undoablePageRemoval = before
        undoNote = count == 1 ? "Eine Seite wurde entfernt." : "\(count) Seiten wurden entfernt."
        commit(document)
        return count
    }

    /// Verschiebt Seiten einer Serie als Block an eine neue Stelle: `position` zählt ab 1 und ist die Nummer, die die erste der
    /// verschobenen Seiten danach trägt (siehe `ScanDocument.movePages`). Die Schnellablage ordnet sich anders (nach Dokumenten) und
    /// bleibt außen vor. „Rückgängig“ stellt die alte Reihenfolge her. Gibt zurück, ob sich etwas geändert hat.
    @discardableResult
    public func movePages(documentID: UUID, pageIDs: [UUID], to position: Int) -> Bool {
        guard var document = latestDocument(id: documentID), !document.isInbox else { return false }
        let before = document
        guard document.movePages(ids: pageIDs, to: position - 1) else { return false }
        let count = Set(pageIDs).intersection(before.pages.map(\.id)).count
        undoablePageRemoval = before
        undoNote = count == 1 ? "Eine Seite wurde verschoben." : "\(count) Seiten wurden verschoben."
        commit(document)
        return true
    }

    /// Fügt zwei Seiten zu einer zusammen (zwei Aufnahmen eines großen Plans): Der Scan der zweiten wird der rechte Teil der ersten.
    /// Die zweite Seite verschwindet aus der Liste; „Rückgängig“ und `unjoinPage` bringen sie zurück. Gibt zurück, ob es ging.
    @discardableResult
    public func joinPages(documentID: UUID, first: UUID, second: UUID) -> Bool {
        guard var document = latestDocument(id: documentID) else { return false }
        let before = document
        guard document.joinPages(first: first, second: second) else { return false }
        pagePreviews[second] = nil
        Self.pruneInbox(&document)
        undoablePageRemoval = before
        undoNote = "Zwei Seiten wurden zu einer verbunden."
        commit(document)
        return true
    }

    /// Trennt eine verbundene Seite: Der zweite Teil wird wieder eine eigene Seite hinter der ersten.
    @discardableResult
    public func unjoinPage(documentID: UUID, pageID: UUID) -> Bool {
        guard var document = latestDocument(id: documentID), document.unjoinPage(id: pageID) else { return false }
        commit(document)
        return true
    }

    /// Vertauscht links und rechts einer verbundenen Seite.
    @discardableResult
    public func swapJoinedParts(documentID: UUID, pageID: UUID) -> Bool {
        guard var document = latestDocument(id: documentID), document.swapJoinedParts(id: pageID) else { return false }
        commit(document)
        return true
    }

    /// Stellt die Naht einer verbundenen Seite ein: Abstand zwischen den Teilen (Anteil der Breite des ersten, negativ überlappt) und
    /// Höhenversatz des zweiten (Anteil der Höhe des ersten). Beides auf ±20 % begrenzt.
    @discardableResult
    public func setSeam(documentID: UUID, pageID: UUID, gap: Double? = nil, shift: Double? = nil) -> Bool {
        guard var document = latestDocument(id: documentID), document.setSeam(pageID: pageID, gap: gap, shift: shift) else { return false }
        commit(document)
        return true
    }

    /// Stellt die Serie wieder her, wie sie vor dem letzten Entfernen von Seiten war.
    @discardableResult
    public func undoPageRemoval() -> Bool {
        guard let document = undoablePageRemoval else { return false }
        undoablePageRemoval = nil
        commit(document)
        return true
    }

    /// Die Aufnahmen der Seiten in der Reihenfolge des Dokuments, jede einmal (bei verbundenen Seiten beide).
    private func scanIDs(documentID: UUID, pageIDs: [UUID]) -> [UUID] {
        let wanted = Set(pageIDs)
        var seen = Set<UUID>()
        return (latestDocument(id: documentID)?.pages ?? []).filter { wanted.contains($0.id) }
            .flatMap(\.scanIDs).filter { seen.insert($0).inserted }
    }

    /// Wie viele Seiten beim Neu-Erkennen dieser Seiten ihre Änderungen von Hand verlieren. Zählt auch die nicht gewählte Hälfte
    /// einer Doppelseite, sie wird mit ausgewertet.
    public func handChanged(documentID: UUID, pageIDs: [UUID]) -> Int {
        let scans = Set(scanIDs(documentID: documentID, pageIDs: pageIDs))
        func changed(_ c: Corrections) -> Bool {
            if c.crop.source == .manual || c.rotation.source == .manual { return true }
            if c.handRemoval.source == .manual && c.handRemoval.hasMask { return true }
            return c.dewarp.source == .manual && c.dewarp.hasField
        }
        let pages = latestDocument(id: documentID)?.pages ?? []
        return pages.filter { page in
            guard !scans.isDisjoint(with: page.scanIDs) else { return false }
            if changed(page.corrections) { return true }
            return page.joined.map { changed($0.corrections) } ?? false
        }.count
    }

    /// Erkennt die Aufnahmen der Seiten nacheinander neu. `progress` meldet vor jeder Aufnahme ihre Nummer und die Anzahl.
    /// Gibt zurück, wie viele Aufnahmen ausgewertet wurden.
    @discardableResult
    public func reanalyzePages(documentID: UUID, pageIDs: [UUID], progress: (Int, Int) -> Void = { _, _ in }) async -> Int {
        let ids = scanIDs(documentID: documentID, pageIDs: pageIDs)
        var done = 0
        for (index, scanID) in ids.enumerated() {
            progress(index + 1, ids.count)
            if await reanalyzeScan(documentID: documentID, scanID: scanID) { done += 1 }
        }
        return done
    }

    /// Erkennt die Aufnahme einer Seite neu und verwirft dabei Änderungen von Hand. Bei einer Doppelseite beide Seiten.
    @discardableResult
    public func reanalyzeScan(documentID: UUID, scanID: UUID) async -> Bool {
        let store = self.store, size = thumbnailSize
        let image: CGImage? = await Task.detached {
            guard let record = try? store.load(id: scanID) else { return nil }
            return store.thumbnail(for: record, maxPixelSize: size)
        }.value
        guard let image else { post(.error, "Die Aufnahme konnte nicht gelesen werden."); return false }
        let isBook = latestDocument(id: documentID)?.pages.contains { $0.scanID == scanID && $0.region != .whole } ?? false
        if isBook {
            await analyzeBookScan(id: scanID, image: image, force: true)
            clearReviewed(documentID: documentID, scanID: scanID)
            return true
        }

        analyzing.insert(scanID)
        let analyze = self.analyze
        let result = await Task.detached { analyze(image) }.value
        analyzing.remove(scanID)
        guard var document = latestDocument(id: documentID) else { return false }
        var turnedPages: [UUID] = []
        for index in document.pages.indices {
            let pageID = document.pages[index].id
            // Die Ausrichtung (Vierteldrehung) kennt die Analyse nicht und bleibt; ist die Seite quer, wird die Schräglage danach neu gemessen.
            if document.pages[index].scanID == scanID && document.pages[index].region == .whole {
                document.pages[index].analysis = result.analysis
                document.pages[index].reviewedKey = nil                       // neu erkannt heißt: wieder ungeprüft
                let adjusted = document.effectiveProfile.adjusted(result.corrections)
                document.updateCorrections(pageID: pageID) { var a = adjusted; a.quarterTurns = $0.quarterTurns; $0 = a }
                if document.pages[index].corrections.quarterTurns != 0 { turnedPages.append(pageID) }
            }
            if document.pages[index].joined?.scanID == scanID {
                document.pages[index].joined?.analysis = result.analysis
                document.pages[index].reviewedKey = nil
                let adjusted = document.effectiveProfile.adjusted(result.corrections)
                document.updateCorrections(pageID: pageID, part: .second) { var a = adjusted; a.quarterTurns = $0.quarterTurns; $0 = a }
                if document.pages[index].joined?.corrections.quarterTurns != 0 { turnedPages.append(pageID) }
            }
        }
        document.revision += 1
        commit(document)
        var forScan = document.effectiveProfile.adjusted(result.corrections)
        forScan.quarterTurns = document.pages.first { $0.scanID == scanID && $0.region == .whole }?.corrections.quarterTurns ?? 0
        try? self.store.saveCorrections(forScan, for: scanID)
        if !turnedPages.isEmpty { await remeasureGeometry(documentID: documentID, pageIDs: turnedPages) }
        if let index = scans.firstIndex(where: { $0.id == scanID }) {
            apply(result.corrections, warnings: result.warnings, analysis: result.analysis, at: index)
        } else {
            for warning in result.warnings { post(.warning, warning, scanID: scanID, asMessage: false) }
        }
        return true
    }

    /// Vorschau einer Seite so, wie sie ins PDF käme (Zuschnitt, Drehung, Handentfernung).
    /// - Parameter maxPixelSize: Die längste Kante der *Seite* (nicht des Scans). Bei einer Doppelseite wird der Scan dafür größer
    ///   gelesen, sonst bekäme die halbe Seite nur die halbe Auflösung und wäre unscharf.
    /// - Parameter fullResolution: Das Original in voller Auflösung, für den Zoom.
    /// Gemerkt wird je Seite, Größe und Korrekturstand. `nil`, wenn das Original fehlt.
    public func pagePreview(documentID: UUID, pageID: UUID, maxPixelSize: Int = 512, fullResolution: Bool = false) async -> CGImage? {
        guard let page = latestDocument(id: documentID)?.page(id: pageID) else { return nil }
        let renderKey = PageGeometry.renderKey(for: page)
        let size = Self.bucket(maxPixelSize)
        let key = "\(pageID.uuidString)/\(fullResolution ? 0 : size)"
        if !fullResolution, let cached = pagePreviewCache[key], cached.key == renderKey { return cached.image }
        let store = self.store
        let image: CGImage? = await Task.detached {
            Self.renderPage(page, store: store, pageSize: size, fullResolution: fullResolution)
        }.value
        if let image, !fullResolution { pagePreviewCache[key] = (renderKey, image) }
        return image
    }

    /// Rechnet eine Seite aus den Originalen im Archiv: die längste Kante der fertigen Seite etwa `size` Punkte, oder das Original in
    /// voller Auflösung. Bei einer verbundenen Seite werden beide Scans mit demselben Anteil ihres Originals gelesen, damit die Teile
    /// im selben Maßstab nebeneinander liegen.
    nonisolated static func renderPage(_ page: DocumentPage, store: ArchiveStore, pageSize size: Int, fullResolution: Bool) -> CGImage? {
        var records: [UUID: ScanRecord] = [:]
        for id in page.scanIDs {
            guard let record = try? store.load(id: id) else { return nil }
            records[id] = record
        }
        let effective = PageGeometry.effectiveCorrections(for: page)
        var fraction: Double?
        if !fullResolution, let part = page.joined, let a = records[page.scanID], let b = records[part.scanID] {
            fraction = joinedFraction(forPage: size, first: (effective, a), second: (part.corrections, b), gap: part.gap, shift: part.shift)
        }
        return PageRenderer.render(page) { id in
            guard let record = records[id] else { return nil }
            if fullResolution { return loadOriginal(store.originalURL(for: record)) }
            if let fraction {
                return store.thumbnail(for: record, maxPixelSize: Int((fraction * Double(max(record.original.width, record.original.height))).rounded(.up)))
            }
            return store.thumbnail(for: record, maxPixelSize: scanSize(forPage: size, corrections: effective, record: record))
        }
    }

    /// Mit welchem Anteil ihrer Originale die beiden Scans einer verbundenen Seite gelesen werden müssen, damit die ganze Seite an der
    /// längsten Kante etwa `page` Punkte hat (höchstens 1: nie größer als die Originale).
    nonisolated static func joinedFraction(forPage page: Int, first: (Corrections, ScanRecord), second: (Corrections, ScanRecord),
                                           gap: Double, shift: Double) -> Double {
        func size(_ corrections: Corrections, _ record: ScanRecord) -> (w: Double, h: Double) {
            var w = Double(record.original.width), h = Double(record.original.height)
            if corrections.enabled, corrections.crop.enabled, let q = corrections.crop.quad {
                let xs = [q.topLeft.x, q.topRight.x, q.bottomRight.x, q.bottomLeft.x], ys = [q.topLeft.y, q.topRight.y, q.bottomRight.y, q.bottomLeft.y]
                w *= (xs.max() ?? 1) - (xs.min() ?? 0); h *= (ys.max() ?? 1) - (ys.min() ?? 0)
            }
            return corrections.quarterTurns % 2 == 1 ? (h, w) : (w, h)
        }
        let a = size(first.0, first.1), b = size(second.0, second.1)
        let width = a.w * (1 + max(0, gap)) + b.w, height = max(a.h, b.h) * (1 + abs(shift))
        return min(1, Double(page) * 1.05 / max(width, height, 1))
    }

    /// Das Original des Scans mit dem Zuschnitt, den die App für diese Seite verwendet (grün; orange, wenn die Automatik unsicher war
    /// oder nur die Bildhälfte gilt) und bei einer Doppelseite dem Rahmen der Nachbarseite (gestrichelt). Außerhalb des Rahmens
    /// ist das Bild abgedunkelt. `nil`, wenn das Original fehlt.
    /// - Parameter maxPixelSize: Die längste Kante des ganzen Scans. `fullResolution` liest stattdessen das ganze Original.
    public func pageOriginalWithCrop(documentID: UUID, pageID: UUID, part: PagePart = .first, maxPixelSize: Int = 2400,
                                     fullResolution: Bool = false) async -> CGImage? {
        guard let document = latestDocument(id: documentID), let page = document.page(id: pageID) else { return nil }
        let effective = part == .second ? page.corrections(of: .second) : PageGeometry.effectiveCorrections(for: page)
        var frames: [CropOverlay.Frame] = []
        if let quad = effective.crop.quad {
            let own = page.corrections(of: part).crop
            let sure = own.enabled && own.quad != nil && (own.source == .manual || (own.confidence ?? 0) >= PageReviewer.defaultThreshold)
            frames.append(.init(quad: quad, style: sure ? .used : .uncertain))
        }
        for other in document.pages where part == .first && other.scanID == page.scanID && other.id != page.id && other.region != .whole {
            if let quad = PageGeometry.effectiveCorrections(for: other).crop.quad { frames.append(.init(quad: quad, style: .neighbour)) }
        }
        let store = self.store, scanID = page.scanID(of: part)
        return await Task.detached {
            guard let record = try? store.load(id: scanID) else { return nil }
            let image = fullResolution ? Self.loadOriginal(store.originalURL(for: record)) : store.thumbnail(for: record, maxPixelSize: maxPixelSize)
            return image.flatMap { CropOverlay.draw(frames, on: $0) }
        }.value
    }

    /// Das Original des Scans ohne Rahmen, zum Ziehen des Zuschnitts. `nil`, wenn es fehlt.
    public func pageOriginal(documentID: UUID, pageID: UUID, part: PagePart = .first, maxPixelSize: Int = 2000) async -> CGImage? {
        guard let page = latestDocument(id: documentID)?.page(id: pageID) else { return nil }
        let store = self.store, scanID = page.scanID(of: part)
        return await Task.detached {
            guard let record = try? store.load(id: scanID) else { return nil }
            return store.thumbnail(for: record, maxPixelSize: maxPixelSize)
        }.value
    }

    /// Breite des Originals in Pixeln, für die Prozentanzeige des Zooms.
    public func scanPixelWidth(documentID: UUID, pageID: UUID, part: PagePart = .first) -> Int? {
        guard let page = latestDocument(id: documentID)?.page(id: pageID) else { return nil }
        return try? store.load(id: page.scanID(of: part)).original.width
    }

    nonisolated private static func loadOriginal(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Ganze Schritte, damit ein Größenregler nicht für jeden Pixel ein neues Bild erzeugt.
    nonisolated static func bucket(_ size: Int) -> Int { max(256, ((size + 255) / 256) * 256) }

    /// Wie groß der ganze Scan gelesen werden muss, damit die Seite darin `page` Pixel an der längsten Kante hat.
    /// Ein Zuschnitt auf die halbe Breite verlangt den doppelten Scan. Nie größer als das Original.
    nonisolated static func scanSize(forPage page: Int, corrections: Corrections, record: ScanRecord) -> Int {
        var share = 1.0
        if corrections.enabled, corrections.crop.enabled, let q = corrections.crop.quad {
            let xs = [q.topLeft.x, q.topRight.x, q.bottomRight.x, q.bottomLeft.x], ys = [q.topLeft.y, q.topRight.y, q.bottomRight.y, q.bottomLeft.y]
            let w = (xs.max() ?? 1) - (xs.min() ?? 0), h = (ys.max() ?? 1) - (ys.min() ?? 0)
            // Die längste Kante der Seite in Pixeln des Scans, bezogen auf dessen längste Kante.
            let sourceLong = Double(max(record.original.width, record.original.height))
            let pageLong = max(w * Double(record.original.width), h * Double(record.original.height))
            share = max(0.05, pageLong / sourceLong)
        }
        let needed = Int((Double(page) / share * 1.05).rounded(.up))
        return min(needed, max(record.original.width, record.original.height))
    }

    /// Schaltet das Aufhellen für alle Seiten einer Serie ein oder aus (für Serien von früher, die es noch nicht kennen).
    /// Seiten, bei denen es schon so steht, bleiben unberührt. Gibt die Zahl der geänderten Seiten zurück.
    @discardableResult
    public func setToneForAllPages(documentID: UUID, _ on: Bool) -> Int {
        guard var document = latestDocument(id: documentID) else { return 0 }
        var changed = 0
        for index in document.pages.indices where document.pages[index].corrections.tone.enabled != on {
            let pageID = document.pages[index].id
            _ = document.updateCorrections(pageID: pageID) { $0.setToneEnabled(on) }
            if let scanIndex = scans.firstIndex(where: { $0.id == document.pages[index].scanID }), document.pages[index].region == .whole {
                scans[scanIndex].corrections.setToneEnabled(on)
                try? store.saveCorrections(scans[scanIndex].corrections, for: scans[scanIndex].id)
            }
            changed += 1
        }
        if changed > 0 { commit(document) }
        return changed
    }

    /// Dreht Seiten um Vierteldrehungen im Uhrzeigersinn (negativ: gegen den Uhrzeigersinn), für quer gescannte Seiten. Bei einer
    /// verbundenen Seite wirkt es auf die genannten Teile (voreingestellt beide). Danach werden Schräglage und Wölbung auf der
    /// aufrechten Seite neu gemessen: Die alten Werte galten für die alte Ausrichtung. Was von Hand eingestellt ist (Drehwinkel,
    /// Wölbung), bleibt. Gibt zurück, bei wie vielen Seiten die Ausrichtung geändert wurde.
    @discardableResult
    public func turnPages(documentID: UUID, pageIDs: [UUID], quarters: Int, parts: [PagePart] = [.first, .second]) async -> Int {
        guard Corrections.normalized(quarters) != 0 else { return 0 }
        let turned = updatePages(documentID: documentID, pageIDs: pageIDs, parts: parts) { _, c in
            c.turn(by: quarters)
            // Die alte Messung gilt nicht mehr; bis die neue da ist, wirkt sie nicht.
            if c.rotation.source == .automatic { c.rotation = RotationCorrection(degrees: 0, enabled: false, source: .automatic, confidence: nil) }
            if c.dewarp.source == .automatic { c.dewarp = .init() }
        }
        if turned > 0 { await remeasureGeometry(documentID: documentID, pageIDs: pageIDs, parts: parts) }
        return turned
    }

    /// Der Rahmen „Historisches Dokument“ für einen Scan: das ganze Papier samt schmalem schwarzem Rand. `nil`, wenn kein Papier zu finden ist.
    /// Hände, die die Handerkennung für diesen Scan gefunden hat, zählen nicht zum Papier.
    nonisolated static func paperQuad(store: ArchiveStore, scanID: UUID, handMask: Data?) -> Quad? {
        guard let record = try? store.load(id: scanID), let image = store.thumbnail(for: record, maxPixelSize: 1600) else { return nil }
        return PaperBounds.detect(in: image, hands: handMask.flatMap { HandMask(pngData: $0) })
    }

    /// „Historisches Dokument“ für Seiten einer Serie: Der Zuschnitt wird das ganze Papier mit einem schmalen schwarzen Rand, auch bei
    /// eingerissenen oder ausgefransten Blättern, bei denen die Dokumenterkennung Papier abschneidet. Gilt als von Hand gesetzt und
    /// ist an. Hälften einer Doppelseite werden übersprungen (dort teilt der Falz). Bei einer verbundenen Seite wirkt es auf beide Teile.
    /// Gibt zurück, bei wie vielen Seiten der Zuschnitt gesetzt wurde und bei wie vielen kein Papier zu finden war.
    @discardableResult
    public func setPaperCrop(documentID: UUID, pageIDs: [UUID], parts: [PagePart] = [.first, .second]) async -> (changed: Int, notFound: Int) {
        guard let document = latestDocument(id: documentID) else { return (0, 0) }
        let store = self.store
        var quads: [String: Quad] = [:]
        var notFound = 0
        for id in pageIDs {
            guard let page = document.page(id: id), page.region == .whole else { continue }
            for part in parts {
                if part == .second && page.joined == nil { continue }
                let scanID = page.scanID(of: part), mask = page.corrections(of: part).handRemoval.mask
                let quad = await Task.detached { Self.paperQuad(store: store, scanID: scanID, handMask: mask) }.value
                if let quad { quads["\(id.uuidString)/\(part.rawValue)"] = quad } else { notFound += 1 }
            }
        }
        var changed = 0
        for part in parts {
            changed += updatePages(documentID: documentID, pageIDs: pageIDs, parts: [part]) { page, c in
                guard let quad = quads["\(page.id.uuidString)/\(part.rawValue)"] else { return }
                c.setCrop(quad)
                if !c.enabled { c.setEnabled(true) }
            }
        }
        // Eine verbundene Seite zählt einmal, auch wenn beide Teile geändert wurden.
        return (min(changed, pageIDs.count), notFound)
    }

    /// „Historisches Dokument“ für einen einzelnen Scan der Aufnahme. Gibt zurück, ob Papier gefunden wurde.
    @discardableResult
    public func setPaperCrop(scanID: UUID) async -> Bool {
        guard let item = scans.first(where: { $0.id == scanID }) else { return false }
        let store = self.store, mask = item.corrections.handRemoval.mask
        guard let quad = await Task.detached(operation: { Self.paperQuad(store: store, scanID: scanID, handMask: mask) }).value else { return false }
        updateCorrections(id: scanID) { c in
            c.setCrop(quad)
            if !c.enabled { c.setEnabled(true) }
        }
        return true
    }

    /// Misst Schräglage und Wölbung eines Scans auf der zugeschnittenen und ausgerichteten Seite, ohne Drehung, Wölbung und Aufhellen.
    nonisolated static func measureGeometry(store: ArchiveStore, scanID: UUID, corrections: Corrections) -> (skew: SkewEstimate?, dewarp: DewarpEstimate?) {
        var c = corrections
        c.rotation.enabled = false; c.tone.enabled = false; c.dewarp.enabled = false
        guard let record = try? store.load(id: scanID),
              let image = store.thumbnail(for: record, maxPixelSize: curvatureMeasuringSize),
              let flat = CorrectionRenderer.render(image, corrections: c) else { return (nil, nil) }
        return (SkewEstimator.estimateAveraged(flat), DewarpEstimator.estimate(flat))
    }

    /// Das Original eines Scans, verkleinert auf höchstens `maxPixelSize` an der längsten Kante, zum Ziehen des Zuschnitts.
    public func scanOriginal(scanID: UUID, maxPixelSize: Int = 2000) async -> CGImage? {
        let store = self.store
        return await Task.detached {
            guard let record = try? store.load(id: scanID) else { return nil }
            return store.thumbnail(for: record, maxPixelSize: maxPixelSize)
        }.value
    }

    /// Dreht einen einzelnen Scan der Aufnahmeansicht um Vierteldrehungen im Uhrzeigersinn (negativ: dagegen), wie `turnPages` für Seiten
    /// einer Serie: Schräglage und Wölbung werden danach neu gemessen, Handeingaben bleiben.
    public func turnScan(id: UUID, quarters: Int) async {
        guard Corrections.normalized(quarters) != 0, scans.contains(where: { $0.id == id }) else { return }
        updateCorrections(id: id) { c in
            c.turn(by: quarters)
            if c.rotation.source == .automatic { c.rotation = RotationCorrection(degrees: 0, enabled: false, source: .automatic, confidence: nil) }
            if c.dewarp.source == .automatic { c.dewarp = .init() }
        }
        guard let corrections = scans.first(where: { $0.id == id })?.corrections else { return }
        let store = self.store
        let result = await Task.detached { Self.measureGeometry(store: store, scanID: id, corrections: corrections) }.value
        updateCorrections(id: id) { c in
            if c.rotation.source == .automatic, let skew = result.skew {
                c.rotation = RotationCorrection(degrees: skew.degrees, enabled: skew.confidence >= Corrections.defaultConfidenceThreshold,
                                                source: .automatic, confidence: skew.confidence)
            }
            if c.dewarp.source == .automatic {
                c.dewarp = result.dewarp.map { DewarpCorrection(enabled: $0.worthApplying, source: .automatic, confidence: $0.reliableShare, field: $0.field) }
                    ?? .notMeasurable
            }
        }
    }

    /// Misst Schräglage und Wölbung der Seiten (und bei verbundenen Seiten der genannten Teile) auf der zugeschnittenen und
    /// ausgerichteten Seite neu und trägt sie ein, wo sie nicht von Hand eingestellt sind.
    func remeasureGeometry(documentID: UUID, pageIDs: [UUID], parts: [PagePart] = [.first, .second]) async {
        guard let document = latestDocument(id: documentID) else { return }
        let store = self.store
        var measured: [String: (skew: SkewEstimate?, dewarp: DewarpEstimate?)] = [:]
        for id in pageIDs {
            guard let page = document.page(id: id) else { continue }
            for part in parts {
                if part == .second && page.joined == nil { continue }
                let corrections = part == .first ? PageGeometry.effectiveCorrections(for: page) : (page.joined?.corrections ?? .none)
                let scanID = page.scanID(of: part)
                let result = await Task.detached { Self.measureGeometry(store: store, scanID: scanID, corrections: corrections) }.value
                measured["\(id.uuidString)/\(part.rawValue)"] = (result.skew, result.dewarp)
            }
        }
        for part in parts {
            updatePages(documentID: documentID, pageIDs: pageIDs, parts: [part]) { page, c in
                guard let m = measured["\(page.id.uuidString)/\(part.rawValue)"] else { return }
                if c.rotation.source == .automatic, let skew = m.skew {
                    c.rotation = RotationCorrection(degrees: skew.degrees, enabled: skew.confidence >= Corrections.defaultConfidenceThreshold,
                                                    source: .automatic, confidence: skew.confidence)
                }
                if c.dewarp.source == .automatic {
                    c.dewarp = m.dewarp.map { DewarpCorrection(enabled: $0.worthApplying, source: .automatic, confidence: $0.reliableShare, field: $0.field) }
                        ?? .notMeasurable
                }
            }
        }
    }

    /// Seiten einer Serie, bei denen „Wölbung ausgleichen: alle Seiten“ etwas tut: Die Wölbung ist noch nicht gemessen, oder sie ist
    /// gemessen, lohnt sich und ist aus.
    public func pagesNeedingCurvature(documentID: UUID) -> Int {
        guard let document = latestDocument(id: documentID), document.effectiveProfile == .book else { return 0 }
        return document.pages.filter { page in
            let d = page.corrections.dewarp
            guard let field = d.field else { return !d.wasMeasured }
            return field.isWorthEqualizing && !d.enabled
        }.count
    }

    /// Misst bei allen Seiten ohne Messung die Wölbung (am vorhandenen Zuschnitt, ohne andere Korrekturen anzufassen) und schaltet
    /// den Ausgleich überall ein, wo er sich lohnt. Gibt die Zahl der Seiten zurück, bei denen sich etwas geändert hat.
    @discardableResult
    public func equalizeCurvatureForAllPages(documentID: UUID) async -> Int {
        guard let start = latestDocument(id: documentID) else { return 0 }
        let store = self.store
        var measured: [UUID: DewarpEstimate?] = [:]
        for page in start.pages where !page.corrections.dewarp.wasMeasured {
            var corrections = PageGeometry.effectiveCorrections(for: page)
            corrections.rotation.enabled = false; corrections.tone.enabled = false; corrections.dewarp.enabled = false
            let scanID = page.scanID, scale = Self.curvatureMeasuringSize
            let estimate: DewarpEstimate? = await Task.detached {
                guard let record = try? store.load(id: scanID),
                      let image = store.thumbnail(for: record, maxPixelSize: scale),
                      let flat = CorrectionRenderer.render(image, corrections: corrections) else { return nil }
                return DewarpEstimator.estimate(flat)
            }.value
            measured[page.id] = .some(estimate)
        }
        guard var document = latestDocument(id: documentID) else { return 0 }
        var changed = 0
        for index in document.pages.indices {
            let pageID = document.pages[index].id
            let current = document.pages[index].corrections.dewarp
            var target = current
            if !current.wasMeasured, let result = measured[pageID] {
                target = result.map { DewarpCorrection(enabled: $0.worthApplying, source: .automatic, confidence: $0.reliableShare, field: $0.field) }
                    ?? .notMeasurable
            }
            if let field = target.field, field.isWorthEqualizing { target.enabled = true }
            guard target != current else { continue }
            _ = document.updateCorrections(pageID: pageID) { $0.dewarp = target; $0.revision += 1 }
            if let scanIndex = scans.firstIndex(where: { $0.id == document.pages[index].scanID }), document.pages[index].region == .whole {
                scans[scanIndex].corrections.dewarp = target
                try? store.saveCorrections(scans[scanIndex].corrections, for: scans[scanIndex].id)
            }
            changed += 1
        }
        if changed > 0 { commit(document) }
        return changed
    }

    /// Längste Kante des Scans, auf dem die Wölbung gemessen wird. Wie bei der Analyse einer Doppelseite.
    nonisolated static let curvatureMeasuringSize = 2400

    /// Das Profil der Serie, zu der ein Scan gehört; ohne Serie gilt Dokument.
    func profile(forScan id: UUID) -> ScanProfile {
        ([series, openedDocument].compactMap { $0 } + savedDocuments).first { $0.pages.contains { $0.uses(scan: id) } }?.effectiveProfile ?? .document
    }

    /// Wechselt das Profil einer Serie. Das Aufhellen aller Seiten folgt dem neuen Profil; was der Nutzer an einer Seite von Hand
    /// eingestellt hat, bleibt. Eine Serie mit Doppelseiten bleibt eine Buchserie (Buch), eine mit Einzelseiten wird nie zum Buch.
    /// Gibt zurück, ob das Profil gilt.
    @discardableResult
    public func setProfile(_ profile: ScanProfile, documentID: UUID) -> Bool {
        guard var document = latestDocument(id: documentID) else { return false }
        let hasSpreads = document.pages.contains { $0.region != .whole }
        guard profile.isBook == hasSpreads || document.pages.isEmpty else {
            post(.warning, hasSpreads ? "Eine Serie mit Doppelseiten bleibt ein Buch." : "Eine Serie mit Einzelseiten lässt sich nicht in ein Buch verwandeln.")
            return false
        }
        document.profile = profile
        for index in document.pages.indices {
            let adjusted = profile.adjusted(document.pages[index].corrections)
            guard adjusted.tone != document.pages[index].corrections.tone else { continue }
            let pageID = document.pages[index].id
            _ = document.updateCorrections(pageID: pageID) { $0.tone = adjusted.tone }
            if document.pages[index].region == .whole, let scanIndex = scans.firstIndex(where: { $0.id == document.pages[index].scanID }) {
                scans[scanIndex].corrections.tone = adjusted.tone
                try? store.saveCorrections(scans[scanIndex].corrections, for: scans[scanIndex].id)
            }
        }
        commit(document)
        return true
    }

    /// Nimmt den Geprüft-Vermerk von den Seiten eines Scans: Nach „Neu erkennen“ kann das Ergebnis zufällig dem alten gleichen,
    /// geprüft ist es deshalb nicht.
    private func clearReviewed(documentID: UUID, scanID: UUID) {
        guard var document = latestDocument(id: documentID) else { return }
        for index in document.pages.indices where document.pages[index].scanID == scanID { document.pages[index].reviewedKey = nil }
        commit(document)
    }

    // MARK: Volle Auflösung

    /// Das Original eines Scans in voller Auflösung mit den aktuellen Korrekturen, für den Zoom. Die Ansichten in der Liste
    /// sind verkleinert und würden beim Hineinzoomen unscharf. Bei einer Buchseite gelten deren Korrekturen und ihr Ausschnitt.
    /// `nil`, wenn das Original nicht lesbar ist.
    public func fullResolutionImage(scanID: UUID, pageID: UUID? = nil) async -> CGImage? {
        let corrections: Corrections
        if let pageID, let page = shownDocument?.page(id: pageID) {
            corrections = PageGeometry.effectiveCorrections(for: page)
        } else if let item = scans.first(where: { $0.id == scanID }) {
            corrections = item.corrections
        } else {
            return nil
        }
        // Eine verbundene Seite besteht aus zwei Scans: ihr Schlüssel enthält auch den zweiten Teil und die Naht.
        let joinedPage = pageID.flatMap { shownDocument?.page(id: $0) }.flatMap { $0.joined != nil ? $0 : nil }
        let key = "\(scanID.uuidString)/\(pageID?.uuidString ?? "-")" + (joinedPage.map { "/" + PageGeometry.renderKey(for: $0) } ?? "")
        if let cached = fullResolutionCache.first(where: { $0.key == key && $0.corrections == corrections }) { return cached.image }

        let store = self.store
        let image: CGImage? = await Task.detached {
            if let joinedPage { return Self.renderPage(joinedPage, store: store, pageSize: 0, fullResolution: true) }
            guard let record = try? store.load(id: scanID),
                  let source = CGImageSourceCreateWithURL(store.originalURL(for: record) as CFURL, nil),
                  let original = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return CorrectionRenderer.render(original, corrections: corrections)
        }.value
        guard let image else { return nil }
        fullResolutionCache.removeAll { $0.key == key }
        fullResolutionCache.append((key, corrections, image))
        if fullResolutionCache.count > 2 { fullResolutionCache.removeFirst(fullResolutionCache.count - 2) }
        return image
    }

    // MARK: Archiv

    private func loadExistingScans() async {
        let store = self.store, size = thumbnailSize
        let items: [ScanItem] = await Task.detached {
            let records = (try? store.allRecords()) ?? []
            return records.suffix(20).reversed().map { record -> ScanItem in
                let thumb = store.thumbnail(for: record, maxPixelSize: size)
                let corrections = (try? store.corrections(for: record.id)) ?? .none
                let corrected = thumb.flatMap { CorrectionRenderer.render($0, corrections: corrections) }
                return ScanItem(record: record, thumbnail: thumb, corrections: corrections, corrected: corrected, warnings: [])
            }
        }.value
        scans = items
        selectedID = items.first?.id
    }

    // MARK: Korrekturen

    /// Analysiert einen Scan automatisch und speichert das Ergebnis, außer jemand hat inzwischen von Hand korrigiert.
    private func analyzeInBackground(id: UUID) {
        guard let image = scans.first(where: { $0.id == id })?.thumbnail else { return }
        if isBookScan(id) { Task { await analyzeBookScan(id: id, image: image) }; return }
        analyzing.insert(id)
        let analyze = self.analyze
        Task {
            let result = await Task.detached { analyze(image) }.value
            analyzing.remove(id)
            guard let index = scans.firstIndex(where: { $0.id == id }) else { return }
            // Hat der Nutzer in der Zwischenzeit etwas geändert, gilt das und nicht die Automatik.
            guard scans[index].corrections.revision == 0 else { return }
            apply(result.corrections, warnings: result.warnings, analysis: result.analysis, at: index)
        }
    }

    /// Verwirft alle Änderungen und analysiert neu.
    public func reanalyze(id: UUID) async {
        guard let index = scans.firstIndex(where: { $0.id == id }), let image = scans[index].thumbnail else { return }
        if isBookScan(id) { await analyzeBookScan(id: id, image: image, force: true); return }
        analyzing.insert(id)
        let analyze = self.analyze
        let result = await Task.detached { analyze(image) }.value
        analyzing.remove(id)
        guard let current = scans.firstIndex(where: { $0.id == id }) else { return }
        apply(result.corrections, warnings: result.warnings, analysis: result.analysis, at: current)
    }

    /// Ob der Scan eine Doppelseite ist, die in zwei Seiten geteilt wird.
    public func isBookScan(_ id: UUID) -> Bool {
        shownDocument?.pages.contains { $0.scanID == id && $0.region != .whole } ?? false
    }

    /// Die Seiten eines Scans in der Reihenfolge des Dokuments.
    public func pages(of scanID: UUID) -> [DocumentPage] {
        shownDocument?.pages.filter { $0.uses(scan: scanID) } ?? []
    }

    /// `force` verwirft auch manuelle Änderungen, sonst gelten sie vor der Automatik.
    private func analyzeBookScan(id: UUID, image: CGImage, force: Bool = false) async {
        analyzing.insert(id)
        let analyzeBook = self.analyzeBook
        let result = await Task.detached { analyzeBook(image) }.value
        analyzing.remove(id)
        // Das Dokument, zu dem der Scan gehört: meist das gezeigte, aber auch ein anderes, wenn der Nutzer inzwischen weitergeblättert hat.
        let candidates = [series, openedDocument].compactMap { $0 } + savedDocuments
        guard var document = candidates.first(where: { $0.pages.contains { $0.scanID == id } }) else { return }
        for index in document.pages.indices where document.pages[index].scanID == id {
            let page = document.pages[index]
            // Was die Analyse wusste, wird immer abgelegt. Die Korrekturen nur, wenn der Nutzer die Seite nicht angefasst hat.
            document.pages[index].analysis = result.analysis
            guard force || page.corrections.revision == 0 else { continue }
            document.updateCorrections(pageID: page.id) { $0 = page.region == .left ? result.left : result.right }
        }
        document.revision += 1
        commit(document)
        if let index = scans.firstIndex(where: { $0.id == id }) { scans[index].warnings = result.warnings }
        for warning in result.warnings { post(.warning, warning, scanID: id, asMessage: false) }
        refreshPagePreviews(scanID: id)
    }

    /// Ändert die Korrekturen einer Buchseite, speichert das Dokument und rendert die Seitenansicht neu.
    public func updatePageCorrections(pageID: UUID, _ change: (inout Corrections) -> Void) {
        guard var document = shownDocument, let page = document.page(id: pageID) else { return }
        document.updateCorrections(pageID: pageID, change)
        commit(document)
        refreshPagePreviews(scanID: page.scanID)
    }

    public func setPageRotation(pageID: UUID, degrees: Double) { updatePageCorrections(pageID: pageID) { $0.setRotation(degrees: degrees) } }
    public func setPageCropEnabled(pageID: UUID, _ on: Bool) { updatePageCorrections(pageID: pageID) { $0.setCropEnabled(on) } }
    public func setPageHandRemovalEnabled(pageID: UUID, _ on: Bool) { updatePageCorrections(pageID: pageID) { $0.setHandRemovalEnabled(on) } }
    public func setPageToneEnabled(pageID: UUID, _ on: Bool) { updatePageCorrections(pageID: pageID) { $0.setToneEnabled(on) } }

    /// Rendert die Ansicht der Seiten eines Scans neu: dieselben Korrekturen wie im PDF, nur kleiner.
    private func refreshPagePreviews(scanID: UUID) {
        guard scans.contains(where: { $0.id == scanID && $0.thumbnail != nil }) else { return }
        let pages = self.pages(of: scanID)
        // Die Miniaturen aller Scans, die diese Seiten brauchen (bei verbundenen Seiten zwei, im selben Maßstab).
        var thumbnails: [UUID: CGImage] = [:]
        for page in pages { for id in page.scanIDs { if let image = scans.first(where: { $0.id == id })?.thumbnail { thumbnails[id] = image } } }
        let images = thumbnails
        Task {
            let rendered: [(UUID, CGImage?)] = await Task.detached {
                pages.map { page in (page.id, PageRenderer.render(page) { images[$0] }) }
            }.value
            for (id, preview) in rendered {
                // Nur übernehmen, wenn die Seite noch dieselben Korrekturen hat wie beim Rendern.
                guard let current = shownDocument?.page(id: id), let old = pages.first(where: { $0.id == id }),
                      PageGeometry.renderKey(for: old) == PageGeometry.renderKey(for: current) else { continue }
                pagePreviews[id] = preview
            }
        }
    }

    private func apply(_ corrections: Corrections, warnings: [String], analysis: PageAnalysis?, at index: Int) {
        scans[index].corrections = profile(forScan: scans[index].id).adjusted(corrections)
        scans[index].warnings = warnings
        scans[index].analysis = analysis
        for warning in warnings { post(.warning, warning, scanID: scans[index].id, asMessage: false) }
        persistAndRender(index: index)
    }

    /// Ändert die Korrekturen eines Scans, speichert sie und rendert die Ansicht neu.
    public func updateCorrections(id: UUID, _ change: (inout Corrections) -> Void) {
        guard let index = scans.firstIndex(where: { $0.id == id }) else { return }
        change(&scans[index].corrections)
        persistAndRender(index: index)
    }

    public func setRotation(id: UUID, degrees: Double) { updateCorrections(id: id) { $0.setRotation(degrees: degrees) } }
    public func setRotationEnabled(id: UUID, _ on: Bool) { updateCorrections(id: id) { $0.setRotationEnabled(on) } }
    public func setCropEnabled(id: UUID, _ on: Bool) { updateCorrections(id: id) { $0.setCropEnabled(on) } }
    public func setHandRemovalEnabled(id: UUID, _ on: Bool) { updateCorrections(id: id) { $0.setHandRemovalEnabled(on) } }
    public func setToneEnabled(id: UUID, _ on: Bool) { updateCorrections(id: id) { $0.setToneEnabled(on) } }
    public func setCorrectionsEnabled(id: UUID, _ on: Bool) { updateCorrections(id: id) { $0.setEnabled(on) } }

    private func persistAndRender(index: Int) {
        let item = scans[index]
        do {
            try store.saveCorrections(item.corrections, for: item.id)
        } catch {
            post(.error, "Die Korrekturen konnten nicht gespeichert werden: \(error.localizedDescription)")
        }
        mirrorToSeries(item)
        guard let image = item.thumbnail else { return }
        let corrections = item.corrections, id = item.id
        Task {
            let rendered = await Task.detached { CorrectionRenderer.render(image, corrections: corrections) }.value
            // Nur übernehmen, wenn inzwischen nicht schon neuere Korrekturen vorliegen.
            guard let current = scans.firstIndex(where: { $0.id == id }), scans[current].corrections == corrections else { return }
            scans[current].corrected = rendered
        }
    }
}
