// Dessine l'icône de l'app et le fond du .dmg. À relancer seulement si le dessin change :
//   swift scripts/art.swift
// Les fichiers produits sont gardés dans le dépôt, la publication n'a pas à les refaire.
import AppKit

func png(_ width: Int, _ height: Int, scale: Int = 1, to path: String, _ draw: (CGRect) -> Void) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width * scale, pixelsHigh: height * scale, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
        bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(CGRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

func color(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// L'icône : un écran sombre, et dessus la bulle de sous-titres avec ses barres de niveau.
func icon(_ frame: CGRect) {
    let s = frame.width / 1024
    // Gabarit des icônes macOS : carré arrondi de 824 px centré dans 1024.
    let body = CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(colors: [color(0x2B3A8F), color(0x8B3F8F), color(0xF0925A)])!.draw(in: shape, angle: -45)

    // Barres de niveau, comme celles affichées pendant la musique.
    let heights: [CGFloat] = [120, 230, 320, 190, 270, 140]
    for (index, height) in heights.enumerated() {
        let x = (262 + CGFloat(index) * 90) * s
        let bar = CGRect(x: x, y: (600 - height / 2) * s, width: 50 * s, height: height * s)
        color(0xFFFFFF, 0.92).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 25 * s, yRadius: 25 * s).fill()
    }
    // Bulle de sous-titre, en bas comme à l'écran.
    let bubble = CGRect(x: 212 * s, y: 210 * s, width: 600 * s, height: 150 * s)
    color(0x121314, 0.82).setFill()
    NSBezierPath(roundedRect: bubble, xRadius: 44 * s, yRadius: 44 * s).fill()
    color(0xFFFFFF).setFill()
    NSBezierPath(roundedRect: CGRect(x: 262 * s, y: 268 * s, width: 500 * s, height: 34 * s), xRadius: 17 * s, yRadius: 17 * s).fill()
}

/// Le fond du .dmg : l'app à gauche, Applications à droite, une flèche entre les deux.
func background(_ frame: CGRect) {
    NSGradient(colors: [color(0xF7F8FA), color(0xE9ECF1)])!.draw(in: frame, angle: -90)
    let arrow = NSBezierPath()
    arrow.move(to: CGPoint(x: 286, y: 218))
    arrow.line(to: CGPoint(x: 372, y: 218))
    arrow.move(to: CGPoint(x: 356, y: 232))
    arrow.line(to: CGPoint(x: 374, y: 218))
    arrow.line(to: CGPoint(x: 356, y: 204))
    arrow.lineWidth = 5
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    color(0x9AA1AB).setStroke()
    arrow.stroke()
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    // 5,9:1 sur ce fond.
    let text = NSAttributedString(
        string: "Glissez SuperTranslate dans Applications",
        attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: color(0x5C6064),
            .paragraphStyle: style,
        ])
    text.draw(in: CGRect(x: 0, y: 92, width: frame.width, height: 22))
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
let iconset = NSTemporaryDirectory() + "AppIcon.iconset"
try? FileManager.default.removeItem(atPath: iconset)
try! FileManager.default.createDirectory(atPath: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    png(size, size, to: "\(iconset)/icon_\(size)x\(size).png", icon)
    png(size, size, scale: 2, to: "\(iconset)/icon_\(size)x\(size)@2x.png", icon)
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset, "-o", "\(root)/../Sources/App/AppIcon.icns"]
try! iconutil.run()
iconutil.waitUntilExit()

png(660, 400, to: "\(root)/dmg/background.png", background)
png(660, 400, scale: 2, to: "\(root)/dmg/background@2x.png", background)
