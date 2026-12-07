@testable import LowTalkerCore
import Synchronization
import Testing
import TestProbes

/// A wait on an utterance, run alongside the test's own calls on the actor, and where it has got
/// to: parked on the actor or returned. Read after each event, it fails a wait that returned where
/// it should have parked, or stayed parked where a wake should have taken it, at once and by name,
/// rather than passing on a lucky schedule or hanging. [LAW:no-ambient-temporal-coupling]
private final class Waiter: Sendable {
    enum Place { case parked, returned }

    private let state = Mutex((parked: 0, returned: false))
    private let changes = Changes()

    /// What the utterance reports through its `onWaitingChanged`.
    func report(_ parked: Int) {
        state.withLock { $0.parked = parked }
        changes.note()
    }

    func run<Heard: Sendable>(_ wait: @escaping @Sendable () async -> Heard) -> Task<Heard, Never> {
        Task {
            let heard = await wait()
            state.withLock { $0.returned = true }
            changes.note()
            return heard
        }
    }

    /// Where the wait is once it is anywhere. A wait not yet run, or woken and not yet back on
    /// the actor, is neither parked nor returned, so this waits for it to become one: a wake
    /// takes the count to nothing on the actor, inside the call that woke it, so a wait read
    /// parked after an event parked after it.
    func place() async -> Place {
        await changes.settled { state.withLock { $0.returned || $0.parked > 0 } }
        return state.withLock { $0.returned ? .returned : .parked }
    }
}

@Suite struct UtteranceTests {
    /// A clip loud enough to be speech.
    static func speech(_ count: Int) -> AudioClip {
        AudioClip(samples: Array(repeating: 0.5, count: count))
    }

    /// A clip too quiet to be speech, but not digital silence.
    static func quiet(_ count: Int) -> AudioClip {
        AudioClip(samples: Array(repeating: 0.001, count: count))
    }

    /// A wait for more than a count returns only once the speech has grown past it,
    /// with everything spoken by then and the hangover after it.
    @Test func audioBeyondACountWaitsForTheSpeechToPassIt() async throws {
        let waiter = Waiter()
        let utterance = Utterance { waiter.report($0) }
        let heard = waiter.run { await utterance.audio(beyond: 1_600 + Utterance.hangover, counting: .speech) }
        await utterance.append(Self.speech(1_600))
        // Speech that only reaches the count leaves the wait parked.
        try #require(await waiter.place() == .parked)
        await utterance.append(Self.speech(1_600))
        try #require(await waiter.place() == .returned)
        let handed = await heard.value
        let (samples, ended) = (handed.samples, handed.ended)
        #expect(samples.count == 3_200 + Utterance.hangover)
        #expect(samples.prefix(3_200).allSatisfy { $0 == 0.5 })
        #expect(samples.dropFirst(3_200).allSatisfy { $0 == 0 })
        #expect(!ended)
    }

    /// Frames are cut from the audio appended, not from each clip: a microphone's buffers
    /// of a hundredth of a second are judged in tenths, as one clip would be. A soft tenth
    /// whose own peak stands within range of the loudest is speech, though half of its
    /// hundredths, judged alone, would be quiet. A frame the end leaves short is judged
    /// as it stands.
    @Test func framesSpanTheClipsTheyArriveIn() async {
        let loud = Self.speech(1_600).samples
        let soft = (0..<10).flatMap { Array(repeating: Float($0.isMultiple(of: 2) ? 0.1 : 0.01), count: 160) }
        let whole = Utterance()
        await whole.append(AudioClip(samples: loud + soft))
        let buffered = Utterance()
        for buffer in AudioClip(samples: loud + soft).chunks(of: 0.01) {
            await buffered.append(buffer)
        }
        let fromWhole = (await whole.audio(beyond: 0, counting: .speech)).samples
        let fromBuffers = (await buffered.audio(beyond: 0, counting: .speech)).samples
        #expect(fromWhole.count == 3_200 + Utterance.hangover)
        #expect(fromBuffers == fromWhole)

        let partway = Utterance()
        await partway.append(Self.speech(3_199))
        await partway.end()
        #expect(await partway.audio(beyond: 0, counting: .speech).samples.count == 3_199 + Utterance.hangover)
    }

