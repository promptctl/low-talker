import AVFoundation
import Foundation
import ModelStorage
import os
import PocketSynthesis
import PocketVoice
import SpeechProvider
import SpeechSynthesis

/// Both the app's audition and the system provider open the single store in
/// the extension. Loading a catalog does not load the Core ML networks.
public struct PocketSpeech: Sendable {
    private static let models = ResidentModel()
    private let installed: InstalledModel<PocketPack>
    // [LAW:no-ambient-temporal-coupling] A temporarily unavailable shared
    // container must not hide custom voices for the lifetime of the provider.
    var recordings: RecordedVoices { get throws { try RecordedVoices.live() } }

    public init(bundle: Bundle) throws {
        guard let resources = bundle.resourceURL else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let root = resources.appending(path: ModelStore<PocketPack>.carriedResourceName).appending(path: PocketPack.sourceDirectory)
        installed = try ModelStore<PocketPack>(directory: root).installedModel(.english)
    }

    public static func inContainingApp(_ app: Bundle) throws -> Self {
        guard let plugins = app.builtInPlugInsURL, let bundle = Bundle(url: plugins.appending(path: "LowTalkerSpeech.appex")) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try Self(bundle: bundle)
    }

    // [LAW:one-source-of-truth] The system and the staged replay use the same
    // snapshot paths, gains and default selection, independent of recordings.
    static func presets(in installed: InstalledModel<PocketPack>) -> [ProviderVoice] {
        Voice.catalog.map { voice in
            let path = installed.folder.appending(path: voice.embedding)
            return ProviderVoice(key: voice.name, name: voice.name.replacingOccurrences(of: "_", with: " ").capitalized,
                                 initiallyVisible: voice.name == Voice.defaultName) {
                try VoiceConditioning(snapshot: Data(contentsOf: path, options: .mappedIfSafe), level: VoiceLevel(decibels: voice.gainDecibels))
            }
        }
    }

    public func voices() throws -> [ProviderVoice] {
        do { return try voices(read: { try $0.sources() }) }
        catch {
            Logger(subsystem: "ai.promptctl.low-talker", category: "voices").error("recorded_voice_catalog_unavailable code=\((error as NSError).code)")
            return Self.presets(in: installed)
        }
    }

    // [LAW:single-enforcer] The host and provider share catalog construction.
    // Only the host can recover interrupted writes and show an error to the user.
    func voices(read: (RecordedVoices) throws -> [RecordedVoice]) throws -> [ProviderVoice] {
        let store = try recordings
        let takes = try read(store)
        return try Self.presets(in: installed) + store.imports.voices() + takes.map { store.provider(for: $0, make: encode) }
    }
    func encode(_ recording: VoiceRecording) async throws -> VoiceConditioning {
        try Task.checkCancellation()
        let result = try await PocketVoiceEncoder(installed).encode(recording)
        try Task.checkCancellation()
        return try await result.calibrated(using: synthesizer())
    }

    public func synthesizer() async throws -> PocketSynthesizer { try await Self.models.get(installed) }
}

private actor ResidentModel {
    var cached: (URL, PocketSynthesizer)?

    func get(_ installed: InstalledModel<PocketPack>) throws -> PocketSynthesizer {
        let clock = ContinuousClock(), start = clock.now
        let cold = cached?.0 != installed.folder
        let log = Logger(subsystem: "ai.promptctl.low-talker", category: "pocket-tts")
        defer {
            log.info("model_access cold=\(cold) duration=\(String(describing: start.duration(to: clock.now)), privacy: .public)")
        }
        if let cached, cached.0 == installed.folder { return cached.1 }
        let model = try PocketSynthesizer(installed)
        cached = (installed.folder, model)
        return model
    }
}
