@testable import LowTalkerCore
import Testing

/// Bookkeeping that keeps the sample count of every pass read into it, as a word each.
private struct Reads: PassBookkeeping, Equatable {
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

    /// A pass waits for more speech than the last pass read, than the last pass the engine
    /// failed to read was handed, and than the bookkeeping's floor: the most of the three.
    @Test func aPassWaitsPastAllThreeBounds() {
        var passes = Passes(Reads(floor: 16_000))
        #expect(passes.passable == 16_000)
        passes.read(through: 20_000, leaving: Reads(floor: 16_000))
        #expect(passes.passable == 20_000)
        passes.miss(through: 24_000, for: .engine(Refused()))
        #expect(passes.passable == 24_000)
        passes.read(through: 25_000, leaving: Reads(floor: 40_000))
        #expect(passes.passable == 40_000)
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
        var handed: [Reads] = []
        var partials: [Partial] = []
        let transcription = try await Passes.transcribe(clips, from: Reads(floor: 16_000), pass: { speech, reads throws(TranscriptionFailure) in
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
