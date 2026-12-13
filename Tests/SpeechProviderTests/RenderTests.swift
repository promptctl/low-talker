import AudioToolbox
import AVFoundation
@testable import SpeechProvider
import SpeechRender
import SpeechSynthesis
import SpeechSynthesisFakes
import Synchronization
import TestProbes
import Testing

@Test func aFinalPartialBufferReportsOnlyTheValidByteCount() throws {
    let ring = try #require(SpeechRenderCreate(16, 4, 2))
    defer { SpeechRenderDestroy(ring) }
    let gen = SpeechRenderBegin(ring)
    #expect(SpeechRenderWrite(ring, gen, [1, 2, 3], 3))
    SpeechRenderFinish(ring, gen)
    var flags: AudioUnitRenderActionFlags = []
    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil))
    let result = SpeechRenderPull(ring, true, &flags, 16, &list)
    #expect(result == noErr)
    #expect(flags.contains(.offlineUnitRenderAction_Complete))
    #expect(list.mBuffers.mDataByteSize == 12)
    let samples = UnsafeBufferPointer(start: list.mBuffers.mData?.assumingMemoryBound(to: Float.self), count: 16)
    #expect(Array(samples.prefix(3)) == [1, 2, 3])
    #expect(samples.dropFirst(3).allSatisfy { $0 == 0 })
}

@Test func replacingAFullQueueDropsOldSpeechAndLetsTheNextRequestFinish() throws {
    let ring = try #require(SpeechRenderCreate(4, 4, 2))
    defer { SpeechRenderDestroy(ring) }
    let first = SpeechRenderBegin(ring)
    #expect(SpeechRenderWrite(ring, first, [1, 2], 2))
    #expect(SpeechRenderWrite(ring, first, [3, 4], 2))
    let second = SpeechRenderBegin(ring)
    var flags: AudioUnitRenderActionFlags = []
    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil))
    #expect(SpeechRenderPull(ring, false, &flags, 4, &list) == kAudioUnitErr_CannotDoInCurrentContext)
    #expect(!SpeechRenderAwaitDrained(ring, first))
    #expect(SpeechRenderWrite(ring, second, [5, 6], 2))
    SpeechRenderAbort(ring, first)
    SpeechRenderFinish(ring, second)
    list.mBuffers.mData = nil
    #expect(SpeechRenderPull(ring, false, &flags, 4, &list) == noErr)
    #expect(flags.contains(.offlineUnitRenderAction_Complete))
    #expect(list.mBuffers.mDataByteSize == 8)
    #expect(Array(UnsafeBufferPointer(start: list.mBuffers.mData?.assumingMemoryBound(to: Float.self), count: 2)) == [5, 6])
    #expect(SpeechRenderAwaitDrained(ring, second))
    #expect(SpeechRenderPull(ring, false, &flags, 5, &list) == kAudioUnitErr_TooManyFramesToProcess)
}

@Test func audioUnitListsOnlyEnabledVoicesAndDrainsARealSystemRequest() async throws {
    let domain = "lowtalker-test-" + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
    let selection = SystemVoiceSelection(domain: domain, changed: {})
    let voices = ["one", "two"].map { name in ProviderVoice(key: name, name: name, initiallyVisible: name == "one") { .init(snapshot: Data()) } }
    let unit = try SpeechUnit(componentDescription: OfflinePull.speechComponent, voices: { voices }, selection: selection, load: { FakeSynthesizer() })
    try unit.allocateRenderResources()
    defer { unit.deallocateRenderResources() }
    #expect(unit.speechVoices.map(\.name) == ["one"])
    try selection.set(voices[1].identifier, visible: true, default: voices[0].identifier)
    #expect(unit.speechVoices.map(\.name) == ["one", "two"])
    try selection.setEnabled(false)
    #expect(unit.speechVoices.isEmpty)
    try SystemVoiceSelection(domain: domain, changed: {}).setEnabled(true)
    #expect(unit.speechVoices.map(\.name) == ["one", "two"])
    let request = AVSpeechSynthesisProviderRequest(ssmlRepresentation: "<speak>Hello &amp; goodbye!</speak>", voice: unit.speechVoices[1])
    unit.synthesizeSpeechRequest(request)
    var pcm = [Float]()
    for index in 0..<32 {
        let result = await OfflinePull.read(unit, count: 173, at: Double(index * 173))
        try #require(result.status == noErr)
        pcm += result.pcm
        if result.complete { break }
    }
    #expect(pcm == VoiceLevel().apply(Array(repeating: Float(1), count: 1920) + Array(repeating: Float(2), count: 1920)))
    unit.cancelSpeechRequest()
    try selection.set(voices[0].identifier, visible: false, default: voices[0].identifier)
    try selection.set(voices[1].identifier, visible: false, default: voices[0].identifier)
    #expect(unit.speechVoices.isEmpty)
}

