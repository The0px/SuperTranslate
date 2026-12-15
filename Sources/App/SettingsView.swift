import SwiftUI

/// Une seule colonne et trois onglets : ce qu'on voit, ce qu'on traduit, ce qui tourne.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @AppStorage("settingsTab") private var tab = Tab.display

    private enum Tab: String, CaseIterable {
        case display, language, engines

        var label: String {
            switch self {
            case .display: "Affichage"
            case .language: "Langue"
            case .engines: "Moteurs"
            }
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            Picker("Section des réglages", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.large)
            VStack(spacing: 16) {
                switch tab {
                case .display: display
                case .language: language
                case .engines: engines
                }
            }
            // Calé en haut : changer d'onglet ne fait pas sauter les commandes.
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .padding(20)
        .frame(width: 480, height: 640)
        .background(Theme.ground)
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

    // MARK: - Affichage

    @ViewBuilder private var display: some View {
        Card(title: "Aperçu") {
            ScreenMock(model: model).frame(maxWidth: .infinity)
            HStack {
                Text("Glissez la zone à l'écran pour la déplacer, tirez ses bords pour la redimensionner.")
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button("Replacer en bas", action: model.resetOverlayPosition)
            }
        }
        Card(title: "Texte") {
            SliderRow(label: "Taille", value: $model.fontSize, range: 14...72, unit: "pt")
            SliderRow(label: "Opacité du fond", value: $model.backgroundOpacity.percent, range: 0...100, step: 5, unit: "%")
            ChoiceRow(label: "Lignes au plus") {
                Picker("Lignes au plus", selection: $model.maxRows) {
                    ForEach(1...3, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
            }
            SwitchRow(label: "Afficher aussi le texte d'origine", isOn: $model.showOriginal)
        }
    }

    // MARK: - Langue

    @ViewBuilder private var language: some View {
        Card(title: "Sous-titres") {
            ModePicker(model: model)
            ChoiceRow(label: "Langue parlée") {
                Picker("Langue parlée", selection: $model.source) {
                    ForEach(SourceLanguage.allCases) { Text($0.label).tag($0) }
                }
            }
            if model.mode == .translation {
                ChoiceRow(label: "Traduire en") {
                    Picker("Traduire en", selection: $model.target) {
                        ForEach(TargetLanguage.allCases) { Text($0.label).tag($0) }
                    }
                }
            }
        }
        if model.mode == .translation {
            Card(title: "Mots à ne pas traduire") {
                TextField("stream, chip, benchmark", text: $model.keptTerms, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...3)
                    .accessibilityLabel("Mots à ne pas traduire, séparés par des virgules")
                Text("Séparés par des virgules. Ils restent tels quels dans les sous-titres.")
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
            }
        }
    }

    // MARK: - Moteurs

    @ViewBuilder private var engines: some View {
        Card(title: "Moteurs", note: "Mémoire : \(Format.bytes(model.memoryBytes))") {
            EnginePickers(model: model)
            Divider().overlay(Theme.line)
            ModelRows(model: model, compact: true)
        }
        Card(title: "Options") {
            SwitchRow(label: "Isoler la voix", isOn: $model.isolatesVoice)
            SwitchRow(label: "Détecter la musique avec EmbeddingGemma (1 Go)", isOn: $model.skipsMusic)
            ChoiceRow(label: "Réactivité") {
                Picker("Réactivité", selection: $model.isResponsive) {
                    Text("Rapide").tag(true)
                    Text("Économe").tag(false)
                }
                .pickerStyle(.segmented)
            }
        }
    }
}
