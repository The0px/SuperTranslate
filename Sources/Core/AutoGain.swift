import Foundation

/// Remonte un son trop faible au niveau qu'attend la transcription. N'agit que sur notre copie
/// de l'audio : le volume entendu ne change pas.
struct AutoGain {
    /// Niveau des passages les plus forts récemment entendus.
    private var level: Float = 0
    private var gain: Float = 1

    private let target: Float = 0.06
    private let maxGain: Float = 30
    /// En dessous, c'est du souffle : l'amplifier ferait transcrire du bruit.
    private let floor: Float = 0.0008

    mutating func process(_ samples: [Float], sampleRate: Double = 16_000) -> [Float] {
        guard !samples.isEmpty else { return samples }
        var sum: Float = 0
        for s in samples { sum += s * s }
        let rms = (sum / Float(samples.count)).squareRoot()
        // Le niveau retombe de moitié en 4 s : une pause entre deux phrases ne fait pas pomper le gain.
        let decay = Float(pow(0.5, Double(samples.count) / sampleRate / 4))
        level = max(rms, level * decay)
        let wanted = level > floor ? min(max(target / level, 1), maxGain) : 1
        // Baisse rapide pour ne pas saturer une voix qui revient fort, montée lente.
        gain += (wanted - gain) * (wanted < gain ? 0.6 : 0.2)
        guard gain > 1.05 else { return samples }
        return samples.map { max(-1, min(1, $0 * gain)) }
    }
}
