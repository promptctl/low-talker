/// What an engine keeps between the passes it reads an utterance in while it is still being
/// spoken: what it has heard so far, and how much speech the next pass waits for.
///
/// [LAW:one-type-per-behavior] Each engine keeps its own: Whisper re-reads from a prefix of
/// confirmed words and settles the words two passes agree on (`Hearing`). The passes that feed
/// it are the same for every engine (`Passes`).
protocol PassBookkeeping: Sendable {
    /// The sample count the speech must exceed before a pass is worth starting while the
    /// utterance is still being spoken.
    var floor: Int { get }
    /// What is heard so far, with the passes the engine failed to read.
    func partial(unread: Partial.Unread?) -> Partial
}

extension PassBookkeeping {
    /// The utterance as heard so far, which is the transcript once no more audio comes.
    var transcript: Transcript {
        partial(unread: nil).reading
    }
}

/// The passes an engine reads an utterance in: the bookkeeping the last pass it read left, how
/// much speech that pass was handed, and the passes it failed to read since.
///
/// [LAW:effects-at-boundaries] A value: a pass hands back the bookkeeping it leaves, and only one
/// that was read is taken in. A pass that fails, or that the turns cancel and run again, starts
/// from the same bookkeeping and advances nothing.
struct Passes<Bookkeeping: PassBookkeeping> {
    private(set) var bookkeeping: Bookkeeping
    /// Samples the latest pass read through.
    private(set) var heard = 0
    /// The passes the engine failed to read, none before the first.
    private(set) var missed: Missed?

    /// [LAW:types-are-the-program] The samples the latest pass the engine failed to read had
    /// been handed, and the passes it failed to read so far, which one miss sets together.
    struct Missed {
        let through: Int
        let unread: Partial.Unread
    }

    init(_ bookkeeping: Bookkeeping) {
        self.bookkeeping = bookkeeping
    }

    /// The sample count the speech must exceed before the next pass is worth starting during
    /// the hold: new audio since the last pass, and past the bookkeeping's floor. A pass the
    /// engine failed to read leaves its audio to the next pass, which waits for more than that
    /// one was handed, so the hold does not read the same failure again over the same audio.
    /// Once the utterance has ended, any speech past `heard` is worth the last pass, however short.
    var passable: Int {
        max(heard, missed?.through ?? 0, bookkeeping.floor)
    }

    var partial: Partial {
        bookkeeping.partial(unread: missed?.unread)
    }

    /// Takes in a pass handed `end` samples, which left `bookkeeping`.
    mutating func read(through end: Int, leaving bookkeeping: Bookkeeping) {
        self.bookkeeping = bookkeeping
        heard = end
    }

    /// The engine failed to read a pass handed `end` samples, for `failure`. What the passes
    /// before it read stands, and the next pass reads this one's audio again with more after it.
    mutating func miss(through end: Int, for failure: TranscriptionFailure) {
        missed = Missed(through: end, unread: Partial.Unread(passes: (missed?.unread.passes ?? 0) + 1, latest: failure))
    }

    /// Hears an utterance out as it arrives: fills it from `audio`, and runs `pass` over the
    /// speech so far whenever the engine is free and speech worth a pass has arrived, telling
    /// `partial` what is heard so far. The bookkeeping the last pass leaves is the transcript,
    /// told with the quiet the utterance let go.
    ///
    /// [LAW:dataflow-not-control-flow] The one branch is the utterance's own state: speech to
    /// hear, or nothing more. A pass over what is there is the same pass whether the key is still
    /// down or just came up. During the hold a pass waits for speech worth one; once the
    /// utterance has ended, whatever speech no pass has heard gets the last pass, however short,
    /// and the engine pads it out to its floor. So a tap-to-toggle "yes" is heard, not decoded as
    /// nothing, and a hold with nothing said in it is still no pass at all.
    ///
    /// A pass during the hold is speculative: the next one reads its audio again. So one the
    /// engine fails to read leaves the reading to the next, and the partial counts it. Only the
    /// last pass's failure, the transcript's own reading, fails the utterance, as does any pass
    /// once the decode is cancelled. [LAW:no-silent-failure]
    static func transcribe(
        _ audio: some AsyncSequence<AudioClip, Never> & Sendable,
        from start: Bookkeeping,
        pass: (Utterance.Speech, Bookkeeping) async throws(TranscriptionFailure) -> Bookkeeping,
        partial: (Partial) -> Void
    ) async throws(TranscriptionFailure) -> Transcription {
        let utterance = Utterance()
        // A value, because an `async let` throws untyped.
        async let fed = Result { () async throws(TranscriptionFailure) in try await utterance.fill(from: audio) }
        var passes = Passes(start)
        var speech = await utterance.audio(beyond: passes.passable)
        while speech.samples.count > passes.heard {
            do throws(TranscriptionFailure) {
                passes.read(through: speech.samples.count, leaving: try await pass(speech, passes.bookkeeping))
            } catch {
                if speech.ended || Task.isCancelled { throw error }
                passes.miss(through: speech.samples.count, for: error)
            }
            if speech.ended { break }
            partial(speech.timeline.place(passes.partial))
            speech = await utterance.audio(beyond: passes.passable)
        }
        try await fed.get()
        // Timed from the audio's first sample, not from the quiet the utterance let go.
        return Transcription(transcript: speech.timeline.place(passes.bookkeeping.transcript), quiet: speech.timeline.quiet)
    }
}

/// An engine told its prompt, hearing an utterance in passes: `followed` characters of the text it
/// follows are told to every pass, and each pass is read by `pass` on a turn of the engine.
///
/// [LAW:one-type-per-behavior] Every engine hears its passes the same way, so an engine hands over
/// only the bookkeeping it starts from and its pass, which reads the speech from that bookkeeping
/// to the next. The pass runs whole on its turn, so one the turns cancel and run again starts from
/// the same bookkeeping.
struct PromptedHearing<Bookkeeping: PassBookkeeping>: Prompted {
    let followed: Int
    let start: Bookkeeping
    let turns: EngineTurns
    let caller: EngineTurns.Caller
    let pass: @Sendable (Utterance.Speech, Bookkeeping) async throws(TranscriptionFailure) -> Bookkeeping

    func transcribe(_ audio: some AsyncSequence<AudioClip, Never> & Sendable, partial: @escaping @Sendable (Partial) -> Void) async throws(TranscriptionFailure) -> Transcription {
        let (turns, caller, pass) = (turns, caller, pass)
        return try await Passes.transcribe(audio, from: start, pass: { speech, bookkeeping async throws(TranscriptionFailure) in
            try await turns.decode(as: caller) { () async throws(TranscriptionFailure) in try await pass(speech, bookkeeping) }
        }, partial: partial)
    }
}
