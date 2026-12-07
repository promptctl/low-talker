/// The bookkeeping of a Parakeet utterance decoded in passes while it is still being spoken.
///
/// A TDT decoder walks the frames in order with a small state, so no pass decodes a frame an
/// earlier pass committed: each resumes the decode at the frontier the last one committed it
/// to, and appends what it reads. That is the buffered streaming NVIDIA's NeMo does for
/// transducers (speech_to_text_streaming_infer_rnnt.py), and it leaves a pass nothing to match
/// against the words before it, so no word is heard twice. A pass commits its decode through the
/// last token it emits before a boundary short of the audio that has arrived
/// (`ParakeetReader.boundary`, `TDTDecoding.Frontier`); the rest of its decode is tentative, the
/// next pass's to read again.
///
/// A committed token is final, but its word is not while a later piece can still join it: the
/// last committed word is open, and a word is confirmed once a committed word opens after it.
/// So confirmation stops at the open word's first sample, or at the first frame of a term the
/// spotter heard across that sample, so a term is confirmed whole or not at all. A confirmed
/// word is frozen: readers take confirmed words as they come, by count (`ConfirmedCursor`).
///
/// [LAW:effects-at-boundaries] A value with no network: a pass hands in what it decoded and
/// what the spotter heard, and reads out where the next pass resumes and reads from.
struct ParakeetHearing: PassBookkeeping {
    /// Where the next pass resumes the decode.
    private(set) var frontier: TDTDecoding.Frontier
    /// The sample confirmation has reached: every confirmed word sounds before it, and the next
    /// pass reads words, and searches for terms, from it on.
    private(set) var settled = 0
    /// The committed tokens of the words sounding from `settled` on.
    private(set) var pending: [TDTDecoding.EmittedToken] = []
    /// The words no later pass changes, in the order heard.
    private(set) var confirmed: [Transcript.Word] = []
    /// The latest pass's words from `settled` on: its committed words, then its tentative ones.
    private(set) var unconfirmed: [Transcript.Word] = []

    /// An utterance no pass has read yet, its decode to start at `frontier`.
    init(from frontier: TDTDecoding.Frontier) {
        self.frontier = frontier
    }

    /// No speech is too short for a pass: one over a fragment commits only what the boundary
    /// before the audio that has arrived lets it, and confirms nothing a later pass must undo.
    var floor: Int { 0 }

    /// The audio that has arrived: the TDT decoder hears a word's soft tail in the hangover's
    /// quiet, which the silence standing in for it lacks. Read over that silence, the last word
    /// of say/jargon, "talk", was "top" (low-engines-7ht.ox3). So each part of the hangover is
    /// read as it arrives, and key-up waits for a pass only over what arrived after the last one
    /// began.
    static var hears: Utterance.Extent { .arrived }

    /// [LAW:types-are-the-program] Nothing is repunctuated: a word is confirmed only once a
    /// committed word opens after it, so its punctuation is confirmed with it and no later
    /// pass reads it again.
    func partial(unread: Partial.Unread?) -> Partial {
        Partial(confirmed: Transcript(words: confirmed), tentative: Transcript(words: unconfirmed), repunctuated: 0, unread: unread)
    }

    /// This hearing with a pass taken in: the tokens it `committed` from the frontier, the
    /// `frontier` they leave, the `tentative` tokens after them, and the terms the spotter
    /// heard from `settled` on.
    func heard(
        committed: [TDTDecoding.EmittedToken],
        tentative: [TDTDecoding.EmittedToken],
        frontier: TDTDecoding.Frontier,
        spotted: [SpottedTerm],
        vocabulary: ParakeetVocabulary
    ) throws(ParakeetReadingError) -> ParakeetHearing {
        let held = pending + committed
        // The open word's first sample; where nothing is committed, confirmation stays put.
        let open = try vocabulary.spoken(held).last?.first.sample ?? settled
        // Spotted terms do not overlap, so at most one is heard across the open word's start, and
        // stepping back to its first frame crosses no other.
        let point = spotted.reduce(open) { point, term in term.first < point && point <= term.last ? term.first : point }
        let spoken = try vocabulary.spoken(held + tentative)
        let words = HeardWord.merging(spotted, into: try spoken.map { tokens throws(ParakeetReadingError) in try vocabulary.word(tokens) })
        var next = self
        next.frontier = frontier
        next.settled = point
        next.confirmed += words.filter { !$0.sounds(after: point) }.map(\.transcript)
        next.unconfirmed = words.filter { $0.sounds(after: point) }.map(\.transcript)
        // Words are in time order, so the ones sounding from the point on are the last; of their
        // tokens, the ones held are committed.
        let unsettled = spoken.filter { HeardWord.sounds(from: $0.first.sample, to: $0.last.sample, after: point) }.flatMap(\.tokens).count
        next.pending = Array(held.dropFirst(held.count + tentative.count - unsettled))
        return next
    }
}
