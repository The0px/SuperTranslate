import CTinyASR
import Foundation

struct TinyWord: Decodable {
    let text: String
    let start: Double
    let end: Double
    /// Vrai s'il se colle au précédent (chinois, japonais).
    let join: Bool?
}

/// Un modèle TinyASR en mémoire. Il ne connaît que les langues de son fichier.
final class TinyRecognizer: @unchecked Sendable {
    fileprivate let handle: OpaquePointer

    fileprivate init(model: URL, vad: URL) throws {
        var reason = [CChar](repeating: 0, count: 512)
        guard let handle = tinyasr_load_file(model.path, vad.path, &reason, reason.count) else {
            throw TinyError.unreadable(String(cString: reason))
        }
        self.handle = handle
        tinyasr_set_threads(handle, TinyModels.threads)
    }

    deinit { tinyasr_free(handle) }
}

/// Une écoute en continu, dans une seule langue. À n'utiliser que depuis un acteur.
final class TinySession {
    private struct Event: Decodable {
        let type: String
        let words: [TinyWord]?
        let open: [TinyWord]?
        let tail: [TinyWord]?
    }

    private let recognizer: TinyRecognizer
    private let handle: OpaquePointer
    private(set) var duration = 0.0

    init(_ recognizer: TinyRecognizer, language: SourceLanguage, terms: [String]) throws {
        var reason = [CChar](repeating: 0, count: 512)
        guard let handle = tinyasr_session_new(recognizer.handle, language.rawValue, nil, 0, 0, &reason, reason.count)
        else { throw TinyError.unreadable(String(cString: reason)) }
        self.recognizer = recognizer
        self.handle = handle
        setTerms(terms)
    }

    deinit { tinyasr_session_free(handle) }

    /// Noms propres et termes rares que le modèle doit préférer quand le son s'en approche.
    func setTerms(_ terms: [String]) {
        tinyasr_session_set_context(handle, terms.joined(separator: ", "), nil, nil, 0)
    }

    /// `committed` : mots définitifs. `open` : ceux de la phrase en cours, `nil` si rien n'a changé.
    func push(_ samples: [Float]) throws -> (committed: [TinyWord], open: [TinyWord]?) {
        duration += Double(samples.count) / Double(StreamingSegmenter.sampleRate)
        guard let json = tinyasr_session_push(handle, samples, samples.count) else { return ([], nil) }
        var committed: [TinyWord] = []
        var open: [TinyWord]?
        for event in try JSONDecoder().decode([Event].self, from: Data(bytes: json, count: strlen(json))) {
            switch event.type {
            case "commit": committed += event.words ?? []
            case "partial": open = (event.open ?? []) + (event.tail ?? [])
            default: break
            }
        }
        return (committed, open)
    }
}

/// Reconnaît la langue parlée : TinyASR, lui, ne la devine jamais.
private final class TinyLanguageDetector: @unchecked Sendable {
    private let handle: OpaquePointer

    init(model: URL, vad: URL) throws {
        let (model, vad) = (try Data(contentsOf: model), try Data(contentsOf: vad))
        let loaded = model.withUnsafeBytes { tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, model.count) }
        guard let loaded else { throw TinyError.unreadable("tinylid") }
        handle = loaded
        _ = vad.withUnsafeBytes { tinylid_set_vad(loaded, $0.bindMemory(to: UInt8.self).baseAddress, vad.count) }
        tinylid_set_threads(loaded, TinyModels.threads)
    }

    deinit { tinylid_free(handle) }

    func detect(_ samples: [Float]) -> TinyModels.Detection? {
        var speech = [Float](repeating: 0, count: samples.count)
        let heard = Double(tinylid_speech(handle, samples, samples.count, &speech)) / Double(StreamingSegmenter.sampleRate)
        let candidates = SourceLanguage.allCases.filter { $0 != .auto }.map(\.rawValue).joined(separator: ",")
        var code = [CChar](repeating: 0, count: 32)
        var probability: Float = 0
        guard heard > 0, tinylid_detect(handle, samples, samples.count, candidates, &code, code.count, &probability) == 1,
            let language = SourceLanguage(rawValue: String(cString: code))
        else { return nil }
        return .init(language: language, probability: probability, speech: heard)
    }
}

