import Foundation

/// Voxtral Realtime par l'API de Mistral : le son part en continu par WebSocket et le texte revient
/// mot après mot, sans jamais être corrigé après coup. Le son quitte donc le Mac.
public actor MistralSegmenter: Segmenting {
    /// Identifiant de la doc et son alias, essayés avant les autres modèles temps réel du compte.
    private static let knownModels = ["voxtral-mini-transcribe-realtime-3", "voxtral-mini-transcribe-realtime-3-0"]
    private var candidates: [String] = []
    private var attempt = 0

    private var language: SourceLanguage
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var isReady = false
    private var failure: Error?

    /// Texte reçu qui n'a pas encore été rendu comme phrase terminée.
    private var text = ""
    private var lastPartial = ""
    /// Sons en attente d'envoi, regroupés par blocs de 100 ms.
    private var pending: [Float] = []
    private var level: Float = 0
    private var quietSince: Date?

    private let silenceRMS: Float = 0.004
    private static let chunk = 1_600

    public init(language: SourceLanguage) {
        self.language = language
    }

    public func setLanguage(_ language: SourceLanguage) {
        guard language != self.language else { return }
        self.language = language
        reset()
    }

    public func reset() {
        if isReady { send(["type": "input_audio.end"]) }
        reader?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
        (socket, reader, isReady) = (nil, nil, false)
        (text, lastPartial, pending) = ("", "", [])
    }

    /// Le serveur garde lui-même le son : rien à couper ici.
    public func keepTail(_ seconds: Double) {}

    public func append(_ samples: [Float]) {
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        let rms = samples.isEmpty ? 0 : (sum / Float(samples.count)).squareRoot()
        level = max(rms, level * 0.9)
        quietSince = level < silenceRMS ? (quietSince ?? Date()) : nil
        pending.append(contentsOf: samples)
        // Pas encore connecté : on garde au plus dix secondes, le reste serait hors sujet à l'arrivée.
        if !isReady, pending.count > 160_000 { pending.removeFirst(pending.count - 160_000) }
        flush()
    }

    public func step() async throws -> SegmenterOutput {
        if let failure { throw failure }
        if socket == nil { try await connect() }
        var out = SegmenterOutput()
        let quiet = quietSince.map { -$0.timeIntervalSinceNow > 1 } ?? false
        out.committed = takeSentences(all: quiet)
        if !out.committed.isEmpty || text != lastPartial {
            lastPartial = text
            out.partial = text.trimmingCharacters(in: .whitespaces)
            // Voxtral ne revient jamais sur un mot envoyé : tout le texte reçu est sûr.
            out.stable = out.partial ?? ""
        }
        let empty = text.trimmingCharacters(in: .whitespaces).isEmpty && out.committed.isEmpty
        out.isSilent = level < silenceRMS && empty
        out.isWordless = level >= silenceRMS && empty
        return out
    }

    // MARK: - Découpage

    /// Sort les phrases terminées du texte reçu. `all` : un silence vient de passer, le reste part aussi.
    private func takeSentences(all: Bool) -> [String] {
        var sentences: [String] = []
        while let end = Self.sentenceEnd(in: text) {
            sentences.append(String(text[..<end]).trimmingCharacters(in: .whitespaces))
            text = String(text[end...])
        }
        let rest = text.trimmingCharacters(in: .whitespaces)
        if all, !rest.isEmpty {
            sentences.append(rest)
            text = ""
        }
        return sentences.filter { !$0.isEmpty }
    }

    /// Fin de la première phrase complète : un point suivi d'une espace, ou une virgule si la phrase
    /// s'éternise. Le dernier signe reçu ne compte pas, la suite peut encore le prolonger (« 3.5 »).
    private static func sentenceEnd(in text: String) -> String.Index? {
        var index = text.startIndex
        var length = 0
        while index < text.endIndex {
            let next = text.index(after: index)
            length += 1
            if next < text.endIndex, text[next] == " " {
                let mark = text[index]
                if ".?!…。？！".contains(mark), length > 12 { return next }
                if ",;:".contains(mark), length > 90 { return next }
            }
            index = next
        }
        return nil
    }

    // MARK: - Connexion

    private func connect() async throws {
        guard let key = MistralKey.read() else { throw MistralError.missingKey }
        if candidates.isEmpty {
            let listed = (try? await MistralModels.realtime()) ?? []
            candidates = Self.knownModels + listed.filter { !Self.knownModels.contains($0) }
        }
        // Un autre appel a pu connecter pendant la lecture de la liste.
        guard socket == nil else { return }
        var request = URLRequest(
            url: URL(string: "wss://api.mistral.ai/v1/audio/transcriptions/realtime?model=\(candidates[attempt])")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        self.socket = socket
        socket.resume()
        reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    guard case .string(let message) = try await socket.receive() else { continue }
                    await self?.receive(message)
                }
            } catch {
                await self?.fail(error)
            }
        }
    }

    private func receive(_ message: String) {
        guard let event = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any],
            let type = event["type"] as? String
        else { return }
        switch type {
        case "session.created":
            var session: [String: Any] = [
                "audio_format": ["encoding": "pcm_s16le", "sample_rate": 16_000],
                // Délai le plus court qui reste précis d'après la doc ; plus bas, les mots sortent faux.
                "target_streaming_delay_ms": 480,
            ]
            if language != .auto { session["language"] = language.rawValue }
            send(["type": "session.update", "session": session])
            isReady = true
            flush()
        case "transcription.text.delta":
            if let delta = event["text"] as? String { text += delta }
        case "error":
            let detail = event["error"] as? [String: Any]
            let reason = (detail?["message"] as? String) ?? String(describing: detail?["message"] ?? "")
            failure = MistralError.closed(reason)
        default:
            break
        }
    }

    private func fail(_ error: Error) {
        guard !(error is CancellationError), socket != nil else { return }
        let code = (socket?.response as? HTTPURLResponse)?.statusCode
        guard let code, code != 101, !isReady else {
            failure = MistralError.closed(error.localizedDescription)
            return
        }
        // Refusé à la connexion : la clé est mauvaise, ou ce modèle n'est pas ouvert à ce compte.
        if code == 401 {
            failure = MistralError.http(401, "")
        } else if attempt + 1 < candidates.count {
            attempt += 1
            reader = nil
            socket = nil
        } else {
            failure = MistralError.realtimeRefused(code, candidates)
        }
    }

    private func flush() {
        guard isReady else { return }
        while pending.count >= Self.chunk {
            let block = pending.prefix(Self.chunk)
            pending.removeFirst(Self.chunk)
            var bytes = Data(capacity: block.count * 2)
            for sample in block {
                var value = Int16(max(-1, min(1, sample)) * 32_767).littleEndian
                withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) }
            }
            send(["type": "input_audio.append", "audio": bytes.base64EncodedString()])
        }
    }

    private func send(_ message: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: message),
            let json = String(data: data, encoding: .utf8)
        else { return }
        socket.send(.string(json)) { _ in }
    }
}
