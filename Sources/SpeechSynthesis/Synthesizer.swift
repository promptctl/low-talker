import Foundation

/// A voice's encoded conditioning. Both recorded and catalog voices cross this
/// boundary as the same snapshot. [LAW:composability]
public struct VoiceConditioning: Sendable {
    public let snapshot: Data
    public let level: VoiceLevel
    public init(snapshot: Data, level: VoiceLevel = VoiceLevel()) { self.snapshot = snapshot; self.level = level }
}

public struct SpeechFrame: Sendable {
    public static let sampleRate = 24_000
    public static let sampleCount = 1920
    public let samples: [Float]
    /// UTF-16 range of the chunk being spoken in the input text.
    public let range: NSRange

    public init(samples: [Float], range: NSRange) {
        precondition(samples.count == Self.sampleCount)
        self.samples = samples
        self.range = range
    }
}

/// Awaiting the consumer bounds the amount of speech queued ahead of playback.
/// A consumer can cancel or fail at any frame. [LAW:no-ambient-temporal-coupling]
public protocol Synthesizer: Sendable {
    func synthesize(_ text: String, voice: VoiceConditioning, seed: UInt64,
                    emit: @Sendable (SpeechFrame) async throws -> Void) async throws
}

extension VoiceConditioning {
    /// Used once when a new local voice is created. The gain follows its
    /// checkpoint-specific conditioning through preview and OS synthesis.
    public func calibrated(using model: any Synthesizer) async throws -> Self {
        let captured = FrameSamples()
        try await model.synthesize(VoiceLevel.sentence, voice: self, seed: VoiceLevel.seed) { frame in
            await captured.append(frame.samples)
        }
        return try await Self(snapshot: snapshot, level: VoiceLevel.calibrated(captured.values))
    }
}

private actor FrameSamples {
    var values: [Float] = []
    func append(_ frame: [Float]) { values.append(contentsOf: frame) }
}
