import Foundation
import SpeechSynthesis
import Testing

@Test func loudnessCalibrationIsIndependentOfSourceAmplitudeAndFrameBoundaries() throws {
    let tone = (0..<SpeechFrame.sampleRate).map { Float(0.1 * sin(2 * Double.pi * 1000 * Double($0) / Double(SpeechFrame.sampleRate))) }
    let louder = tone.map { $0 * 2 }
    let a = try VoiceLevel.calibrated(tone), b = try VoiceLevel.calibrated(louder)
    #expect(abs(a.decibels - b.decibels - 6.0206) < 0.01)
    let together = a.apply(tone)
    #expect(a.apply(Array(tone.prefix(541))) + a.apply(Array(tone.dropFirst(541))) == together)
    #expect(zip(together, b.apply(louder)).allSatisfy { abs($0 - $1) < 0.0001 })
    #expect(a.apply([1000, -1000]).allSatisfy { abs($0) <= 0.842 })
    #expect(throws: VoiceLevel.LevelError.noSpeech) { try VoiceLevel.calibrated(Array(repeating: 0, count: SpeechFrame.sampleRate)) }
}
