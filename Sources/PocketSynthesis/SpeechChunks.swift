import Foundation
import NaturalLanguage

struct SpeechChunk {
    let range: NSRange
    let tokens: [Int]
    let trailingFrames: Int
    var frameLimit: Int { Int(ceil((Double(tokens.count) / 3 + 2) * 12.5)) }

    static func chunks(of text: String, encode: (String) -> [Int]) -> [Self] {
        let sentences = NLTokenizer(unit: .sentence)
        sentences.string = text
        var result: [Self] = []
        for sentence in sentences.tokens(for: text.startIndex..<text.endIndex) {
            var start = sentence.lowerBound
            while start < sentence.upperBound {
                while start < sentence.upperBound, text[start].isWhitespace { start = text.index(after: start) }
                guard start < sentence.upperBound else { break }
                var end = start, best = start, lastSpace: String.Index?
                while end < sentence.upperBound {
                    end = text.unicodeScalars.index(after: end)
                    let scalar = text.unicodeScalars[text.unicodeScalars.index(before: end)]
                    if scalar.properties.isWhitespace { lastSpace = best }
                    let candidate = String(text[start..<end])
                    if encode(prepared(candidate)).count > 50 { break }
                    best = end
                }
                if best < sentence.upperBound, let lastSpace, lastSpace > start { best = lastSpace }
                let slice = String(text[start..<best])
                let tokens = encode(prepared(slice))
                result.append(Self(range: NSRange(start..<best, in: text), tokens: tokens,
                                   trailingFrames: slice.split(whereSeparator: \.isWhitespace).count <= 4 ? 5 : 3))
                start = best
            }
        }
        return result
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
            let radius = sqrt(-2 * log(uniform()) * 0.3)
            let angle = 2 * Double.pi * uniform()
            values.append(Float(radius * cos(angle)))
            values.append(Float(radius * sin(angle)))
        }
        return values
    }
}
