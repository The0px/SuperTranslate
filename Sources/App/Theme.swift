import AppKit
import SwiftUI

/// Jetons visuels, déclarés une seule fois : fond neutre, cartes à 20 px, la couleur vient du contenu.
enum Theme {
    static let ground = dynamic(light: 0xF3F5F7, dark: 0x121314)
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x1B1C1E)
    static let line = dynamic(light: 0xE6E6E6, dark: 0x2D2F32)
    static let inset = dynamic(light: 0xECEEF1, dark: 0x222427)
    static let ink = dynamic(light: 0x1B1D1F, dark: 0xECECEE)
    // 6,3:1 sur la carte claire, 7,4:1 sur la carte sombre.
    static let muted = dynamic(light: 0x5C6064, dark: 0xA2A6AB)

    static let cardRadius: CGFloat = 20
    static let controlRadius: CGFloat = 10

    static let title = Font.system(size: 20, weight: .semibold)
    static let section = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 13)
    static let small = Font.system(size: 12)

    private static func dynamic(light: Int, dark: Int) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let hex = isDark ? dark : light
                return NSColor(
                    srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
            })
    }
}

/// Carte de réglages : un titre, une note facultative à droite, puis le contenu.
struct Card<Content: View>: View {
    let title: String
    var note: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(Theme.section).foregroundStyle(Theme.ink)
                Spacer()
                if let note {
                    Text(note).font(Theme.small).foregroundStyle(Theme.muted).monospacedDigit()
                }
            }
            content
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.line)
        }
    }
}

enum Format {
    /// Tailles en Mo et Go, à la française, quelle que soit la langue du système.
    static func bytes(_ bytes: Int64) -> String {
        let megabytes = Double(bytes) / 1_000_000
        if megabytes < 1000 { return "\(Int(megabytes.rounded())) Mo" }
        return String(format: "%.2f Go", megabytes / 1000).replacingOccurrences(of: ".", with: ",")
    }
}
