import SwiftUI

struct SubtitleRow: Identifiable, Equatable {
    let id: Int
    let text: String
    let original: String
    let settled: Bool

    /// Affichée à la place du vide pendant un passage musical : on voit que l'app écoute toujours.
    static let music = SubtitleRow(id: -3, text: LivePipeline.notes, original: "", settled: true)

    var isNotes: Bool { text == LivePipeline.notes }

    static let sample = [
        SubtitleRow(
            id: -2, text: "Voici à quoi ressembleront vos sous-titres.",
            original: "This is what your subtitles will look like.", settled: true),
        SubtitleRow(
            id: -1, text: "La phrase en cours s'écrit mot après mot…",
            original: "The sentence in progress is written from the left…", settled: false),
    ]
}

/// Une ligne de sous-titre. `scale` sert à la maquette des réglages, qui la dessine en miniature.
struct SubtitleBubble: View {
    let row: SubtitleRow
    let fontSize: Double
    let showOriginal: Bool
    let backgroundOpacity: Double
    var maxLines = 2
    var scale: Double = 1
    var meter: AudioMeter?

    private var mainText: some View {
        Text(row.text)
            .font(.system(size: fontSize * scale, weight: .semibold))
            .foregroundStyle(.white)
            .contentTransition(.identity)
            .transaction { $0.animation = nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2 * scale) {
            // En transcription, l'original et le sous-titre sont le même texte : inutile de le doubler.
            if showOriginal, row.original != row.text, !row.original.isEmpty {
                Text(row.original)
                    .font(.system(size: fontSize * 0.58 * scale, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    // Une seule ligne : on garde la fin, c'est elle qui correspond aux derniers mots.
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            if row.isNotes {
                LevelBars(meter: meter, height: fontSize * 1.2 * scale)
                    .accessibilityLabel("Musique")
            } else if !row.text.isEmpty {
                // Le texte limité à `maxLines` lignes donne sa taille à la bulle ; le texte entier est posé
                // dessus, calé en bas : d'une phrase trop longue, on voit la fin plutôt que le début.
                mainText.lineLimit(max(1, maxLines)).hidden()
                    .overlay(alignment: .bottomLeading) { mainText.fixedSize(horizontal: false, vertical: true) }
                    .clipped()
                    // Un fond très transparent ne suffit plus au contraste : l'ombre prend le relais.
                    .shadow(color: .black.opacity(0.9), radius: backgroundOpacity < 0.5 ? 3 * scale : 0)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 18 * scale)
        .padding(.vertical, 9 * scale)
        .background(
            .black.opacity(backgroundOpacity),
            in: RoundedRectangle(cornerRadius: 14 * scale, style: .continuous))
    }
}

/// Une seule bulle, ajustée au texte et centrée. Plusieurs lignes reçues sont mises bout à bout.
struct SubtitleStack: View {
    let rows: [SubtitleRow]
    let fontSize: Double
    let showOriginal: Bool
    let backgroundOpacity: Double
    var maxLines = 2
    var scale: Double = 1
    var meter: AudioMeter?

    private var merged: SubtitleRow? {
        if let notes = rows.last, notes.isNotes { return notes }
        let rows = rows.filter { !$0.isNotes }
        guard let last = rows.last else { return nil }
        return SubtitleRow(
            id: 0, text: rows.map(\.text).filter { !$0.isEmpty }.joined(separator: " "),
            original: rows.map(\.original).filter { !$0.isEmpty }.joined(separator: " "), settled: last.settled)
    }

    var body: some View {
        if let merged {
            SubtitleBubble(
                row: merged, fontSize: fontSize, showOriginal: showOriginal,
                backgroundOpacity: backgroundOpacity, maxLines: maxLines, scale: scale, meter: meter)
        }
    }
}

/// Cinq barres qui suivent le son capté. Sert d'indicateur de niveau dans le menu et de signe
/// « musique » dans les sous-titres. Sans mesure (maquette des réglages), elles restent au repos.
struct LevelBars: View {
    var meter: AudioMeter?
    var value: KeyPath<AudioMeter, Double> = \.pulse
    let height: Double
    var color = Color(red: 0.2, green: 0.45, blue: 1)

    var body: some View {
        if let meter {
            Live(meter: meter, value: value, height: height, color: color)
        } else {
            Bars(level: 0.7, height: height, color: color)
        }
    }

    private struct Live: View {
        @ObservedObject var meter: AudioMeter
        let value: KeyPath<AudioMeter, Double>
        let height: Double
        let color: Color
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            Bars(level: meter[keyPath: value], height: height, color: color)
                // Très court : au-delà, les barres traînent derrière le rythme.
                .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: meter[keyPath: value])
        }
    }

    private struct Bars: View {
        let level: Double
        let height: Double
        let color: Color
        private static let weights: [Double] = [0.55, 1, 0.75, 0.9, 0.5]

        var body: some View {
            HStack(spacing: height * 0.14) {
                ForEach(Self.weights.indices, id: \.self) { index in
                    Capsule()
                        .fill(color)
                        .frame(width: height * 0.14, height: height * (0.18 + 0.82 * level * Self.weights[index]))
                }
            }
            .frame(height: height)
        }
    }
}
