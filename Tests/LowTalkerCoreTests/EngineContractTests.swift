import Foundation
import LowTalkerCore
import LowTalkerCoreFakes
import Testing

/// The one fake engine keeps every statement of the engine's contract, which is what makes the
/// suites built on it worth trusting; an engine that breaks a statement is told it did, and the
/// fake refuses to be configured as one.
@Suite struct EngineContractTests {
    /// A second of tone: loud enough to be heard, a buffer at a time.
    static let speech = AudioClip.tone(16_000)
    static let words = Transcript(typed: " one two three four")
    static let refused = Vocabulary([try! Vocabulary.Term("Kubernetes")])

    /// The fake as a streaming engine: a word confirmed per quarter second heard, up to half of
    /// them, the rest read tentatively, and any vocabulary with a term in it refused.
    static let fake = EngineContract(engine: { turns in
        let engine = FakeTranscriber(
            reading: { samples in Transcript(words: Array(words.words.dropFirst(confirmed(samples)))) },
            confirming: { samples in Transcript(words: Array(words.words.prefix(confirmed(samples)))) },
            refusing: { vocabulary throws(VocabularyError) in
                if !vocabulary.terms.isEmpty { throw .tooLong(tokens: 300, limit: 224) }
            },
            turns: turns
        ) { _ in words }
        return (engine, engine.served)
    }, speech: speech, refused: refused)

    private static func confirmed(_ samples: [Float]) -> Int {
        min(words.words.count / 2, Int(AudioClip(samples: samples).duration / 0.25))
    }

    @Test(.timeLimit(.minutes(1)), arguments: EngineContract.Statement.allCases)
    func theFakeKeepsTheStatement(_ statement: EngineContract.Statement) async throws {
        #expect(try await Self.fake.disagreements(with: statement) == [])
    }

    /// The statements a subject of this file's own breaks, so the contract is seen to tell.
    static func subject(_ engine: any Transcriber) -> EngineContract {
        EngineContract(engine: { _ in (engine, engine) }, speech: speech, refused: refused)
    }

    @Test func confirmedWordsThatShrinkDisagree() async throws {
        #expect(try await Self.subject(Shrinking()).disagreements(with: .confirmedWordsOpenTheTranscript) != [])
    }

    @Test func aFinalThatDoesNotOpenWithTheConfirmedWordsDisagrees() async throws {
        #expect(try await Self.subject(Unopened()).disagreements(with: .confirmedWordsOpenTheTranscript) != [])
    }

    @Test func aVocabularyRefusedAfterHearingDisagrees() async throws {
        #expect(try await Self.subject(RefusingLate()).disagreements(with: .aRefusedVocabularyHearsNothing) != [])
    }

    /// An engine that says it follows text it was never given is told so, of the empty text and of
    /// one shorter than its claim.
    @Test func anEngineThatClaimsMoreThanTheTextHoldsDisagrees() async throws {
        #expect(try await Self.subject(Claiming { $0.count + 1 }).disagreements(with: .theTextFollowedIsItsLastWords).count == 2)
    }

    /// An engine that says it follows part of a word is told so.
    @Test func anEngineThatFollowsPartOfAWordDisagrees() async throws {
        #expect(try await Self.subject(Claiming { min(2, $0.count) }).disagreements(with: .theTextFollowedIsItsLastWords).count == 1)
    }

    @Test func anEngineThatIgnoresTurnsDisagrees() async throws {
        #expect(try await Self.subject(Turnless()).disagreements(with: .aServedDecodeWaitsForTheHold) != [])
        #expect(try await Self.subject(Turnless()).disagreements(with: .aServedCallerCancelledWhileWaitingFailsCancelled) != [])
    }

    /// The fake fails the test that configures it as an engine that cannot exist.
    @Test func theFakeRefusesConfirmedWordsThatShrink() async throws {
        let engine = FakeTranscriber(confirming: { samples in Transcript(typed: samples.count > 1_600 ? " one" : " one two") }) { _ in Self.words }
        await withKnownIssue { _ = try? await engine.transcribe(Self.speech.streamed, expecting: .empty, partial: { _ in }) }
    }

