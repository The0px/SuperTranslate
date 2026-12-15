import SwiftUI

struct SubtitleOverlay: View {
    @ObservedObject var model: AppModel
    /// Les sous-titres s'effacent après quelques secondes sans nouveauté.
    @State private var faded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Une phrase à la fois : celle en cours dès qu'elle a du texte, sinon la dernière terminée.
    private var rows: [SubtitleRow] {
        var rows: [SubtitleRow] = []
        if let draft = model.snapshot.draft, !draft.translation.isEmpty {
            rows = [SubtitleRow(id: draft.id, text: draft.translation, original: draft.source, settled: false)]
        } else if let last = model.snapshot.lines.last {
            rows = [SubtitleRow(id: last.id, text: last.translation, original: last.source, settled: last.isSettled)]
        }
        rows = rows.filter { !$0.text.isEmpty || model.showOriginal }
        if faded { rows = [] }
        if model.snapshot.isMusic { rows = [.music] }
        // Réglages ouverts et écoute arrêtée : un exemple pour juger du rendu. Pendant l'écoute, un
        // silence doit rester vide, pas afficher un faux sous-titre.
        if model.isPreviewing, !model.isRunning, rows.isEmpty { rows = [SubtitleRow.sample[0]] }
        return rows
    }

    private var showsFrame: Bool { model.isPreviewing || model.isOverlayHovered }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear
            SubtitleStack(
                rows: rows, fontSize: model.fontSize, showOriginal: model.showOriginal,
                backgroundOpacity: model.backgroundOpacity, maxLines: model.maxRows, meter: model.meter)
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if showsFrame {
                // Le cadre matérialise la zone réservée aux sous-titres pendant qu'on la règle.
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.black.opacity(0.18))
                    .strokeBorder(.white.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    .overlay { CornerHandles().stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round)) }
            }
        }
        // Seuls l'apparition et le départ du bloc sont animés. Animer chaque changement de texte superposait
        // l'ancien et le nouveau quand le brouillon change dix fois par seconde.
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: rows.isEmpty)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsFrame)
        .task(id: model.snapshot) {
            faded = false
            try? await Task.sleep(for: .seconds(7))
            if !Task.isCancelled { faded = true }
        }
    }
}

/// Quatre équerres aux coins : elles disent « on peut tirer ici », sans bouton à viser.
private struct CornerHandles: Shape {
    func path(in rect: CGRect) -> Path {
        let inset: CGFloat = 9, arm: CGFloat = 16, radius: CGFloat = 12
        let box = rect.insetBy(dx: inset, dy: inset)
        var path = Path()
        for (corner, sx, sy) in [
            (CGPoint(x: box.minX, y: box.minY), 1.0, 1.0), (CGPoint(x: box.maxX, y: box.minY), -1.0, 1.0),
            (CGPoint(x: box.minX, y: box.maxY), 1.0, -1.0), (CGPoint(x: box.maxX, y: box.maxY), -1.0, -1.0),
        ] {
            path.move(to: CGPoint(x: corner.x, y: corner.y + sy * (radius + arm)))
            path.addLine(to: CGPoint(x: corner.x, y: corner.y + sy * radius))
            path.addQuadCurve(to: CGPoint(x: corner.x + sx * radius, y: corner.y), control: corner)
            path.addLine(to: CGPoint(x: corner.x + sx * (radius + arm), y: corner.y))
        }
        return path
    }
}