@Test func realtimePullCanExceedTheWholeRingAndRetryWithADifferentSize() throws {
    let ring = try #require(SpeechRenderCreate(8, 2, 2))
    defer { SpeechRenderDestroy(ring) }
    let gen = SpeechRenderBegin(ring)
    var flags: AudioUnitRenderActionFlags = []
    func pull(_ count: UInt32) -> (OSStatus, [Float]) {
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: .init(mNumberChannels: 1, mDataByteSize: 0, mData: nil))
        let status = SpeechRenderPull(ring, false, &flags, count, &list)
        return (status, Array(UnsafeBufferPointer(start: list.mBuffers.mData?.assumingMemoryBound(to: Float.self), count: Int(list.mBuffers.mDataByteSize) / 4)))
    }
    #expect(SpeechRenderWrite(ring, gen, [1, 2], 2))
    #expect(SpeechRenderWrite(ring, gen, [3, 4], 2))
    #expect(pull(8).0 == kAudioUnitErr_CannotDoInCurrentContext)
    #expect(pull(2).1 == [1, 2])
    #expect(SpeechRenderWrite(ring, gen, [5, 6], 2))
    #expect(SpeechRenderWrite(ring, gen, [7, 8], 2))
    SpeechRenderFinish(ring, gen)
    #expect(pull(8).1 == [3, 4, 5, 6, 7, 8])
    #expect(flags.contains(.offlineUnitRenderAction_Complete))
}

private func speak(_ saved: AVSpeechSynthesisProviderVoice, on unit: SpeechUnit) async -> OfflinePull {
    unit.synthesizeSpeechRequest(.init(ssmlRepresentation: "<speak>Hello.</speak>", voice: saved))
    return await OfflinePull.read(unit, count: 4096)
}

@Test func aRetainedVoiceRespectsBothSwitchesBeforeReadingItsSnapshot() async throws {
    let domain = "lowtalker-test-" + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
    let selection = SystemVoiceSelection(domain: domain, changed: {})
    let reads = Mutex(0)
    let voice = ProviderVoice(key: "saved", name: "Saved", initiallyVisible: true) {
        reads.withLock { $0 += 1 }
        return .init(snapshot: Data())
    }
    let unit = try SpeechUnit(componentDescription: OfflinePull.speechComponent, voices: { [voice] }, selection: selection, load: { FakeSynthesizer(frames: 1) })
    try unit.allocateRenderResources()
    defer { unit.deallocateRenderResources() }
    let saved = try #require(unit.speechVoices.first)
    try selection.set(voice.identifier, visible: false, default: voice.identifier)
    let hidden = await speak(saved, on: unit)
    #expect(hidden.status == noErr && hidden.complete && hidden.pcm.isEmpty)
    try selection.set(voice.identifier, visible: true, default: voice.identifier)
    try selection.setEnabled(false)
    let disabled = await speak(saved, on: unit)
    #expect(disabled.status == noErr && disabled.complete && disabled.pcm.isEmpty)
    #expect(reads.withLock { $0 } == 0)
    try selection.setEnabled(true)
    let restored = await speak(saved, on: unit)
    #expect(restored.status == noErr && restored.complete && restored.pcm.count == SpeechFrame.sampleCount)
    #expect(reads.withLock { $0 } == 1)
}

