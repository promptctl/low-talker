import AVFoundation
import CoreAudioKit
import PocketSpeech
import SpeechProvider

public final class AudioUnitFactory: NSObject, AUAudioUnitFactory {
    public func beginRequest(with context: NSExtensionContext) {}

    public func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        let library = Result { try PocketSpeech(bundle: Bundle(for: Self.self)) }
        return try SpeechUnit(componentDescription: componentDescription,
                              voices: { try library.get().voices() }, load: { try await library.get().synthesizer() })
    }
}
