import Foundation
import SpeechProvider
import SpeechSynthesis
import Synchronization
import Testing

@Test func appAndProviderAgreeOnSelectedVoicesAcrossLaunchesAndCatalogUpdates() throws {
    let domain = "lowtalker-test-" + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
    let refreshes = Mutex(0)
    let app = SystemVoiceSelection(domain: domain) { refreshes.withLock { $0 += 1 } }
    let provider = SystemVoiceSelection(domain: domain)
    let voices = ["one", "two", "three"].map { key in
        ProviderVoice(key: key, name: key, initiallyVisible: key == "one") { VoiceConditioning(snapshot: Data()) }
    }
    #expect(try provider.advertised(voices).map(\.name) == ["one"])
    #expect(try provider.advertised(voices.reversed()).map(\.name) == ["one"])
    try app.set(voices[1].identifier, visible: true, default: voices[0].identifier)
    #expect(try provider.advertised(voices).map(\.name) == ["one", "two"])
    try app.set(voices[0].identifier, visible: false, default: voices[0].identifier)
    try app.set(voices[1].identifier, visible: false, default: voices[0].identifier)
    try app.set(voices[1].identifier, visible: false, default: voices[0].identifier)
    #expect(try provider.advertised(voices.reversed()).isEmpty)
    #expect(refreshes.withLock { $0 } == 3)
}
