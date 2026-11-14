import CUVC
import Foundation

/// Ergebnis des Versuchs, den Scanner per Software neu am USB anzumelden.
public enum ScannerResetOutcome: Equatable, Sendable {
    /// Das Gerät wurde zur Neu-Anmeldung aufgefordert. Es verschwindet einige Sekunden und kommt wieder.
    case requested
    /// Kein CZUR-Scanner am USB.
    case notFound
    /// Das Gerät ließ sich nicht öffnen oder nicht neu anmelden; `code` ist der Wert von IOKit.
    case failed(code: Int)

    public var message: String {
        switch self {
        case .requested: "Der Scanner meldet sich am USB neu an. Das dauert einige Sekunden."
        case .notFound: "Am USB wurde kein Scanner gefunden. Ist er angeschlossen?"
        case .failed(let code): "Der Scanner ließ sich nicht zurücksetzen (Code \(code)). Bitte das USB-Kabel abziehen und wieder einstecken."
        }
    }
}

/// Meldet den Scanner am USB neu an, wie Abziehen und Einstecken des Kabels. Hilft, wenn er nach einem Druck auf die Gerätetaste
/// oder mitten im Betrieb hängt und nur noch Bildsalat liefert.
public enum ScannerReset {
    public static func reenumerate() -> ScannerResetOutcome {
        let code = Int(cuvc_reset_device())
        switch code {
        case 0: return .requested
        case -1: return .notFound
        default: return .failed(code: code)
        }
    }
}