    /// Quiet after speech is not more speech: the audio is what was spoken plus the
    /// hangover, the hangover carrying the quiet that has actually arrived, and a
    /// wait for more does not return until the utterance ends.
    @Test func quietDoesNotGrowTheSpeech() async throws {
        let waiter = Waiter()
        let utterance = Utterance { waiter.report($0) }
        await utterance.append(Self.speech(1_600))
        await utterance.append(Self.quiet(16_000))
        let handed = await utterance.audio(beyond: 0, counting: .speech)
        let (samples, ended) = (handed.samples, handed.ended)
        #expect(samples.count == 1_600 + Utterance.hangover)
        #expect(samples.dropFirst(1_600).allSatisfy { $0 == 0.001 })
        #expect(!ended)
        let more = waiter.run { await utterance.audio(beyond: 1_600 + Utterance.hangover, counting: .speech) }
        await utterance.append(Self.quiet(16_000))
        // Quiet leaves the wait parked: it has not grown the speech.
        try #require(await waiter.place() == .parked)
        await utterance.end()
        try #require(await waiter.place() == .returned)
        let after = await more.value
        let (final, over) = (after.samples, after.ended)
        #expect(final.count == 1_600 + Utterance.hangover)
        #expect(over)
    }

    /// A wait counting the audio that has arrived returns as more of the hangover arrives, where
    /// one counting the speech stays parked; quiet past the hangover is let go, so it leaves
    /// either parked until the end.
    @Test func aWaitCountingWhatArrivedReturnsAsTheHangoverArrives() async throws {
        let waiter = Waiter()
        let utterance = Utterance { waiter.report($0) }
        await utterance.append(Self.speech(1_600))
        let heard = waiter.run { await utterance.audio(beyond: 1_600, counting: .arrived) }
        try #require(await waiter.place() == .parked)
        await utterance.append(Self.quiet(1_600))
        try #require(await waiter.place() == .returned)
        let handed = await heard.value
        #expect(handed.arrived == 3_200)
        #expect(handed.samples.count == 1_600 + Utterance.hangover)
        #expect(!handed.ended)

        let past = Waiter()
        let rest = Utterance { past.report($0) }
        await rest.append(Self.speech(1_600))
        await rest.append(Self.quiet(Utterance.hangover))
        let more = past.run { await rest.audio(beyond: 1_600 + Utterance.hangover, counting: .arrived) }
        await rest.append(Self.quiet(16_000))
        try #require(await past.place() == .parked)
        await rest.end()
        try #require(await past.place() == .returned)
        #expect(await more.value.arrived == 1_600 + Utterance.hangover)
    }

    /// Speech after quiet takes the quiet with it, but for what is past the hangover of
    /// the speech before and the lead-in of the speech after: a pause stays a pause,
    /// however long it ran, and no pass is handed more quiet than that.
    @Test func speechAfterQuietCarriesTheHangoverAndTheLeadIn() async {
        let utterance = Utterance()
        await utterance.append(Self.speech(1_600))
        await utterance.append(Self.quiet(16_000))
        await utterance.append(Self.speech(1_600))
        let handed = await utterance.audio(beyond: 1_600 + Utterance.hangover, counting: .speech)
        let (samples, timeline) = (handed.samples, handed.timeline)
        let pause = Utterance.hangover + Utterance.leadIn
        #expect(samples.count == 1_600 + pause + 1_600 + Utterance.hangover)
        #expect(samples[1_600..<1_600 + pause].allSatisfy { $0 == 0.001 })
        #expect(samples[1_600 + pause..<3_200 + pause].allSatisfy { $0 == 0.5 })
        #expect(timeline.quiet.letGo == AudioClip.duration(for: 16_000 - pause))
    }

