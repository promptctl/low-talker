import AVFoundation
import Foundation
import LowTalkerCore
import ModelStorage
import PocketSynthesis
import PocketVoice
import SpeechSynthesis
import Synchronization
import Testing

@Suite(.enabled(if: ProcessInfo.processInfo.environment["POCKET_REPLAY_STORE"] != nil))
struct PocketReplayTests {
    @Test func catalogSpeaksTheFixtureSentences() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["POCKET_REPLAY_STORE"]))
        let pack = ModelStorage.ModelStore<PocketPack>(directory: root.appending(path: PocketPack.sourceDirectory))
        let synth = try PocketSynthesizer(pack.installedModel(.english))
        let models = try LowTalkerCore.ModelStore.applicationSupport()
        let listener = try await ParakeetTranscriber(models.installedModel(.parakeet(.tdtV3)), turns: EngineTurns())
        let sentences = ["Hello world.", "The sun is shining."]
        for voice in Voice.catalog {
            let conditioning = try await synth.conditioning(for: voice)
            for sentence in sentences {
                let samples = Mutex<[Float]>([])
                try await synth.synthesize(sentence, voice: conditioning, seed: 123) { frame in
                    samples.withLock { $0.append(contentsOf: frame.samples) }
                }
                let pcm = samples.withLock { $0 }
                let clip = try resample(pcm)
                let heard = try await listener.transcribe(clip, expecting: .empty).transcript.text
                #expect(words(heard) == words(sentence), "\(voice.name): \(sentence) heard as \(heard)")
                print("pocket-replay voice=\(voice.name) samples=\(pcm.count) matched=\(words(heard) == words(sentence))")
            }
        }
    }

    private func words(_ text: String) -> [Substring] { text.lowercased().split { !$0.isLetter && !$0.isNumber } }

    private func resample(_ pcm: [Float]) throws -> AudioClip {
        let url = URL.temporaryDirectory.appending(component: "pocket-replay-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(SpeechFrame.sampleRate), channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)))
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBufferPointer { src in buffer.floatChannelData![0].update(from: src.baseAddress!, count: src.count) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        return try AudioClip(contentsOf: url)
    }
}
