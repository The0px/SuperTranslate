import SwiftUI

/// Réglages du système : trois onglets, des formulaires groupés.
struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        TabView {
            Tab("Affichage", systemImage: "captions.bubble") { display }
            Tab("Langue", systemImage: "globe") { language }
            Tab("Moteurs", systemImage: "cpu") { engines }
        }
        .formStyle(.grouped)
        .frame(width: 540)
        .fixedSize(horizontal: false, vertical: true)
        // Tant que les réglages sont ouverts, la superposition montre un exemple et son cadre.
        .onAppear { model.isPreviewing = true }
        .onDisappear { model.isPreviewing = false }
        .task {
            // Mémoire et état des modèles relus pendant que la fenêtre est visible, pas en permanence.
            while !Task.isCancelled {
                model.refreshModels()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private var display: some View {
        Form {
            Section {
                ScreenMock(model: model).frame(maxWidth: .infinity)
                LabeledContent {
                    Button("Replacer en bas", action: model.resetOverlayPosition)
                } label: {
                    Text("Zone des sous-titres")
                    Text("Glissez-la à l'écran pour la déplacer, tirez ses bords pour la redimensionner.")
                }
            }
            Section("Texte") {
                ValueSlider(label: "Taille", value: $model.fontSize, range: 14...72, step: 1, unit: "pt")
                ValueSlider(
                    label: "Opacité du fond", value: $model.backgroundOpacity.percent, range: 0...100, step: 5, unit: "%")
                Picker("Lignes au plus", selection: $model.maxRows) {
                    ForEach(1...3, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle("Afficher aussi le texte d'origine", isOn: $model.showOriginal)
            }
        }
    }

    private var language: some View {
        Form {
            Section {
                Picker("Type de sous-titres", selection: $model.mode) {
                    ForEach(SubtitleMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Langue parlée", selection: $model.source) {
                    ForEach(SourceLanguage.allCases) { Text($0.label).tag($0) }
                }
                if model.mode == .translation {
                    Picker("Traduire en", selection: $model.target) {
                        ForEach(TargetLanguage.allCases) { Text($0.label).tag($0) }
                    }
                }
            } footer: {
                Text(model.mode.note).frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.mode == .translation {
                Section {
                    TextField("Mots à ne pas traduire", text: $model.keptTerms, prompt: Text("stream, chip, benchmark"))
                } footer: {
                    Text("Séparés par des virgules. Ils restent tels quels dans les sous-titres.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            InterfaceLanguageSection()
        }
    }

    private var engines: some View {
        Form {
            EnginePickers(model: model)
            Section {
                ModelRows(model: model)
            } header: {
                Text("État")
            } footer: {
                Text("Mémoire utilisée par l'app : \(Format.bytes(model.memoryBytes))")
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section("Options") {
                Toggle(isOn: $model.followsSpeed) {
                    Text("Suivre la vitesse de lecture")
                    Text("Raccourcit les sous-titres quand la vidéo est accélérée.")
                }
                Toggle("Isoler la voix", isOn: $model.isolatesVoice)
                Toggle(isOn: $model.skipsMusic) {
                    Text("Ignorer la musique")
                    Text("Charge EmbeddingGemma, 1 Go de plus en mémoire.")
                }
                Picker("Réactivité", selection: $model.isResponsive) {
                    Text("Rapide").tag(true)
                    Text("Économe").tag(false)
                }
                .pickerStyle(.segmented)
            }
        }
    }
}
