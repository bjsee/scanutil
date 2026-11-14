import CoreGraphics
import Foundation
import Testing
@testable import ScannerKit

@Suite("Scanner-Protokoll und Zurücksetzen")
struct ScannerLogTests {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("scanutil-log-\(UUID().uuidString)/scanner.log")
    }

    @Test func linesAreAppendedWithATimestampAndTheFolderIsCreated() throws {
        let file = temporaryFile(); defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        ScannerLog.write("Sitzung beginnt", to: file)
        ScannerLog.write("Gerät getrennt", to: file)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines[0].range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} Sitzung beginnt$"#, options: .regularExpression) != nil, "\(lines[0])")
        #expect(lines[1].hasSuffix(" Gerät getrennt"))
    }

    @Test func aFullFileIsReplacedAndOnlyOneOldCopyIsKept() throws {
        let file = temporaryFile(); defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let line = String(repeating: "x", count: 200)
        for i in 0..<(ScannerLog.maximumBytes / 200 + 600) { ScannerLog.write("\(i) \(line)", to: file) }
        let old = file.appendingPathExtension("1")
        #expect(FileManager.default.fileExists(atPath: old.path), "Die volle Datei wurde abgelöst")
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        #expect(size < ScannerLog.maximumBytes, "Die neue Datei ist klein: \(size)")
        #expect(!FileManager.default.fileExists(atPath: file.appendingPathExtension("2").path), "Nur eine alte Kopie")
    }

    @Test func manyThreadsWritingAtOnceLoseNoLine() throws {
        let file = temporaryFile(); defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        DispatchQueue.concurrentPerform(iterations: 200) { ScannerLog.write("Zeile \($0)", to: file) }
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 200)
        #expect(Set(lines.map { String($0.split(separator: " ", maxSplits: 2).last ?? "") }).count == 200, "Jede Zeile einmal und ganz")
    }

    @Test func onlyTheLastFiveSamplesOfGarbledImagesStay() throws {
        let file = temporaryFile(); defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let image = context.makeImage()!
        for _ in 0..<8 { ScannerLog.saveSample(image, to: file); Thread.sleep(forTimeInterval: 0.005) }
        let samples = try FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent().appendingPathComponent("proben"), includingPropertiesForKeys: nil)
        #expect(samples.count == 5 && samples.allSatisfy { $0.pathExtension == "png" && $0.lastPathComponent.hasPrefix("gestoert-") }, "\(samples.map(\.lastPathComponent))")
    }

    @Test func theResetOutcomesExplainWhatToDo() {
        #expect(ScannerResetOutcome.requested.message.contains("neu an"))
        #expect(ScannerResetOutcome.notFound.message.contains("kein Scanner"))
        let failed = ScannerResetOutcome.failed(code: -536870203).message
        #expect(failed.contains("-536870203") && failed.contains("USB-Kabel"), "Bei einem Fehler steht der Code und der Ausweg: \(failed)")
        #expect(ScannerError.garbledImage.errorDescription?.contains("zurücksetzen") == true)
    }

    @Test func theLogLivesInTheLibraryLogsFolderUnlessRedirected() {
        #expect(ScannerLog.url.path.hasSuffix("Logs/Chronik-Scanner/scanner.log") || ProcessInfo.processInfo.environment["SCANUTIL_LOG_FILE"] != nil)
    }
}