    /// Quiet before speech is let go but for the lead-in, however long it ran and
    /// however it was cut into clips: a minute of it and then speech, sent as one clip or
    /// in clips of a second, is handed to a pass as the lead-in and then the speech, and
    /// the timeline says how much went.
    @Test(arguments: [1.0, 61.1]) func quietBeforeSpeechIsLetGoButTheLeadIn(clipSeconds: Double) async {
        let utterance = Utterance()
        let audio = AudioClip(samples: Self.quiet(60 * 16_000).samples + Self.speech(1_600).samples)
        for clip in audio.chunks(of: clipSeconds) {
            await utterance.append(clip)
        }
        let handed = await utterance.audio(beyond: 0, counting: .speech)
        let (samples, timeline) = (handed.samples, handed.timeline)
        #expect(samples.count == Utterance.leadIn + 1_600 + Utterance.hangover)
        #expect(samples.prefix(Utterance.leadIn).allSatisfy { $0 == 0.001 })
        #expect(samples[Utterance.leadIn..<Utterance.leadIn + 1_600].allSatisfy { $0 == 0.5 })
        #expect(timeline.quiet.letGo == AudioClip.duration(for: 60 * 16_000 - Utterance.leadIn))
    }

    /// The timeline places a time in the kept samples back in the audio appended: past
    /// every stretch let go before it, and none let go after it. A word ending where quiet
    /// was let go ended before it; one starting there, or an instant there, is after it.
    @Test func theTimelinePlacesKeptTimesInTheAudio() {
        var timeline = Timeline()
        timeline.letGo(16_000, at: 0)
        timeline.letGo(32_000, at: 8_000)
        #expect(timeline.place(0.25) == 1.25)
        #expect(timeline.place(0.5) == 3.5)
        #expect(timeline.place(0.5, ending: true) == 1.5)
        #expect(timeline.quiet.letGo == 3)
        let words = [Transcript.Word(text: " hello", time: 0.2...0.5, confidence: 1.0), Transcript.Word(text: " oh", time: 0.5...0.5, confidence: 1.0)]
        #expect(timeline.place(Transcript(words: words)).words.map(\.time) == [1.2...1.5, 3.5...3.5])
    }

    /// The end wakes a wait that the speech never satisfied, with what there is.
    @Test func theEndWakesAWaitWithWhatArrived() async throws {
        let waiter = Waiter()
        let utterance = Utterance { waiter.report($0) }
        let heard = waiter.run { await utterance.audio(beyond: 100_000, counting: .speech) }
        await utterance.append(Self.speech(1_605))
        try #require(await waiter.place() == .parked)
        await utterance.end()
        try #require(await waiter.place() == .returned)
        let handed = await heard.value
        let (samples, arrived, ended) = (handed.samples, handed.arrived, handed.ended)
        #expect(samples.count == 1_605 + Utterance.hangover)
        #expect(arrived == 1_605)
        #expect(ended)
    }

    /// A hold with nothing said in it has no speech to hand a pass: the hangover
    /// rides on speech, so with none there is not even that.
    @Test func nothingSaidIsNoAudioAtAll() async {
        let utterance = Utterance()
        await utterance.append(Self.quiet(32_000))
        await utterance.end()
        let handed = await utterance.audio(beyond: 0, counting: .speech)
        let (samples, ended) = (handed.samples, handed.ended)
        #expect(samples.isEmpty)
        #expect(ended)
    }

