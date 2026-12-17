import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

public enum AudioCaptureError: Error, LocalizedError {
    case coreAudio(String, OSStatus)
    case unsupportedFormat

    public var errorDescription: String? {
        switch self {
        case .coreAudio(let step, let status): return String(localized: "Capture audio impossible (\(step), code \(String(status))).")
        case .unsupportedFormat: return String(localized: "Format audio du système non pris en charge.")
        }
    }
}

/// Capture le son de toutes les apps par un « process tap » Core Audio (macOS 14.4+), sans pilote virtuel
/// ni autorisation d'enregistrement d'écran. Livre du 16 kHz mono.
public final class SystemAudioCapture: @unchecked Sendable {
    /// Appelé hors du fil principal, par blocs d'environ 100 ms.
    public var onSamples: (@Sendable ([Float]) -> Void)?

    private let queue = DispatchQueue(label: "supertranslate.audio", qos: .userInitiated)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var channels = 2
    private var pending: [Float] = []
    private var running = false
    private var listening = false

    private static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    public init() {}

    public func start() throws {
        try queue.sync {
            guard !running else { return }
            do {
                try open()
            } catch {
                close()
                throw error
            }
            running = true
            watchOutputDevice()
        }
    }

    public func stop() {
        queue.sync {
            running = false
            close()
        }
    }

    // MARK: - Mise en place

    private func open() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownProcessObject())
        description.uuid = UUID()
        description.name = "SuperTranslate"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tapID), "création du tap")

        var format = AudioStreamBasicDescription()
        try read(tapID, kAudioTapPropertyFormat, &format, "format du tap")
        guard format.mFormatID == kAudioFormatLinearPCM,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32
        else { throw AudioCaptureError.unsupportedFormat }
        channels = Int(format.mChannelsPerFrame)
        let mono = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: format.mSampleRate, channels: 1, interleaved: false)!
        inputFormat = mono
        converter = AVAudioConverter(from: mono, to: Self.outputFormat)

        // Le tap n'a pas d'horloge : on l'adosse à la sortie par défaut dans un périphérique agrégé privé.
        let outputUID = try Self.defaultOutputUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SuperTranslate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString]
            ],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "périphérique agrégé")
        // Le son arrive à la cadence de la sortie, pas à celle qu'annonce le tap : sur une sortie réglée
        // à 96 kHz, se fier au tap (48 kHz) rendait la parole deux fois plus lente et plus grave.
        var rate = Float64(0)
        if (try? read(aggregateID, kAudioDevicePropertyNominalSampleRate, &rate, "cadence")) != nil, rate > 0,
            rate != format.mSampleRate
        {
            let actual = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
            inputFormat = actual
            converter = AVAudioConverter(from: actual, to: Self.outputFormat)
        }
        LivePipeline.trace("capture : tap \(Int(format.mSampleRate)) Hz, sortie \(Int(rate)) Hz")
        // La cadence de la sortie peut changer en cours d'écoute (réglage Audio MIDI, app de musique) :
        // la capture est alors reconstruite avec la nouvelle.
        var cadence = Self.address(kAudioDevicePropertyNominalSampleRate)
        AudioObjectAddPropertyListenerBlock(aggregateID, &cadence, queue) { [weak self] _, _ in
            guard let self, self.running else { return }
            var current = Float64(0)
            guard (try? self.read(self.aggregateID, kAudioDevicePropertyNominalSampleRate, &current, "cadence")) != nil,
                current > 0, current != self.inputFormat?.sampleRate
            else { return }
            self.close()
            try? self.open()
        }
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
                self?.handle(input)
            }, "création de l'IOProc")
        try check(AudioDeviceStart(aggregateID, procID), "démarrage")
    }

    private func close() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        converter = nil
        pending.removeAll()
    }

    /// Casque branché, AirPods déconnectés… : l'agrégé pointe sur l'ancienne sortie, il faut le reconstruire.
    private func watchOutputDevice() {
        guard !listening else { return }
        listening = true
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) {
            [weak self] _, _ in
            guard let self, self.running else { return }
            self.close()
            try? self.open()
        }
    }

    // MARK: - Flux audio

    private func handle(_ input: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, let inputFormat, let converter else { return }

        let interleaved = buffers.count == 1
        let stride = interleaved ? max(1, Int(first.mNumberChannels)) : 1
        let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * stride)
        guard frames > 0,
            let source = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frames)),
            let mono = source.floatChannelData?[0]
        else { return }
        source.frameLength = AVAudioFrameCount(frames)

        // Mixage en mono : moyenne des canaux.
        for i in 0..<frames { mono[i] = 0 }
        var count: Float = 0
        for buffer in buffers {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            for channel in 0..<stride {
                for i in 0..<frames { mono[i] += data[i * stride + channel] }
                count += 1
            }
        }
        if count > 1 {
            for i in 0..<frames { mono[i] /= count }
        }

        let capacity = AVAudioFrameCount(Double(frames) * 16_000 / inputFormat.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return source
        }
        guard error == nil, output.frameLength > 0, let samples = output.floatChannelData?[0] else { return }
        pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
        if pending.count >= 1_600 {
            onSamples?(pending)
            pending.removeAll(keepingCapacity: true)
        }
    }

    // MARK: - Core Audio

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw AudioCaptureError.coreAudio(step, status) }
    }

    private func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T, _ step: String)
        throws
    {
        var address = Self.address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value), step)
    }

    private static func defaultOutputUID() throws -> String {
        var device = AudioObjectID(kAudioObjectUnknown)
        var address = address(kAudioHardwarePropertyDefaultOutputDevice)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr else { throw AudioCaptureError.coreAudio("sortie par défaut", status) }

        var uid: Unmanaged<CFString>?
        address = Self.address(kAudioDevicePropertyDeviceUID)
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else { throw AudioCaptureError.coreAudio("identifiant de la sortie", status) }
        return uid.takeRetainedValue() as String
    }

    /// Notre propre processus, à exclure du tap. Inconnu de Core Audio tant que l'app n'a émis aucun son.
    private static func ownProcessObject() -> [AudioObjectID] {
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? [object] : []
    }
}
