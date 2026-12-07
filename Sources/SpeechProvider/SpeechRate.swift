import Accelerate
import Foundation
import SpeechSynthesis

/// Streaming waveform-similarity overlap-add. Analysis follows the requested
/// clock, while each overlap aligns to the actual waveform to retain pitch.
struct SpeechRate: Sendable {
    private static let hop = SpeechFrame.sampleRate / 100
    private let rate: Double
    private var input: [Float] = []
    private var base = 0, received = 0, emitted = 0
    private var overlap: [Float] = []

    init(_ rate: Double) { self.rate = min(4, max(0.25, rate)) }

    mutating func append(_ samples: [Float]) -> [Float] {
        guard rate != 1 else { return samples }
        input.append(contentsOf: samples)
        received += samples.count
        return render(final: false)
    }

    mutating func finish() -> [Float] {
        guard rate != 1, received > 0 else { return [] }
        input.append(contentsOf: repeatElement(0, count: Self.hop * 3))
        return render(final: true)
    }

    private mutating func render(final: Bool) -> [Float] {
        let hop = Self.hop
        let target = Int((Double(received) / rate).rounded())
        var output: [Float] = []
        while emitted < target {
            let nominal = Int((Double(emitted) * rate).rounded())
            if !final && (nominal + 3 * hop > received || emitted + 2 * hop > target) { break }
            let valid = min(hop, target - emitted)
            // Keep one synthesis hop for the endpoint. At fast rates the
            // nominal analysis hops can otherwise skip a final consonant.
            let atEnd = final && emitted + valid == target
            let offset = atEnd ? max(base, received - valid) - base : aligned(near: nominal)
            for i in 0..<valid {
                let sample = input[offset + i]
                if overlap.isEmpty { output.append(sample) }
                else {
                    let fraction = Float(i) / Float(hop)
                    output.append(overlap[i] + fraction * (sample - overlap[i]))
                }
            }
            overlap = Array(input[offset + hop..<offset + 2 * hop])
            emitted += valid
        }
        let next = Int((Double(emitted) * rate).rounded())
        let drop = min(received - base, max(0, next - hop - base))
        if drop > 0 { input.removeFirst(drop); base += drop }
        return output
    }

    private func aligned(near nominal: Int) -> Int {
        let hop = Self.hop
        let end = min(received - 1, base + input.count - 2 * hop)
        let center = max(base, min(nominal, end))
        guard !overlap.isEmpty else { return center - base }
        let lower = max(base, center - hop) - base
        let upper = min(end, center + hop) - base
        return input.withUnsafeBufferPointer { input in
            overlap.withUnsafeBufferPointer { tail in
                let origin = input.baseAddress!, reference = tail.baseAddress!
                var best = center - base, bestScore = -Double.infinity
                for offset in lower...upper {
                    var dot: Float = 0, energy: Float = 0
                    vDSP_dotpr(origin + offset, 1, reference, 1, &dot, vDSP_Length(hop))
                    vDSP_dotpr(origin + offset, 1, origin + offset, 1, &energy, vDSP_Length(hop))
                    // Favor the nominal position when equally good periods
                    // match, including silence.
                    let score = Double(dot) / sqrt(max(Double(energy), 1e-18))
                        - Double(abs(offset - (center - base))) * 1e-9
                    if score > bestScore { bestScore = score; best = offset }
                }
                return best
            }
        }
    }
}
