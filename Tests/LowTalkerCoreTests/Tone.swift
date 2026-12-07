import Foundation
import LowTalkerCore

extension AudioClip {
    /// A 440 Hz tone `samples` long, loud enough to be heard: the suite's one stand-in for the
    /// speech a scripted engine hears words in.
    static func tone(_ samples: Int) -> AudioClip {
        AudioClip(samples: (0..<samples).map { Float(sin(2 * Double.pi * 440 * Double($0) / sampleRate)) })
    }

    /// This clip a microphone buffer at a time, as a press streams it.
    var streamed: AsyncStream<AudioClip> {
        AsyncStream { continuation in
            chunks(of: 0.1).forEach { continuation.yield($0) }
            continuation.finish()
        }
    }
}
