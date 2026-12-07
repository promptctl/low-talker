import CoreML
import Foundation
import ModelStorage
import PocketVoice
import SpeechSynthesis

/// Mono PCM at the synthesis sample rate. The earlier of the Mimi input window
/// and the KV budget limits how long the recording flow can listen.
public struct VoiceRecording: Sendable {
    static let encoderWindow = 240_000
    public static let maximumSampleCount = min(encoderWindow,
        min(256, VoiceCache.capacity - SpeechChunk.tokenLimit - SpeechChunk.frameLimit(tokens: SpeechChunk.tokenLimit)) * SpeechFrame.sampleCount
            - SpeechFrame.sampleCount)
    public static var maximumDuration: TimeInterval { Double(maximumSampleCount) / Double(SpeechFrame.sampleRate) }
    public let samples: [Float]

    public init(samples: [Float]) throws {
        guard samples.count <= Self.maximumSampleCount else { throw RecordingError.tooLong }
        guard !samples.isEmpty, samples.allSatisfy({ (-1...1).contains($0) }) else { throw RecordingError.invalidAudio }
        self.samples = samples
    }
}

public enum RecordingError: Error, LocalizedError {
    case tooLong, invalidAudio
    public var errorDescription: String? {
        switch self {
        case .tooLong: "A voice recording can be at most \(Int(VoiceRecording.maximumDuration)) seconds long."
        case .invalidAudio: "The recording must contain normalized audio samples between −1 and 1."
        }
    }
}

/// Used by the containing app when a recording is saved. The speech provider
/// can read the resulting snapshot without loading the recording encoder.
public actor PocketVoiceEncoder {
    private let encoder: MLModel
    private let prefill: MLModel
    private let bos: [Float]

    public init(_ installed: InstalledModel<PocketPack>) throws {
        try self.init(encoder: installed.folder(of: .encoder).appending(path: PocketPack.encoder),
                      prefill: installed.folder.appending(path: "cond_prefill.mlmodelc"),
                      bos: installed.folder.appending(path: "constants_bin/bos_before_voice.bin"))
    }

    init(encoder: URL, prefill: URL, bos: URL) throws {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU
        self.encoder = try MLModel(contentsOf: encoder, configuration: config)
        self.prefill = try MLModel(contentsOf: prefill, configuration: config)
        let data = try Data(contentsOf: bos)
        guard data.count == VoiceCache.width * 4 else { throw PackError.invalid("voice BOS size") }
        self.bos = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    package static func validateSnapshot(_ data: Data) throws {
        _ = try VoiceCache(VoiceConditioning(snapshot: data))
    }

    public func encode(_ recording: VoiceRecording) throws -> VoiceConditioning {
        try Task.checkCancellation()
        let audio = try tensor([1, 1, VoiceRecording.encoderWindow])
        audio.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            _ = buffer.update(from: recording.samples)
        }
        let features = try encoder.frame(["audio": audio]).array("conditioning")
        let rows = (recording.samples.count + SpeechFrame.sampleCount - 1) / SpeechFrame.sampleCount
        guard features.dataType == .float32,
              features.shape.map(\.intValue) == [1, VoiceRecording.encoderWindow / SpeechFrame.sampleCount, VoiceCache.width] else {
            throw PackError.invalid("Mimi encoder conditioning shape")
        }
        let conditioning = try tensor([1, 256, VoiceCache.width])
        try conditioning.withUnsafeMutableBufferPointer(ofType: Float.self) { destination, _ in
            _ = destination.update(from: bos)
            for index in 0..<(rows * VoiceCache.width) {
                let value = features[index].floatValue
                guard value.isFinite else { throw PackError.invalid("non-finite voice conditioning") }
                destination[VoiceCache.width + index] = value
            }
        }
        try Task.checkCancellation()
        let state = try PocketSynthesizer.conditioned(using: prefill, VoiceCache.emptyState(), frames: conditioning, count: rows + 1)
        return try VoiceCache.snapshot(of: state, count: rows + 1)
    }
}