    /// Speech shorter than any wait is still handed over whole once the utterance
    /// ends: the speech plus its hangover, nothing withheld for being short, and the
    /// hangover that never arrived is silence that says so.
    @Test func shortSpeechIsHandedOverWholeAtTheEnd() async throws {
        let waiter = Waiter()
        let utterance = Utterance { waiter.report($0) }
        let heard = waiter.run { await utterance.audio(beyond: 16_000, counting: .speech) }
        await utterance.append(Self.speech(6_400))
        await utterance.append(Self.quiet(1_600))
        try #require(await waiter.place() == .parked)
        await utterance.end()
        try #require(await waiter.place() == .returned)
        let handed = await heard.value
        let (samples, arrived, ended) = (handed.samples, handed.arrived, handed.ended)
        #expect(samples.count == 6_400 + Utterance.hangover)
        #expect(arrived == 8_000)
        #expect(samples.dropFirst(arrived).allSatisfy { $0 == 0 })
        #expect(samples.prefix(6_400).allSatisfy { $0 == 0.5 })
        #expect(ended)
    }

    /// Filling from a sequence appends every clip in order and then ends.
    @Test func fillingFromASequenceAppendsEveryClipThenEnds() async throws {
        let utterance = Utterance()
        let clips = AsyncStream<AudioClip> { continuation in
            continuation.yield(Self.speech(1_000))
            continuation.yield(AudioClip(samples: Array(repeating: 0.25, count: 600)))
            continuation.finish()
        }
        try await utterance.fill(from: clips)
        let handed = await utterance.audio(beyond: 0, counting: .speech)
        let (samples, ended) = (handed.samples, handed.ended)
        #expect(Array(samples.prefix(1_600)) == Self.speech(1_000).samples + Array(repeating: 0.25, count: 600))
        #expect(samples.count == 1_600 + Utterance.hangover)
        #expect(ended)
    }

    /// Cancelling the fill ends the utterance: the stream's iteration returns nil on
    /// cancellation, so a waiter parked for more speech is woken with the end and
    /// never waits on a key-up that is not coming.
    @Test func cancellingTheFillEndsTheUtteranceAndWakesAWaiter() async throws {
        let waiter = Waiter()
        let utterance = Utterance { waiter.report($0) }
        // The continuation is held to the end: dropping it would finish the stream.
        let (never, feed) = AsyncStream<AudioClip>.makeStream()
        let filling = Task { try await utterance.fill(from: never) }
        let heard = waiter.run { await utterance.audio(beyond: 100_000, counting: .speech) }
        try #require(await waiter.place() == .parked)
        filling.cancel()
        // The fill ends the utterance once the cancel ends its iteration.
        _ = await filling.result
        try #require(await waiter.place() == .returned)
        let handed = await heard.value
        let (samples, ended) = (handed.samples, handed.ended)
        #expect(ended)
        #expect(samples.isEmpty)
        feed.finish()
    }

