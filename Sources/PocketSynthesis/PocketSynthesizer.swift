import CoreML
import Foundation
import ModelStorage
import PocketVoice
import SpeechSynthesis
import os

/// A loaded checkpoint. Only the networks and immutable constants are shared.
/// All recurrent state is local to an utterance. [LAW:no-shared-mutable-globals]
public actor PocketSynthesizer: Synthesizer {
    let prefill: MLModel
    private let step: MLModel
    private let flow: MLModel
    private let mimi: MLModel
    let constants: URL
    private let temperature: Double
    private let tokenizer: Tokenizer
    private let table: Data
    private let bos: MLMultiArray
    private let codecState: [(input: String, output: String, shape: [Int])]
    private let pcmOutput: String

    public init(_ installed: InstalledModel<PocketPack>) throws {
        try self.init(folder: installed.folder)
    }

    init(folder: URL) throws {
        let clock = ContinuousClock(), start = clock.now
        let log = Logger(subsystem: "ai.promptctl.low-talker", category: "pocket-tts")
        var loaded = false
        defer { log.info("model_load ready=\(loaded) duration=\(String(describing: start.duration(to: clock.now)), privacy: .public)") }
        struct Checkpoint: Decodable { let default_temperature: Double }
        let checkpoint = try JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: folder.appending(path: "manifest.json")))
        guard checkpoint.default_temperature.isFinite, checkpoint.default_temperature >= 0 else { throw PackError.invalid("sampling temperature") }
        temperature = checkpoint.default_temperature
        constants = folder.appending(path: "constants_bin")
        tokenizer = try Tokenizer(model: Data(contentsOf: constants.appending(path: "tokenizer.model")))
        table = try Data(contentsOf: constants.appending(path: "text_embed_table.bin"), options: .mappedIfSafe)
        guard table.count == (tokenizer.count + 1) * VoiceCache.width * 4 else { throw PackError.invalid("text embedding table size") }
        let bosData = try Data(contentsOf: constants.appending(path: "bos_emb.bin"))
        guard bosData.count == 32 * 4 else { throw PackError.invalid("BOS embedding size") }
        bos = try tensor(bosData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }, shape: [32])
        func load(_ name: String, units: MLComputeUnits) throws -> MLModel {
            let config = MLModelConfiguration()
            config.computeUnits = units
            return try MLModel(contentsOf: folder.appending(path: name + ".mlmodelc"), configuration: config)
        }
        prefill = try load("cond_prefill", units: .cpuAndGPU)
        step = try load("flowlm_step", units: .cpuAndGPU)
        flow = try load("flow_decoder_fused", units: .all)
        mimi = try load("mimi_decoder", units: .cpuOnly)

        // The conversion writes the decoder's state inputs and corresponding
        // outputs in order; their generated output names are not stable APIs.
        struct Schema: Decodable {
            struct Feature: Decodable { let name: String }
            let inputSchema: [Feature], outputSchema: [Feature]
        }
        let metadata = folder.appending(path: "mimi_decoder.mlmodelc/metadata.json")
        guard let schema = try JSONDecoder().decode([Schema].self, from: Data(contentsOf: metadata)).first,
              schema.inputSchema.first?.name == "latent", let pcm = schema.outputSchema.first,
              schema.inputSchema.count == schema.outputSchema.count else { throw PackError.invalid("Mimi state interface") }
        pcmOutput = pcm.name
        let model = mimi
        codecState = try zip(schema.inputSchema.dropFirst(), schema.outputSchema.dropFirst()).map { input, output in
            guard let shape = model.modelDescription.inputDescriptionsByName[input.name]?.multiArrayConstraint?.shape,
                  model.modelDescription.outputDescriptionsByName[output.name] != nil else { throw PackError.invalid("Mimi state \(input.name)") }
            return (input.name, output.name, shape.map(\.intValue))
        }
        loaded = true
    }

    public func conditioning(for voice: Voice) throws -> VoiceConditioning {
        VoiceConditioning(snapshot: try Data(contentsOf: constants.deletingLastPathComponent().appending(path: voice.embedding), options: .mappedIfSafe), level: VoiceLevel(decibels: voice.gainDecibels))
    }

    public func synthesize(_ text: String, voice: VoiceConditioning, seed: UInt64,
                           emit: @Sendable (SpeechFrame) async throws -> Void) async throws {
        try Task.checkCancellation()
        let snapshot = try VoiceCache(voice)
        var noise = Noise(state: seed, temperature: temperature)
        var chunks = SpeechChunks(text)
        while let chunk = chunks.next(encode: tokenizer.encode) {
            try Task.checkCancellation()
            let frames = try textConditioning(chunk.tokens)
            var state = try Self.conditioned(using: prefill, snapshot.expanded(), frames: frames, count: chunk.tokens.count)
            var codec = try Dictionary(uniqueKeysWithValues: codecState.map { row in
                (row.input, try tensor(row.shape, initial: row.input.hasSuffix("_cache") ? .nan : (row.input.hasSuffix("_first") ? 1 : 0)))
            })
            var sequence = try tensor([1, 1, 32], initial: .nan)
            var eos = EndOfSpeech(trailingFrames: chunk.trailingFrames)
            for frame in 0..<chunk.frameLimit {
                try Task.checkCancellation()
                var inputs = state
                inputs["sequence"] = sequence
                inputs["bos_emb"] = bos
                let generated = try step.frame(inputs)
                state = try Self.nextState(generated, positions: Self.stepPositions)
                if try eos.finished(frame: frame, logit: generated.array("var_2384")[0].floatValue) { break }
                let embedding = try tensor(floats(generated.array("input"), count: 1024), shape: [1, 1024])
                let latent = try flow.frame([
                    "transformer_out": embedding, "latent_init": try tensor(noise.latent(), shape: [1, 32])
                ]).array("latent_final")
                sequence = try tensor(floats(latent, count: 32), shape: [1, 1, 32])
                codec["latent"] = latent
                let decoded = try mimi.frame(codec)
                for row in codecState { codec[row.input] = try decoded.array(row.output) }
                let samples = try floats(decoded.array(pcmOutput), count: SpeechFrame.sampleCount)
                guard samples.allSatisfy(\.isFinite) else { throw PackError.invalid("decoder produced non-finite audio") }
                try await emit(SpeechFrame(samples: samples, range: chunk.range))
            }
            guard eos.heardEnd else { throw PackError.invalid("FlowLM reached the frame limit without an end-of-speech signal") }
        }
    }

    private func textConditioning(_ tokens: [Int]) throws -> MLMultiArray {
        let frames = try tensor([1, 256, VoiceCache.width])
        frames.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            table.withUnsafeBytes { table in
                for (row, id) in tokens.enumerated() {
                    UnsafeMutableRawPointer(buffer.baseAddress! + row * VoiceCache.width)
                        .copyMemory(from: table.baseAddress!.advanced(by: id * VoiceCache.width * 4), byteCount: VoiceCache.width * 4)
                }
            }
        }
        return frames
    }

    static func conditioned(using prefill: MLModel, _ state: [String: MLMultiArray], frames: MLMultiArray, count: Int) throws -> [String: MLMultiArray] {
        var inputs = state
        inputs["conditioning"] = frames
        inputs["valid_len"] = try tensor([1], initial: Float(count))
        let output = try prefill.frame(inputs)
        return try Self.nextState(output, positions: Self.prefillPositions)
    }

    private static let prefillPositions = [438, 849, 1260, 1671, 2082, 2310]
    private static let stepPositions = [425, 811, 1197, 1583, 1969, 2355]
    private static let cacheSuffixes = ["_1", "_3", "_5", "_7", "_9", ""]

    private static func nextState(_ output: any MLFeatureProvider, positions: [Int]) throws -> [String: MLMultiArray] {
        var state: [String: MLMultiArray] = [:]
        for i in 0..<VoiceCache.layers {
            state["cache\(i)"] = try output.array("new_cache\(cacheSuffixes[i])_internal_tensor_assign_2")
            state["position\(i)"] = try output.array("var_\(positions[i])")
        }
        return state
    }
}

extension MLModel {
    func frame(_ inputs: [String: MLMultiArray]) throws -> any MLFeatureProvider {
        try autoreleasepool {
            try prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
        }
    }
}
