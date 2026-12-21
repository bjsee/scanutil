import ArchiveKit
import Foundation
import ScannerKit
import Testing
@testable import ScanutilUI

@MainActor
@Suite("Seiten in der Serie verschieben")
struct PageMovingTests {
    private func makeModel() async -> (AppModel, URL) {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("scanutil-move-\(UUID().uuidString)")
        let model = AppModel(scanner: MockScanner(previewsEnabled: false), store: ArchiveStore(root: archive), thumbnailSize: 128,
                             sound: SilentSound(), defaults: nil)
        await model.connect()
        return (model, archive)
    }

    @Test func aRescannedLastPageMovesToItsPlaceIsSavedAndCanBeUndone() async throws {
        let (model, dir) = await makeModel(); defer { try? FileManager.default.removeItem(at: dir) }
        model.startSeries(title: "Test")
        for _ in 0..<5 { await model.scan() }
        let doc = try #require(model.series)
        let ids = doc.pages.map(\.id)
        // Die letzte Seite (der Neuscan) kommt an Position 2.
        #expect(model.movePages(documentID: doc.id, pageIDs: [ids[4]], to: 2))
        let after = try #require(model.latestDocument(id: doc.id))
        #expect(after.pages.map(\.id) == [ids[0], ids[4], ids[1], ids[2], ids[3]])
        #expect(model.undoNote == "Eine Seite wurde verschoben.")
        let saved = try ArchiveStore(root: dir).loadDocument(id: doc.id)
        #expect(saved.pages.map(\.id) == after.pages.map(\.id), "gespeichert, nicht nur im Speicher")
        #expect(model.undoPageRemoval())
        #expect(model.latestDocument(id: doc.id)?.pages.map(\.id) == ids)
        await model.disconnect()
    }

    @Test func movingSeveralPagesSaysSoAndNothingChangesWhenThePlaceIsTheSame() async throws {
        let (model, dir) = await makeModel(); defer { try? FileManager.default.removeItem(at: dir) }
        model.startSeries(title: "Test")
        for _ in 0..<4 { await model.scan() }
        let doc = try #require(model.series)
        let ids = doc.pages.map(\.id)
        #expect(model.movePages(documentID: doc.id, pageIDs: [ids[2], ids[3]], to: 1))
        #expect(model.undoNote == "2 Seiten wurden verschoben.")
        #expect(model.latestDocument(id: doc.id)?.pages.map(\.id) == [ids[2], ids[3], ids[0], ids[1]])
        model.undoablePageRemoval = nil
        #expect(!model.movePages(documentID: doc.id, pageIDs: [ids[2]], to: 1), "Schon an dieser Stelle")
        #expect(!model.movePages(documentID: doc.id, pageIDs: [UUID()], to: 1), "Unbekannte Seite")
        #expect(model.undoablePageRemoval == nil, "Ohne Änderung nichts zum Rückgängigmachen")
        await model.disconnect()
    }

    @Test func theInboxKeepsItsOrder() async throws {
        let (model, dir) = await makeModel(); defer { try? FileManager.default.removeItem(at: dir) }
        model.startInbox()
        await model.scan(); await model.scan()
        let doc = try #require(model.series)
        let ids = doc.pages.map(\.id)
        #expect(!model.movePages(documentID: doc.id, pageIDs: [ids[1]], to: 1))
        #expect(model.latestDocument(id: doc.id)?.pages.map(\.id) == ids)
        await model.disconnect()
    }

    @Test func markedPagesMoveTogetherWhenTheDraggedOneIsAmongThem() {
        let editor = SeriesEditorModel()
        var doc = ScanDocument(title: "T")
        for _ in 0..<4 { doc.append(DocumentPage(scanID: UUID())) }
        let ids = doc.pages.map(\.id)
        #expect(editor.pagesToMove(dragging: ids[1], in: doc) == [ids[1]], "Ohne Markierung nur die gezogene Seite")
        editor.mark([ids[3], ids[0]])
        #expect(editor.pagesToMove(dragging: ids[3], in: doc) == [ids[0], ids[3]], "Markierte, in Dokumentreihenfolge")
        #expect(editor.pagesToMove(dragging: ids[1], in: doc) == [ids[1]], "Eine nicht markierte Seite zieht nur sich selbst")
    }
}
