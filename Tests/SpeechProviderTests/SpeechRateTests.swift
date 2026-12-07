import Foundation
@testable import SpeechProvider
import Testing

@Test(arguments: [0.25, 0.5, 0.75, 1, 1.13, 1.5, 2, 4])
func streamedRatePreservesPitchAndDuration(_ rate: Double) {
    let pitch = 180.0, count = 10117
    let input: [Float] = (0..<count).map { index in
        let phase = 2 * Double.pi * pitch * Double(index) / 24000
        return Float(0.4 * sin(phase) + 0.1 * sin(phase * 2))
    }
    func stretched(_ chunk: Int) -> [Float] {
        var processor = SpeechRate(rate), output: [Float] = []
        for i in stride(from: 0, to: count, by: chunk) {
            output += processor.append(Array(input[i..<min(i + chunk, count)]))
        }
        output += processor.finish()
        return output
    }
    let output = stretched(1920)
    #expect(output.count == Int((Double(count) / rate).rounded()))
    #expect(output == stretched(137))
    if rate == 1 { #expect(output == input) }
    let center = output.dropFirst(400).dropLast(400)
    let crossings = zip(center.indices, center.dropFirst()).compactMap { index, next in center[index] <= 0 && next > 0 ? index : nil }
    if let first = crossings.first, let last = crossings.last, last > first {
        let measured = 24000 * Double(crossings.count - 1) / Double(last - first)
        #expect(abs(measured - pitch) < pitch * 0.02)
    } else { Issue.record("No measurable pitch") }
}

@Test(arguments: [2.0, 4.0])
func fastSpeechIncludesTheEndOfTheLastSyllable(_ rate: Double) {
    var samples = Array(repeating: Float.zero, count: 19200)
    for i in samples.indices.suffix(240) { samples[i] = Float(0.6 * sin(2 * .pi * 180 * Double(i) / 24000)) }
    var processor = SpeechRate(rate), output: [Float] = []
    for i in stride(from: 0, to: samples.count, by: 1920) { output += processor.append(Array(samples[i..<i + 1920])) }
    output += processor.finish()
    #expect(output.count == Int(Double(samples.count) / rate))
    #expect(output.suffix(240).map(abs).max() ?? 0 > 0.2)
}
