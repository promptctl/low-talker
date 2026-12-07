import AVFoundation
import Foundation
@testable import SpeechProvider
import SpeechSynthesisFakes
import Synchronization
import Testing

@Test func originalSSMLRangesSurviveEscapesInlineTagsAndRepeatedText() throws {
    let ssml = "<speak><s>A &amp; 🐣.</s><s>A &amp; 🐣.</s><p><![CDATA[One!]]> Two <prosody rate='50%'>slow</prosody> words.</p></speak>"
    let parts = try Utterance(ssml: ssml).parts
    let source = ssml as NSString
    #expect(parts.compactMap(\.sentence).map(source.substring(with:)) ==
            ["A &amp; 🐣.", "A &amp; 🐣.", "One!", "Two <prosody rate='50%'>slow</prosody> words."])
    #expect(parts.compactMap(\.sentence).prefix(2) == [NSRange(location: 10, length: 11), NSRange(location: 28, length: 11)])
    #expect(parts.first { $0.text == "slow" }?.prosody.rate == 0.5)
    let metadata = "<speak><metadata><title>Private draft.</title></metadata>Read this.</speak>"
    let spoken = try Utterance(ssml: metadata).parts
    #expect(spoken.map(\.text) == ["Read this."])
    #expect(spoken.compactMap(\.sentence) == [(metadata as NSString).range(of: "Read this.")])
    #expect(throws: ProviderError.invalidSSML) { try Utterance(ssml: "<!DOCTYPE speak><speak>Hi.</speak>") }
}

@Test(arguments: [50, 100, 200])
func providerMarksFirstOutputByteOfEverySentence(_ percentage: Int) throws {
    let voice = ProviderVoice(key: "marker", name: "Marker", initiallyVisible: true) { .init(snapshot: Data()) }
    let description = AudioComponentDescription(componentType: kAudioUnitType_SpeechSynthesizer, componentSubType: 0x4c745370,
                                                 componentManufacturer: 0x50724374, componentFlags: 0, componentFlagsMask: 0)
    let unit = try SpeechUnit(componentDescription: description, voices: { [voice] }, selection: SystemVoiceSelection(domain: UUID().uuidString), load: { FakeSynthesizer(frames: 1) })
    let source = "<speak><s><prosody rate='\(percentage)%'>First.</prosody></s><s>Second!</s></speak>"
    let request = AVSpeechSynthesisProviderRequest(ssmlRepresentation: source, voice: voice.systemVoice)
    let events = Mutex<[(String, Int)]>([])
    unit.speechSynthesisOutputMetadataBlock = { markers, original in
        events.withLock { values in
            for marker in markers {
                values.append(((original.ssmlRepresentation as NSString).substring(with: marker.textRange), marker.byteSampleOffset))
            }
        }
    }
    try unit.allocateRenderResources()
    defer { unit.deallocateRenderResources() }
    unit.synthesizeSpeechRequest(request)
    var time = AudioTimeStamp()
    time.mFlags = .sampleTimeValid
    for _ in 0..<64 {
        var flags: AudioUnitRenderActionFlags = []
        var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: .init(mNumberChannels: 1, mDataByteSize: 0, mData: nil))
        try #require(unit.renderBlock(&flags, &time, 257, 0, &buffers, nil) == noErr)
        time.mSampleTime += 257
        if flags.contains(.offlineUnitRenderAction_Complete) { break }
    }
    let received = events.withLock { $0 }
    #expect(received.map(\.0) == ["First.", "Second!"])
    #expect(received.map(\.1) == [0, 1920 * 100 / percentage * 4])
}
