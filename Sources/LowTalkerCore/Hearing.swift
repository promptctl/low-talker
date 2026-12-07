/// The bookkeeping of an utterance decoded in passes while it is still being
/// spoken: which words are settled, what the latest pass read after them, and
/// what the next pass starts from.
///
/// Every pass reads from the cut to the end of the audio so far. It starts a few
/// confirmed words back, the prefix, and is told those words in advance, so the
/// decoder continues a sentence it has heard rather than starting cold at a word
/// boundary; the words it reads for the prefix are dropped. A word settles when
/// two passes in a row read it the same (the local-agreement rule of
/// whisper_streaming, Macháček et al. 2023) and it ended at least `margin` before
/// the later pass's end, so that the next pass, starting no later than that word,
/// still spans more than `margin` of speech. The engine decodes no window shorter
/// than its end clip; the transcriber pads an utterance shorter than that out to
/// the floor with silence, and this margin keeps every later pass over speech alone.
///
/// A settled word's trailing punctuation is still the next pass's to revise, since
/// that pass is told the prefix without it (`saying`). So the last settled word is
/// final only once a word settles after it: until then the partial shows it as
/// tentative, and nothing that reads the confirmed words as they come takes it.
///
/// [LAW:effects-at-boundaries] A value with no engine and no clock: words come in
/// with the sample count they were read through, and the engine reads out where
/// to start next and what to say first. The pass itself is the engine's.
struct Hearing: PassBookkeeping {
    /// Samples a settled word must end before a pass's end.
    let margin: Int
    /// How many confirmed words a pass starts from.
    let context: Int
    /// Words two passes agreed on, read again only as a pass's prefix. No later pass
    /// changes them, but for the last one's trailing punctuation.
    private(set) var confirmed: [Transcript.Word] = []
    /// The latest pass's reading of everything after the confirmed words.
    private(set) var tentative: [Transcript.Word] = []
    /// Passes that changed the last confirmed word's punctuation.
    private(set) var repunctuated = 0

    init(margin: Int, context: Int) {
        precondition(margin >= 0, "a margin reaches back from a pass's end, not forward")
        precondition(context >= 0, "a pass starts from some confirmed words, or none")
        self.margin = margin
        self.context = context
    }

    /// The confirmed words the next pass starts from and is told in advance.
    var prefix: [Transcript.Word] {
        Array(confirmed.suffix(context))
    }

    /// What the next pass is told to say first: the prefix's text without its final
    /// punctuation. Told a sentence-final period and then hearing a pause, Whisper
    /// closes the transcript there and every word after the pause is lost; told the
    /// words alone, it reads the punctuation back itself and goes on. A prefix word
    /// is matched the same way, so it is dropped whether it comes back punctuated
    /// or not.
    var saying: String {
        Self.saying(prefix)
    }

    fileprivate static func saying(_ prefix: [Transcript.Word]) -> String {
        unpunctuated(prefix.map(\.text).joined())
    }

    private static func unpunctuated(_ text: String) -> String {
        String(text.reversed().drop(while: \.isPunctuation).reversed())
    }

    /// [LAW:one-source-of-truth] The one rule for two passes reading the same word:
    /// trailing punctuation is the later pass's to revise, in a prefix or in a
    /// tentative word alike.
    static func sameWord(_ earlier: Transcript.Word, _ later: Transcript.Word) -> Bool {
        unpunctuated(earlier.text) == unpunctuated(later.text)
    }

    /// Where the next pass starts: the first prefix word's start, so the pass hears
    /// the words it is told. [LAW:one-source-of-truth] Derived from the confirmed
    /// words, so it moves forward exactly as they settle and never back.
    var cut: Int {
        Self.cut(prefix)
    }

    fileprivate static func cut(_ prefix: [Transcript.Word]) -> Int {
        prefix.first.map { AudioClip.sampleCount(for: $0.time.lowerBound) } ?? 0
    }

    /// More than `margin` past the cut, so the first pass reads a second of speech rather
    /// than a fragment padded out with silence.
    var floor: Int {
        cut + margin
    }

    /// The speech with its hangover: Whisper reads the hangover's quiet as it reads the silence
    /// standing in for it, so a pass over more of it reads the same words, and the encoder costs
    /// the same however short the tail. So when the speaker stops before releasing the key, the
    /// pass in flight at key-up is the last one.
    static var hears: Utterance.Extent { .speech }

    /// This hearing with a pass over `speech` taken in, which `decode` reads as words from the
    /// cut on, the prefix's first.
    func reading(_ speech: Utterance.Speech, by decode: (Pass) async throws(TranscriptionFailure) -> [Transcript.Word]) async throws(TranscriptionFailure) -> Hearing {
        var next = self
        next.hear(try await decode(Pass(samples: speech.samples, arrived: speech.arrived, prefix: prefix)), through: speech.samples.count)
        return next
    }

    /// Takes in a pass that read `words`, from the cut through `end` samples. The
    /// words it read for its prefix come first and are dropped; a prefix read
    /// differently stays, visible, rather than vanishing. A prefix read the same
    /// punctuates the last confirmed word as this pass does.
    mutating func hear(_ words: [Transcript.Word], through end: Int) {
        let reread = zip(prefix, words).prefix { Self.sameWord($0, $1) }.count
        if reread == prefix.count, let last = confirmed.last, let reading = words.prefix(reread).last {
            // The settled reading's time stays: `cut` derives from confirmed times and never moves back.
            repunctuated += reading.text == last.text ? 0 : 1
            confirmed[confirmed.count - 1] = Transcript.Word(text: reading.text, time: last.time, confidence: last.confidence)
        }
        let fresh = words.dropFirst(reread)
        let agreed = zip(tentative, fresh).prefix { Self.sameWord($0, $1) }.count
        let settled = fresh.prefix(agreed).prefix { AudioClip.sampleCount(for: $0.time.upperBound) <= end - margin }
        confirmed += settled
        tentative = Array(fresh.dropFirst(settled.count))
    }

    /// [LAW:types-are-the-program] The partial's confirmed words are the ones whose text
    /// is final, so a reader can take them as they come: every confirmed word but the
    /// last, whose punctuation the next pass may still revise.
    func partial(unread: Partial.Unread?) -> Partial {
        Partial(confirmed: Transcript(words: confirmed.dropLast()), tentative: Transcript(words: confirmed.suffix(1) + tentative), repunctuated: repunctuated, unread: unread)
    }
}

extension Hearing {
    /// What one pass is asked to read: the speech so far, how much of it arrived before
    /// the silence run out past it, and the confirmed words it starts from, which say where
    /// in it to start and what to say first.
    struct Pass: Equatable, Sendable {
        let samples: [Float]
        let arrived: Int
        let prefix: [Transcript.Word]

        var cut: Int { Hearing.cut(prefix) }
        var saying: String { Hearing.saying(prefix) }
    }
}
