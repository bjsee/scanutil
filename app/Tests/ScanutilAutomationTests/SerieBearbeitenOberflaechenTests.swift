import ApplicationServices
import Foundation
import Testing

/// „Serie bearbeiten“ an der echten App: Fenster öffnen, Unsicheres finden, filtern, als geprüft abhaken.
/// Läuft nur mit `SCANUTIL_UI_TESTS=1`, im Hintergrund wie die anderen Oberflächentests.
@Suite("Oberfläche: Serie bearbeiten", .serialized, .enabled(if: ProcessInfo.processInfo.environment["SCANUTIL_UI_TESTS"] != nil))
struct SerieBearbeitenOberflaechenTests {
    /// Rauschen: Die Automatik ist bei jeder Aufnahme unsicher, so gibt es etwas zu prüfen.
    private func recordedSeries(scans: Int, mode: String = "noise") throws -> UISession {
        let s = try UISession.launch(mode: mode)
        #expect(s.app.wait { s.app.string("status-text")?.hasPrefix("Bereit") == true }, "App wurde nicht bereit")
        #expect(s.app.press("series-start-button"))
        #expect(s.app.wait { s.app.element("series-page-count") != nil })
        for n in 1...scans {
            #expect(s.app.wait { s.app.isEnabled("scan-button") == true })
            #expect(s.app.press("scan-button"))
            #expect(s.app.wait { s.originals.count == n }, "Original \(n) fehlt")
        }
        // Die Analyse schreibt ihre Zusammenfassung an die Seiten: darauf warten, sonst gälte die Seite noch als „nicht ausgewertet“.
        #expect(s.app.wait(timeout: 30) { s.pages.count == scans && s.pages.allSatisfy { $0["analysis"] != nil } }, "Analyse fehlt")
        #expect(s.app.press("series-end-button"))
        #expect(s.app.wait { s.app.element("series-start-button") != nil })
        return s
    }

    private func openEditor(_ s: UISession) {
        #expect(s.app.press("series-list-button"))
        #expect(s.app.wait { s.app.element("series-list-view") != nil })
        #expect(s.app.wait { s.app.element("series-edit-button") != nil })
        #expect(s.app.press("series-edit-button"))
        #expect(s.app.wait(timeout: 15) { s.app.element("editor-grid") != nil }, "Die Seite „Serie bearbeiten“ öffnet sich nicht")
    }

    @Test func theEditorShowsEveryPageAndMarksTheUnsureOnes() throws {
        let s = try recordedSeries(scans: 2); defer { s.close() }
        #expect(s.app.windows.count == 1)
        openEditor(s)
        #expect(s.app.windows.count == 1, "Der Editor ist eine Seite im Fenster, kein zweites Fenster")
        #expect(s.app.wait { s.app.element("editor-page-1") != nil && s.app.element("editor-page-2") != nil }, "Nicht alle Seiten im Raster")
        for n in 1...2 {
            let state = s.app.string("editor-page-\(n)")
            #expect(state == "prüfen" || state == "problem", "Seite \(n) zeigt \(state ?? "nichts")")
        }
        #expect(s.app.element("editor-filter-uncertain") != nil)
        #expect(s.app.string("editor-filter-uncertain") == "2", "Zahl am Filter: \(s.app.string("editor-filter-uncertain") ?? "keine")")
    }

    @Test func reviewingAPageSavesItAndTakesItOutOfTheUncertainFilter() throws {
        let s = try recordedSeries(scans: 2); defer { s.close() }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-page-1") != nil })
        #expect(s.app.press("editor-page-1"))
        #expect(s.app.wait { s.app.element("editor-reviewed") != nil })
        #expect(s.app.press("editor-reviewed"))
        #expect(s.app.wait(timeout: 10) { s.pages.first?["reviewedKey"] != nil }, "Geprüft steht nicht im Dokument")
        #expect(s.app.wait { s.app.string("editor-page-1") == "geprüft" }, "Seite zeigt \(s.app.string("editor-page-1") ?? "nichts")")
        #expect(s.app.wait { s.app.string("editor-filter-uncertain") == "1" })

        #expect(s.app.press("editor-filter-uncertain"))
        #expect(s.app.wait { s.app.element("editor-page-1") == nil && s.app.element("editor-page-2") != nil }, "Der Filter blendet die geprüfte Seite nicht aus")
        #expect(s.app.press("editor-filter-all"))
        #expect(s.app.wait { s.app.element("editor-page-1") != nil })
    }

