import Foundation
@testable import LowTalkerCore
import Testing

@Suite struct HearingTests {
    /// A second of margin, in samples, the same rule the engine derives its own by.
    static let margin = AudioClip.sampleCount(for: 1)

    static func word(_ text: String, _ start: Double, _ end: Double) -> Transcript.Word {
        Transcript.Word(text: text, time: start...end, confidence: 0.9)
    }

    static func samples(_ seconds: Double) -> Int {
        AudioClip.sampleCount(for: seconds)
    }

    static func hearing() -> Hearing {
        Hearing(margin: margin, context: 3)
    }

    /// Before any pass, a pass needs more than the margin, and a first pass settles nothing.
    @Test func theFirstPassSettlesNothing() {
        var hearing = Self.hearing()
        #expect(hearing.floor == Self.margin)
        #expect(hearing.prefix.isEmpty)
        hearing.hear([Self.word(" see", 0.2, 0.5), Self.word(" you", 0.6, 0.9)], through: Self.samples(3))
        #expect(hearing.confirmed.isEmpty)
        #expect(hearing.tentative.map(\.text) == [" see", " you"])
        #expect(hearing.cut == 0)
        #expect(hearing.floor == Self.margin)
    }

    /// Words two passes agree on settle up to the margin before the later pass's
    /// end, with the later pass's timing; the next pass starts where the first
    /// prefix word does and says the prefix.
    @Test func agreedWordsSettleUpToTheMargin() {
        var hearing = Self.hearing()
        hearing.hear([
            Self.word(" see", 0.2, 0.5), Self.word(" you", 0.6, 0.9), Self.word(" at", 1.0, 1.2), Self.word(" noon", 1.3, 1.8),
        ], through: Self.samples(2))
        hearing.hear([
            Self.word(" see", 0.2, 0.5), Self.word(" you", 0.6, 0.92), Self.word(" at", 1.0, 1.2), Self.word(" noon", 1.3, 1.8), Self.word(" soon", 2.0, 2.4),
        ], through: Self.samples(2.5))
        #expect(hearing.confirmed.map(\.text) == [" see", " you", " at"])
        #expect(hearing.confirmed[1].time == 0.6...0.92)
        #expect(hearing.tentative.map(\.text) == [" noon", " soon"])
        #expect(hearing.prefix.map(\.text) == [" see", " you", " at"])
        #expect(hearing.cut == Self.samples(0.2))
        #expect(hearing.floor == Self.samples(0.2) + Self.margin)
        #expect(hearing.partial(unread: nil).text == " see you at noon soon")
    }

    /// A word the later pass punctuates differently is still the same word: it
    /// settles, with the later pass's punctuation, and holds nothing after it back.
    @Test func aPunctuationRevisionStillAgrees() {
        var hearing = Self.hearing()
        hearing.hear([Self.word(" drinking", 0.2, 0.5), Self.word(" blood", 0.6, 0.9), Self.word(" and", 1.0, 1.2)], through: Self.samples(2))
        hearing.hear([Self.word(" drinking", 0.2, 0.5), Self.word(" blood.", 0.6, 0.9), Self.word(" and", 1.0, 1.2)], through: Self.samples(2.5))
        #expect(hearing.confirmed.map(\.text) == [" drinking", " blood.", " and"])
        #expect(hearing.tentative.isEmpty)
    }

