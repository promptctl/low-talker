import AudioToolbox
import Identity

/// A speech host pulls on an audio thread. Waiting on a Swift cooperative
/// worker can starve the async synthesizer when a runner has only three cores.
public struct OfflinePull: Sendable {
    // [LAW:one-source-of-truth] The replay and the fast tests host the same
    // speech component without registering it with macOS.
    public static var speechComponent: AudioComponentDescription {
        func code(_ name: String) -> FourCharCode {
            precondition(name.utf8.count == 4)
            return name.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
        }
        return .init(componentType: kAudioUnitType_SpeechSynthesizer, componentSubType: code(AppIdentity.speechComponentSubtype),
                     componentManufacturer: code(AppIdentity.speechComponentManufacturer), componentFlags: 0, componentFlagsMask: 0)
    }

    public let status: OSStatus
    public let pcm: [Float]
    public let complete: Bool

    public static func read(_ unit: AUAudioUnit & Sendable, count: UInt32, at sample: Double = 0) async -> Self {
        await onAThreadOfItsOwn {
            var flags: AudioUnitRenderActionFlags = [], timestamp = AudioTimeStamp()
            timestamp.mFlags = .sampleTimeValid
            timestamp.mSampleTime = sample
            var buffer = AudioBufferList(mNumberBuffers: 1, mBuffers: .init(mNumberChannels: 1, mDataByteSize: 0, mData: nil))
            let status = unit.renderBlock(&flags, &timestamp, count, 0, &buffer, nil)
            let frames = status == noErr ? Int(buffer.mBuffers.mDataByteSize) / MemoryLayout<Float>.size : 0
            let samples = UnsafeBufferPointer(start: buffer.mBuffers.mData?.assumingMemoryBound(to: Float.self), count: frames)
            return Self(status: status, pcm: Array(samples), complete: flags.contains(.offlineUnitRenderAction_Complete))
        }
    }
}
