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
    private let installed: InstalledModel<PocketPack>
    private let resources: URL
    let recordings: Result<RecordedVoices, Error>

    public init(bundle: Bundle) throws {
        guard let resources = bundle.resourceURL else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let root = resources.appending(path: ModelStore<PocketPack>.carriedResourceName).appending(path: PocketPack.sourceDirectory)
        installed = try ModelStore<PocketPack>(directory: root).installedModel(.english)
        self.resources = resources
        recordings = Result { try RecordedVoices.live() }
    }

    public static func inContainingApp(_ app: Bundle) throws -> Self {
        guard let plugins = app.builtInPlugInsURL, let bundle = Bundle(url: plugins.appending(path: "LowTalkerSpeech.appex")) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try Self(bundle: bundle)
    }

    public func voices() throws -> [ProviderVoice] {
        var list = Voice.catalog.map { voice in
            let path = installed.folder.appending(path: voice.embedding)
            return ProviderVoice(key: voice.name, name: voice.name.replacingOccurrences(of: "_", with: " ").capitalized,
                                 initiallyVisible: voice.name == Voice.defaultName) {
                try VoiceConditioning(snapshot: Data(contentsOf: path, options: .mappedIfSafe), level: VoiceLevel(decibels: voice.gainDecibels))
            }
        }
        // A personal build may carry an additional local voice. Only the
        // explicit personal build input supplies it; the release pack excludes it.
        let cosette = resources.appending(path: "personal-voices/cosette.safetensors")
        if FileManager.default.fileExists(atPath: cosette.path) {
            list.append(ProviderVoice(key: "cosette", name: "Cosette") {
                try VoiceConditioning(snapshot: Data(contentsOf: cosette, options: .mappedIfSafe), level: VoiceLevel(decibels: 8.77))
            })
        }
        do {
            let store = try recordings.get()
            list += try store.sources().map { store.provider(for: $0, make: encode) }
        } catch {
            Logger(subsystem: "ai.promptctl.low-talker", category: "voices").error("recorded_voice_catalog_unavailable code=\((error as NSError).code)")
        }
        return list
    }
    func encode(_ recording: VoiceRecording) async throws -> VoiceConditioning {
        try Task.checkCancellation()
        let result = try await PocketVoiceEncoder(installed).encode(recording)
        try Task.checkCancellation()
        return try await result.calibrated(using: synthesizer())
    }

    public func synthesizer() throws -> PocketSynthesizer { try PocketSynthesizer(installed) }
}
