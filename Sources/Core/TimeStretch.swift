import Accelerate

/// Ralentit la parole sans changer la hauteur de la voix (WSOLA). Les modèles de transcription ont appris
/// sur de la parole à vitesse normale : une vidéo lue en ×2 leur est rendue à son débit d'origine.
enum TimeStretch {
    /// - Parameter rate: durée d'origine sur durée rendue ; 0,5 double la longueur. 1 ou plus : rien n'est fait.
    static func slow(_ samples: [Float], rate: Double, sampleRate: Int = 16_000) -> [Float] {
        let window = sampleRate / 40
        let hop = window / 2
        // ± 10 ms : assez pour recaler une période de voix grave.
        let search = sampleRate / 100
        guard rate < 1, samples.count > window * 4 else { return samples }

        let step = Double(hop) * rate
        let frames = Int(Double(samples.count - window - search) / step)
        guard frames > 1 else { return samples }
        var weights = [Float](repeating: 0, count: window)
        vDSP_hann_window(&weights, vDSP_Length(window), Int32(vDSP_HANN_DENORM))
        var out = [Float](repeating: 0, count: frames * hop + window)
        var frame = [Float](repeating: 0, count: window)
        let last = samples.count - window
        var previous = 0

        samples.withUnsafeBufferPointer { input in
            for index in 0..<frames {
                let ideal = Int(Double(index) * step)
                var best = ideal
                // La suite naturelle de la tranche précédente : on cherche, autour de la position voulue,
                // la tranche qui lui ressemble le plus, pour que le recouvrement ne crée pas d'écho.
                let target = previous + hop
                if index > 0, target <= last {
                    var bestScore = -Float.infinity
                    var candidate = max(0, ideal - search)
                    let end = min(last, ideal + search)
                    while candidate <= end {
                        var score: Float = 0
                        vDSP_dotpr(input.baseAddress! + candidate, 1, input.baseAddress! + target, 1, &score, vDSP_Length(hop))
                        if score > bestScore { bestScore = score; best = candidate }
                        candidate += 2
                    }
                }
                best = min(best, last)
                vDSP_vmul(input.baseAddress! + best, 1, weights, 1, &frame, 1, vDSP_Length(window))
                out.withUnsafeMutableBufferPointer { output in
                    vDSP_vadd(output.baseAddress! + index * hop, 1, frame, 1, output.baseAddress! + index * hop, 1, vDSP_Length(window))
                }
                previous = best
            }
        }
        return out
    }
}