    /// The prefix is the last `context` confirmed words, so the cut follows the
    /// confirmed words forward and never reaches back to the utterance's start.
    @Test func thePrefixIsTheLastConfirmedWords() {
        var hearing = Self.hearing()
        let words = [Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3), Self.word(" c", 0.4, 0.5), Self.word(" d", 0.6, 0.7)]
        hearing.hear(words, through: Self.samples(2))
        hearing.hear(words, through: Self.samples(3))
        #expect(hearing.confirmed.map(\.text) == [" a", " b", " c", " d"])
        #expect(hearing.prefix.map(\.text) == [" b", " c", " d"])
        #expect(hearing.cut == Self.samples(0.2))
    }

    /// A word read differently holds back itself and everything after it, however
    /// long ago the later words ended.
    @Test func aDisagreementHoldsBackEverythingAfterIt() {
        var hearing = Self.hearing()
        hearing.hear([Self.word(" a", 0.05, 0.1), Self.word(" b", 0.2, 0.3), Self.word(" c", 0.4, 0.5)], through: Self.samples(2))
        hearing.hear([Self.word(" a", 0.05, 0.1), Self.word(" x", 0.2, 0.3), Self.word(" c", 0.4, 0.5)], through: Self.samples(3))
        #expect(hearing.confirmed.map(\.text) == [" a"])
        #expect(hearing.tentative.map(\.text) == [" x", " c"])
        #expect(hearing.cut == Self.samples(0.05))
    }

    /// The cut never moves back: a pass that settles nothing leaves it where it was.
    @Test func aPassThatSettlesNothingLeavesTheCut() {
        var hearing = Self.hearing()
        hearing.hear([Self.word(" a", 0.05, 0.1)], through: Self.samples(2))
        hearing.hear([Self.word(" a", 0.05, 0.1)], through: Self.samples(3))
        #expect(hearing.cut == Self.samples(0.05))
        hearing.hear([Self.word(" a", 0.05, 0.1)], through: Self.samples(4))
        #expect(hearing.cut == Self.samples(0.05))
        #expect(hearing.confirmed.map(\.text) == [" a"])
        #expect(hearing.tentative.isEmpty)
        #expect(hearing.floor == Self.samples(0.05) + Self.margin)
    }

    /// A pass reads its prefix back over the prefix's own audio; that reading is
    /// dropped, so the confirmed words are never doubled and agreement starts at
    /// the first word after the prefix.
    @Test func thePrefixReReadingIsDropped() {
        var hearing = Self.hearing()
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3), Self.word(" c", 0.4, 0.5)], through: Self.samples(2))
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3), Self.word(" c", 0.4, 0.5)], through: Self.samples(3))
        #expect(hearing.confirmed.map(\.text) == [" a", " b", " c"])
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3), Self.word(" c", 0.4, 0.5), Self.word(" d", 2.0, 2.3)], through: Self.samples(3.5))
        #expect(hearing.confirmed.map(\.text) == [" a", " b", " c"])
        #expect(hearing.tentative.map(\.text) == [" d"])
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3), Self.word(" c", 0.4, 0.5), Self.word(" d", 2.0, 2.3)], through: Self.samples(4))
        #expect(hearing.confirmed.map(\.text) == [" a", " b", " c", " d"])
        #expect(hearing.partial(unread: nil).text == " a b c d")
    }

    /// The prefix is said without its final punctuation, and its words are dropped
    /// whether they come back with their punctuation or without it; the last one
    /// takes the punctuation it came back with.
    @Test func thePrefixIsSaidWithoutItsFinalPunctuation() {
        var hearing = Self.hearing()
        let words = [Self.word(" Hi", 0, 0.1), Self.word(" there!'", 0.2, 0.3), Self.word(" hissed", 0.4, 0.5), Self.word(" Lumpy,", 0.6, 0.7)]
        hearing.hear(words, through: Self.samples(2))
        hearing.hear(words, through: Self.samples(3))
        #expect(hearing.confirmed.map(\.text) == [" Hi", " there!'", " hissed", " Lumpy,"])
        #expect(hearing.saying == " there!' hissed Lumpy")
        hearing.hear([Self.word(" there!'", 0.2, 0.3), Self.word(" hissed", 0.4, 0.5), Self.word(" Lumpy", 0.6, 0.7), Self.word(" filled", 2.5, 2.8)], through: Self.samples(3.5))
        #expect(hearing.tentative.map(\.text) == [" filled"])
        #expect(hearing.partial(unread: nil).text == " Hi there!' hissed Lumpy filled")
    }

    /// A prefix read differently is not the prefix: it stays in the reading, visible
    /// next to the confirmed words, rather than vanishing as if it had matched.
    @Test func aDifferentlyReadPrefixStaysVisible() {
        var hearing = Self.hearing()
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3)], through: Self.samples(2))
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3)], through: Self.samples(3))
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" uh", 0.2, 0.3), Self.word(" c", 2.5, 2.8)], through: Self.samples(4))
        #expect(hearing.confirmed.map(\.text) == [" a", " b"])
        #expect(hearing.tentative.map(\.text) == [" uh", " c"])
        #expect(hearing.partial(unread: nil).text == " a b uh c")
    }

    /// Once nothing more comes, the last reading is the transcript: confirmed
    /// words, then the last pass's words after its prefix.
    @Test func theTranscriptIsConfirmedThenTentative() {
        var hearing = Self.hearing()
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3)], through: Self.samples(2))
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3)], through: Self.samples(3))
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3), Self.word(" c", 2.5, 2.8)], through: Self.samples(4))
        #expect(hearing.transcript.text == " a b c")
    }

    /// One case seen on studious: the passes a press heard, as (words, seconds read
    /// through), and the text the transcript reads.
    struct Revision: Sendable, CustomTestStringConvertible {
        let passes: [([Transcript.Word], Double)]
        let reads: String
        var testDescription: String { reads }
    }

    static let revisions = [
        // The settled "7." read again as "7" with ":00." after it.
        Revision(passes: [
            ([word(" after", 0.2, 0.5), word(" 7.", 0.6, 0.9)], 2),
            ([word(" after", 0.2, 0.5), word(" 7.", 0.6, 0.9)], 2.5),
            ([word(" after", 0.2, 0.5), word(" 7", 0.6, 0.9), word(":00.", 1.0, 1.4)], 3),
            ([word(" after", 0.2, 0.5), word(" 7", 0.6, 0.9), word(":00.", 1.0, 1.4)], 3.5),
        ], reads: " after 7:00."),
        // The settled "years" read again with the period that ends its sentence.
        Revision(passes: [
            ([word(" few", 0.2, 0.5), word(" years", 0.6, 0.9)], 2),
            ([word(" few", 0.2, 0.5), word(" years", 0.6, 0.9)], 2.5),
            ([word(" few", 0.2, 0.5), word(" years.", 0.6, 0.9), word(" We", 1.0, 1.2)], 3),
            ([word(" few", 0.2, 0.5), word(" years.", 0.6, 0.9), word(" We", 1.0, 1.2), word(" started", 1.3, 1.6)], 3.5),
        ], reads: " few years. We started"),
        // The settled "rain." read again without its period, the sentence going on.
        Revision(passes: [
            ([word(" night", 0.2, 0.5), word(" rain.", 0.6, 0.9)], 2),
            ([word(" night", 0.2, 0.5), word(" rain.", 0.6, 0.9)], 2.5),
            ([word(" night", 0.2, 0.5), word(" rain", 0.6, 0.9), word(" a", 1.0, 1.2)], 3),
            ([word(" night", 0.2, 0.5), word(" rain", 0.6, 0.9), word(" a", 1.0, 1.2), word(" conductor", 1.3, 1.8)], 3.5),
        ], reads: " night rain a conductor"),
    ]

    /// A later pass revises the last settled word's punctuation, and the text taken from
    /// the partials as they come, then the rest of the transcript, reads as the transcript
    /// does: no punctuation doubled, lost or orphaned.
    @Test(arguments: revisions) func theConfirmedWordsTakenAsTheyComeReadAsTheTranscript(_ revision: Revision) {
        var hearing = Self.hearing()
        var cursor = ConfirmedCursor()
        var committed = ""
        for (words, through) in revision.passes {
            hearing.hear(words, through: Self.samples(through))
            committed += cursor.advance(through: hearing.partial(unread: nil).confirmed.words).text
        }
        committed += cursor.advance(through: hearing.transcript.words).text
        #expect(hearing.transcript.text == revision.reads)
        #expect(committed == revision.reads)
        #expect(hearing.partial(unread: nil).repunctuated == 1)
    }

    /// The last confirmed word is tentative in the partial, since the next pass may still
    /// punctuate it; once a word settles after it, it is final.
    @Test func theLastConfirmedWordIsNotFinalInThePartial() {
        var hearing = Self.hearing()
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3)], through: Self.samples(2))
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b", 0.2, 0.3)], through: Self.samples(3))
        #expect(hearing.partial(unread: nil).confirmed.text == " a")
        #expect(hearing.partial(unread: nil).tentative.text == " b")
        #expect(hearing.partial(unread: nil).repunctuated == 0)
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b,", 0.2, 0.3), Self.word(" c", 2.5, 2.8)], through: Self.samples(4))
        hearing.hear([Self.word(" a", 0, 0.1), Self.word(" b,", 0.2, 0.3), Self.word(" c", 2.5, 2.8)], through: Self.samples(4.5))
        #expect(hearing.partial(unread: nil).confirmed.text == " a b,")
        #expect(hearing.partial(unread: nil).tentative.text == " c")
        #expect(hearing.partial(unread: nil).repunctuated == 1)
    }
}
