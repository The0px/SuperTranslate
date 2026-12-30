import CoreML
import FluidAudio
import Foundation

public struct TimedWord: Sendable, Equatable {
    public let text: String
    public let start: Double
    public let end: Double
}

public struct Transcript: Sendable {
    public let text: String
    /// Vide si les têtes d'alignement ne sont pas chargées.
    public let words: [TimedWord]
}

/// Les moteurs de transcription. Cohere Nano est rapide et léger ; le grand modèle comprend mieux les
/// voix difficiles mais pèse dix fois plus lourd ; TinyASR est minuscule, au prix de plus d'erreurs.
public enum TranscriberModel: String, CaseIterable, Identifiable, Sendable {
    case nano, full, tiny, apple, voxtral

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .nano: "Cohere Transcribe 2.0 Nano"
        case .full: "Cohere Transcribe 2.0"
        case .tiny: "TinyASR"
        case .apple: String(localized: "Apple (intégré à macOS)")
        case .voxtral: String(localized: "Voxtral Realtime (API Mistral)")
        }
    }

    /// Vrai si le son quitte le Mac.
    public var isRemote: Bool { self == .voxtral }
    /// Vrai pour les modèles chargés en mémoire par l'app.
    public var isLocal: Bool { isCohere || self == .tiny }
    var isCohere: Bool { self == .nano || self == .full }

    var cohere: CohereAsrConfig.Model {
        switch self {
        case .full: .transcribe2
        case .nano, .tiny, .apple, .voxtral: .transcribe2Nano
        }
    }

    /// Dossier du modèle ; `nil` pour Apple (modèles du système) et Voxtral (en ligne).
    public var directory: URL? {
        if self == .tiny { return TinyModels.directory }
        guard isCohere else { return nil }
        return Transcriber.modelsDirectory.appendingPathComponent(cohere.repo.folderName, isDirectory: true)
    }
}

/// Charge le modèle choisi ; transcrit avec Cohere Transcribe 2.0 en Core ML.
public actor Transcriber {
    private var models: CoherePipeline.LoadedModels?
    private let pipeline = CoherePipeline()
    private let tiny = TinyModels()
    public private(set) var model: TranscriberModel
    private var remoteReady = false

    public init(model: TranscriberModel = .nano) { self.model = model }

    /// Changer de taille libère le modèle chargé : le suivant se charge à la prochaine écoute.
    public func setModel(_ model: TranscriberModel) async {
        guard model != self.model else { return }
        self.model = model
        await unload()
    }

    /// Le moteur qui découpe le son en phrases, selon le modèle choisi.
    public func makeSegmenter(language: SourceLanguage) -> any Segmenting {
        switch model {
        case .apple: AppleSegmenter(language: language)
        case .voxtral: MistralSegmenter(language: language)
        case .tiny: TinySegmenter(models: tiny, language: language)
        case .nano, .full: StreamingSegmenter(transcriber: self, language: language)
        }
    }

    public static var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("SuperTranslate/Models", isDirectory: true)
    }

    public func load(language: SourceLanguage = .en, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if !model.isLocal {
            if model == .apple {
                try await AppleSegmenter.prepare(language: language, progress: progress)
            } else if !MistralKey.exists {
                throw MistralError.missingKey
            }
            remoteReady = true
            return
        }
        if model == .tiny { return try await tiny.load(language: language, progress: progress) }
        guard models == nil else { return }
        // Le modèle peut changer pendant le téléchargement (réglages) : tout ce chargement reste sur
        // celui demandé au départ, et son résultat est jeté s'il n'est plus le bon.
        let wanted = model
        let root = Self.modelsDirectory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = wanted.cohere.repo
        try await ModelHub.download(repo, to: root) { p in progress?(p.fractionCompleted) }
        let dir = root.appendingPathComponent(repo.folderName)
        // Le grand encodeur (16 bits, 4 Go) est deux fois plus rapide sur le GPU que sur le Neural Engine.
        let encoderUnits: MLComputeUnits? = wanted == .full ? .cpuAndGPU : nil
        let loaded = try await CoherePipeline.loadModels(
            encoderDir: dir, decoderDir: dir, vocabDir: dir,
            model: wanted.cohere,
            encoderComputeUnits: encoderUnits,
            // Les têtes d'alignement sont en FP32 : le CPU suffit et évite de réveiller le GPU, réservé à LFM3.
            alignmentComputeUnits: .cpuOnly)
        // La première passe sur le GPU compile le modèle et dure plusieurs secondes : on la fait ici,
        // pendant le chargement, plutôt que sur les premiers mots entendus.
        if wanted == .full {
            _ = try? await pipeline.transcribe(
                audio: [Float](repeating: 0, count: 16_000), models: loaded, language: nil, transcriptMode: .clean)
        }
        guard wanted == model else { throw CancellationError() }
        models = loaded
    }

    public var isLoaded: Bool {
        get async {
            if model == .tiny { return await tiny.isLoaded }
            return model.isLocal ? models != nil : remoteReady
        }
    }

    public func unload() async {
        models = nil
        remoteReady = false
        await tiny.unload()
    }

    /// `samples` : 16 kHz mono, 35 s au plus.
    public func transcribe(_ samples: [Float], language: SourceLanguage) async throws -> Transcript {
        guard let models else { throw CohereAsrError.modelNotFound("modèles non chargés") }
        let result = try await pipeline.transcribe(
            audio: samples, models: models,
            language: language.cohere, transcriptMode: .clean)
        let words = (result.wordTimings ?? []).map {
            TimedWord(text: $0.word, start: $0.startTime, end: $0.endTime)
        }
        return Transcript(text: result.text.trimmingCharacters(in: .whitespacesAndNewlines), words: words)
    }
}
