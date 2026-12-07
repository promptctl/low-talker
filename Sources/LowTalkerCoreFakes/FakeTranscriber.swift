import LowTalkerCore
import Synchronization
import TestProbes
import Testing

/// The one fake of the engine port: an engine that answers however the test configures it, and
/// keeps a log of everything it was given to hear. Scripted words, partials, a refusal, a failure,
/// a wait on a gate and a turn held are all values handed to it, so every caller's tests run on
/// one engine whose semantics `EngineContract` states. [LAW:one-type-per-behavior]
///
/// It hears as the real engine does where a caller can tell: the vocabulary is refused, if at
/// all, before any audio is taken in; a pass runs per clip as it arrives; and the refusal, every
/// pass and the final answer are each a decode on `turns` as `caller`, so holds and served
/// callers meet the real turn rules.
/// A configuration that would make it an engine `EngineContract` says cannot exist - confirmed
/// words that shrink, a final that does not open with them, a vocabulary refused once audio was
/// taken - fails the test that built it. [LAW:no-silent-failure]
public final class FakeTranscriber: Transcriber {
    /// One utterance as far as the fake has heard it.
    public struct Heard: Sendable {
        public let vocabulary: Vocabulary
        /// The text the utterance was told it follows.
        public let following: String
        /// Utterances the fake had answered, with words or a failure, when this one began.
        public let answeredBefore: Int
        public fileprivate(set) var samples: [Float] = []
        public fileprivate(set) var clips = 0
        /// Whether its audio has ended, and whether the caller had been cancelled by the time
        /// the fake stopped hearing it, however that was.
        public fileprivate(set) var ended = false
        public fileprivate(set) var cancelled = false
    }

    /// [LAW:one-source-of-truth] One log `served` shares, so either engine says what both heard.
    private final class Log: Sendable {
        struct State {
            var utterances: [Heard] = []
            var answered = 0
            var changes: Changes?
        }

        let state = Mutex(State())

        func update<T>(_ body: (inout State) -> T) -> T {
            let (result, changes) = state.withLock { state in (body(&state), state.changes) }
            changes?.note()
            return result
        }
    }

    private let log: Log
    private let reading: @Sendable ([Float]) -> Transcript
    private let confirming: @Sendable ([Float]) -> Transcript
    private let repunctuating: @Sendable ([Float]) -> Int
    private let unreading: @Sendable ([Float]) -> Partial.Unread?
    private let missedAtKeyUp: Partial.Unread?
    private let quiet: Quiet
    private let refusing: @Sendable (Vocabulary) throws(VocabularyError) -> Void
    private let following: @Sendable (String) -> Int
    /// The turns every decode runs on, which a caller holding the engine must hold.
    public let turns: EngineTurns
    private let caller: EngineTurns.Caller
    private let answer: @Sendable (AudioClip) async throws(TranscriptionFailure) -> Transcript

    /// `reading` is what a pass makes of the audio so far and `confirming` the words two passes
    /// have agreed on, which the answer has to begin with, `repunctuating` how many passes so far
    /// changed a settled word's punctuation, and `unreading` the passes the engine failed to read
    /// and why the latest did; one pass runs per clip as it arrives, and reads and confirms
    /// nothing unless a test says otherwise. A pass the key came up during that the engine failed
    /// to read is told as `missedAtKeyUp`, once the audio has ended. `refusing` throws for a
    /// vocabulary the engine cannot carry, and `following` says how many characters of a text
    /// followed the engine tells its passes: all of it from its first word, unless a test says
    /// otherwise. `answer` is the final reading of the whole clip, told with `quiet`, and runs as
    /// a decode on `turns`.
    public init(
        reading: @escaping @Sendable ([Float]) -> Transcript = { _ in Transcript(typed: "") },
        confirming: @escaping @Sendable ([Float]) -> Transcript = { _ in Transcript(typed: "") },
        repunctuating: @escaping @Sendable ([Float]) -> Int = { _ in 0 },
        unreading: @escaping @Sendable ([Float]) -> Partial.Unread? = { _ in nil },
        missedAtKeyUp: Partial.Unread? = nil,
        quiet: Quiet = .none,
        refusing: @escaping @Sendable (Vocabulary) throws(VocabularyError) -> Void = { _ in },
        following: @escaping @Sendable (String) -> Int = { $0.drop(while: \.isWhitespace).count },
        turns: EngineTurns = EngineTurns(),
        _ answer: @escaping @Sendable (AudioClip) async throws(TranscriptionFailure) -> Transcript
    ) {
        self.reading = reading
        self.confirming = confirming
        self.repunctuating = repunctuating
        self.unreading = unreading
        self.missedAtKeyUp = missedAtKeyUp
        self.quiet = quiet
        self.refusing = refusing
        self.following = following
        self.turns = turns
        self.answer = answer
        caller = .dictation
        log = Log()
    }

    fileprivate init(_ engine: FakeTranscriber, as caller: EngineTurns.Caller) {
        reading = engine.reading
        confirming = engine.confirming
        repunctuating = engine.repunctuating
        unreading = engine.unreading
        missedAtKeyUp = engine.missedAtKeyUp
        quiet = engine.quiet
        refusing = engine.refusing
        following = engine.following
        turns = engine.turns
        answer = engine.answer
        log = engine.log
        self.caller = caller
    }

    /// The same engine, hearing for callers the server answers, as `WhisperKitTranscriber.served`.
    public var served: FakeTranscriber {
        FakeTranscriber(self, as: .served)
    }

