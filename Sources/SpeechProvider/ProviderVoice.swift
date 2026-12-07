import AVFAudio
import Foundation
import Identity
import SpeechSynthesis

/// A system identifier and the local conditioning used to serve it.
public struct ProviderVoice: Sendable {
    public let name: String
    public let identifier: String
    public let recordingID: UUID?
    public let initiallyVisible: Bool
    public let load: @Sendable () async throws -> VoiceConditioning

    public init(key: String, name: String, initiallyVisible: Bool = false, recordingID: UUID? = nil, load: @escaping @Sendable () async throws -> VoiceConditioning) {
        self.name = name
        self.recordingID = recordingID
        self.initiallyVisible = initiallyVisible
        identifier = AppIdentity.speechProviderBundleIdentifier + "." + key
        self.load = load
    }

    public static func defaultIdentifier(in voices: [Self]) -> String? {
        voices.first(where: \.initiallyVisible)?.identifier
    }

    var systemVoice: AVSpeechSynthesisProviderVoice {
        .init(name: name, identifier: identifier, primaryLanguages: ["en-US"], supportedLanguages: ["en-US"])
    }
}
