import AVFoundation
import Foundation
import LowTalkerCore
import ModelStorage
@testable import PocketSpeech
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
        let installed = try pack.installedModel(.english)
        let synth = try PocketSynthesizer(installed)
        let models = try LowTalkerCore.ModelStore.applicationSupport()
        let listener = try await ParakeetTranscriber(models.installedModel(.parakeet(.tdtV3)), turns: EngineTurns())
        let sentences = ["Hello world.", "The sun is shining."]
        var voices: [(String, VoiceConditioning)] = []
        for voice in Voice.catalog { voices.append((voice.name, try await synth.conditioning(for: voice))) }
        let temp = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        if let directory = ProcessInfo.processInfo.environment["POCKET_REPLAY_IMPORTS"] {
            let library = ImportedVoices(root: temp)
            let files = try FileManager.default.contentsOfDirectory(at: URL(filePath: directory), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "safetensors" }
            try #require(!files.isEmpty)
            for file in files {
                let voice = try await library.add(file) { try await $0.calibrated(using: synth) }
                voices.append((voice.name, try await voice.load()))
            }
        }
        let encoder = try PocketVoiceEncoder(installed)
        let recording = try fixtureRecording()
        let recorded = try await encoder.encode(recording).calibrated(using: synth)
        voices.append(("fixture-recording", recorded))
        for (name, conditioning) in voices {
            for sentence in sentences {
                let samples = Mutex<[Float]>([])
                try await synth.synthesize(sentence, voice: conditioning, seed: 123) { frame in
                    samples.withLock { $0.append(contentsOf: conditioning.level.apply(frame.samples)) }
                }
                let pcm = samples.withLock { $0 }
                let clip = try resample(pcm)
                let heard = try await listener.transcribe(clip, expecting: .empty).transcript.text
                #expect(words(heard) == words(sentence), "\(name): \(sentence) heard as \(heard)")
                print("pocket-replay voice=\(name) samples=\(pcm.count) matched=\(words(heard) == words(sentence))")
            }
        }
    }

    private func fixtureRecording() throws -> VoiceRecording {
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let file = try AVAudioFile(forReading: tests.appending(path: "LowTalkerCoreTests/Fixtures/hello-16k-mono.wav"))
        let source = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: source)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(SpeechFrame.sampleRate), channels: 1))
        let converter = try #require(AVAudioConverter(from: source.format, to: format))
        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(VoiceRecording.maximumSampleCount)))
        // AVAudioConverter calls the input block synchronously on this thread.
        nonisolated(unsafe) let input = source
        nonisolated(unsafe) var used = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            if used { status.pointee = .endOfStream; return nil }
            used = true
            status.pointee = .haveData
            return input
        }
        if let error { throw error }
        try #require(status != .error && output.frameLength > 0)
        return try VoiceRecording(samples: Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))))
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
