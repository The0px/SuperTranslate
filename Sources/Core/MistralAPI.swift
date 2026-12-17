import Foundation
import os
import Security

/// Clé d'API Mistral, gardée dans le trousseau du Mac : jamais dans les réglages ni dans un fichier.
public enum MistralKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.supertranslate.mistral",
        kSecAttrAccount as String: "api-key",
    ]

    public static func read() -> String? {
        var item: CFTypeRef?
        let wanted = query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 }
        guard SecItemCopyMatching(wanted as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Une clé vide efface celle qui est enregistrée.
    public static func save(_ key: String) {
        SecItemDelete(query as CFDictionary)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Lisible seulement Mac déverrouillé, jamais copiée vers iCloud ni vers un autre appareil.
        let protection: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        SecItemAdd(query.merging(protection) { $1 } as CFDictionary, nil)
    }

    public static var exists: Bool { read() != nil }
}

public enum MistralError: Error, LocalizedError {
    case missingKey
    case http(Int, String)
    case closed(String)
    case realtimeRefused(Int, [String])

    public var errorDescription: String? {
        switch self {
        case .missingKey: String(localized: "Clé d'API Mistral manquante : ajoutez-la dans les réglages.")
        case .http(401, _): String(localized: "Clé d'API Mistral refusée.")
        case .http(429, _): String(localized: "Limite de l'API Mistral atteinte, réessayez dans un instant.")
        case .http(let code, let body): String(localized: "Erreur \(String(code)) de l'API Mistral. \(String(body.prefix(160)))")
        case .closed(let reason): String(localized: "Connexion à Mistral interrompue. \(reason)")
        case .realtimeRefused(let code, let tried):
            String(localized: "Mistral refuse la transcription en temps réel avec cette clé (erreur \(String(code))). Vérifiez que votre offre y donne accès. Modèles essayés : \(tried.joined(separator: ", ")).")
        }
    }
}

/// Liste des modèles du compte, lue sur l'API : elle suit les sorties et les retraits de Mistral.
public enum MistralModels {
    /// Identifiants des modèles capables de converser, triés.
    public static func chat() async throws -> [String] {
        try await list().filter(\.chats).map(\.id)
    }

    /// Modèles de transcription en temps réel du compte, le plus récent d'abord.
    static func realtime() async throws -> [String] {
        let ids = try await list().map(\.id).filter { $0.contains("realtime") && $0.contains("transcribe") }
        // « latest » suit la version courante ; sinon l'ordre alphabétique inverse met la plus récente en tête.
        return ids.filter { $0.contains("latest") } + ids.filter { !$0.contains("latest") }.reversed()
    }

    private static func list() async throws -> [(id: String, chats: Bool)] {
        guard let key = MistralKey.read() else { throw MistralError.missingKey }
        var request = URLRequest(url: URL(string: "https://api.mistral.ai/v1/models")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw MistralError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let models = json?["data"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        return models.compactMap { model -> (id: String, chats: Bool)? in
            guard let id = model["id"] as? String, seen.insert(id).inserted else { return nil }
            // Sans indication de capacité, on garde le modèle plutôt que de le cacher à tort.
            return (id, (model["capabilities"] as? [String: Any])?["completion_chat"] as? Bool ?? true)
        }
        .sorted { $0.id < $1.id }
    }
}

/// Modèles de texte de Mistral, par l'API.
enum MistralChat {
    typealias Message = [String: String]

    private static let endpoint = URL(string: "https://api.mistral.ai/v1/chat/completions")!

    /// Émet le texte au fil de la génération. `prefix` : début de réponse imposé, que le modèle prolonge.
    /// Réglages de raisonnement essayés dans l'ordre : sans raisonnement d'abord (le direct n'attend pas),
    /// puis le plus faible pour les modèles qui raisonnent toujours, puis rien pour ceux qui l'ignorent.
    private static let efforts: [String?] = ["none", "low", nil]
    /// Réglage retenu pour chaque modèle, une fois qu'une requête est passée.
    private static let accepted = OSAllocatedUnfairLock(initialState: [String: Int]())

    static func stream(model: String, messages: [Message], prefix: String? = nil, maxTokens: Int) async throws
        -> AsyncThrowingStream<String, Error>
    {
        guard let key = MistralKey.read() else { throw MistralError.missingKey }
        var turns: [[String: Any]] = messages
        if let prefix, !prefix.isEmpty {
            turns.append(["role": "assistant", "content": prefix, "prefix": true])
        }
        var choice = accepted.withLock { $0[model] } ?? 0
        while true {
            var body: [String: Any] = ["model": model, "messages": turns, "stream": true, "temperature": 0]
            // Un modèle qui raisonne dépense ses jetons à réfléchir avant d'écrire : il lui faut de la marge.
            body["max_tokens"] = efforts[choice] == "none" ? maxTokens : maxTokens + 1500
            if let effort = efforts[choice] { body["reasoning_effort"] = effort }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                var text = ""
                for try await line in bytes.lines { text += line }
                // Paramètre refusé par ce modèle : on essaie le réglage suivant.
                if [400, 422].contains(http.statusCode), choice + 1 < efforts.count {
                    choice += 1
                    continue
                }
                throw MistralError.http(http.statusCode, text)
            }
            let kept = choice
            accepted.withLock { $0[model] = kept }
            return pieces(of: bytes)
        }
    }

    private static func pieces(of bytes: URLSession.AsyncBytes) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                            let choices = json["choices"] as? [[String: Any]],
                            let delta = choices.first?["delta"] as? [String: Any]
                        else { continue }
                        // Les modèles à raisonnement envoient une liste de morceaux : seul le texte de la
                        // réponse est gardé, pas la réflexion.
                        if let text = delta["content"] as? String {
                            if !text.isEmpty { continuation.yield(text) }
                        } else if let chunks = delta["content"] as? [[String: Any]] {
                            for chunk in chunks where chunk["type"] as? String == "text" {
                                if let text = chunk["text"] as? String, !text.isEmpty { continuation.yield(text) }
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func complete(model: String, messages: [Message], maxTokens: Int) async throws -> String {
        var text = ""
        for try await piece in try await stream(model: model, messages: messages, maxTokens: maxTokens) { text += piece }
        return text
    }
}
