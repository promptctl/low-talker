import Foundation
import ModelStorage

/// The English 100M checkpoint. Its two manifests belong in the voice store so a
/// dictation bench cannot mistake the pack for a WhisperKit model.
public enum PocketPack: String, StoredModel {
    case english = "pocket-tts-english-2026-10"

    public enum Part: String, StorePart {
        case weights, encoder
    }

    public var parts: [Part] { [.weights, .encoder] }
    public static let repository = "FluidInference/pocket-tts-coreml"
    public static let revision = "c2e998e269e4d4b51f74061faddb8450cd8f9a9a"
    public static let checkpoint = "v2.1/english_2026-10"
    public static let upstreamEncoder = "mimi_encoderv2.mlmodelc"
    public static let encoder = "mimi_encoder-english_2026-10-6fb0dcad.mlmodelc"
    public static let sourceDirectory = "voice-store/" + revision

    public static let programs = ["cond_prefill", "flowlm_step", "flow_decoder_fused", "mimi_decoder"]

    public func entries(of part: Part) -> [String] {
        switch part {
        case .encoder: [Self.upstreamEncoder]
        case .weights:
            Self.programs.map { $0 + ".mlmodelc" } +
            ["manifest.json", "constants/mimi_init_state.npz", "constants_bin/tokenizer.model",
             "constants_bin/text_embed_table.bin", "constants_bin/bos_emb.bin", "constants_bin/bos_before_voice.bin",
             "constants_bin/speaker_proj_weight.bin"] + Voice.catalog.map(\.embedding)
        }
    }

    public func accepts(_ manifest: Manifest, for part: Part) -> Bool {
        guard let expected = try? installedManifest(for: part) else { return false }
        return expected == manifest
    }

    package func installedManifest(for part: Part) throws -> Manifest {
        let origin = try upstreamManifest(for: part)
        guard part == .encoder else { return origin }
        return try Manifest(folder: origin.folder, files: origin.files.map {
            Manifest.File(path: Self.encoder + $0.path.dropFirst(Self.upstreamEncoder.count), size: $0.size)
        })
    }

    package func upstreamManifest(for part: Part) throws -> Manifest {
        let repo = "models/" + Self.repository
        let folder = part == .weights ? repo + "/" + Self.checkpoint : repo
        let entries = Set(entries(of: part))
        let expected = Self.upstreamFiles.compactMap { path, size -> Manifest.File? in
            let prefix = part == .weights ? Self.checkpoint + "/" : ""
            guard path.hasPrefix(prefix) else { return nil }
            let relative = String(path.dropFirst(prefix.count))
            let root = String(relative.prefix { $0 != "/" })
            guard entries.contains(relative) || entries.contains(root) else { return nil }
            return Manifest.File(path: relative, size: size)
        }
        return try Manifest(folder: folder, files: expected)
    }

}

public struct Voice: Codable, Hashable, Sendable {
    public let name: String
    public let recording: URL
    public let source: Source
    public var embedding: String { "constants_bin/\(name).safetensors" }

    public enum Source: String, Codable, Sendable {
        case alba = "Alba MacKenna"
        case vctk = "CSTR VCTK Corpus, University of Edinburgh"
        case voiceZero = "Voice-Zero, LibriVox"
        case unmute = "Unmute Voice Donation Project"
        case kyutai = "Kyutai"
        case commonVoice = "Mozilla Common Voice"

        public var license: String {
            switch self {
            case .alba, .vctk: "CC-BY-4.0"
            case .voiceZero, .unmute, .kyutai, .commonVoice: "CC0-1.0"
            }
        }
    }

    private init(_ name: String, _ source: Source, _ path: String) {
        self.name = name
        self.source = source
        let repository = source == .commonVoice ? "pocket-tts/blob/add_lang_not_documented" : "tts-voices/blob/main"
        self.recording = URL(string: "https://huggingface.co/kyutai/\(repository)/\(path)")!
    }

    // [LAW:one-source-of-truth] The model installer, the speech provider and the
    // notices all name speakers from the recording that licensed their voice.
    public static let catalog = [
        Voice("alba", .alba, "alba-mackenna/casual.wav"),
        Voice("anna", .vctk, "vctk/p228_023_enhanced.wav"),
        Voice("azelma", .vctk, "vctk/p303_023_enhanced.wav"),
        Voice("bill_boerst", .voiceZero, "voice-zero/bill_boerst.wav"),
        Voice("caro_davy", .voiceZero, "voice-zero/caro_davy.wav"),
        Voice("charles", .vctk, "vctk/p254_023_enhanced.wav"),
        Voice("eponine", .vctk, "vctk/p262_023_enhanced.wav"),
        Voice("estelle", .kyutai, "unmute-prod-website/developpeuse-3.wav"),
        Voice("eve", .vctk, "vctk/p361_023_enhanced.wav"),
        Voice("fantine", .vctk, "vctk/p244_023_enhanced.wav"),
        Voice("george", .vctk, "vctk/p315_023_enhanced.wav"),
        Voice("giovanni", .commonVoice, "common_voice_it_36520747-enhanced-v2.mp3"),
        Voice("jane", .vctk, "vctk/p339_023_enhanced.wav"),
        Voice("javert", .unmute, "voice-donations/Butter.wav"),
        Voice("lola", .commonVoice, "common_voice_es_19762977-enhanced-v2.mp3"),
        Voice("marius", .unmute, "voice-donations/Selfie.wav"),
        Voice("mary", .vctk, "vctk/p333_023_enhanced.wav"),
        Voice("michael", .vctk, "vctk/p360_023_enhanced.wav"),
        Voice("paul", .vctk, "vctk/p259_023_enhanced.wav"),
        Voice("peter_yearsley", .voiceZero, "voice-zero/peter_yearsley.wav"),
        Voice("stuart_bell", .voiceZero, "voice-zero/stuart_bell.wav"),
        Voice("vera", .vctk, "vctk/p229_023_enhanced.wav")
    ]
}