    /// An utterance no clip of which reached the audible floor is refused with its
    /// loudest peak, not heard as nothing said.
    @Test func nothingReachingTheFloorIsRefused() async {
        let utterance = Utterance()
        let clips = AsyncStream<AudioClip> { continuation in
            continuation.yield(Self.quiet(1_600))
            continuation.yield(AudioClip(samples: [0.005, -0.008]))
            continuation.finish()
        }
        let refusal = await #expect(throws: TranscriptionFailure.self) {
            try await utterance.fill(from: clips)
        }
        guard case .nothingSpoken(let peak, _)? = refusal else { Issue.record("refused as \(String(describing: refusal))"); return }
        #expect(peak == 0.008)
    }

    /// Speech is judged against the utterance's own loudest clip, not a level: a
    /// clip within the range of the loudest is speech and one under it is not, at
    /// full level and at a tenth of it alike, so a soft speaker in a quiet room is cut
    /// into speech and quiet where a loud one is.
    @Test(arguments: [Float(1), 0.1]) func speechStandsWithinRangeOfTheLoudest(scale: Float) async {
        let utterance = Utterance()
        await utterance.append(AudioClip(samples: Array(repeating: 0.0005 * scale, count: 16_000)))
        await utterance.append(AudioClip(samples: Array(repeating: 0.5 * scale, count: 1_600)))
        await utterance.append(AudioClip(samples: Array(repeating: 0.04 * scale, count: 1_600)))
        await utterance.append(AudioClip(samples: Array(repeating: 0.03 * scale, count: 1_600)))
        let samples = (await utterance.audio(beyond: 0, counting: .speech)).samples
        #expect(samples.count == Utterance.leadIn + 3_200 + Utterance.hangover)
    }

    /// A click past the floor does not make the room a speaker: noise under the floor that
    /// stands no higher than the room is quiet, though it lies within range of the click,
    /// so a tap left open after a keystroke hands no pass a minute of it to read words
    /// into (low-dictation-f15). Speech under the floor that does stand above the room is
    /// still speech, and the room and what it refused are on the record. A microphone that
    /// opens on digital silence has not heard the room yet, so the click's room is the one
    /// after it.
    @Test(arguments: [Float(0.002), 0]) func theRoomAfterAClickIsQuiet(opening: Float) async {
        let room = AudioClip(samples: (0..<16_000).map { $0.isMultiple(of: 2) ? 0.002 : -0.002 })
        let utterance = Utterance()
        await utterance.append(AudioClip(samples: (0..<16_000).map { $0.isMultiple(of: 2) ? opening : -opening }))
        await utterance.append(AudioClip(samples: Array(repeating: 0.03, count: 1_600)))
        for _ in 0..<60 { await utterance.append(room) }
        let handed = await utterance.audio(beyond: 0, counting: .speech)
        let (samples, timeline) = (handed.samples, handed.timeline)
        #expect(samples.count == Utterance.leadIn + 1_600 + Utterance.hangover)
        // Let go: all of the room but the click's lead-in and hangover, and the lead-in of
        // speech that may yet follow.
        // The room before the click is under the floor, so only the minute after it was refused as room.
        #expect(timeline.quiet == Quiet(letGo: AudioClip.duration(for: 61 * 16_000 - 2 * Utterance.leadIn - Utterance.hangover), room: 0.002, refusedAsRoom: 60, transients: .none))

        await utterance.append(AudioClip(samples: Array(repeating: 0.008, count: 1_600)))
        // The few samples the end cuts a frame short to are no tenth of a second, so no room reading.
        await utterance.append(AudioClip(samples: Array(repeating: 0.001, count: 5)))
        await utterance.end()
        let ended = await utterance.audio(beyond: 0, counting: .speech)
        #expect(ended.samples.count == Utterance.leadIn + 1_600 + Utterance.hangover + Utterance.leadIn + 1_600 + Utterance.hangover)
        #expect(ended.timeline.quiet.room == 0.002)
    }

    /// A frame opening on a click as loud as speech, 0.03 s of it, and quiet for the rest.
    static let click = AudioClip(samples: Array(repeating: 0.4, count: 480) + Array(repeating: 0.001, count: 1_120))

    /// A click in a pause goes with the quiet around it (low-unfiled-50ff.7r3): no pass is handed it
    /// while speech might yet follow, and once quiet past its hangover is let go, it goes too, so
    /// the speech after the pause carries the pause and nothing else.
    @Test func aClickInAPauseGoesWithTheQuiet() async {
        let utterance = Utterance()
        await utterance.append(Self.speech(1_600))
        await utterance.append(Self.quiet(32_000))
        await utterance.append(Self.click)
        #expect(await utterance.audio(beyond: 0, counting: .speech).samples.count == 1_600 + Utterance.hangover)
        await utterance.append(Self.quiet(32_000))
        await utterance.append(Self.speech(1_600))
        await utterance.end()
        let handed = await utterance.audio(beyond: 0, counting: .speech)
        let (samples, timeline) = (handed.samples, handed.timeline)
        let pause = Utterance.hangover + Utterance.leadIn
        #expect(samples.count == 1_600 + pause + 1_600 + Utterance.hangover)
        #expect(!samples.contains(0.4))
        #expect(timeline.quiet.transients == Transients(count: 1, longest: 0.03))
    }

    /// A click a tenth of a second before speech is one burst with it, and rides with it.
    @Test func aClickJustBeforeSpeechRidesWithIt() async {
        let utterance = Utterance()
        await utterance.append(Self.click)
        await utterance.append(Self.quiet(1_600))
        await utterance.append(Self.speech(1_600))
        await utterance.end()
        let handed = await utterance.audio(beyond: 0, counting: .speech)
        let (samples, timeline) = (handed.samples, handed.timeline)
        #expect(samples.count == 3 * 1_600 + Utterance.hangover)
        #expect(samples.prefix(480).allSatisfy { $0 == 0.4 })
        #expect(timeline.quiet.transients == .none)
    }

    /// Typing is no speech: keystrokes five a second join one burst, and however many of them
    /// there are, none sounds long enough without a break to be a syllable, so the utterance is
    /// refused with the run of them as one transient.
    @Test func typingIsNoSpeech() async {
        let utterance = Utterance()
        let clips = AsyncStream<AudioClip> { continuation in
            for _ in 0..<20 {
                continuation.yield(Self.click)
                continuation.yield(Self.quiet(1_600))
            }
            continuation.finish()
        }
        let refusal = await #expect(throws: TranscriptionFailure.self) {
            try await utterance.fill(from: clips)
        }
        guard case .nothingSpoken(let peak, let quiet)? = refusal else { Issue.record("refused as \(String(describing: refusal))"); return }
        #expect(peak == 0.4)
        #expect(quiet.transients == Transients(count: 1, longest: 0.03))
    }

    /// A soft speaker after a loud click is heard: the click, refused as a transient, is no
    /// speaker to judge what follows against, so speech 24 dB under it is speech once the
    /// click has gone with the quiet.
    @Test func aSoftSpeakerAfterALoudClickIsHeard() async {
        let utterance = Utterance()
        await utterance.append(Self.click)
        await utterance.append(Self.quiet(16_000))
        await utterance.append(AudioClip(samples: Array(repeating: 0.02, count: 16_000)))
        await utterance.end()
        let handed = await utterance.audio(beyond: 0, counting: .speech)
        let (samples, timeline) = (handed.samples, handed.timeline)
        #expect(samples.count == Utterance.leadIn + 16_000 + Utterance.hangover)
        #expect(!samples.contains(0.4))
        #expect(timeline.quiet.transients == Transients(count: 1, longest: 0.03))
    }

    /// A soft speaker near the floor is heard though a syllable runs from a frame over the floor
    /// into one under it: the run carries the range across the frames, so the second frame is
    /// judged against the first, not against itself alone.
    @Test func aRunAtTheFloorCarriesItsRangeAcrossFrames() async throws {
        let utterance = Utterance()
        let clips = AsyncStream<AudioClip> { continuation in
            continuation.yield(Self.quiet(16_000))
            continuation.yield(AudioClip(samples: Self.quiet(960).samples + Array(repeating: 0.012, count: 640)))
            continuation.yield(AudioClip(samples: Array(repeating: 0.008, count: 1_600)))
            continuation.finish()
        }
        try await utterance.fill(from: clips)
        let samples = (await utterance.audio(beyond: 0, counting: .speech)).samples
        #expect(samples.count == Utterance.leadIn + 640 + 1_600 + Utterance.hangover)
    }

    /// A click in the same burst as speech sets no range either: the speech is judged against
    /// its own loudest syllable, so a softer word after it, within range of the speaker but not
    /// of the click, is speech.
    @Test func aClickJoinedToSpeechSetsNoRange() async {
        let utterance = Utterance()
        await utterance.append(Self.click)
        await utterance.append(Self.quiet(1_600))
        await utterance.append(AudioClip(samples: Array(repeating: 0.05, count: 1_600)))
        await utterance.append(AudioClip(samples: Array(repeating: 0.02, count: 1_600)))
        await utterance.end()
        let handed = await utterance.audio(beyond: 0, counting: .speech)
        let (samples, timeline) = (handed.samples, handed.timeline)
        #expect(samples.count == 4 * 1_600 + Utterance.hangover)
        #expect(timeline.quiet.transients == .none)
    }
}
