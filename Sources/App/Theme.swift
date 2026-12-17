import Foundation

enum Format {
    /// Tailles en Mo et Go, écrites dans la langue de l'interface.
    static func bytes(_ bytes: Int64) -> String {
        let megabytes = Double(bytes) / 1_000_000
        if megabytes < 1000 { return "\(Int(megabytes.rounded())) " + String(localized: "Mo") }
        let locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "fr")
        return (megabytes / 1000).formatted(.number.precision(.fractionLength(2)).locale(locale)) + " " + String(localized: "Go")
    }
}