/// Télécharge et garde en mémoire les fichiers de TinyASR : un modèle par groupe de langues, environ 35 Mo chacun.
public actor TinyModels {
    struct Detection {
        let language: SourceLanguage
        let probability: Float
        /// Secondes de parole entendues dans l'extrait.
        let speech: Double
    }

    /// Révision figée : un modèle remplacé en ligne ne doit pas changer l'app en silence.
    private static let source = URL(
        string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models/")!
    private static let vad = "silero_vad.onnx"
    private static let languageModel = "tinylid.bin"

    static var directory: URL { Transcriber.modelsDirectory.appendingPathComponent("tinyasr", isDirectory: true) }

    /// Au-delà de deux, le texte n'arrive pas plus tôt : l'attente entre fils ne fait que coûter du processeur.
    fileprivate static let threads: UInt32 = 2

    private var recognizers: [String: TinyRecognizer] = [:]
    private var detector: TinyLanguageDetector?

    var isLoaded: Bool { detector != nil || !recognizers.isEmpty }

    func unload() {
        recognizers = [:]
        detector = nil
    }

    func load(language: SourceLanguage, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if language == .auto {
            // Le modèle de la langue suit dès qu'elle est reconnue.
            _ = try await loadedDetector(progress: progress)
        } else {
            _ = try await recognizer(for: language, progress: progress)
        }
    }

    func recognizer(
        for language: SourceLanguage, progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> TinyRecognizer {
        let name = Self.file(for: language)
        if let loaded = recognizers[name] { return loaded }
        let vad = try await Self.fetch(Self.vad)
        let model = try await Self.fetch(name, progress: progress)
        if let loaded = recognizers[name] { return loaded }
        let loaded = try TinyRecognizer(model: model, vad: vad)
        recognizers[name] = loaded
        return loaded
    }

    /// `nil` si l'extrait ne contient pas de parole.
    func detect(_ samples: [Float]) async throws -> Detection? {
        try await loadedDetector().detect(samples)
    }

    private func loadedDetector(progress: (@Sendable (Double) -> Void)? = nil) async throws -> TinyLanguageDetector {
        if let detector { return detector }
        let vad = try await Self.fetch(Self.vad)
        let model = try await Self.fetch(Self.languageModel, progress: progress)
        if let detector { return detector }
        let loaded = try TinyLanguageDetector(model: model, vad: vad)
        detector = loaded
        return loaded
    }

    private static func file(for language: SourceLanguage) -> String {
        switch language {
        case .auto, .en, .es, .it, .pt: "en-es-it-pt.tzf"
        case .fr, .de: "fr-de.tzf"
        case .nl: "nl-sv-no-da-is-af.tzf"
        case .pl: "pl-cs-sk.tzf"
        case .el, .ar, .ja, .zh, .vi, .ko: "\(language.rawValue).tzf"
        }
    }

    private static func fetch(_ name: String, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let file = directory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) { return file }
        let (archive, response) = try await URLSession.shared.download(
            from: source.appendingPathComponent(name + ".gz"), delegate: DownloadProgress(progress))
        defer { try? FileManager.default.removeItem(at: archive) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TinyError.download(name) }
        guard let data = gunzip(try Data(contentsOf: archive)) else { throw TinyError.unreadable(name) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return file
    }

    /// Foundation ne lit que le flux compressé nu : l'en-tête et la fin du format gzip sont retirés à la main.
    private static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data.prefix(1024))
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var start = 10
        if flags & 4 != 0 { start += 2 + Int(bytes[10]) + Int(bytes[11]) << 8 }
        // Nom du fichier, puis commentaire : deux textes terminés par un zéro.
        for flag: UInt8 in [8, 16] where flags & flag != 0 {
            guard start < bytes.count, let end = bytes[start...].firstIndex(of: 0) else { return nil }
            start = end + 1
        }
        if flags & 2 != 0 { start += 2 }
        guard start < data.count - 8 else { return nil }
        let size = data.suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        let raw = data.subdata(in: data.startIndex + start ..< data.endIndex - 8)
        guard let result = try? (raw as NSData).decompressed(using: .zlib) as Data, result.count == size else { return nil }
        return result
    }
}

private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: (@Sendable (Double) -> Void)?
    private var observation: NSKeyValueObservation?

    init(_ report: (@Sendable (Double) -> Void)?) { self.report = report }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [report] value, _ in report?(value.fractionCompleted) }
    }
}

enum TinyError: Error, LocalizedError {
    case download(String)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .download(let name): String(localized: "Téléchargement de TinyASR impossible (\(name)).")
        case .unreadable(let reason): String(localized: "Modèle TinyASR illisible : \(reason)")
        }
    }
}