    @Test func theFakeRefusesAFinalThatDoesNotOpenWithItsConfirmedWords() async throws {
        let engine = FakeTranscriber(confirming: { _ in Transcript(typed: " two") }) { _ in Self.words }
        await withKnownIssue { _ = try? await engine.transcribe(Self.speech, expecting: .empty) }
    }

    @Test func theFakeRefusesAVocabularyRefusedAfterHearing() async throws {
        let engine = FakeTranscriber { _ throws(TranscriptionFailure) in throw .vocabulary(.tooLong(tokens: 300, limit: 224)) }
        await withKnownIssue { _ = try? await engine.transcribe(Self.speech, expecting: Self.refused) }
    }
}

/// A test engine told nothing it keeps: it is its own prompted engine, and follows no text.
private protocol Unprompted: Transcriber, Prompted {}

extension Unprompted {
    var followed: Int { 0 }
    func prompted(expecting vocabulary: Vocabulary, following: String) async throws(TranscriptionFailure) -> any Prompted { self }
}

/// Confirms two words, then one.
private struct Shrinking: Unprompted {
    func transcribe(_ audio: some AsyncSequence<AudioClip, Never> & Sendable, partial: @escaping @Sendable (Partial) -> Void) async throws(TranscriptionFailure) -> Transcription {
        var passes = 0
        for await _ in audio {
            passes += 1
            partial(Partial(confirmed: Transcript(typed: passes == 1 ? " one two" : " one"), tentative: Transcript(words: []), repunctuated: 0, unread: nil))
        }
        return Transcription(transcript: EngineContractTests.words, quiet: .none, finalPass: true)
    }
}

/// Confirms a word its final does not begin with.
private struct Unopened: Unprompted {
    func transcribe(_ audio: some AsyncSequence<AudioClip, Never> & Sendable, partial: @escaping @Sendable (Partial) -> Void) async throws(TranscriptionFailure) -> Transcription {
        for await _ in audio {
            partial(Partial(confirmed: Transcript(typed: " two"), tentative: Transcript(words: []), repunctuated: 0, unread: nil))
        }
        return Transcription(transcript: EngineContractTests.words, quiet: .none, finalPass: true)
    }
}

/// Hears the audio out before refusing the vocabulary.
private struct RefusingLate: Unprompted {
    func transcribe(_ audio: some AsyncSequence<AudioClip, Never> & Sendable, partial: @escaping @Sendable (Partial) -> Void) async throws(TranscriptionFailure) -> Transcription {
        for await _ in audio {}
        throw .vocabulary(.tooLong(tokens: 300, limit: 224))
    }
}

/// Answers at once, whoever holds the engine.
private struct Turnless: Unprompted {
    func transcribe(_ audio: some AsyncSequence<AudioClip, Never> & Sendable, partial: @escaping @Sendable (Partial) -> Void) async throws(TranscriptionFailure) -> Transcription {
        for await _ in audio {}
        return Transcription(transcript: EngineContractTests.words, quiet: .none, finalPass: true)
    }
}

/// Says it follows as much of a text as `followed` makes of it.
private struct Claiming: Transcriber {
    let followed: @Sendable (String) -> Int

    func prompted(expecting vocabulary: Vocabulary, following: String) async throws(TranscriptionFailure) -> any Prompted {
        Claimed(followed: followed(following))
    }

    struct Claimed: Prompted {
        let followed: Int

        func transcribe(_ audio: some AsyncSequence<AudioClip, Never> & Sendable, partial: @escaping @Sendable (Partial) -> Void) async throws(TranscriptionFailure) -> Transcription {
            for await _ in audio {}
            return Transcription(transcript: EngineContractTests.words, quiet: .none, finalPass: true)
        }
    }
}
