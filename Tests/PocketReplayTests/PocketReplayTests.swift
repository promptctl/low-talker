import AVFoundation
import Foundation
import LowTalkerCore
import ModelStorage
@testable import PocketSpeech
import PocketSynthesis
import PocketVoice
import SpeechProvider
import SpeechSynthesis
import Synchronization
import TestProbes
import Testing

@Suite(.enabled(if: ProcessInfo.processInfo.environment["POCKET_REPLAY_STORE"] != nil))
struct PocketReplayTests {
    @Test func catalogSpeaksTheFixtureSentences() async throws {
        let environment = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(environment["POCKET_REPLAY_STORE"]))
        let pack = ModelStorage.ModelStore<PocketPack>(directory: root.appending(path: PocketPack.sourceDirectory))
        let installed = try pack.installedModel(.english)
        let synth = try PocketSynthesizer(installed)
        // [LAW:one-source-of-truth] Both halves of the replay use the staged
        // release, even on a developer Mac with other models installed.
        let models = LowTalkerCore.ModelStore(directory: root)
        let listener = try await ParakeetTranscriber(models.installedModel(.parakeet(.tdtV3)), turns: EngineTurns())
        let sentences = ["Hello world.", "The sun is shining."]
        var voices: [(String, VoiceConditioning)] = []
        let presets = PocketSpeech.presets(in: installed)
        for voice in presets { voices.append((voice.name, try await voice.load())) }
        let temp = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        // Exercise a real import on a clean runner without anyone's voice files.
        let library = ImportedVoices(root: temp)
        let preset = try #require(Voice.catalog.first { $0.name == Voice.defaultName })
        var imports = [installed.folder.appending(path: preset.embedding)]
        if let directory = environment["POCKET_REPLAY_IMPORTS"] {
            let files = try FileManager.default.contentsOfDirectory(at: URL(filePath: directory), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "safetensors" }
            try #require(!files.isEmpty)
            imports += files
        }
        for file in imports {
            let voice = try await library.add(file) { try await $0.calibrated(using: synth) }
            voices.append(("imported-" + voice.name, try await voice.load()))
        }
        let encoder = try PocketVoiceEncoder(installed)
        let recording = try fixtureRecording()
        let recorded = try await encoder.encode(recording).calibrated(using: synth)
        voices.append(("fixture-recording", recorded))
        var matches = 0
        for (name, conditioning) in voices {
            for sentence in sentences {
                let samples = Mutex<[Float]>([])
                try await synth.synthesize(sentence, voice: conditioning, seed: 123) { frame in
                    samples.withLock { $0.append(contentsOf: conditioning.level.apply(frame.samples)) }
                }
                let pcm = samples.withLock { $0 }
                let clip = try resample(pcm)
                let heard = try await listener.transcribe(clip, expecting: .empty).transcript.text
                let matched = words(heard) == words(sentence)
                #expect(matched, "\(name): \(sentence) heard as \(heard)")
                if matched { matches += 1 }
                print("pocket-replay voice=\(name) samples=\(pcm.count) matched=\(matched)")
            }
        }
        try await readParagraph(synth, presets: presets, listener: listener)
        if let report = environment["POCKET_REPLAY_REPORT"], matches == voices.count * sentences.count {
            try "Matched \(matches) utterances across \(voices.count) voices.\n".write(toFile: report, atomically: true, encoding: .utf8)
        }
    }

    // [LAW:verifiable-goals] Hold generation noise constant when measuring
    // pauses. The model, rate conversion, markers and render buffer are real.
    private struct ReplaySynthesizer: Synthesizer {
        let model: PocketSynthesizer
        func synthesize(_ text: String, voice: VoiceConditioning, seed: UInt64,
                        emit: @Sendable (SpeechFrame) async throws -> Void) async throws {
            try await model.synthesize(text, voice: voice, seed: VoiceLevel.seed, emit: emit)
        }
    }

    // [LAW:behavior-not-structure] Pull speech as a macOS client would, across
    // many render buffers, and require a marker for every spoken sentence.
    private func readParagraph(_ synth: PocketSynthesizer, presets: [ProviderVoice], listener: ParakeetTranscriber) async throws {
        let unit = try SpeechUnit(componentDescription: OfflinePull.speechComponent, voices: { presets },
                                  selection: .init(domain: UUID().uuidString, changed: {}), load: { ReplaySynthesizer(model: synth) })
        try unit.allocateRenderResources()
        defer { unit.cancelSpeechRequest(); unit.deallocateRenderResources() }
        let selected = try #require(unit.speechVoices.first)
        try #require(selected.name.lowercased() == Voice.defaultName)
        let offsets = Mutex<[Int]>([])
        unit.speechSynthesisOutputMetadataBlock = { markers, _ in
            offsets.withLock { $0.append(contentsOf: markers.map(\.byteSampleOffset)) }
        }
        let joins = [
            ("rate", "Here's the <prosody rate='50%'>actual</prosody> audio you requested.", "requested"),
            ("capacity", "The library will open its reading room early on Saturdays through the end of the summer so that families who take the first bus into town can return their books before the market opens and still have time to meet their friends for breakfast at the cafe on the square.", "square")
        ]
        let sentences = ["The morning train crossed the river just as the sun came up.",
                         "I opened my book and found the note you left inside.", "It was a pleasure to see you again."] + joins.map(\.1)
        let ssml = "<speak>" + sentences.map { "<s>\($0)</s>" }.joined() + "</speak>"
        unit.synthesizeSpeechRequest(.init(ssmlRepresentation: ssml, voice: selected))
        var pcm = [Float]()
        while pcm.count < 120 * SpeechFrame.sampleRate {
            let result = await OfflinePull.read(unit, count: 1024, at: Double(pcm.count))
            try #require(result.status == noErr && (result.complete || !result.pcm.isEmpty))
            let finite = result.pcm.allSatisfy(\.isFinite)
            try #require(finite)
            pcm += result.pcm
            if result.complete { break }
        }
        try #require(pcm.count > SpeechFrame.sampleRate && pcm.count < 120 * SpeechFrame.sampleRate)
        let markers = offsets.withLock { $0 }
        try #require(markers.count == sentences.count && markers.first == 0)
        let stride = MemoryLayout<Float>.stride
        try #require(markers.allSatisfy { $0.isMultiple(of: stride) })
        let boundaries = markers.map { $0 / stride } + [pcm.count]
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            try #require(start >= 0 && start < end && end <= pcm.count)
            // Reject a silent render even when it reports the right byte counts.
            let audible = pcm[start..<end].contains { abs($0) > 0.001 }
            try #require(audible, "Silent sentence starting at sample \(start)")
        }
        for (index, (name, _, lastWord)) in joins.enumerated() {
            let position = sentences.count - joins.count + index
            let speech = pcm[boundaries[position]..<boundaries[position + 1]]
            let milliseconds = longestPause(in: speech)
            let heard = try await listener.transcribe(resample(Array(speech)), expecting: .empty).transcript.text
            print("pocket-replay join=\(name) longest_internal_pause_ms=\(milliseconds) heard=\(heard)")
            #expect(milliseconds < 350, "Sentence-like pause within the \(name) fixture")
            #expect(words(heard).last == Substring(lastWord), "Stopped before the end of the \(name) fixture")
        }
        print("pocket-replay paragraph samples=\(pcm.count) markers=\(markers)")
    }

    // Measure energy over 10 ms rather than treating an isolated decoder
    // transient at the very start as the first word of a sentence.
    private func longestPause(in pcm: ArraySlice<Float>) -> Int {
        let window = SpeechFrame.sampleRate / 100
        var lastSound: Int?, longest = 0
        for start in stride(from: pcm.startIndex, to: pcm.endIndex, by: window) {
            let samples = pcm[start..<min(pcm.endIndex, start + window)]
            let energy = samples.reduce(Float.zero) { $0 + $1 * $1 }
            if energy > Float(samples.count) * 0.003 * 0.003 {
                if let lastSound { longest = max(longest, start - lastSound) }
                lastSound = samples.endIndex
            }
        }
        return longest * 1000 / SpeechFrame.sampleRate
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