    @Test func aPageMovesOneStepAndToATypedPositionAndIsSaved() throws {
        let s = try recordedSeries(scans: 3); defer { s.close() }
        func order() -> [String] { s.pages.compactMap { $0["id"] as? String } }
        let start = order()
        #expect(start.count == 3)
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-page-3") != nil })
        #expect(s.app.press("editor-page-1"))
        #expect(s.app.wait { s.app.element("editor-move-later") != nil })
        #expect(s.app.isEnabled("editor-move-earlier") == false, "Die erste Seite kann nicht weiter nach vorn")

        // Eine Stelle nach hinten.
        #expect(s.app.press("editor-move-later"))
        #expect(s.app.wait(timeout: 10) { order() == [start[1], start[0], start[2]] }, "Reihenfolge: \(order())")
        #expect(s.app.wait { s.app.element("editor-undo-note") != nil }, "Rückgängig fehlt")

        // Auf Position 3 tippen.
        #expect(s.app.type("3", into: "editor-move-position"))
        #expect(s.app.press("editor-move-to"))
        #expect(s.app.wait(timeout: 10) { order() == [start[1], start[2], start[0]] }, "Reihenfolge: \(order())")

        // Rückgängig bringt die vorige Reihenfolge zurück.
        #expect(s.app.press("editor-undo-remove"))
        #expect(s.app.wait(timeout: 10) { order() == [start[1], start[0], start[2]] }, "Reihenfolge: \(order())")
    }

