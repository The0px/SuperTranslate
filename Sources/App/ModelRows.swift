import SwiftUI

/// Les modèles en service et leur état réel : en mémoire, sur le disque, ou à télécharger.
struct ModelRows: View {
    @ObservedObject var model: AppModel

    var body: some View {
        row(
            symbol: "waveform", name: model.transcriberModel.shortName, detail: model.transcriberModel.detail,
            bytes: model.transcriberBytes, state: model.transcriberState)
        if model.mode.usesTranslator {
            row(
                symbol: "character.bubble",
                name: model.translatorModel == .mistral ? model.mistralModel : model.translatorModel.shortName,
                detail: model.translatorModel.detail, bytes: model.translatorBytes, state: model.translatorState)
        }
        // Seulement s'il sert : inutile d'afficher un modèle que le réglage laisse éteint.
        if model.skipsMusic {
            row(
                symbol: "music.note", name: "EmbeddingGemma 2", detail: String(localized: "Détection de musique · MLX · GPU"),
                bytes: model.classifierBytes, state: model.classifierState)
        }
    }

    private func row(symbol: String, name: String, detail: String, bytes: Int64?, state: ModelState) -> some View {
        LabeledContent {
            Text(state.label).monospacedDigit()
        } label: {
            Label {
                Text(name)
                Text(bytes.map { "\(detail) · \(Format.bytes($0))" } ?? detail)
            } icon: {
                Image(systemName: symbol)
            }
        }
    }
}

extension ModelState {
    var label: String {
        switch self {
        case .missing: String(localized: "À télécharger")
        case .onDisk: String(localized: "Sur le disque")
        case .loading(let fraction): fraction.map { String(localized: "Chargement") + " \(Int($0 * 100)) %" } ?? String(localized: "Chargement…")
        case .loaded: String(localized: "En mémoire")
        case .external(let label): label
        }
    }
}

extension TranscriberModel {
    var shortName: String {
        switch self {
        case .nano: "Cohere Transcribe 2.0 Nano"
        case .full: "Cohere Transcribe 2.0"
        case .tiny: "TinyASR"
        case .apple: String(localized: "Reconnaissance vocale Apple")
        case .voxtral: "Voxtral Realtime"
        }
    }

    var detail: String {
        switch self {
        case .nano: "Core ML · Neural Engine · 8 bits"
        case .full: "Core ML · GPU · 16 bits"
        case .tiny: String(localized: "Très léger, moins précis · CPU · 4 bits")
        case .apple: String(localized: "Intégré à macOS · sur ce Mac")
        case .voxtral: String(localized: "API Mistral · le son quitte ce Mac")
        }
    }
}

extension TranslatorModel {
    var shortName: String {
        switch self {
        case .lfm3: "LFM3-1.7B"
        case .hymt: "Hy-MT3 1.8B"
        case .apple: String(localized: "Traduction Apple")
        case .mistral: "Mistral"
        }
    }

    var detail: String {
        switch self {
        case .lfm3: "MLX · GPU · 4 bits"
        case .hymt: String(localized: "Spécialisé traduction · MLX · GPU · 4 bits")
        case .apple: String(localized: "Intégré à macOS · sur ce Mac")
        case .mistral: String(localized: "API Mistral · le texte quitte ce Mac")
        }
    }
}
