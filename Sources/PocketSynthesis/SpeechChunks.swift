import Foundation
import NaturalLanguage

struct SpeechChunk {
    let range: NSRange
    let tokens: [Int]
    let trailingFrames: Int
    static let tokenLimit = 50
    static func frameLimit(tokens: Int) -> Int { Int(ceil((Double(tokens) / 3 + 2) * 12.5)) }
    var frameLimit: Int { Self.frameLimit(tokens: tokens.count) }

}

/// Only tokenize the chunk the synthesizer is about to speak. Stop looking
/// ahead when the normalized sentence reaches the model’s token budget.
struct SpeechChunks {
    private let text: String
    private var sentences: IndexingIterator<[Range<String.Index>]>
    private var remainder: Range<String.Index>?

    init(_ text: String) {
        self.text = text
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        sentences = tokenizer.tokens(for: text.startIndex..<text.endIndex).makeIterator()
    }

    mutating func next(encode: (String) -> [Int]) -> SpeechChunk? {
        let scalars = text.unicodeScalars
        while let span = remainder ?? sentences.next() {
            remainder = nil
            guard let start = scalars[span].firstIndex(where: { !$0.properties.isWhitespace }) else { continue }
            var end = start
            var best = start, split: String.Index?
            var bestTokens: [Int] = [], splitTokens: [Int] = []
            var normalized = ""
            while end < span.upperBound {
                let scalar = scalars[end]
                if scalar.properties.isWhitespace {
                    // Keep the source offset, but visit a long run of layout
                    // whitespace only once, regardless of how many tokens fit.
                    split = best
                    splitTokens = bestTokens
                    repeat { end = scalars.index(after: end) }
                    while end < span.upperBound && scalars[end].properties.isWhitespace
                    normalized.append(" ")
                    continue
                }
                end = scalars.index(after: end)
                normalized.unicodeScalars.append(scalar)
                let tokens = encode(Self.prepared(normalized))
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
            if best < span.upperBound { remainder = best..<span.upperBound }
            let words = text[start..<best].split(whereSeparator: \.isWhitespace)
            return SpeechChunk(range: NSRange(start..<best, in: text), tokens: bestTokens,
                               trailingFrames: words.count <= 4 ? 5 : 3)
        }
        return nil
    }

    private static func prepared(_ text: String) -> String {
        var normalized = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let first = normalized.first else { return "" }
        normalized.replaceSubrange(normalized.startIndex...normalized.startIndex, with: first.uppercased())
        if let last = normalized.last, !".!?…".contains(last) { normalized.append(".") }
        return normalized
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
