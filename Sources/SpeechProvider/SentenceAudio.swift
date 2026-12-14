import SpeechSynthesis

/// [LAW:single-enforcer] The model can end a generation at a token limit
/// or a rate change. Only the sentence knows whether that end is a pause.
/// Hold the quiet tail until the next sound reveals which kind it is.
struct SentenceAudio {
    private static let floor: Float = 0.001 // −60 dBFS before voice gain
    private static let edge = SpeechFrame.sampleRate / 20 // 50 ms on each side
    private var quiet = [Float]()
    private var hasSpeech = false
    private var joining = false
    private(set) var trimmed = 0

    mutating func append(_ samples: [Float], beginsChunk: Bool = false) -> [Float] {
        if beginsChunk && hasSpeech { joining = true }
        guard let last = samples.lastIndex(where: { abs($0) > Self.floor }) else {
            if !hasSpeech { return samples }
            quiet.append(contentsOf: samples)
            return []
        }
        var voiced = samples[...last]
        if joining {
            let leading = voiced.prefix { abs($0) <= Self.floor }
            quiet.append(contentsOf: leading)
            voiced = voiced.dropFirst(leading.count)
            if quiet.count > 2 * Self.edge {
                trimmed += quiet.count - 2 * Self.edge
                quiet = Array(quiet.prefix(Self.edge) + quiet.suffix(Self.edge))
            }
            joining = false
        }
        hasSpeech = true
        quiet.append(contentsOf: voiced)
        let output = quiet
        quiet = Array(samples[(last + 1)...])
        return output
    }

    var tail: [Float] { quiet }
}
