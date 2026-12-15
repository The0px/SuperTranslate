import SwiftUI

/// Les modèles de l'app et leur état réel. Partagé par le menu et les réglages.
struct ModelRows: View {
    @ObservedObject var model: AppModel
    /// Version courte pour le menu : une ligne par modèle, sans détails techniques.
    var compact = false

    var body: some View {
        VStack(spacing: 0) {
            row(
                symbol: "waveform", tint: .orange, name: transcriberName, role: "Transcription", detail: transcriberDetail,
                bytes: model.transcriberBytes,
                state: model.transcriberState)
            Divider().overlay(Theme.line).padding(.vertical, compact ? 8 : 12)
            row(
                symbol: "character.bubble", tint: .blue, name: translatorName, role: "Traduction",
                detail: translatorDetail, bytes: model.translatorBytes, state: model.translatorState)
            // Seulement s'il sert : inutile d'afficher un modèle que le réglage laisse éteint.
            if model.skipsMusic {
                Divider().overlay(Theme.line).padding(.vertical, compact ? 8 : 12)
                row(
                    symbol: "music.note", tint: .pink, name: "EmbeddingGemma 2", role: "Détection de musique",
                    detail: "MLX · GPU · 4 bits", bytes: model.classifierBytes, state: model.classifierState)
            }
        }
    }

    private var transcriberName: String {
        switch model.transcriberModel {
        case .nano: compact ? "Cohere Transcribe Nano" : "Cohere Transcribe 2.0 Nano"
        case .full: compact ? "Cohere Transcribe" : "Cohere Transcribe 2.0"
        case .apple: "Reconnaissance vocale Apple"
        case .voxtral: "Voxtral Realtime"
        }
    }

    private var transcriberDetail: String {
        switch model.transcriberModel {
        case .nano: "Core ML · Neural Engine · 8 bits"
        case .full: "Core ML · GPU · 16 bits"
        case .apple: "Intégré à macOS · sur ce Mac"
        case .voxtral: "API Mistral · le son quitte ce Mac"
        }
    }

    private var translatorName: String {
        switch model.translatorModel {
        case .lfm3: "LFM3-1.7B"
        case .apple: "Traduction Apple"
        case .mistral: model.mistralModel
        }
    }

    private var translatorDetail: String {
        switch model.translatorModel {
        case .lfm3: "MLX · GPU · 4 bits"
        case .apple: "Intégré à macOS · sur ce Mac"
        case .mistral: "API Mistral · le texte quitte ce Mac"
        }
    }

    private func row(
        symbol: String, tint: Color, name: String, role: String, detail: String, bytes: Int64?, state: ModelState
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: compact ? 13 : 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: compact ? 28 : 40, height: compact ? 28 : 40)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: compact ? 8 : 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Group {
                    Text(compact ? role : meta(role: role, bytes: bytes))
                    if !compact { Text(detail) }
                }
                .font(Theme.small)
                .foregroundStyle(Theme.muted)
                .monospacedDigit()
                .lineLimit(1)
            }
            Spacer(minLength: 8)
            StateChip(state: state)
        }
        .accessibilityElement(children: .combine)
    }

    private func meta(role: String, bytes: Int64?) -> String {
        guard let bytes else { return role }
        return "\(role) · \(Format.bytes(bytes))"
    }
}

private struct StateChip: View {
    let state: ModelState

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label).font(.system(size: 11, weight: .medium)).monospacedDigit()
        }
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.16), in: Capsule())
        .fixedSize()
    }

    private var label: String {
        switch state {
        case .missing: return "À télécharger"
        case .onDisk: return "Sur le disque"
        case .loading(let fraction): return fraction.map { "Chargement \(Int($0 * 100)) %" } ?? "Chargement…"
        case .loaded: return "En mémoire"
        case .external(let label): return label
        }
    }

    private var color: Color {
        switch state {
        case .missing: return .orange
        case .onDisk: return .gray
        case .loading: return .blue
        case .loaded: return .green
        case .external: return .teal
        }
    }
}
