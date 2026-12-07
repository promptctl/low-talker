import Foundation
@testable import PocketSynthesis
import SpeechSynthesis
import SpeechSynthesisFakes
import Synchronization
import Testing

private let fixtures = Bundle.module.resourceURL!.appending(path: "Fixtures")

private func stubSynthesizer() throws -> PocketSynthesizer {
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
    try Data(count: 32 * 4).write(to: constants.appending(path: "bos_emb.bin"))
    try Data(#"{"default_temperature":0.3}"#.utf8).write(to: folder.appending(path: "manifest.json"))
    return try PocketSynthesizer(folder: folder)
}

@Suite struct SynthesisTests {
    @Test func vocabularyIDsAndFallbackFollowModelOrder() throws {
        let tokenizer = try Tokenizer(model: Data(contentsOf: fixtures.appending(path: "tokenizer.model")))
        #expect(tokenizer.encode("Hello world.") == [257, 258, 259])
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

    @Test(arguments: [false, true])
    func streamingContract(stub: Bool) async throws {
        let synth: any Synthesizer = stub ? try stubSynthesizer() : FakeSynthesizer(frames: 11)
        let voice = try VoiceConditioning(snapshot: Data(contentsOf: fixtures.appending(path: "stub.safetensors")))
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
