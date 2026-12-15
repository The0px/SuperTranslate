import AVFoundation
import AudioToolbox

/// Isole la voix dans la copie du son envoyée à la transcription, avec l'effet d'isolation vocale
/// d'Apple. Ce qui sort des haut-parleurs n'est pas touché : on ne traite que notre copie.
public final class VoiceEnhancer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let input: AVAudioFormat
    private let output: AVAudioFormat

    /// - Parameter sampleRate: celui de l'audio reçu et rendu (mono).
    public init(sampleRate: Double = 16_000, strength: Double = 1) throws {
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        let effect = AVAudioUnitEffect(audioComponentDescription: description)
        // 16 kHz de bout en bout : à 48 kHz l'effet, rendu hors temps réel, ne sort que du silence.
        input = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        output = input
        let working = input
        engine.attach(player)
        engine.attach(effect)
        engine.connect(player, to: effect, format: working)
        engine.connect(effect, to: engine.mainMixerNode, format: working)
        try engine.enableManualRenderingMode(.offline, format: output, maximumFrameCount: 8192)
        AudioUnitSetParameter(
            effect.audioUnit, kAUSoundIsolationParam_SoundToIsolate, kAudioUnitScope_Global, 0,
            AudioUnitParameterValue(kAUSoundIsolationSoundType_Voice), 0)
        AudioUnitSetParameter(
            effect.audioUnit, kAUSoundIsolationParam_WetDryMixPercent, kAudioUnitScope_Global, 0, AudioUnitParameterValue(strength * 100), 0)
        try engine.start()
        player.play()
    }

    /// Rend autant d'échantillons qu'il en reçoit ; la voix sort avec un léger retard, propre à l'effet.
    public func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)),
            let rendered = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 8192)
        else { return samples }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        player.scheduleBuffer(buffer)

        var result: [Float] = []
        result.reserveCapacity(samples.count)
        while result.count < samples.count {
            let wanted = AVAudioFrameCount(min(8192, samples.count - result.count))
            // En cas d'échec de l'effet, mieux vaut le son brut qu'un trou dans la transcription.
            guard (try? engine.renderOffline(wanted, to: rendered)) == .success, rendered.frameLength > 0 else {
                return samples
            }
            result.append(contentsOf: UnsafeBufferPointer(start: rendered.floatChannelData![0], count: Int(rendered.frameLength)))
        }
        return result
    }
}
