import AudioToolbox
import AVFoundation
import SpeechProvider
import SpeechRender
import SpeechSynthesis
import SpeechSynthesisFakes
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

@Test func audioUnitListsOnlyEnabledVoicesAndDrainsARealSystemRequest() throws {
    let domain = "lowtalker-test-" + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
    let selection = SystemVoiceSelection(domain: domain, changed: {})
    let voices = ["one", "two"].map { name in ProviderVoice(key: name, name: name, initiallyVisible: name == "one") { .init(snapshot: Data()) } }
    let component = AudioComponentDescription(componentType: kAudioUnitType_SpeechSynthesizer, componentSubType: 0x4c745370,
                                             componentManufacturer: 0x50724374, componentFlags: 0, componentFlagsMask: 0)
    let unit = try SpeechUnit(componentDescription: component, voices: { voices }, selection: selection, load: { FakeSynthesizer() })
    try unit.allocateRenderResources()
    defer { unit.deallocateRenderResources() }
    #expect(unit.speechVoices.map(\.name) == ["one"])
    try selection.set(voices[1].identifier, visible: true, default: voices[0].identifier)
    #expect(unit.speechVoices.map(\.name) == ["one", "two"])
    try selection.setEnabled(false)
    #expect(unit.speechVoices.isEmpty)
    try SystemVoiceSelection(domain: domain).setEnabled(true)
    #expect(unit.speechVoices.map(\.name) == ["one", "two"])
    let request = AVSpeechSynthesisProviderRequest(ssmlRepresentation: "<speak>Hello &amp; goodbye!</speak>", voice: unit.speechVoices[1])
    unit.synthesizeSpeechRequest(request)
    let render = unit.renderBlock
    var timestamp = AudioTimeStamp()
    timestamp.mFlags = .sampleTimeValid
    var pcm = [Float]()
    for _ in 0..<32 {
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil))
        var flags: AudioUnitRenderActionFlags = []
        let status = render(&flags, &timestamp, 173, 0, &list, nil)
        try #require(status == noErr)
        let count = Int(list.mBuffers.mDataByteSize) / MemoryLayout<Float>.size
        pcm += UnsafeBufferPointer(start: list.mBuffers.mData?.assumingMemoryBound(to: Float.self), count: count)
        timestamp.mSampleTime += 173
        if flags.contains(.offlineUnitRenderAction_Complete) { break }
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

@Test func interruptedOrFailedAURequestsEndAndAnotherRequestCanStartCleanly() throws {
    let voice = ProviderVoice(key: "normal", name: "Working") { .init(snapshot: Data()) }
    let badVoice = ProviderVoice(key: "missing-cache", name: "Missing cache") { throw CocoaError(.fileReadNoSuchFile) }
    let desc = AudioComponentDescription(componentType: kAudioUnitType_SpeechSynthesizer, componentSubType: 0x4c745370,
                                         componentManufacturer: 0x50724374, componentFlags: 0, componentFlagsMask: 0)
    let unit = try SpeechUnit(componentDescription: desc, voices: { [voice, badVoice] }, load: { FakeSynthesizer(frames: 64) })
    try unit.allocateRenderResources()
    defer { unit.cancelSpeechRequest(); unit.deallocateRenderResources() }
    let render = unit.renderBlock
    func request(_ id: String) -> AVSpeechSynthesisProviderRequest {
        .init(ssmlRepresentation: "<speak>Hello.</speak>", voice: .init(name: "Test", identifier: id, primaryLanguages: ["en-US"], supportedLanguages: ["en-US"]))
    }
    func pull() throws -> (Int, Bool) {
        var flags: AudioUnitRenderActionFlags = [], time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: .init(mNumberChannels: 1, mDataByteSize: 0, mData: nil))
        try #require(render(&flags, &time, 127, 0, &list, nil) == noErr)
        return (Int(list.mBuffers.mDataByteSize), flags.contains(.offlineUnitRenderAction_Complete))
    }
    unit.synthesizeSpeechRequest(request(voice.identifier))
    #expect(try pull().0 == 508)
    unit.cancelSpeechRequest()
    let stopped = try pull()
    #expect(stopped.0 == 0 && stopped.1)
    for id in ["unknown", badVoice.identifier] {
        unit.synthesizeSpeechRequest(request(id))
        let failed = try pull()
        #expect(failed.0 == 0 && failed.1)
    }
    unit.synthesizeSpeechRequest(request(voice.identifier))
    #expect(try pull().0 == 508)
}
