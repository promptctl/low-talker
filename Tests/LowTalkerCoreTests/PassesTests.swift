@testable import LowTalkerCore
import Testing

/// How much of the speech an engine hears, as a type a bookkeeping is made for.
private protocol Hears: Sendable {
    static var extent: Utterance.Extent { get }
}

private enum HearsSpeech: Hears {
    static var extent: Utterance.Extent { .speech }
}

private enum HearsArrived: Hears {
    static var extent: Utterance.Extent { .arrived }
}

/// Bookkeeping that keeps the sample count of every pass read into it, as a word each, for an
/// engine that hears `Engine.extent` of the speech.
private struct Reads<Engine: Hears>: PassBookkeeping, Equatable {
    static var hears: Utterance.Extent { Engine.extent }
    var floor: Int
    var reads: [Int] = []

    func partial(unread: Partial.Unread?) -> Partial {
        Partial(confirmed: Transcript(words: []), tentative: Transcript(words: reads.map { Transcript.Word(text: " \($0)", time: 0...0, confidence: 1.0) }), repunctuated: 0, unread: unread)
    }

    func reading(_ speech: Utterance.Speech) -> Reads {
        var next = self
        next.reads.append(speech.samples.count)
        return next
    }
}

private struct Refused: Error {}

@Suite struct PassesTests {
    static func speech(_ seconds: Double) -> AudioClip {
        AudioClip(samples: Array(repeating: 0.5, count: AudioClip.sampleCount(for: seconds)))
    }

    /// Too quiet to be speech after `speech`, but not digital silence.
    static func quiet(_ seconds: Double) -> AudioClip {
        AudioClip(samples: Array(repeating: 0.001, count: AudioClip.sampleCount(for: seconds)))
    }

    /// Speech of `count` samples, all of them arrived, during the hold.
    private static func held(_ count: Int) -> Utterance.Speech {
        Utterance.Speech(arrived: Array(repeating: 0.5, count: count), through: count, ended: false, timeline: Timeline())
    }

    /// A pass waits for more speech than the last pass read, than the last pass the engine
    /// failed to read was handed, and than the bookkeeping's floor: the most of the three.
    @Test func aPassWaitsPastAllThreeBounds() {
        var passes = Passes(Reads<HearsSpeech>(floor: 16_000))
        #expect(passes.passable == 16_000)
        passes.read(Self.held(20_000), leaving: Reads(floor: 16_000))
        #expect(passes.passable == 20_000)
        passes.miss(Self.held(24_000), for: .engine(Refused()))
        #expect(passes.passable == 24_000)
        passes.read(Self.held(25_000), leaving: Reads(floor: 40_000))
        #expect(passes.passable == 40_000)
    }

    /// The speech the engine was handed with quiet arriving after the last pass began, and the
    /// transcription it read: a pass over 1.2 s of speech, then 0.2 s of quiet and the key up.
    private static func quietAfterTheLastPass<Engine: Hears>(_ engine: Engine.Type) async throws -> (arrived: [Int], transcription: Transcription) {
        let (clips, feed) = AsyncStream<AudioClip>.makeStream()
        let (started, start) = AsyncStream<Void>.makeStream()
        let feeding = Task {
            var passes = started.makeAsyncIterator()
            feed.yield(Self.speech(1.2))
            _ = await passes.next()
            feed.yield(Self.quiet(0.2))
            feed.finish()
        }
        var arrived: [Int] = []
        let transcription = try await Passes.transcribe(clips, from: Reads<Engine>(floor: 0), pass: { speech, reads throws(TranscriptionFailure) in
            arrived.append(speech.arrived)
            start.yield()
            return reads.reading(speech)
        }, partial: { _ in })
        start.finish()
        await feeding.value
        return (arrived, transcription)
    }

    /// Quiet that arrives within the hangover after the last pass began is handed to one more
    /// pass when the engine hears the hangover's quiet, whether the key is still down or has come
    /// up, so its transcript is read from that quiet and not from the silence that stood in for
    /// it. An engine that reads the quiet as that silence is handed no pass for it: the pass in
    /// flight when the quiet came was its last, and the transcription says no pass read it after
    /// the key came up.
    @Test func quietAfterTheLastPassIsReadByAnEngineThatHearsIt() async throws {
        #expect(try await Self.quietAfterTheLastPass(HearsArrived.self).arrived == [19_200, 22_400])
        let speaking = try await Self.quietAfterTheLastPass(HearsSpeech.self)
        #expect(speaking.arrived == [19_200])
        #expect(!speaking.transcription.finalPass)
    }

    /// Speech that never passes the floor during the hold is read by one pass once the key comes
    /// up, and the transcription says a pass read it then.
    @Test func aPassOnceTheKeyIsUpIsAFinalPass() async throws {
        let (clips, feed) = AsyncStream<AudioClip>.makeStream()
        feed.yield(Self.speech(1.2))
        feed.finish()
        var ended: [Bool] = []
        let transcription = try await Passes.transcribe(clips, from: Reads<HearsSpeech>(floor: .max), pass: { speech, reads throws(TranscriptionFailure) in
            ended.append(speech.ended)
            return reads.reading(speech)
        }, partial: { _ in })
        #expect(ended == [true])
        #expect(transcription.finalPass)
    }

    /// A pass the engine fails to read during the hold advances nothing: the next pass is handed
    /// the bookkeeping the last pass read left, over more speech, and the partials count the miss.
    @Test func aFailedPassHandsTheNextTheLastGoodBookkeeping() async throws {
        let (clips, feed) = AsyncStream<AudioClip>.makeStream()
        let (started, start) = AsyncStream<Void>.makeStream()
        let feeding = Task {
            var passes = started.makeAsyncIterator()
            feed.yield(Self.speech(1.2))
            for _ in 0..<2 {
                _ = await passes.next()
                feed.yield(Self.speech(0.5))
            }
            feed.finish()
        }
        var handed: [Reads<HearsSpeech>] = []
        var partials: [Partial] = []
        let transcription = try await Passes.transcribe(clips, from: Reads<HearsSpeech>(floor: 16_000), pass: { speech, reads throws(TranscriptionFailure) in
            handed.append(reads)
            start.yield()
            if handed.count == 2 { throw .engine(Refused()) }
            return reads.reading(speech)
        }, partial: { partials.append($0) })
        start.finish()
        await feeding.value
        let hangover = Utterance.hangover
        #expect(handed.map(\.reads) == [[], [19_200 + hangover], [19_200 + hangover]])
        #expect(transcription.transcript.text == " \(19_200 + hangover) \(35_200 + hangover)")
        #expect(partials.first?.unread == nil)
        #expect(partials.dropFirst().allSatisfy { $0.unread?.passes == 1 })
    }
}
