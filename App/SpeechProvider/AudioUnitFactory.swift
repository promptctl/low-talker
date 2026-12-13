import AVFoundation
import CoreAudioKit
import PocketSpeech
import SpeechProvider

public final class AudioUnitFactory: NSObject, AUAudioUnitFactory {
    public func beginRequest(with context: NSExtensionContext) {}

    public func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        // [LAW:no-silent-failure] Report a missing pack to the host at creation.
        let library = try PocketSpeech(bundle: Bundle(for: Self.self))
        return try SpeechUnit(componentDescription: componentDescription,
                              voices: { try library.voices() }, load: { try await library.synthesizer() })
    }
}
