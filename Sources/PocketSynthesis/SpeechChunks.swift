import Foundation
import NaturalLanguage

struct SpeechChunk {
    let range: NSRange
    let tokens: [Int]
    let trailingFrames: Int
    var frameLimit: Int { Int(ceil((Double(tokens.count) / 3 + 2) * 12.5)) }

}

/// Only tokenize the chunk the synthesizer is about to speak. Stop looking
/// ahead at a fixed number of scalars even for a paragraph without whitespace.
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
            var best = start
            var bestTokens: [Int] = []
            var end = start
            // Probe in blocks. A single scalar is at most four fallback bytes.
            while end < span.upperBound {
                let next = scalars.index(end, offsetBy: 32, limitedBy: span.upperBound) ?? span.upperBound
                let candidate = encode(Self.prepared(String(text[start..<next])))
                if candidate.count <= 50 {
                    best = next
                    bestTokens = candidate
                    end = next
                    continue
                }
                while end < next {
                    end = scalars.index(after: end)
                    let shorter = encode(Self.prepared(String(text[start..<end])))
                    if shorter.count > 50 { break }
                    best = end
                    bestTokens = shorter
                }
                break
            }
            if best < span.upperBound {
                if let space = scalars[start..<best].lastIndex(where: { $0.properties.isWhitespace }), space > start {
                    best = space
                    bestTokens = encode(Self.prepared(String(text[start..<best])))
                }
                remainder = best..<span.upperBound
            }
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

    init(trailingFrames: Int) { self.trailingFrames = trailingFrames }

    mutating func finished(frame: Int, logit: Float) -> Bool {
        if deadline == nil, frame >= 6, logit > -4 { deadline = frame + trailingFrames }
        return deadline.map { frame >= $0 } ?? false
    }
}
