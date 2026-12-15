import Foundation
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLMCommon
import MLXVLM
import Tokenizers

public enum AudioKind: String, Sendable {
    case speech, music, noise
}

public struct AudioVerdict: Sendable {
    public let kind: AudioKind
    /// Similarité cosinus avec chaque étiquette, pour le réglage et le diagnostic.
    public let scores: [AudioKind: Float]
}

/// Reconnaît parole, musique et bruit en comparant l'extrait audio à des descriptions en texte :
/// EmbeddingGemma 2 place les deux dans le même espace vectoriel.
public actor AudioClassifier {
    public static let modelID = "mlx-community/embeddinggemma-2-4bit"

    private var model: (any MultimodalEmbedding)?
    private var labels: [(kind: AudioKind, vector: [Float])] = []

    /// Plusieurs formulations par classe : la moyenne est plus stable qu'une seule phrase.
    private static let descriptions: [AudioKind: [String]] = [
        .speech: ["a person speaking", "someone talking", "spoken words, a voice giving a talk"],
        .music: ["music", "a song with instruments", "instrumental music playing"],
        .noise: ["background noise", "silence", "sound effects without any voice"],
    ]

    public init() {}

    public func load(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard model == nil else { return }
        var configuration = ModelConfiguration(id: Self.modelID)
        // L'encodeur d'images ne sert à rien ici et pèserait en mémoire.
        configuration.excludedComponents = [.vision]
        let loaded = try await MultimodalEmbeddingFactory.shared.loadContainer(
            from: #hubDownloader(HubClient(host: HubClient.defaultHost, tokenProvider: .none)),
            using: #huggingFaceTokenizerLoader(),
            configuration: configuration
        ) { p in progress?(p.fractionCompleted) }
        var labels: [(AudioKind, [Float])] = []
        for (kind, texts) in Self.descriptions {
            let vectors = try await loaded.embed(texts.map { EmbeddingInput([.text($0)]) }, task: .none)
            labels.append((kind, Self.mean(vectors)))
        }
        self.labels = labels
        model = loaded
    }

    public var isLoaded: Bool { model != nil }

    public func unload() {
        model = nil
        labels = []
        Memory.clearCache()
    }

    /// - Parameter samples: mono, 16 kHz.
    public func classify(_ samples: [Float]) async throws -> AudioVerdict {
        guard let model else { throw ClassifierError.notLoaded }
        let vector = try await model.embed(
            [EmbeddingInput([.audio(.array(MLXArray(samples)))])], task: .none)[0]
        var scores: [AudioKind: Float] = [:]
        for label in labels {
            scores[label.kind] = zip(vector, label.vector).reduce(0) { $0 + $1.0 * $1.1 }
        }
        let best = scores.max { $0.value < $1.value }?.key ?? .speech
        return AudioVerdict(kind: best, scores: scores)
    }

    private static func mean(_ vectors: [[Float]]) -> [Float] {
        var sum = [Float](repeating: 0, count: vectors[0].count)
        for vector in vectors { for (i, value) in vector.enumerated() { sum[i] += value } }
        let norm = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return sum.map { $0 / max(norm, 1e-9) }
    }
}

public enum ClassifierError: Error { case notLoaded }