    @Test func markedPagesGetPaperBrighteningTogetherAndTheOthersStayAsTheyAre() throws {
        let s = try recordedSeries(scans: 3); defer { s.close() }
        func toneEnabled(_ page: Int) -> Bool? {
            let pages = s.pages
            guard pages.indices.contains(page) else { return nil }
            return ((pages[page]["corrections"] as? [String: Any])?["tone"] as? [String: Any])?["enabled"] as? Bool
        }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-page-3") != nil })
        #expect(s.app.element("editor-mark-strip") == nil, "Ohne Markierung gibt es die Leiste nicht")

        // Seite 1 und 3 markieren.
        #expect(s.app.press("editor-mark-1"))
        #expect(s.app.press("editor-mark-3"))
        #expect(s.app.wait { s.app.string("editor-mark-count")?.hasPrefix("2") == true }, "Anzeige: \(s.app.string("editor-mark-count") ?? "keine")")
        #expect(s.app.string("editor-mark-1") == "markiert" && s.app.string("editor-mark-2") == "nicht markiert")

        // Aus für beide markierten Seiten; Seite 2 bleibt, wie sie war.
        let before2 = toneEnabled(1)
        #expect(s.app.press("editor-batch-tone-off"))
        #expect(s.app.wait(timeout: 10) { toneEnabled(0) == false && toneEnabled(2) == false }, "Aus ist nicht gespeichert: \(String(describing: toneEnabled(0))), \(String(describing: toneEnabled(2)))")
        #expect(toneEnabled(1) == before2, "Die nicht markierte Seite bleibt unberührt")
        #expect(s.app.wait { s.app.string("editor-batch-note")?.contains("Papier aufhellen") == true })

        // An für beide.
        #expect(s.app.press("editor-batch-tone-on"))
        #expect(s.app.wait(timeout: 10) { toneEnabled(0) == true && toneEnabled(2) == true }, "An ist nicht gespeichert")
        #expect(toneEnabled(1) == before2)

        // Drehung: alle markierten auf 0°, dann auf einen eingetippten Winkel. Seite 2 bleibt.
        let rotation2 = s.rotation(ofPage: 1)?.degrees
        #expect(s.app.press("editor-batch-rotation-zero"))
        #expect(s.app.wait(timeout: 10) {
            s.rotation(ofPage: 0).map { abs($0.degrees) < 0.001 && $0.source == "manual" } == true
                && s.rotation(ofPage: 2).map { abs($0.degrees) < 0.001 && $0.source == "manual" } == true
        }, "0° ist nicht gespeichert")
        #expect(s.rotation(ofPage: 1)?.degrees == rotation2, "Die nicht markierte Seite behält ihren Winkel")
        // Das Feld enthält nach „0°“ die „0“, getippt wird angehängt: aus „0“ und „,5“ wird „0,5“.
        #expect(s.app.type(",5", into: "editor-batch-rotation-field"))
        #expect(s.app.press("editor-batch-rotation-set"))
        #expect(s.app.wait(timeout: 10) {
            s.rotation(ofPage: 0).map { abs($0.degrees - 0.5) < 0.001 } == true && s.rotation(ofPage: 2).map { abs($0.degrees - 0.5) < 0.001 } == true
        }, "Der eingetippte Winkel ist nicht gespeichert")
        #expect(s.app.wait { s.app.string("editor-batch-note")?.contains("+0,50") == true },
                "Rückmeldung: \(s.app.string("editor-batch-note") ?? "keine")")

        // Die Markierung lässt sich aufheben; „Alle markieren“ markiert alle sichtbaren Seiten.
        #expect(s.app.press("editor-mark-none"))
        #expect(s.app.wait { s.app.element("editor-mark-strip") == nil }, "Die Leiste sollte verschwinden")
        #expect(s.app.press("editor-mark-all"))
        #expect(s.app.wait { s.app.string("editor-mark-count")?.hasPrefix("3") == true })
    }

    @Test func pagesCanBeTurnedByNinetyDegreesSingleAndMarked() throws {
        let s = try recordedSeries(scans: 2); defer { s.close() }
        func turns(_ page: Int) -> Int? {
            let pages = s.pages
            guard pages.indices.contains(page) else { return nil }
            return (pages[page]["corrections"] as? [String: Any])?["quarterTurns"] as? Int
        }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-page-2") != nil })
        // Einzelne Seite: Seite 1 links drehen.
        #expect(s.app.press("editor-page-1"))
        #expect(s.app.wait { s.app.element("editor-turn-left") != nil })
        #expect(s.app.press("editor-turn-left"))
        #expect(s.app.wait(timeout: 20) { turns(0) == 3 }, "Links drehen ist nicht gespeichert: \(String(describing: turns(0)))")
        #expect(turns(1) == 0, "Die andere Seite bleibt")
        #expect(s.app.wait { s.app.string("editor-turn-state") != nil }, "Die Seite zeigt ihre Ausrichtung")

        // Markierte Seiten: beide rechts drehen. Seite 1 geht von 3 auf 0, Seite 2 von 0 auf 1.
        #expect(s.app.press("editor-mark-all"))
        #expect(s.app.wait { s.app.element("editor-batch-turn-right") != nil })
        #expect(s.app.press("editor-batch-turn-right"))
        #expect(s.app.wait(timeout: 30) { turns(0) == 0 && turns(1) == 1 }, "Seiten: \(String(describing: turns(0))), \(String(describing: turns(1)))")
        #expect(s.app.wait { s.app.string("editor-batch-note")?.contains("nach rechts") == true })
    }

    @Test func twoMarkedPagesCanBeJoinedIntoOnePageWithSeamPartsSwapAndSplit() throws {
        let s = try recordedSeries(scans: 2); defer { s.close() }
        func joined() -> [String: Any]? { s.pages.first?["joined"] as? [String: Any] }
        func part2Turns() -> Int? { (joined()?["corrections"] as? [String: Any])?["quarterTurns"] as? Int }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-page-2") != nil })
        #expect(s.app.element("editor-batch-join") == nil)

        #expect(s.app.press("editor-mark-1")); #expect(s.app.press("editor-mark-2"))
        #expect(s.app.wait { s.app.element("editor-batch-join") != nil }, "Mit genau zwei markierten Seiten gibt es „Zu einer Seite verbinden“")
        #expect(s.app.press("editor-batch-join"))
        #expect(s.app.wait(timeout: 15) { s.pages.count == 1 && joined() != nil }, "Aus zwei Seiten sollte eine werden: \(s.pages.count)")
        #expect(s.app.wait { s.app.element("editor-page-2") == nil }, "Die zweite Seite ist aus dem Raster")
        #expect(s.app.wait { s.app.element("editor-joined-controls") != nil }, "Die Steuerung der Naht erscheint")
        #expect(s.app.wait { s.app.string("editor-undo-note") == "Zwei Seiten wurden zu einer verbunden." })

        // Zweiten Teil wählen und links drehen: wirkt nur auf ihn.
        #expect(s.app.press("editor-part-second"))
        #expect(s.app.press("editor-turn-left"))
        #expect(s.app.wait(timeout: 20) { part2Turns() == 3 }, "Der zweite Teil ist nicht gedreht: \(String(describing: part2Turns()))")
        #expect((s.pages.first?["corrections"] as? [String: Any])?["quarterTurns"] as? Int == 0, "Der erste Teil bleibt aufrecht")

        // Naht: Abstand vergrößern, Höhe verschieben.
        #expect(s.app.press("editor-seam-gap-plus"))
        #expect(s.app.wait(timeout: 10) { (joined()?["gap"] as? Double).map { abs($0 - 0.005) < 1e-9 } == true }, "Abstand: \(String(describing: joined()?["gap"]))")
        #expect(s.app.press("editor-seam-shift-down"))
        #expect(s.app.wait(timeout: 10) { (joined()?["shift"] as? Double).map { abs($0 - 0.0025) < 1e-9 } == true })

        // Tauschen: Der zweite Scan ist danach der erste.
        let secondScan = joined()?["scanID"] as? String
        #expect(s.app.press("editor-join-swap"))
        #expect(s.app.wait(timeout: 10) { s.pages.first?["scanID"] as? String == secondScan }, "Nach dem Tauschen ist der andere Scan der erste")

        // Trennen: wieder zwei Seiten.
        #expect(s.app.press("editor-join-split"))
        #expect(s.app.wait(timeout: 10) { s.pages.count == 2 && s.pages.first?["joined"] == nil }, "Seiten: \(s.pages.count)")
        #expect(s.app.wait { s.app.element("editor-page-2") != nil })
    }

    @Test func aCropThatIsSwitchedOffShowsAHintWithAButtonToTurnItOn() throws {
        let s = try recordedSeries(scans: 1); defer { s.close() }
        func crop() -> [String: Any]? { (s.pages.first?["corrections"] as? [String: Any])?["crop"] as? [String: Any] }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-page-1") != nil })
        #expect(s.app.press("editor-page-1"))
        #expect(s.app.wait { s.app.element("editor-crop-half") != nil })
        #expect(s.app.press("editor-crop-half"))                                   // „Ganzes Bild“: von Hand und an
        #expect(s.app.wait(timeout: 10) { crop()?["enabled"] as? Bool == true && crop()?["source"] as? String == "manual" })
        #expect(s.app.element("editor-crop-off-hint") == nil, "Solange der Zuschnitt wirkt, gibt es keinen Hinweis")

        #expect(s.app.press("editor-crop"))                                        // „Zuschnitt anwenden“ ausschalten
        #expect(s.app.wait(timeout: 10) { crop()?["enabled"] as? Bool == false })
        #expect(s.app.wait { s.app.element("editor-crop-off-hint") != nil }, "Ein Rahmen, der nicht wirkt, wird gemeldet")
        #expect(s.app.wait { s.app.string("editor-page-1") == "prüfen" || s.app.string("editor-page-1") == "problem" })

        #expect(s.app.press("editor-crop-enable"))
        #expect(s.app.wait(timeout: 10) { crop()?["enabled"] as? Bool == true })
        #expect(s.app.wait { s.app.element("editor-crop-off-hint") == nil }, "Der Hinweis verschwindet")
    }

    @Test func theHistoricDocumentButtonSetsTheCropToThePaperOfOnePageAndOfMarkedPages() throws {
        let s = try recordedSeries(scans: 2, mode: "document"); defer { s.close() }
        func crop(_ page: Int) -> [String: Any]? {
            let pages = s.pages
            guard pages.indices.contains(page) else { return nil }
            return (pages[page]["corrections"] as? [String: Any])?["crop"] as? [String: Any]
        }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-page-2") != nil })
        #expect(s.app.press("editor-page-1"))
        #expect(s.app.wait { s.app.element("editor-crop-historic") != nil }, "Kein Knopf „Historisches Dokument“ im Zuschnitt")
        #expect(s.app.press("editor-crop-historic"))
        #expect(s.app.wait(timeout: 20) { crop(0)?["source"] as? String == "manual" && crop(0)?["enabled"] as? Bool == true }, "Seite 1: \(String(describing: crop(0)))")
        #expect(crop(1)?["source"] as? String != "manual", "Die andere Seite bleibt")

        // Für markierte Seiten: Seite 2 mit der Leiste.
        #expect(s.app.press("editor-mark-2"))
        #expect(s.app.wait { s.app.element("editor-batch-crop-historic") != nil })
        #expect(s.app.press("editor-batch-crop-historic"))
        #expect(s.app.wait(timeout: 20) { crop(1)?["source"] as? String == "manual" && crop(1)?["enabled"] as? Bool == true }, "Seite 2: \(String(describing: crop(1)))")
        #expect(s.app.wait { s.app.string("editor-batch-note")?.contains("Historisches Dokument") == true })
    }

    @Test func changingTheRotationInTheEditorIsSavedAsManualAndReopensThePage() throws {
        let s = try recordedSeries(scans: 1); defer { s.close() }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-reviewed") != nil || s.app.element("editor-page-1") != nil })
        #expect(s.app.press("editor-page-1"))
        #expect(s.app.wait { s.app.element("editor-rotation") != nil })
        #expect(s.app.press("editor-reviewed"))
        #expect(s.app.wait(timeout: 10) { s.pages.first?["reviewedKey"] != nil })
        #expect(s.app.adjust("editor-rotation", to: 4) != nil)
        #expect(s.app.wait(timeout: 10) { s.rotation(ofPage: 0).map { abs($0.degrees - 4) < 0.1 && $0.source == "manual" } ?? false }, "Winkel nicht gespeichert")
        #expect(s.app.wait { s.app.string("editor-page-1") != "geprüft" }, "Nach der Änderung muss die Seite wieder offen sein")
    }

    @Test func theSelectedPageShowsTheOriginalWithItsCropAndCanSwitchToTheResult() throws {
        let s = try recordedSeries(scans: 1); defer { s.close() }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-page-1") != nil })
        #expect(s.app.press("editor-page-1"))
        #expect(s.app.wait(timeout: 15) { s.app.element("editor-preview") != nil }, "Keine große Ansicht der gewählten Seite")
        #expect(s.app.wait(timeout: 15) { s.app.element("editor-preview-zoom-in") != nil }, "Die große Ansicht lässt sich nicht zoomen")
        #expect(s.app.element("editor-preview-mode") != nil)
        #expect(s.app.element("editor-card-size") != nil, "Der Größenregler fehlt")
    }

    @Test func cropAndRotationHaveVisibleControlsThatChangeThePage() throws {
        let s = try recordedSeries(scans: 1); defer { s.close() }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-page-1") != nil })
        #expect(s.app.press("editor-page-1"))
        #expect(s.app.wait { s.app.element("editor-crop-edit") != nil && s.app.element("editor-rotation-plus") != nil }, "Werkzeuge fehlen")

        // Drehung in Schritten von 0,1°.
        #expect(s.app.press("editor-rotation-zero"))
        #expect(s.app.wait(timeout: 10) { s.rotation(ofPage: 0).map { $0.degrees == 0 && $0.source == "manual" } ?? false })
        #expect(s.app.press("editor-rotation-plus"))
        #expect(s.app.press("editor-rotation-plus"))
        #expect(s.app.wait(timeout: 10) { s.rotation(ofPage: 0).map { abs($0.degrees - 0.2) < 0.01 } ?? false }, "Schritte: \(String(describing: s.rotation(ofPage: 0)))")

        // „Rahmen ziehen“ zeigt den Rahmen mit vier Ecken.
        #expect(s.app.press("editor-crop-edit"))
        #expect(s.app.wait(timeout: 15) { s.app.element("editor-crop-editor") != nil }, "Kein Rahmen zum Ziehen")
        for corner in ["topLeft", "topRight", "bottomRight", "bottomLeft"] {
            #expect(s.app.wait { s.app.element("editor-crop-handle-\(corner)") != nil }, "Ecke \(corner) fehlt")
        }
        // „Ganzes Bild“ setzt den Zuschnitt von Hand.
        #expect(s.app.press("editor-crop-half"))
        #expect(s.app.wait(timeout: 10) {
            ((s.pages.first?["corrections"] as? [String: Any])?["crop"] as? [String: Any])?["source"] as? String == "manual"
        }, "Zuschnitt nicht als manuell gespeichert")
    }

    @Test func theSidebarListsTheSeriesAndSwitchesBetweenThem() throws {
        let s = try recordedSeries(scans: 1); defer { s.close() }
        // Eine zweite Serie, damit es etwas zu wechseln gibt.
        #expect(s.app.press("series-start-button"))
        #expect(s.app.wait { s.app.element("start-series-sheet") != nil })
        #expect(s.app.type("Zweite", into: "series-name-field"))
        #expect(s.app.press("series-sheet-confirm"))
        #expect(s.app.wait { s.app.element("series-page-count") != nil })
        #expect(s.app.press("series-end-button"))
        #expect(s.app.wait { s.app.elements("nav-series-item").count == 2 }, "Serien in der Seitenleiste: \(s.app.elements("nav-series-item").count)")
        let labels = s.app.labels("nav-series-item")
        #expect(labels.count == 2)

        // Ein Klick öffnet die Serie zum Bearbeiten, ein zweiter wechselt.
        let items = s.app.elements("nav-series-item")
        for item in items {
            #expect(AXUIElementPerformAction(item, kAXPressAction as CFString) == .success)
            #expect(s.app.wait { s.app.element("editor-grid") != nil || s.app.element("editor-empty") != nil })
        }
        #expect(s.app.wait { s.app.element("editor-title") != nil })

        // Ein- und Ausklappen.
        #expect(s.app.press("nav-series-toggle"))
        #expect(s.app.wait { s.app.elements("nav-series-item").isEmpty }, "Die Liste klappt nicht zu")
        #expect(s.app.press("nav-series-toggle"))
        #expect(s.app.wait { s.app.elements("nav-series-item").count == 2 })
    }

    @Test func aSeriesIsRenamedInTheEditorAndTheNameAndDateShowUpInTheSidebar() throws {
        let s = try recordedSeries(scans: 1); defer { s.close() }
        openEditor(s)
        #expect(s.app.wait { s.app.element("editor-rename") != nil })
        #expect(s.app.press("editor-rename"))
        #expect(s.app.wait { s.app.element("editor-title-field") != nil })
        #expect(s.app.type(" Chronik", into: "editor-title-field"))
        #expect(s.app.press("editor-title-ok"))
        #expect(s.app.wait(timeout: 10) { s.documentTitles.contains { $0.hasSuffix("Chronik") } }, "Titel auf der Platte: \(s.documentTitles)")
        // Der Name steht in der Beschreibung des Eintrags, der Zeitpunkt im Wert.
        func names() -> [String] { s.app.elements("nav-series-item").map { AppDriver.string($0, kAXDescriptionAttribute) ?? AppDriver.string($0, kAXTitleAttribute) ?? "" } }
        #expect(s.app.wait { names().contains { $0.hasSuffix("Chronik") } }, "Seitenleiste: \(names())")
        #expect(s.app.labels("nav-series-item").contains { $0.hasPrefix("zuletzt bearbeitet") }, "Zeitpunkt fehlt: \(s.app.labels("nav-series-item"))")
        #expect(s.app.string("editor-summary")?.contains("zuletzt bearbeitet") == true, "Datum fehlt: \(s.app.string("editor-summary") ?? "-")")
        #expect(s.document?["modifiedAt"] != nil, "Die letzte Bearbeitung steht nicht im Dokument")
    }
}
