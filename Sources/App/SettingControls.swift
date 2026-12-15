import SwiftUI

/// Libellé et valeur sur une ligne, curseur dessous sur toute la largeur.
struct SliderRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    let unit: String

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(label).font(Theme.body).foregroundStyle(Theme.ink)
                Spacer()
                // `verbatim` : sinon SwiftUI écrit « 1.000 px » avec un séparateur de milliers.
                Text(verbatim: "\(Int(value.rounded())) \(unit)")
                    .font(Theme.body)
                    .monospacedDigit()
                    .foregroundStyle(Theme.muted)
            }
            // Arrondi dans la liaison plutôt que par `step:`, qui hérisse le curseur de graduations.
            Slider(
                value: Binding(get: { value }, set: { value = ($0 / step).rounded() * step }),
                in: range
            )
            .controlSize(.small)
            .accessibilityLabel(label)
            .accessibilityValue("\(Int(value.rounded())) \(unit)")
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

/// Choix du type de sous-titres, avec ce que chacun implique. Partagé par le menu et les réglages.
struct ModePicker: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Type de sous-titres", selection: $model.mode) {
                Text("Transcription").tag(SubtitleMode.transcript)
                Text("Corrigée").tag(SubtitleMode.corrected)
                Text("Traduction").tag(SubtitleMode.translation)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(note).font(Theme.small).foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var note: String {
        switch model.mode {
        case .transcript: "Le texte entendu, tel quel. Le plus rapide, sans LFM3."
        case .corrected: "Le texte entendu, relu par LFM3 pour corriger les mots mal compris."
        case .translation: "Traduit dans la langue choisie, en corrigeant les mots mal compris."
        }
    }
}

/// Interrupteur compact avec son libellé à gauche.
struct SwitchRow: View {
    let label: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(label).font(Theme.body).foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }
}

/// Libellé à gauche, commande à droite, toujours à la même largeur.
struct ChoiceRow<Control: View>: View {
    let label: String
    @ViewBuilder var control: Control

    var body: some View {
        HStack {
            Text(label).font(Theme.body).foregroundStyle(Theme.ink)
            Spacer()
            control.labelsHidden().frame(width: 220, alignment: .trailing)
        }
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
        VStack(alignment: .leading, spacing: 12) {
            ChoiceRow(label: "Transcription") {
                Picker("Moteur de transcription", selection: $model.transcriberModel) {
                    ForEach(TranscriberModel.allCases) { Text($0.label).tag($0) }
                }
            }
            ChoiceRow(label: "Traduction") {
                Picker("Moteur de traduction", selection: $model.translatorModel) {
                    ForEach(TranslatorModel.allCases) { Text($0.label).tag($0) }
                }
            }
            if model.translatorModel.isRemote {
                ChoiceRow(label: "Modèle Mistral") {
                    Picker("Modèle Mistral", selection: $model.mistralModel) {
                        ForEach(listedModels, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
            if usesMistral { MistralKeyField(sent: sent) { keyVersion += 1 } }
        }
        .task(id: "\(model.translatorModel.isRemote)-\(keyVersion)") {
            guard model.translatorModel.isRemote else { return }
            mistralModels = (try? await MistralModels.chat()).flatMap { $0.isEmpty ? nil : $0 } ?? Self.fallbackModels
        }
    }

    /// Le modèle choisi reste dans la liste même si le compte ne le propose plus.
    private var listedModels: [String] {
        mistralModels.contains(model.mistralModel) ? mistralModels : [model.mistralModel] + mistralModels
    }

    private var sent: String {
        switch (model.transcriberModel.isRemote, model.translatorModel.isRemote) {
        case (true, true): "Le son et le texte partent"
        case (true, false): "Le son part"
        default: "Le texte transcrit part"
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
        VStack(alignment: .leading, spacing: 8) {
            if hasKey {
                HStack {
                    Label("Clé Mistral enregistrée dans le trousseau", systemImage: "lock.fill")
                        .font(Theme.body)
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    Button("Supprimer", role: .destructive) { save("") }
                }
            } else {
                HStack(spacing: 8) {
                    SecureField("Clé d'API Mistral", text: $key)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { save(key) }
                    Button("Enregistrer") { save(key) }
                        .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            Text("\(sent) sur les serveurs de Mistral. La clé reste dans le trousseau de ce Mac.")
                .font(Theme.small)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(Theme.inset, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
    }

    private func save(_ value: String) {
        MistralKey.save(value)
        key = ""
        hasKey = MistralKey.exists
        onChange()
    }
}
