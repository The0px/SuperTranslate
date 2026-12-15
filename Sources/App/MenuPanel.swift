import SwiftUI

struct MenuPanel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: AppUpdater

    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            ModePicker(model: model)
            languages
            Divider()
            quickSettings
            Divider()
            ModelRows(model: model, compact: true)
            Divider()
            HStack {
                Button("Réglages…") {
                    // Le panneau du menu ne se referme pas seul quand une fenêtre s'ouvre.
                    dismiss()
                    openWindow(id: SettingsWindow.id)
                    // App sans icône de Dock : sans cela la fenêtre s'ouvre derrière les autres.
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut(",")
                Button("Mises à jour…") {
                    dismiss()
                    NSApp.activate(ignoringOtherApps: true)
                    updater.check()
                }
                .disabled(!updater.canCheck)
                Spacer()
                Button("Quitter") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
        .padding(18)
        .frame(width: 340)
        .onAppear { model.refreshModels() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("SuperTranslate")
                        .font(.system(size: 16, weight: .semibold))
                    Text(status)
                        .font(.system(size: 12))
                        .foregroundStyle(isError ? .red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if model.isRunning { LevelBars(meter: model.meter, value: \.level, height: 22, color: .accentColor)
                        .accessibilityLabel("Niveau sonore") }
            }
            if case .preparing(_, let fraction?) = model.phase {
                ProgressView(value: fraction)
            }
            Button(action: model.toggle) {
                Text(buttonTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            // Style dessiné à la main : le style système passe en gris pâle quand le panneau n'est pas
            // la fenêtre active, et le libellé blanc devient illisible.
            .buttonStyle(SolidButtonStyle(color: model.isRunning ? .red : .accentColor))
            .keyboardShortcut(.defaultAction)
        }
    }

    private var languages: some View {
        VStack(spacing: 8) {
            pickerRow("Langue parlée") {
                Picker("Langue parlée", selection: $model.source) {
                    ForEach(SourceLanguage.allCases) { Text($0.label).tag($0) }
                }
            }
            if model.mode == .translation {
                pickerRow("Sous-titres en") {
                    Picker("Sous-titres en", selection: $model.target) {
                        ForEach(TargetLanguage.allCases) { Text($0.label).tag($0) }
                    }
                }
            }
        }
    }

    /// Les réglages qu'on change en cours de visionnage, pour ne pas ouvrir la fenêtre à chaque fois.
    private var quickSettings: some View {
        VStack(spacing: 10) {
            SliderRow(label: "Taille du texte", value: $model.fontSize, range: 14...72, unit: "pt")
            SliderRow(
                label: "Opacité du fond",
                value: $model.backgroundOpacity.percent,
                range: 0...100, step: 5, unit: "%")
            SwitchRow(label: "Texte d'origine", isOn: $model.showOriginal)
            SwitchRow(label: "Isoler la voix", isOn: $model.isolatesVoice)
            SwitchRow(label: "Ignorer la musique", isOn: $model.skipsMusic)
        }
    }

    private func pickerRow(_ label: String, @ViewBuilder picker: () -> some View) -> some View {
        HStack {
            Text(label).font(Theme.body)
            Spacer()
            picker().labelsHidden().frame(width: 170)
        }
    }

    private var isError: Bool {
        if case .failed = model.phase { return true }
        return false
    }

    private var buttonTitle: String {
        switch model.phase {
        case .idle, .failed: return "Démarrer la traduction"
        case .preparing: return "Annuler"
        case .running: return "Arrêter"
        }
    }

    private var status: String {
        switch model.phase {
        case .idle:
            return "Sous-titres traduits en direct, pour le son de n'importe quelle app."
        case .preparing(let label, let fraction):
            // Au premier lancement, les modèles (≈ 1,6 Go) sont téléchargés une fois pour toutes.
            return fraction.map { "\(label) \(Int($0 * 100)) %" } ?? label
        case .running:
            return model.heardAudio
                ? "À l'écoute. Glissez les sous-titres pour les déplacer."
                : "Aucun son reçu. Lancez une vidéo, ou autorisez SuperTranslate dans Réglages › Confidentialité › Enregistrement de l'écran et de l'audio système."
        case .failed(let message):
            return message
        }
    }
}

/// Bouton plein dont la couleur ne dépend pas de l'état actif de la fenêtre.
private struct SolidButtonStyle: ButtonStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .background(color.opacity(configuration.isPressed ? 0.75 : 1), in: Capsule())
            .contentShape(Capsule())
    }
}
