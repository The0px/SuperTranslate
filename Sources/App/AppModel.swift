import AppKit
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparing(String, Double?)
        case running
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var snapshot = SubtitleSnapshot()
    @Published private(set) var heardAudio = false
    /// Les phrases validées depuis l'ouverture de l'app, pour la fenêtre principale.
    @Published private(set) var history: [SubtitleLine] = []
    /// Décale les numéros de phrase à chaque écoute : ceux du pipeline repartent de zéro.
    private var sessionOffset = 0
    @Published private(set) var transcriberState: ModelState = .missing
    @Published private(set) var translatorState: ModelState = .missing
    @Published private(set) var transcriberBytes: Int64?
    @Published private(set) var translatorBytes: Int64?
    @Published private(set) var memoryBytes: Int64 = 0
    /// Objet séparé : le niveau change dix fois par seconde et ne doit redessiner que le vumètre.
    let meter = AudioMeter()

    @AppStorage("source") var source: SourceLanguage = .en { didSet { languagesChanged() } }
    @AppStorage("target") var target: TargetLanguage = .fr { didSet { languagesChanged() } }
    @AppStorage("fontSize") var fontSize: Double = 26
    @AppStorage("showOriginal") var showOriginal = false
    @AppStorage("maxRows") var maxRows = 2
    @AppStorage("subtitleMode") var mode: SubtitleMode = .translation { didSet { modeChanged() } }
    /// Mots à laisser tels quels dans les sous-titres, séparés par des virgules.
    @AppStorage("keptTerms") var keptTerms = "" { didSet { keptTermsChanged() } }
    /// Passe de correction séparée avant la traduction. Désactivée par défaut : elle fige l'écran
    /// jusqu'à une seconde par phrase, et la traduction corrige déjà d'elle-même les mots évidents.
    @AppStorage("correctsTwice") var correctsTranscript = false { didSet { keptTermsChanged() } }
    /// Isole la voix dans la copie du son transcrite ; ce qui sort des haut-parleurs n'est pas touché.
    @AppStorage("isolatesVoice") var isolatesVoice = false { didSet { keptTermsChanged() } }
    /// Ne sous-titre pas la musique sans paroles. Désactivé par défaut : EmbeddingGemma 2 pèse lourd en mémoire.
    @AppStorage("skipsMusic") var skipsMusic = false { didSet { musicFilterChanged() } }
    @Published private(set) var classifierState: ModelState = .missing
    @Published private(set) var classifierBytes: Int64?
    private let classifier = AudioClassifier()
    /// Suivi serré de la parole (un passage toutes les 150 ms) ou économe (500 ms).
    @AppStorage("isResponsive") var isResponsive = true
    /// Raccourcit les sous-titres quand le débit de parole monte (vidéo accélérée).
    @AppStorage("followsSpeed") var followsSpeed = true { didSet { keptTermsChanged() } }
    @AppStorage("transcriberModel") var transcriberModel: TranscriberModel = .nano {
        didSet { transcriberModelChanged() }
    }
    @AppStorage("translatorModel") var translatorModel: TranslatorModel = .hymt {
        didSet { translatorModelChanged() }
    }
    /// Modèle de texte appelé quand la traduction passe par l'API de Mistral.
    @AppStorage("mistralModel") var mistralModel = "mistral-small-latest" {
        didSet { translatorModelChanged() }
    }
    @AppStorage("backgroundOpacity") var backgroundOpacity: Double = 0.72
    @AppStorage("overlayWidth") var overlayWidth: Double = 1000 { didSet { applyOverlaySize() } }
    @AppStorage("overlayHeight") var overlayHeight: Double = 240 { didSet { applyOverlaySize() } }

    /// Vrai tant que la fenêtre de réglages est ouverte : la superposition montre un exemple et son cadre.
    @Published var isPreviewing = false { didSet { refreshOverlay() } }

    /// Pointeur au-dessus de la superposition : elle montre alors son cadre et ses poignées.
    @Published var isOverlayHovered = false

    static let widthRange: ClosedRange<Double> = 360...2400
    static let heightRange: ClosedRange<Double> = 90...600

    var isRunning: Bool { phase == .running }

    private let transcriber = Transcriber()
    private let translator = Translator()
    private let capture = SystemAudioCapture()
    private var pipeline: LivePipeline?
    private var tasks: [Task<Void, Never>] = []
    private lazy var overlay = OverlayController(model: self)

    init() {
        // `--start` : démarre l'écoute dès le lancement (raccourci, script, ouverture de session).
        let chosen = (transcriberModel, translatorModel, mistralModel)
        Task {
            await transcriber.setModel(chosen.0)
            await translator.setModel(chosen.1, mistralModel: chosen.2)
        }
        refreshModels()
        Task { @MainActor [weak self] in
            while let self {
                try? await Task.sleep(for: .seconds(15))
                await self.releaseUnusedModels()
            }
        }
        if CommandLine.arguments.contains("--start") {
            Task { @MainActor [weak self] in self?.toggle() }
        }
    }

    /// Moment où l'écoute s'est arrêtée (ou les modèles ont été préchargés sans servir).
    private var idleSince: Date?

    /// Rend la mémoire des modèles qui ne servent pas. Le traducteur part après une minute sans parole
    /// et revient seul en moins d'une seconde ; la transcription, longue à recharger, seulement après
    /// deux minutes d'arrêt.
    private func releaseUnusedModels() async {
        if case .preparing = phase { return }
        var released = false
        if await translator.isLoaded, await translator.idleTime > 60 {
            await translator.unload()
            released = true
        }
        if !isRunning, let idleSince, -idleSince.timeIntervalSinceNow > 120 {
            await transcriber.unload()
            await classifier.unload()
            self.idleSince = nil
            released = true
        }
        if released { refreshModels() }
    }

    func toggle() {
        switch phase {
        case .running, .preparing: stop()
        case .idle, .failed: start()
        }
    }

    private func start() {
        idleSince = nil
        phase = .preparing(String(localized: "Préparation…"), nil)
        let task = Task {
            do {
                try await loadModels()
                try Task.checkCancellation()
                try run(await transcriber.makeSegmenter(language: source))
            } catch is CancellationError {
            } catch {
                stop()
                phase = .failed(error.localizedDescription)
            }
        }
        tasks.append(task)
    }

    private func loadModels() async throws {
        phase = .preparing(String(localized: "Modèle de transcription…"), 0)
        transcriberState = .loading(0)
        try await transcriber.load(language: source) { [weak self] fraction in
            Task { @MainActor in self?.report(\.transcriberState, String(localized: "Modèle de transcription…"), fraction) }
        }
        transcriberState = .loaded
        // La transcription seule se passe de LFM3 : environ 1 Go de mémoire en moins.
        if mode.usesTranslator { try await loadTranslator() }
        if skipsMusic { try await loadClassifier() }
        refreshModels()
    }

    private func loadTranslator() async throws {
        if case .preparing = phase { phase = .preparing(String(localized: "Modèle de traduction…"), 0) }
        translatorState = .loading(0)
        try await translator.load { [weak self] fraction in
            Task { @MainActor in self?.report(\.translatorState, String(localized: "Modèle de traduction…"), fraction) }
        }
        translatorState = .loaded
    }

    /// Le mode vient de changer : LFM3 est chargé au besoin avant que le pipeline ne s'en serve.
    /// L'écoute repart avec le nouveau modèle : l'ancien est libéré, le nouveau se charge (ou se télécharge).
    private func transcriberModelChanged() {
        var wasRunning = isRunning
        if case .preparing = phase { wasRunning = true }
        if wasRunning { stop() }
        let model = transcriberModel
        Task {
            await transcriber.setModel(model)
            refreshModels()
            if wasRunning { start() }
        }
    }

    /// Le traducteur change de moteur ; s'il sert en ce moment, le nouveau est préparé tout de suite.
    private func translatorModelChanged() {
        let chosen = (translatorModel, mistralModel)
        Task {
            await translator.setModel(chosen.0, mistralModel: chosen.1)
            if isRunning, mode.usesTranslator {
                do { try await loadTranslator() } catch { fail(error) }
            }
            refreshModels()
        }
    }

    private func modeChanged() {
        let (mode, pipeline) = (mode, pipeline)
        Task {
            if mode.usesTranslator, isRunning, translatorState != .loaded {
                await pipeline?.setMode(.transcript)
                try? await loadTranslator()
                refreshModels()
            }
            await pipeline?.setMode(mode)
        }
    }

    private func loadClassifier() async throws {
        phase = .preparing(String(localized: "Modèle de détection de musique…"), 0)
        classifierState = .loading(0)
        do {
            try await classifier.load { [weak self] fraction in
                Task { @MainActor in self?.report(\.classifierState, String(localized: "Modèle de détection de musique…"), fraction) }
            }
        } catch {
            classifierState = .missing
            throw error
        }
        classifierState = .loaded
    }

    /// Le réglage vient de changer : charge ou libère EmbeddingGemma 2 sans interrompre l'écoute.
    private func musicFilterChanged() {
        let pipeline = pipeline
        let wanted = skipsMusic
        Task {
            if wanted {
                guard isRunning, classifierState != .loaded else { return }
                classifierState = .loading(nil)
                try? await classifier.load()
                await pipeline?.setClassifier(classifier)
            } else {
                await pipeline?.setClassifier(nil)
                await classifier.unload()
            }
            classifierState = .onDisk
            refreshModels()
        }
    }

    private func report(_ state: ReferenceWritableKeyPath<AppModel, ModelState>, _ label: String, _ fraction: Double) {
        // Les rappels de progression arrivent en différé : ne pas écraser un état déjà « chargé ».
        if case .loading = self[keyPath: state] { self[keyPath: state] = .loading(fraction) }
        if case .preparing(let current, _) = phase, current == label { phase = .preparing(label, fraction) }
    }

    /// Charge les modèles sans lancer l'écoute, pour un démarrage immédiat ensuite.
    func preloadModels() {
        guard phase == .idle || isFailed else { return }
        phase = .preparing(String(localized: "Préparation…"), nil)
        tasks.append(
            Task {
                do {
                    try await loadModels()
                    if case .preparing = phase { phase = .idle }
                    idleSince = Date()
                } catch is CancellationError {
                } catch {
                    phase = .failed(error.localizedDescription)
                    refreshModels()
                }
            })
    }

    /// Rend la mémoire des modèles ; ils restent sur le disque.
    func unloadModels() {
        guard !isRunning else { return }
        Task {
            await transcriber.unload()
            await translator.unload()
            await classifier.unload()
            refreshModels()
        }
    }

    /// Relit l'état réel : en mémoire, sur le disque, ou absent.
    func refreshModels() {
        Task {
            let loaded = (await transcriber.isLoaded, await translator.isLoaded)
            let directories = (transcriberModel.directory, translatorModel.directory)
            let bytes = await Task.detached {
                (directories.0.flatMap(ModelStorage.diskBytes(at:)), directories.1.flatMap(ModelStorage.diskBytes(at:)))
            }.value
            transcriberBytes = bytes.0
            translatorBytes = bytes.1
            let classifierLoaded = await classifier.isLoaded
            classifierBytes = await Task.detached { ModelStorage.diskBytes(at: ModelStorage.classifierDirectory) }.value
            if case .loading = classifierState {} else {
                classifierState = classifierLoaded ? .loaded : classifierBytes == nil ? .missing : .onDisk
            }
            if case .loading = transcriberState {} else {
                transcriberState = transcriberModel.isLocal
                    ? (loaded.0 ? .loaded : bytes.0 == nil ? .missing : .onDisk)
                    : .external(transcriberModel.isRemote ? String(localized: "En ligne") : String(localized: "Système"))
            }
            if case .loading = translatorState {} else {
                translatorState = translatorModel.isLocal
                    ? (loaded.1 ? .loaded : bytes.1 == nil ? .missing : .onDisk)
                    : .external(translatorModel.isRemote ? String(localized: "En ligne") : String(localized: "Système"))
            }
            refreshMemory()
        }
    }

    func refreshMemory() {
        let bytes = ModelStorage.memoryFootprint()
        // Arrondi à 10 Mo : inutile de redessiner pour quelques octets.
        let rounded = bytes / 10_485_760 * 10_485_760
        if rounded != memoryBytes { memoryBytes = rounded }
    }

    var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    private func run(_ segmenter: any Segmenting) throws {
        let pipeline = LivePipeline(segmenter: segmenter, translator: translator, source: source, target: target)
        self.pipeline = pipeline
        keptTermsChanged()
        if skipsMusic {
            let classifier = classifier
            Task { await pipeline.setClassifier(classifier) }
        }
        snapshot = SubtitleSnapshot()
        sessionOffset += 1_000_000
        heardAudio = false

        // Une file et un seul lecteur : avec une tâche par morceau, deux morceaux de son pouvaient se
        // croiser avant d'atteindre la transcription, et la phrase arrivait hachée.
        let (audio, feed) = AsyncStream.makeStream(of: [Float].self)
        capture.onSamples = { [weak self] samples in
            var peak: Float = 0
            for sample in samples { peak = max(peak, abs(sample)) }
            feed.yield(samples)
            Task { @MainActor in self?.heard(peak) }
        }
        tasks.append(Task { for await samples in audio { await pipeline.append(samples) } })
        try capture.start()

        tasks.append(
            Task { [weak self] in
                for await snapshot in pipeline.snapshots { self?.record(snapshot) }
            })
        tasks.append(
            Task { [weak self] in
                while !Task.isCancelled {
                    let began = ContinuousClock.now
                    do {
                        try await pipeline.tick()
                    } catch {
                        self?.fail(error)
                        return
                    }
                    let period = Duration.seconds(self?.isResponsive ?? true ? pipeline.period : 0.5)
                    let rest = period - (ContinuousClock.now - began)
                    if rest > .zero { try? await Task.sleep(for: rest) }
                }
            })
        phase = .running
        refreshOverlay()
    }

    private func record(_ snapshot: SubtitleSnapshot) {
        self.snapshot = snapshot
        for line in snapshot.lines where !(line.translation.isEmpty && line.source.isEmpty) {
            let entry = SubtitleLine(
                id: sessionOffset + line.id, source: line.source, translation: line.translation, isSettled: line.isSettled)
            // Une phrase déjà notée revient quand sa traduction se termine : elle est parmi les dernières.
            if let index = history.suffix(8).firstIndex(where: { $0.id == entry.id }) {
                if history[index] != entry { history[index] = entry }
            } else {
                history.append(entry)
            }
        }
    }

    func clearHistory() { history = [] }

    /// Le texte de la séance, une phrase par ligne, pour le partage.
    var transcriptText: String {
        history.map { $0.translation.isEmpty ? $0.source : $0.translation }.joined(separator: "\n")
    }

    private func fail(_ error: Error) {
        stop()
        phase = .failed(error.localizedDescription)
    }

    private func heard(_ peak: Float) {
        meter.update(peak)
        if peak > 0.002, !heardAudio { heardAudio = true }
    }

    func stop() {
        capture.stop()
        capture.onSamples = nil
        tasks.forEach { $0.cancel() }
        tasks = []
        pipeline = nil
        // Un chargement annulé laisserait un état « en cours » affiché pour toujours.
        if case .loading = transcriberState { transcriberState = .missing }
        if case .loading = translatorState { translatorState = .missing }
        refreshModels()
        refreshOverlay(running: false)
        meter.update(0)
        phase = .idle
        idleSince = Date()
    }

    /// Pousse les options de traduction vers le pipeline en cours.
    private func keptTermsChanged() {
        guard let pipeline else { return }
        let terms = keptTerms.split(whereSeparator: { ",;\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let corrects = correctsTranscript
        let isolates = isolatesVoice
        let follows = followsSpeed
        let mode = mode
        Task {
            await pipeline.setMode(mode)
            await pipeline.setIsolatesVoice(isolates)
            await pipeline.setFollowsSpeed(follows)
            await pipeline.setKeptTerms(terms)
            await pipeline.setCorrectsTranscript(corrects)
        }
    }

    private func languagesChanged() {
        guard let pipeline else { return }
        let (source, target) = (source, target)
        Task { await pipeline.setLanguages(source: source, target: target) }
    }

    func resetOverlayPosition() { overlay.resetPosition() }

    private func refreshOverlay(running: Bool? = nil) {
        if running ?? isRunning || isPreviewing { overlay.show() } else { overlay.hide() }
    }

    /// La fenêtre vient d'être redimensionnée à la souris : on mémorise sa taille sans la lui réimposer,
    /// sinon largeur puis hauteur seraient appliquées l'une après l'autre et le cadre sauterait.
    func resizeOverlay(width: Double, height: Double) {
        followsSettings = false
        overlayWidth = width
        overlayHeight = height
        followsSettings = true
    }

    private var followsSettings = true

    private func applyOverlaySize() {
        if followsSettings { overlay.applySize() }
    }
}

enum ModelState: Equatable {
    case missing
    case onDisk
    case loading(Double?)
    case loaded
    /// Moteur que l'app ne charge pas elle-même : modèle du système ou service en ligne.
    case external(String)
}

/// Niveau sonore récent (0…1), la preuve visible que l'app entend le son du Mac.
@MainActor
final class AudioMeter: ObservableObject {
    @Published private(set) var level: Double = 0
    /// Niveau rapporté à la moyenne des dernières secondes : il bat avec le rythme même quand le son
    /// est fort en continu, là où `level` resterait collé au maximum.
    @Published private(set) var pulse: Double = 0
    private var average: Double = 0

    func update(_ peak: Float) {
        let raw = Double(peak)
        average = raw == 0 ? 0 : average * 0.97 + raw * 0.03
        let beat = average > 0.0005 ? min(1, max(0, raw / (average * 1.8))) : 0
        let nextPulse = max(beat, pulse * 0.55)
        pulse = nextPulse < 0.01 ? 0 : nextPulse
        let next = max(Double(min(1, peak * 3)), level * 0.7)
        let rounded = next < 0.01 ? 0 : next
        if rounded != level { level = rounded }
    }
}