@Test func aFailedLoadCanRecoverOnTheSameAudioUnitAndReuseTheModel() async throws {
    let voice = ProviderVoice(key: "normal", name: "Working", initiallyVisible: true) { .init(snapshot: Data()) }
    let available = Mutex(false), successes = Mutex(0)
    let unit = try SpeechUnit(componentDescription: OfflinePull.speechComponent, voices: { [voice] }, selection: .init(domain: UUID().uuidString)) {
        guard available.withLock({ $0 }) else { throw CocoaError(.fileReadUnknown) }
        successes.withLock { $0 += 1 }
        return FakeSynthesizer(frames: 1)
    }
    try unit.allocateRenderResources()
    defer { unit.deallocateRenderResources() }
    let saved = try #require(unit.speechVoices.first)
    let failed = await speak(saved, on: unit)
    #expect(failed.status == noErr && failed.complete && failed.pcm.isEmpty)
    available.withLock { $0 = true }
    for _ in 0..<2 {
        let recovered = await speak(saved, on: unit)
        #expect(recovered.status == noErr && recovered.complete && recovered.pcm.count == SpeechFrame.sampleCount)
    }
    #expect(successes.withLock { $0 } == 1)
}

private extension PreparedSynthesizer {
    // [LAW:no-ambient-temporal-coupling] Run on the loader's actor. A second
    // caller can enter only when the first has suspended waiting for its model.
    func request(entered: Gate) async throws -> any Synthesizer {
        entered.open()
        return try await get()
    }
}

@Test func cancellingOneRequestLeavesTheSharedColdLoadRunning() async throws {
    let loading = Gate(), attempts = Mutex(0)
    let prepared = PreparedSynthesizer {
        attempts.withLock { $0 += 1 }
        await loading.wait()
        try Task.checkCancellation()
        return FakeSynthesizer()
    }
    await loading.changed.settled { loading.waiting == 1 }
    let started = Gate(), joined = Gate()
    let first = Task { try await prepared.request(entered: started) }
    await started.wait()
    let second = Task { try await prepared.request(entered: joined) }
    await joined.wait()
    first.cancel()
    await #expect(throws: CancellationError.self) { _ = try await first.value }
    #expect(loading.waiting == 1)
    loading.open()
    _ = try await second.value
    #expect(attempts.withLock { $0 } == 1)
}

@Test func interruptedOrFailedAURequestsEndAndAnotherRequestCanStartCleanly() async throws {
    let domain = "lowtalker-test-" + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
    let selection = SystemVoiceSelection(domain: domain, changed: {})
    let voice = ProviderVoice(key: "normal", name: "Working", initiallyVisible: true) { .init(snapshot: Data()) }
    let badVoice = ProviderVoice(key: "missing-cache", name: "Missing cache") { throw CocoaError(.fileReadNoSuchFile) }
    try selection.set(badVoice.identifier, visible: true, default: voice.identifier)
    let unit = try SpeechUnit(componentDescription: OfflinePull.speechComponent, voices: { [voice, badVoice] }, selection: selection, load: { FakeSynthesizer(frames: 64) })
    try unit.allocateRenderResources()
    defer { unit.cancelSpeechRequest(); unit.deallocateRenderResources() }
    func request(_ id: String) -> AVSpeechSynthesisProviderRequest {
        .init(ssmlRepresentation: "<speak>Hello.</speak>", voice: .init(name: "Test", identifier: id, primaryLanguages: ["en-US"], supportedLanguages: ["en-US"]))
    }
    unit.synthesizeSpeechRequest(request(voice.identifier))
    #expect(await OfflinePull.read(unit, count: 127).pcm.count == 127)
    unit.cancelSpeechRequest()
    let stopped = await OfflinePull.read(unit, count: 127)
    #expect(stopped.status == noErr && stopped.pcm.isEmpty && stopped.complete)
    for id in ["unknown", badVoice.identifier] {
        unit.synthesizeSpeechRequest(request(id))
        let failed = await OfflinePull.read(unit, count: 127)
        #expect(failed.status == noErr && failed.pcm.isEmpty && failed.complete)
    }
    unit.synthesizeSpeechRequest(request(voice.identifier))
    #expect(await OfflinePull.read(unit, count: 127).pcm.count == 127)
}
