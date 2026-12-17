import SwiftUI

/// Curseur de formulaire avec sa valeur lisible à droite.
struct ValueSlider: View {
    let label: LocalizedStringKey
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let unit: String

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 10) {
                Slider(value: $value, in: range, step: step) { Text(label) }
                    .labelsHidden()
                    .frame(minWidth: 180)
                Text("\(Int(value.rounded())) \(unit)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
        }
    }
}

/// L'écran en miniature : la zone et les sous-titres y sont dessinés à l'échelle, avec les vrais réglages.
struct ScreenMock: View {
    @ObservedObject var model: AppModel

    private var screen: CGSize { NSScreen.main?.frame.size ?? CGSize(width: 1512, height: 982) }

    var body: some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / screen.width
            ZStack(alignment: .bottom) {
                // Une « vidéo » factice : assez contrastée pour juger l'opacité du fond.
                LinearGradient(
                    colors: [Color(red: 0.12, green: 0.2, blue: 0.42), Color(red: 0.55, green: 0.3, blue: 0.5),
                             Color(red: 0.95, green: 0.62, blue: 0.4)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "play.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.white.opacity(0.35))
                    .frame(maxHeight: .infinity)
                    .accessibilityHidden(true)
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 20 * scale, style: .continuous)
                        .strokeBorder(.white.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    SubtitleStack(
                        rows: [SubtitleRow.sample[0]], fontSize: model.fontSize, showOriginal: model.showOriginal,
                        backgroundOpacity: model.backgroundOpacity, maxLines: model.maxRows, scale: scale
                    )
                    .padding(8 * scale)
                }
                .frame(
                    width: min(model.overlayWidth, screen.width) * scale,
                    height: min(model.overlayHeight, screen.height) * scale
                )
                .padding(.bottom, 48 * scale)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .aspectRatio(screen.width / screen.height, contentMode: .fit)
        .accessibilityLabel("Aperçu de la zone des sous-titres sur l'écran")
    }
}

extension Binding where Value == Double {
    /// 0…1 présenté en pourcentage.
    var percent: Binding<Double> {
        Binding(get: { wrappedValue * 100 }, set: { wrappedValue = $0 / 100 })
    }
}

/// Choix des moteurs de transcription et de traduction, avec la clé Mistral quand l'un d'eux est en ligne.
struct EnginePickers: View {
    @ObservedObject var model: AppModel

    /// Liste de secours, tant que celle du compte n'a pas été lue (pas de clé, pas de réseau).
    private static let fallbackModels = [
        "ministral-3b-latest", "ministral-8b-latest", "ministral-14b-latest", "mistral-small-latest",
    ]
    @State private var mistralModels = EnginePickers.fallbackModels
    /// Change à chaque clé enregistrée ou supprimée, pour relire la liste.
    @State private var keyVersion = 0

    private var usesMistral: Bool { model.transcriberModel.isRemote || model.translatorModel.isRemote }

    var body: some View {
        Section {
            Picker("Transcription", selection: $model.transcriberModel) {
                ForEach(TranscriberModel.allCases) { Text($0.label).tag($0) }
            }
            Picker("Traduction", selection: $model.translatorModel) {
                ForEach(TranslatorModel.allCases) { Text($0.label).tag($0) }
            }
            if model.translatorModel.isRemote {
                Picker("Modèle Mistral", selection: $model.mistralModel) {
                    ForEach(listedModels, id: \.self) { Text($0).tag($0) }
                }
            }
        } header: {
            Text("Moteurs")
        }
        .task(id: "\(model.translatorModel.isRemote)-\(keyVersion)") {
            guard model.translatorModel.isRemote else { return }
            mistralModels = (try? await MistralModels.chat()).flatMap { $0.isEmpty ? nil : $0 } ?? Self.fallbackModels
        }
        if usesMistral { MistralKeyField(sent: sent) { keyVersion += 1 } }
    }

    /// Le modèle choisi reste dans la liste même si le compte ne le propose plus.
    private var listedModels: [String] {
        mistralModels.contains(model.mistralModel) ? mistralModels : [model.mistralModel] + mistralModels
    }

    private var sent: String {
        switch (model.transcriberModel.isRemote, model.translatorModel.isRemote) {
        case (true, true): String(localized: "Le son et le texte partent sur les serveurs de Mistral. La clé reste dans le trousseau de ce Mac.")
        case (true, false): String(localized: "Le son part sur les serveurs de Mistral. La clé reste dans le trousseau de ce Mac.")
        default: String(localized: "Le texte transcrit part sur les serveurs de Mistral. La clé reste dans le trousseau de ce Mac.")
        }
    }
}

/// Saisie de la clé d'API Mistral. Elle va droit dans le trousseau : une fois enregistrée, l'app ne
/// la réaffiche jamais, on ne peut que la remplacer ou la supprimer.
private struct MistralKeyField: View {
    let sent: String
    var onChange: () -> Void = {}
    @State private var key = ""
    @State private var hasKey = MistralKey.exists

    var body: some View {
        Section {
            if hasKey {
                LabeledContent {
                    Button("Supprimer", role: .destructive) { save("") }
                } label: {
                    Label("Clé enregistrée dans le trousseau", systemImage: "lock.fill")
                }
            } else {
                SecureField("Clé d'API", text: $key)
                    .onSubmit { save(key) }
                LabeledContent("") {
                    Button("Enregistrer") { save(key) }
                        .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        } header: {
            Text("Mistral")
        } footer: {
            Text(sent)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func save(_ value: String) {
        MistralKey.save(value)
        key = ""
        hasKey = MistralKey.exists
        onChange()
    }
}
