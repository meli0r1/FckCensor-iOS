#if canImport(AVFoundation) && canImport(MediaToolbox)
import AVFoundation
import AudioToolbox
import MediaToolbox
#if canImport(CensorDSP)
import CensorDSP
#endif

private enum PlayerEqualizerError: LocalizedError {
    case noAudioTrack, allocation, tap(OSStatus)
    var errorDescription: String? {
        switch self {
        case .noAudioTrack: return "Эквалайзер недоступен для этого аудиоисточника."
        case .allocation: return "Не удалось подготовить обработку звука."
        case .tap(let status): return "Не удалось подключить эквалайзер (\(status))."
        }
    }
}

// Render callbacks never enter an actor, retain a Swift object, allocate buffers,
// or acquire a lock. Context allocation belongs only to tap initialization.
private func equalizerTapInit(_ tap: MTAudioProcessingTap, _ clientInfo: UnsafeMutableRawPointer?, _ storage: UnsafeMutablePointer<UnsafeMutableRawPointer?>) {
    storage.pointee = FCKEQCreate()
}

private func equalizerTapFinalize(_ tap: MTAudioProcessingTap) {
    FCKEQDestroy(MTAudioProcessingTapGetStorage(tap))
}

private func equalizerTapPrepare(_ tap: MTAudioProcessingTap, _ maximumFrames: CMItemCount, _ format: UnsafePointer<AudioStreamBasicDescription>) {
    let value = format.pointee
    let nonInterleaved = value.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
    let supported = value.mFormatID == kAudioFormatLinearPCM
        && value.mFormatFlags & kAudioFormatFlagIsFloat != 0
        && value.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
        && value.mBitsPerChannel == 32
        && value.mBytesPerFrame == (nonInterleaved ? 4 : 4 * value.mChannelsPerFrame)
    FCKEQSetPCMFormat(MTAudioProcessingTapGetStorage(tap), value.mSampleRate,
        value.mChannelsPerFrame, nonInterleaved, supported)
}

private func equalizerTapUnprepare(_ tap: MTAudioProcessingTap) {
    FCKEQUnprepare(MTAudioProcessingTapGetStorage(tap))
}

private func equalizerTapProcess(_ tap: MTAudioProcessingTap, _ requestedFrames: CMItemCount,
    _ flags: MTAudioProcessingTapFlags, _ bufferList: UnsafeMutablePointer<AudioBufferList>,
    _ providedFrames: UnsafeMutablePointer<CMItemCount>, _ outputFlags: UnsafeMutablePointer<MTAudioProcessingTapFlags>) {
    providedFrames.pointee = 0
    outputFlags.pointee = flags
    let state = MTAudioProcessingTapGetStorage(tap)
    let status = MTAudioProcessingTapGetSourceAudio(tap, requestedFrames, bufferList, outputFlags, nil, providedFrames)
    if status != noErr { FCKEQRecordSourceError(state, status) }
    guard status == noErr, providedFrames.pointee >= 0, providedFrames.pointee <= CMItemCount(UInt32.max) else {
        providedFrames.pointee = 0; outputFlags.pointee = 0; return
    }
    guard providedFrames.pointee > 0 else { return }
    if outputFlags.pointee & kMTAudioProcessingTapFlag_StartOfStream != 0 { FCKEQReset(state) }
    FCKEQProcessAudioBufferList(state, UnsafeMutableRawPointer(bufferList), UInt32(providedFrames.pointee))
}

@MainActor
final class PlayerEqualizer {
    // Both the item audio mix and this object retain the tap. Its finalizer owns
    // the C context, so a warm/outgoing AVPlayer can never render a freed state.
    private let tap: MTAudioProcessingTap
    private let state: UnsafeMutableRawPointer

    private init(tap: MTAudioProcessingTap, state: UnsafeMutableRawPointer) {
        self.tap = tap; self.state = state
    }

    var isUnsupported: Bool { FCKEQIsUnsupported(state) }
    var audioLevels: PlaybackAudioLevels {
        let values = FCKEQReadAudioLevels(state)
        return PlaybackAudioLevels(energy: Double(values.energy), bass: Double(values.bass),
            beat: Double(values.beat), sequence: values.sequence)
    }
    var audioMeterDiagnostics: FCKAudioMeterDiagnostics { FCKEQReadAudioMeterDiagnostics(state) }
    func reset() { FCKEQRequestReset(state) }

    static func attach(to item: AVPlayerItem, configuration: EQProcessingConfiguration) async throws -> PlayerEqualizer {
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        try Task.checkCancellation()
        guard let track = tracks.first else { throw PlayerEqualizerError.noAudioTrack }
        var callbacks = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: nil, init: equalizerTapInit, finalize: equalizerTapFinalize,
            prepare: equalizerTapPrepare, unprepare: equalizerTapUnprepare, process: equalizerTapProcess)
        let tap: MTAudioProcessingTap
#if compiler(>=6.2)
        // SDK 26 imports the retained out-parameter as an ARC-managed CF object.
        var created: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &created)
        guard status == noErr, let created = created else { throw PlayerEqualizerError.tap(status) }
        tap = created
#else
        // Xcode 15/16 expose the same create result through Unmanaged.
        var created: Unmanaged<MTAudioProcessingTap>?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &created)
        guard status == noErr, let created = created else {
            if let created = created { _ = created.takeRetainedValue() }
            throw PlayerEqualizerError.tap(status)
        }
        tap = created.takeRetainedValue()
#endif
        let storage: UnsafeMutableRawPointer? = MTAudioProcessingTapGetStorage(tap)
        guard let state = storage else { throw PlayerEqualizerError.allocation }
        let processor = PlayerEqualizer(tap: tap, state: state)
        processor.update(configuration)
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix(); mix.inputParameters = [parameters]
        item.audioMix = mix
        return processor
    }

    func update(_ configuration: EQProcessingConfiguration) {
        // This temporary buffer belongs to the main/control thread only. C
        // publishes its own bounded atomic snapshot for subsequent render blocks.
        let bands: [FCKEQBand] = configuration.bands.prefix(Int(FCKEQ_MAX_BANDS)).map { source in
            var band = FCKEQBand()
            switch source.type {
            case .bell: band.type = 0
            case .lowShelf: band.type = 1
            case .highShelf: band.type = 2
            case .lowPass: band.type = 3
            case .highPass: band.type = 4
            }
            band.frequency = Float(source.frequency); band.gain = Float(source.gain); band.q = Float(source.q)
            band.dynamicEnabled = source.dynamic ? 1 : 0
            band.threshold = Float(source.threshold); band.ratio = Float(source.ratio)
            band.attackMS = Float(source.attack); band.releaseMS = Float(source.release)
            return band
        }
        bands.withUnsafeBufferPointer {
            FCKEQConfigure(state, $0.baseAddress, UInt32($0.count), Float(configuration.preampDB), configuration.enabled)
        }
    }
}
#endif
