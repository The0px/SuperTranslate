import AVFoundation
import Foundation
import Speech

/// Ce qu'un moteur de transcription doit fournir au pipeline, qu'il retranscrive un tampon
/// (Cohere) ou qu'il écoute en continu (Apple).
public protocol Segmenting: Actor {
    func setLanguage(_ language: SourceLanguage)
    func reset()
    func keepTail(_ seconds: Double)
    func append(_ samples: [Float])
    func step() async throws -> SegmenterOutput
    func setFollowsSpeed(_ enabled: Bool)
    /// Noms et termes à reconnaître en priorité.
    func setKeptTerms(_ terms: [String])
    /// Temps idéal entre deux `step`, en secondes.
    nonisolated var period: Double { get }
}

extension Segmenting {
    /// Les moteurs en flux continu rendent leurs phrases eux-mêmes : rien à resserrer.
    public func setFollowsSpeed(_ enabled: Bool) {}
    public func setKeptTerms(_ terms: [String]) {}
    public nonisolated var period: Double { 0.15 }
}

extension StreamingSegmenter: Segmenting {}

/// Reconnaissance vocale d'Apple, intégrée à macOS. C'est un vrai moteur en flux continu : il reçoit
/// le son au fil de l'eau et rend un texte provisoire, puis des phrases définitives.
public actor AppleSegmenter: Segmenting {
    private var language: SourceLanguage
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var reader: Task<Void, Never>?
    private var failure: Error?

    private var finals: [String] = []
    private var volatile = ""
    private var lastPartial = ""
    /// Sons reçus avant que le moteur soit prêt.
    private var pending: [Float] = []
    private var level: Float = 0

    private static let inputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let silenceRMS: Float = 0.004

    public init(language: SourceLanguage) {
        self.language = language
    }

    /// Télécharge au besoin le modèle de la langue, géré par macOS.
    public static func prepare(language: SourceLanguage, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let transcriber = try await makeTranscriber(language)
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
        let observation = request.progress.observe(\.fractionCompleted) { value, _ in progress?(value.fractionCompleted) }
        defer { observation.invalidate() }
        try await request.downloadAndInstall()
    }

    private static func makeTranscriber(_ language: SourceLanguage) async throws -> SpeechTranscriber {
        // Pas de détection de langue chez Apple : « automatique » retombe sur l'anglais.
        let wanted = Locale(identifier: language == .auto ? "en-US" : language.localeIdentifier)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw AppleEngineError.unsupportedLanguage(language.label)
        }
        return SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
    }

    public func setLanguage(_ language: SourceLanguage) {
        guard language != self.language else { return }
        self.language = language
        reset()
    }

    public func reset() {
        input?.finish()
        reader?.cancel()
        (input, reader, analyzer, converter) = (nil, nil, nil, nil)
        (finals, volatile, lastPartial, pending) = ([], "", "", [])
    }

    /// Le moteur gère lui-même sa mémoire du son : rien à couper.
    public func keepTail(_ seconds: Double) {}

    public func append(_ samples: [Float]) {
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        let rms = samples.isEmpty ? 0 : (sum / Float(samples.count)).squareRoot()
        // Lissage court : un silence d'une seconde doit se voir, pas un creux entre deux mots.
        level = max(rms, level * 0.9)
        guard input != nil else {
            pending.append(contentsOf: samples)
            if pending.count > 16_000 * 10 { pending.removeFirst(pending.count - 16_000 * 10) }
            return
        }
        feed(samples)
    }

    public func step() async throws -> SegmenterOutput {
        if let failure { throw failure }
        if analyzer == nil { try await start() }
        var out = SegmenterOutput()
        out.committed = finals
        finals = []
        if !out.committed.isEmpty || volatile != lastPartial {
            lastPartial = volatile
            out.partial = volatile
            // Le dernier mot du texte provisoire est celui qu'Apple révise le plus souvent.
            out.stable = volatile.split(separator: " ").dropLast().joined(separator: " ")
        }
        let quiet = level < silenceRMS
        out.isSilent = quiet && volatile.isEmpty && out.committed.isEmpty
        out.isWordless = !quiet && volatile.isEmpty && out.committed.isEmpty
        return out
    }

    private func start() async throws {
        let transcriber = try await Self.makeTranscriber(language)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) ?? Self.inputFormat
        converter = format == Self.inputFormat ? nil : AVAudioConverter(from: Self.inputFormat, to: format)
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        try await analyzer.start(inputSequence: stream)
        self.analyzer = analyzer
        input = continuation
        reader = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    await self?.receive(String(result.text.characters), isFinal: result.isFinal)
                }
            } catch {
                await self?.fail(error)
            }
        }
        let waiting = pending
        pending = []
        feed(waiting)
    }

    private func receive(_ text: String, isFinal: Bool) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            if !text.isEmpty { finals.append(text) }
            volatile = ""
        } else {
            volatile = text
        }
    }

    private func fail(_ error: Error) {
        if !(error is CancellationError) { failure = error }
    }

    private func feed(_ samples: [Float]) {
        guard !samples.isEmpty, let input,
            let buffer = AVAudioPCMBuffer(pcmFormat: Self.inputFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
        }
        guard let converter else {
            input.yield(AnalyzerInput(buffer: buffer))
            return
        }
        let ratio = converter.outputFormat.sampleRate / Self.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(samples.count) * ratio) + 16
        guard let converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, converted.frameLength > 0 { input.yield(AnalyzerInput(buffer: converted)) }
    }
}

public enum AppleEngineError: Error, LocalizedError {
    case unsupportedLanguage(String)
    case missingTranslation(String)
    case modelUnavailable

    public var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let name): String(localized: "Apple ne transcrit pas cette langue : \(name).")
        case .missingTranslation(let pair):
            String(localized: "Langues de traduction Apple à télécharger (\(pair)) : Réglages Système > Général > Langue et région > Langues de traduction.")
        case .modelUnavailable: String(localized: "Apple Intelligence n'est pas disponible ou pas activé sur ce Mac.")
        }
    }
}
