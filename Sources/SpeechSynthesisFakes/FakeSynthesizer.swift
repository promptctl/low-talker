import Foundation
import SpeechSynthesis

public struct FakeSynthesizer: Synthesizer {
    public let frames: Int
    public init(frames: Int = 2) { self.frames = frames }

    public func synthesize(_ text: String, voice: VoiceConditioning, seed: UInt64,
                           emit: @Sendable (SpeechFrame) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard text.contains(where: { !$0.isWhitespace }) else { return }
        for index in 0..<frames {
            try Task.checkCancellation()
            try await emit(SpeechFrame(samples: .init(repeating: Float(index + 1), count: SpeechFrame.sampleCount),
                                       range: NSRange(text.startIndex..., in: text)))
        }
    }
}
