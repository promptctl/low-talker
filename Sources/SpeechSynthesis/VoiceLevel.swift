import Foundation

/// A gain for this voice and checkpoint. Fixed gain keeps its intonation and
/// dynamics intact without delaying the first frame of an ordinary request.
public struct VoiceLevel: Sendable, Codable {
    public static let sentence = "When the rain stopped, I opened the window and heard the birds singing across the street."
    public static let seed: UInt64 = 123
    public static let targetLUFS = -22.6
    public let decibels: Double
    public init(decibels: Double = 0) { self.decibels = decibels }

    public func apply(_ samples: [Float]) -> [Float] {
        let gain = Float(pow(10, decibels / 20))
        let knee: Float = 0.7079458, span: Float = 0.1334493
        return samples.map { sample in
            let value = sample * gain, amplitude = abs(value)
            guard amplitude > knee else { return value }
            return copysign(knee + span * (1 - exp(-(amplitude - knee) / span)), value)
        }
    }

    /// BS.1770 K-weighted mono energy in 400 ms blocks with a 100 ms hop.
    /// Ignore absolute silence and blocks below the relative speech gate.
    public static func calibrated(_ pcm: [Float]) throws -> Self {
        let rate = SpeechFrame.sampleRate, hop = rate / 10
        guard pcm.count >= 4 * hop, pcm.allSatisfy(\.isFinite) else { throw LevelError.noSpeech }
        var shelf = Biquad.shelf, highpass = Biquad.highpass
        var energies: [Double] = [], sum = 0.0
        for (i, x) in pcm.enumerated() {
            let y = highpass.step(shelf.step(Double(x)))
            sum += y * y
            if (i + 1).isMultiple(of: hop) { energies.append(sum); sum = 0 }
        }
        let blocks = (3..<energies.count).map { energies[$0-3...$0].reduce(0, +) / Double(4 * hop) }
        func lu(_ energy: Double) -> Double { -0.691 + 10 * log10(energy) }
        let absolute = blocks.filter { lu($0) >= -70 }
        guard !absolute.isEmpty else { throw LevelError.noSpeech }
        let gate = lu(absolute.reduce(0, +) / Double(absolute.count)) - 10
        let speech = absolute.filter { lu($0) >= gate }
        let integrated = lu(speech.reduce(0, +) / Double(speech.count))
        // Reconstruct intersample peaks at four phases with a windowed-sinc
        // interpolator. The extra margin also covers interpolation differences.
        var peak = Double(pcm.map(abs).max() ?? 0)
        for kernel in interpolation {
            for i in pcm.indices {
                var y = 0.0
                for tap in kernel.indices {
                    let j = i + tap - 11
                    if pcm.indices.contains(j) { y += Double(pcm[j]) * kernel[tap] }
                }
                peak = max(peak, abs(y))
            }
        }
        return Self(decibels: min(15, targetLUFS - integrated, -1.6 - 20 * log10(peak)))
    }

    private static let interpolation: [[Double]] = (1...3).map { phase in
        let taps = (0..<24).map { i -> Double in
            let x = Double(i - 11) - Double(phase) / 4
            return sin(.pi * x) / (.pi * x) * (0.5 + 0.5 * cos(.pi * x / 12))
        }
        let norm = taps.reduce(0, +)
        return taps.map { $0 / norm }
    }

    public enum LevelError: Error { case noSpeech }
}

private struct Biquad {
    let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    var z1 = 0.0, z2 = 0.0

    mutating func step(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    static let shelf: Self = {
        let k = tan(.pi * 1681.974450955533 / Double(SpeechFrame.sampleRate)), q = 0.7071752369554196
        let vh = pow(10, 3.999843853973347 / 20), vb = pow(vh, 0.4996667741545416)
        let a = 1 + k / q + k * k
        return Self(b0: (vh + vb*k/q + k*k)/a, b1: 2*(k*k - vh)/a, b2: (vh - vb*k/q + k*k)/a,
                    a1: 2*(k*k - 1)/a, a2: (1 - k/q + k*k)/a)
    }()
    static let highpass: Self = {
        let k = tan(.pi * 38.13547087602444 / Double(SpeechFrame.sampleRate)), q = 0.5003270373238773
        let a = 1 + k/q + k*k
        return Self(b0: 1, b1: -2, b2: 1, a1: 2*(k*k - 1)/a, a2: (1-k/q+k*k)/a)
    }()
}
