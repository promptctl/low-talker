import Foundation

struct SpeechChunk {
    let range: NSRange
    let tokens: [Int]
    let trailingFrames: Int
    static let tokenLimit = 50
    static func frameLimit(tokens: Int) -> Int { Int(ceil((Double(tokens) / 3 + 2) * 12.5)) }
    var frameLimit: Int { Self.frameLimit(tokens: tokens.count) }

}

/// Tokenize one piece of the supplied phrase at a time. Each range identifies
/// a new model generation to the audio joiner, including mid-sentence splits.
struct SpeechChunks {
    private let text: String
    private var cursor: String.Index

    init(_ text: String) {
        self.text = text
        cursor = text.startIndex
    }

    // [LAW:single-enforcer] The speech provider owns sentence boundaries.
    // A model capacity limit never adds a full stop or capitalizes a continuation.
    mutating func next(encode: (String) -> [Int]) -> SpeechChunk? {
        let scalars = text.unicodeScalars
        guard let start = scalars[cursor...].firstIndex(where: { !$0.properties.isWhitespace }) else { return nil }
        var end = start
        var best = start, split: String.Index?
        var bestTokens: [Int] = [], splitTokens: [Int] = []
        var normalized = ""
        while end < text.endIndex {
            let scalar = scalars[end]
            if scalar.properties.isWhitespace {
                split = best
                splitTokens = bestTokens
                repeat { end = scalars.index(after: end) }
                while end < text.endIndex && scalars[end].properties.isWhitespace
                normalized.append(" ")
                continue
            }
            end = scalars.index(after: end)
            normalized.unicodeScalars.append(scalar)
            let tokens = encode(normalized)
            if tokens.count > SpeechChunk.tokenLimit {
                if let split, split > start {
                    best = split
                    bestTokens = splitTokens
                }
                break
            }
            best = end
            bestTokens = tokens
        }
        cursor = best
        let words = text[start..<best].split(whereSeparator: \.isWhitespace)
        return SpeechChunk(range: NSRange(start..<best, in: text), tokens: bestTokens,
                           trailingFrames: words.count <= 4 ? 5 : 3)
    }
}

/// SplitMix64 with Box–Muller sampling. Supplying the seed makes an entire
/// utterance reproducible, including across chunk boundaries.
struct Noise {
    var state: UInt64
    let temperature: Double
    mutating func uniform() -> Double {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return (Double((z ^ (z >> 31)) >> 11) + 0.5) / 9_007_199_254_740_992
    }

    mutating func latent() -> [Float] {
        var values: [Float] = []
        for _ in 0..<16 {
            let radius = sqrt(-2 * log(uniform()) * temperature)
            let angle = 2 * Double.pi * uniform()
            values.append(Float(radius * cos(angle)))
            values.append(Float(radius * sin(angle)))
        }
        return values
    }
}


/// Ignore early end signals, then keep the first deadline through the tail.
struct EndOfSpeech {
    let trailingFrames: Int
    private var deadline: Int?
    var heardEnd: Bool { deadline != nil }

    init(trailingFrames: Int) { self.trailingFrames = trailingFrames }

    mutating func finished(frame: Int, logit: Float) -> Bool {
        if deadline == nil, frame >= 6, logit > -4 { deadline = frame + trailingFrames }
        return deadline.map { frame >= $0 } ?? false
    }
}
