import Foundation
@testable import PocketSpeech
import SpeechProvider
import TestProbes
import Testing

@Test @MainActor func aHiddenVoiceCanBePreviewedAndStoppedDuringPreparation() async throws {
    let audition = Audition()
    let voice = ProviderVoice(key: "hidden", name: "Hidden") { .init(snapshot: Data()) }
    let loading = Gate()
    audition.play(voice, load: {
        await loading.wait()
        throw CocoaError(.fileReadUnknown)
    }) { _ in Issue.record("A stopped preview reported a failure") }
    await loading.changed.settled { loading.waiting == 1 }
    let preparing = try #require(audition.preview)
    #expect(preparing.identifier == voice.identifier && preparing.preparing)
    audition.stop()
    #expect(audition.preview == nil)
    await loading.changed.settled { loading.waiting == 0 }

    // A later, genuine failure must clear progress and report the cause.
    let failed = Gate()
    audition.play(voice, load: { throw CocoaError(.fileReadNoSuchFile) }) { error in
        #expect((error as? CocoaError)?.code == .fileReadNoSuchFile)
        failed.open()
    }
    await failed.wait()
    #expect(audition.preview == nil)
}
