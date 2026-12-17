import SwiftUI

/// La fenêtre de l'app : le fil des sous-titres de la séance, les commandes dans la barre d'outils.
struct MainView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openSettings) private var openSettings

    private var isEmpty: Bool { model.history.isEmpty && model.snapshot.draft == nil }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if isEmpty { placeholder } else { TranscriptList(model: model) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            StatusBar(model: model)
        }
        .frame(minWidth: 700, minHeight: 380)
        // Le nom de l'app est déjà dans la barre des menus : la place va aux commandes.
        .toolbar(removing: .title)
        .navigationSubtitle(model.isRunning && model.heardAudio ? String(localized: "À l'écoute") : "")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Type de sous-titres", selection: $model.mode) {
                    ForEach(SubtitleMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .help(model.mode.note)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                ShareLink(item: model.transcriptText)
                    .disabled(model.history.isEmpty)
                    .help("Partager le texte de la séance")
                Button("Effacer", systemImage: "trash", action: model.clearHistory)
                    .disabled(model.history.isEmpty)
                    .help("Effacer le texte de la séance")
                Button(model.toggleTitle, systemImage: model.phase == .idle || model.isFailed ? "play.fill" : "stop.fill",
                       action: model.toggle)
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderedProminent)
                    .tint(model.isRunning ? .red : .accentColor)
            }
        }
        .onAppear { model.refreshModels() }
        .task {
            // `--settings` : ouvre les réglages dès le lancement.
            if CommandLine.arguments.contains("--settings") { openSettings() }
        }
    }

    private var placeholder: some View {
        ContentUnavailableView {
            Label(
                model.isFailed
                    ? String(localized: "Écoute interrompue")
                    : model.isRunning ? String(localized: "En attente de paroles") : String(localized: "Aucun sous-titre"),
                systemImage: model.isFailed ? "exclamationmark.triangle" : "captions.bubble")
        } description: {
            Text(model.statusText)
        } actions: {
            if !model.isRunning {
                Button(model.toggleTitle, action: model.toggle)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// Les phrases de la séance, la plus récente en bas, puis la phrase en cours en gris.
private struct TranscriptList: View {
    @ObservedObject var model: AppModel
    private static let end = "end"

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(model.history) { TranscriptRow(line: $0, showsSource: model.mode == .translation) }
                if let draft = model.snapshot.draft {
                    TranscriptRow(line: draft, showsSource: model.mode == .translation)
                        .foregroundStyle(.secondary)
                }
                Color.clear.frame(height: 1).listRowSeparator(.hidden).id(Self.end)
            }
            .onChange(of: model.history.count) { proxy.scrollTo(Self.end, anchor: .bottom) }
            .onChange(of: model.snapshot.draft?.id) { proxy.scrollTo(Self.end, anchor: .bottom) }
        }
    }
}

private struct TranscriptRow: View {
    let line: SubtitleLine
    let showsSource: Bool

    private var text: String { line.translation.isEmpty ? line.source : line.translation }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(text).font(.title3)
            if showsSource, !line.source.isEmpty, line.source != text {
                Text(line.source).font(.callout).foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Barre du bas : les langues à gauche, ce qui tourne et ce que ça coûte à droite.
private struct StatusBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Picker("Langue parlée", selection: $model.source) {
                ForEach(SourceLanguage.allCases) { Text($0.label).tag($0) }
            }
            .fixedSize()
            if model.mode == .translation {
                Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                Picker("Traduire en", selection: $model.target) {
                    ForEach(TargetLanguage.allCases) { Text($0.label).tag($0) }
                }
                .fixedSize()
            }
            Spacer(minLength: 12)
            if case .preparing(let label, let fraction) = model.phase {
                ProgressView(value: fraction) { EmptyView() }
                    .frame(width: 110)
                    .accessibilityLabel(label)
            }
            if model.isRunning {
                LevelBars(meter: model.meter, value: \.level, height: 14, color: .accentColor)
                    .accessibilityLabel("Niveau sonore")
            }
            Text(summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .labelsHidden()
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var summary: String {
        var parts = [model.transcriberModel.shortName]
        if model.mode.usesTranslator { parts.append(model.translatorModel == .mistral ? model.mistralModel : model.translatorModel.shortName) }
        if case .preparing(let label, _) = model.phase { parts = [label] }
        return (parts + [Format.bytes(model.memoryBytes)]).joined(separator: " · ")
    }
}