    /// Moves `changes` whenever the log does, so a test awaits the engine hearing something
    /// instead of polling for it. [LAW:no-ambient-temporal-coupling]
    public func noting(_ changes: Changes) {
        log.update { $0.changes = changes }
    }

    /// Every utterance begun, in order, each as far as it has been heard.
    public var utterances: [Heard] { log.state.withLock { $0.utterances } }
    /// Every utterance whose audio has ended, each as the one clip its audio added up to.
    public var clips: [AudioClip] { utterances.filter(\.ended).map { AudioClip(samples: $0.samples) } }
    /// What each utterance was heard expecting, in the order they were begun.
    public var expected: [Vocabulary] { utterances.map(\.vocabulary) }
    /// The text each utterance was told it follows, in the order they were begun.
    public var followed: [String] { utterances.map(\.following) }
    /// The audio of the latest utterance, as far as it has arrived and been read.
    public var hearing: [Float] { utterances.last?.samples ?? [] }

    /// The utterance logged as begun, and its vocabulary refused, if at all, as a decode before any
    /// audio, as the real engine refuses one.
    public func prompted(expecting vocabulary: Vocabulary, following text: String) async throws(TranscriptionFailure) -> any Prompted {
        let index = log.update { state in
            state.utterances.append(Heard(vocabulary: vocabulary, following: text, answeredBefore: state.answered))
            return state.utterances.count - 1
        }
        let refusing = refusing
        do throws(TranscriptionFailure) {
            try await decode { () throws(TranscriptionFailure) in
                do throws(VocabularyError) { try refusing(vocabulary) } catch { throw .vocabulary(error) }
            }
        } catch {
            over(index)
            throw error
        }
        return Told(engine: self, index: index, followed: following(text))
    }

    /// The fake told its prompt, hearing the utterance logged at `index`.
    private struct Told: Prompted {
        let engine: FakeTranscriber
        let index: Int
        let followed: Int

        func transcribe(_ audio: some AsyncSequence<AudioClip, Never> & Sendable, partial: @escaping @Sendable (Partial) -> Void) async throws(TranscriptionFailure) -> Transcription {
            try await engine.hear(audio, at: index, partial: partial)
        }
    }

    /// The utterance at `index` is over, answered with words or a failure.
    private func over(_ index: Int) {
        log.update { state in
            state.utterances[index].cancelled = Task.isCancelled
            state.answered += 1
        }
    }

    private func hear(_ audio: some AsyncSequence<AudioClip, Never> & Sendable, at index: Int, partial: @escaping @Sendable (Partial) -> Void) async throws(TranscriptionFailure) -> Transcription {
        defer { over(index) }
        var samples: [Float] = []
        var confirmed = Transcript(words: [])
        // One pass over the audio so far, held to the contract as it is told.
        func hear(_ unread: Partial.Unread?) async throws(TranscriptionFailure) {
            let heard = try await decode { [samples] () throws(TranscriptionFailure) in self.pass(over: samples, unread: unread) }
            if let broken = EngineContract.confirming(heard.confirmed, after: confirmed) { Issue.record("the fake broke the engine's contract: \(broken)") }
            confirmed = heard.confirmed
            partial(heard)
        }
        for await clip in audio {
            samples += clip.samples
            try await hear(unreading(samples))
            log.update { state in
                state.utterances[index].samples += clip.samples
                state.utterances[index].clips += 1
            }
        }
        if let missedAtKeyUp { try await hear(missedAtKeyUp) }
        log.update { $0.utterances[index].ended = true }
        let clip = AudioClip(samples: samples)
        let answer = answer
        let answered = await Result { () async throws(TranscriptionFailure) in
            try await decode { () async throws(TranscriptionFailure) in try await answer(clip) }
        }
        if case .failure(.vocabulary(let refusal)) = answered {
            Issue.record("the fake refused its vocabulary (\(refusal)) after hearing the audio; a vocabulary is refused through `refusing`, before any is taken")
        }
        if case .success(let transcript) = answered, let broken = EngineContract.ending(transcript, after: confirmed) {
            Issue.record("the fake broke the engine's contract: \(broken)")
        }
        // The answer is read once the audio has ended.
        return Transcription(transcript: try answered.get(), quiet: quiet, finalPass: true)
    }

    /// A decode on `turns` as `caller`. [LAW:single-enforcer] The turn rules are `EngineTurns`':
    /// each decode waits its turn, and one a hold cancelled while it ran fails, as the real
    /// engine's does, and is run again.
    private func decode<T: Sendable>(_ body: @escaping @Sendable () async throws(TranscriptionFailure) -> T) async throws(TranscriptionFailure) -> T {
        try await turns.decode(as: caller) { () async throws(TranscriptionFailure) in
            let decoded = try await body()
            if Task.isCancelled { throw .cancelled }
            return decoded
        }
    }

    private func pass(over samples: [Float], unread: Partial.Unread?) -> Partial {
        Partial(confirmed: confirming(samples), tentative: reading(samples), repunctuated: repunctuating(samples), unread: unread)
    }
}

extension LatencyHarness.Engine {
    /// The fake as the harness loads the real engine: hearing for dictation and served callers
    /// alike on its own turns, so a hold the harness takes is one its served callers meet,
    /// whichever caller `engine` was made for.
    public init(_ engine: FakeTranscriber) {
        self.init(dictation: FakeTranscriber(engine, as: .dictation), served: engine.served, turns: engine.turns)
    }
}
