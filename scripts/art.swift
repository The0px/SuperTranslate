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

/// Le fond du .dmg : une flèche tracée à la main, des éclats autour du dossier, et la consigne
/// affichée comme l'app affiche un sous-titre, l'original en petit au-dessus de sa traduction.
func background(_ frame: CGRect) {
    color(0xFFFFFF).setFill()
    frame.fill()
    let ink = color(0x121314)

    func stroke(_ path: NSBezierPath, _ tint: NSColor, width: CGFloat) {
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        tint.setStroke()
        path.stroke()
    }

    // Flèche bombée, volontairement pas droite : elle doit avoir l'air dessinée au feutre.
    let arrow = NSBezierPath()
    arrow.move(to: CGPoint(x: 272, y: 214))
    arrow.curve(to: CGPoint(x: 386, y: 226), controlPoint1: CGPoint(x: 306, y: 244), controlPoint2: CGPoint(x: 352, y: 246))
    arrow.move(to: CGPoint(x: 362, y: 246))
    arrow.curve(to: CGPoint(x: 388, y: 225), controlPoint1: CGPoint(x: 374, y: 240), controlPoint2: CGPoint(x: 383, y: 233))
    arrow.curve(to: CGPoint(x: 357, y: 212), controlPoint1: CGPoint(x: 377, y: 219), controlPoint2: CGPoint(x: 367, y: 215))
    stroke(arrow, ink, width: 7)

    // Trois éclats aux couleurs de l'icône, comme un son qui sort du dossier quand l'app y tombe.
    let pivot = CGPoint(x: 540, y: 282)
    for (angle, tint) in [(18.0, 0x2B3A8F), (48.0, 0x8B3F8F), (78.0, 0xF0925A)] {
        let radians = angle * .pi / 180
        let spark = NSBezierPath()
        spark.move(to: CGPoint(x: pivot.x + 12 * cos(radians), y: pivot.y + 12 * sin(radians)))
        spark.line(to: CGPoint(x: pivot.x + 30 * cos(radians), y: pivot.y + 30 * sin(radians)))
        stroke(spark, color(tint), width: 7)
    }

    // Petites barres de niveau à côté de l'app : elle écoute déjà.
    for (index, height) in [10.0, 22, 14].enumerated() {
        let bar = NSBezierPath()
        let x = 92 - CGFloat(index) * 12
        bar.move(to: CGPoint(x: x, y: 230 - height / 2))
        bar.line(to: CGPoint(x: x, y: 230 + height / 2))
        stroke(bar, color([0xF0925A, 0x8B3F8F, 0x2B3A8F][index]), width: 6)
    }

    let bubble = CGRect(x: 180, y: 72, width: 300, height: 58)
    color(0x121314, 0.9).setFill()
    NSBezierPath(roundedRect: bubble, xRadius: 16, yRadius: 16).fill()
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    // 9,6:1 sur la bulle.
    NSAttributedString(
        string: "Drag me to Applications",
        attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: color(0xB4B8BE),
            .paragraphStyle: style,
        ]
    ).draw(in: CGRect(x: bubble.minX, y: bubble.minY + 34, width: bubble.width, height: 16))
    NSAttributedString(
        string: "Glissez-moi dans Applications",
        attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold), .foregroundColor: color(0xFFFFFF),
            .paragraphStyle: style,
        ]
    ).draw(in: CGRect(x: bubble.minX, y: bubble.minY + 9, width: bubble.width, height: 22))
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
