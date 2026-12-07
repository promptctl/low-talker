import AudioToolbox
import SpeechProvider
import TestProbes

/// A speech host pulls on an audio thread. Waiting on a Swift cooperative
/// worker can starve the async synthesizer when a runner has only three cores.
struct OfflinePull: Sendable {
    let status: OSStatus
    let pcm: [Float]
    let complete: Bool

    static func read(_ unit: SpeechUnit, count: UInt32, at sample: Double = 0) async -> Self {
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
