import Foundation
@testable import PocketSynthesis
import SpeechSynthesis
import SpeechSynthesisFakes
import Synchronization
import Testing

private let fixtures = Bundle.module.resourceURL!.appending(path: "Fixtures")

private func stubSynthesizer(eosLogit: Float = 0) throws -> PocketSynthesizer {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
    let constants = folder.appending(path: "constants_bin")
    try fm.createDirectory(at: constants, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    for name in ["cond_prefill", "flowlm_step", "flow_decoder_fused", "mimi_decoder"] {
        let path = name + ".mlmodelc"
        try fm.createSymbolicLink(at: folder.appending(path: path), withDestinationURL: fixtures.appending(path: path))
    }
    let vocabulary = try Data(contentsOf: fixtures.appending(path: "tokenizer.model"))
    try vocabulary.write(to: constants.appending(path: "tokenizer.model"))
    let count = try Tokenizer(model: vocabulary).count
    try Data(count: (count + 1) * 1024 * 4).write(to: constants.appending(path: "text_embed_table.bin"))
    try Array(repeating: eosLogit, count: 32).withUnsafeBytes { try Data($0).write(to: constants.appending(path: "bos_emb.bin")) }
    try Data(#"{"default_temperature":0.3}"#.utf8).write(to: folder.appending(path: "manifest.json"))
    return try PocketSynthesizer(folder: folder)
}

@Suite struct SynthesisTests {
    @Test func vocabularyIDsAndFallbackFollowModelOrder() throws {
        let tokenizer = try Tokenizer(model: Data(contentsOf: fixtures.appending(path: "tokenizer.model")))
        #expect(tokenizer.encode("Hello world.") == [257, 258, 259])
        #expect(tokenizer.encode("é") == [256, 260])
        #expect(tokenizer.encode("e\u{301}") == [256, 101, 204, 129])
        #expect(tokenizer.encode("🎙") == [256] + Array("🎙".utf8).map(Int.init))
        #expect(throws: (any Error).self) { try Tokenizer(model: Data([10, 127])) }
        #expect(throws: (any Error).self) { try VoiceCache(VoiceConditioning(snapshot: Data(repeating: 255, count: 8))) }
    }

    @Test func chunksStayWithinTheTokenBudgetAndPreserveUTF16Ranges() throws {
        let tokenizer = try Tokenizer(model: Data(contentsOf: fixtures.appending(path: "tokenizer.model")))
        let joined = String(repeating: "🎙", count: 45)
        let text = "Hello world. " + joined + " world."
        var parts = SpeechChunks(text), spans: [String] = []
        while let chunk = parts.next(encode: tokenizer.encode) {
            #expect((1...50).contains(chunk.tokens.count))
            let range = try #require(Range(chunk.range, in: text))
            spans.append(String(text[range]))
        }
        #expect(spans.first == "Hello world.")
        #expect(spans.joined().filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace })
    }

    @Test func aLongRunOfLayoutWhitespaceDoesNotDelaySpeech() throws {
        var parts = SpeechChunks("Read" + String(repeating: " ", count: 100_000) + "this.")
        var probes = 0
        let chunk = try #require(parts.next { text in
            probes += 1
            return Array(text.utf8).map(Int.init)
        })
        #expect(probes < 12)
        #expect(chunk.range == NSRange(location: 0, length: 100_009))
        #expect(chunk.tokens == Array("Read this.".utf8).map(Int.init))
    }

    @Test func aTokenBudgetBreakDoesNotEndOrRestartASentence() throws {
        let sentence = "The library will open its reading room early on Saturdays through the end of the summer so that families who take the first bus into town can return their books before the market opens and still have time to meet their friends for breakfast at the cafe on the square."
        var chunks = SpeechChunks(sentence)
        var input: [String] = []
        while let chunk = chunks.next(encode: { Array($0.utf8).map(Int.init) }) {
            #expect(chunk.tokens.count <= SpeechChunk.tokenLimit)
            input.append(String(decoding: chunk.tokens.map(UInt8.init), as: UTF8.self))
        }
        #expect(input.count > 1)
        #expect(input.joined(separator: " ") == sentence)
    }

    @Test func noiseAndEndOfSpeechAreReproducible() {
        var a = Noise(state: 6, temperature: 0.3), b = a
        let first = a.latent()
        #expect(b.latent() == first)
        #expect(a.latent() != first)
        var quiet = Noise(state: 6, temperature: 0)
        #expect(quiet.latent().allSatisfy { $0 == 0 })
        var end = EndOfSpeech(trailingFrames: 3)
        let decisions = (0...10).map { frame in
            end.finished(frame: frame, logit: frame == 5 || frame == 7 ? 0 : -4)
        }
        #expect(decisions == Array(repeating: false, count: 10) + [true])
    }

    @Test func recordingLimitAndEncoderStateMatchTheCheckpoint() async throws {
        #expect(VoiceRecording.maximumDuration == 10)
        #expect(throws: RecordingError.tooLong) { try VoiceRecording(samples: Array(repeating: 0, count: VoiceRecording.maximumSampleCount + 1)) }
        #expect(throws: RecordingError.invalidAudio) { try VoiceRecording(samples: []) }
        #expect(throws: RecordingError.invalidAudio) { try VoiceRecording(samples: [.greatestFiniteMagnitude]) }
        #expect(throws: RecordingError.invalidAudio) { try VoiceRecording(samples: [.nan]) }
        let bos = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: bos) }
        try Data(count: 1024 * 4).write(to: bos)
        let encoder = try PocketVoiceEncoder(encoder: fixtures.appending(path: "mimi_encoder.mlmodelc"),
                                             prefill: fixtures.appending(path: "cond_prefill.mlmodelc"), bos: bos)
        let samples = Array(repeating: Float(0.1), count: SpeechFrame.sampleCount + 1)
        let snapshot = try await encoder.encode(VoiceRecording(samples: samples))
        let cache = try VoiceCache(snapshot)
        #expect(cache.positions == Array(repeating: 3, count: VoiceCache.layers))
        #expect(cache.caches.allSatisfy { $0.count == 2 * 3 * 1024 * 4 })
        let first = cache.caches[0].withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
        let expected = Float(samples.count) * 0.1 / Float(VoiceRecording.encoderWindow)
        #expect(abs(first - expected) < 0.00001)
        let inverse = try await encoder.encode(VoiceRecording(samples: samples.map { -$0 }))
        let inverseCache = try VoiceCache(inverse)
        let other = inverseCache.caches[0].withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
        #expect(abs(other + expected) < 0.00001)
    }

    @Test func aChunkWithoutAnEndSignalReportsTruncation() async throws {
        let synth = try stubSynthesizer(eosLogit: -8)
        let voice = try VoiceConditioning(snapshot: Data(contentsOf: fixtures.appending(path: "stub.safetensors")))
        await #expect(throws: PackError.self) {
            try await synth.synthesize("Hello.", voice: voice, seed: 1) { _ in }
        }
    }

    @Test(arguments: [false, true])
    func streamingContract(stub: Bool) async throws {
        let synth: any Synthesizer = stub ? try stubSynthesizer() : FakeSynthesizer(frames: 11)
        let voice = try VoiceConditioning(snapshot: Data(contentsOf: fixtures.appending(path: "stub.safetensors")))
        for silence in ["", " \n"] {
            try await synth.synthesize(silence, voice: voice, seed: 9) { _ in
                Issue.record("Empty requests must complete without producing audio")
            }
        }
        let text = "Hello world."
        let result = Mutex<[Float]>([])
        try await synth.synthesize(text, voice: voice, seed: 9) { frame in
            #expect(frame.range == NSRange(text.startIndex..., in: text))
            #expect(frame.samples.count == 1920)
            #expect(frame.samples.allSatisfy { $0 == frame.samples[0] })
            result.withLock { $0.append(frame.samples[0]) }
        }
        #expect(result.withLock { $0 } == (1...11).map(Float.init))
        enum Stop: Error { case failed }
        await #expect(throws: Stop.failed) {
            try await synth.synthesize(text, voice: voice, seed: 9) { _ in throw Stop.failed }
        }
        let delivered = Mutex(0)
        let task = Task {
            try await synth.synthesize(text, voice: voice, seed: 9) { frame in
                #expect(frame.samples[0] == 1)
                delivered.withLock { $0 += 1 }
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(delivered.withLock { $0 } == 1)
    }
}
