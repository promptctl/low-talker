import Foundation
@testable import InputMethod
import Testing

/// What a transcript becomes against the text around where it goes, and which rules said so.
@Suite struct FittingTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let before: String
        let after: String
        let transcript: String
        let fitted: String
        let rules: Set<Fitting.Rule>

        var testDescription: String { name }
    }

    static let cases: [Case] = [
        Case(name: "the field's start", before: "", after: "", transcript: " hello world.", fitted: "Hello world.", rules: [.trimmed, .capitalized]),
        Case(name: "mid-line, the engine's space replaced by one", before: "Say", after: "", transcript: " hello", fitted: " hello", rules: [.trimmed, .spacedBefore]),
        Case(name: "mid-line after a space", before: "Say ", after: "", transcript: " hello", fitted: "hello", rules: [.trimmed]),
        Case(name: "after a newline", before: "Hi.\n", after: "", transcript: "next", fitted: "Next", rules: [.capitalized]),
        Case(name: "after a newline and indentation", before: "Hi\n  ", after: "", transcript: "next", fitted: "Next", rules: [.capitalized]),
        Case(name: "after a period", before: "Hi.", after: "", transcript: "there", fitted: " There", rules: [.capitalized, .spacedBefore]),
        Case(name: "after a question mark and a space", before: "Why? ", after: "", transcript: "because", fitted: "Because", rules: [.capitalized]),
        Case(name: "after an exclamation mark", before: "Stop!", after: "", transcript: "now", fitted: " Now", rules: [.capitalized, .spacedBefore]),
        Case(name: "after an ellipsis", before: "Well… ", after: "", transcript: "fine", fitted: "Fine", rules: [.capitalized]),
        Case(name: "after a quote a period closes", before: "He said \"Stop.\" ", after: "", transcript: "then", fitted: "Then", rules: [.capitalized]),
        Case(name: "after a quote no period closes", before: "said \"hi\"", after: "", transcript: "then", fitted: " then", rules: [.spacedBefore]),
        Case(name: "before a word", before: "", after: "world", transcript: "hello", fitted: "Hello ", rules: [.capitalized, .spacedAfter]),
        Case(name: "before a number", before: "Room ", after: "4", transcript: "one", fitted: "one ", rules: [.spacedAfter]),
        Case(name: "before punctuation", before: "Say ", after: ", please", transcript: "hello", fitted: "hello", rules: []),
        Case(name: "before a sentence that continues", before: "I think ", after: "and more", transcript: "so.", fitted: "so ", rules: [.periodDropped, .spacedAfter]),
        Case(name: "before a space and a sentence that continues", before: "I think ", after: " and more", transcript: "so.", fitted: "so", rules: [.periodDropped]),
        Case(name: "before a comma", before: "Say ", after: ", please", transcript: "hello.", fitted: "hello", rules: [.periodDropped]),
        Case(name: "before a period and a sentence", before: "Say ", after: ". Next", transcript: "hello.", fitted: "hello", rules: [.periodDropped]),
        Case(name: "before a closing quote", before: "He said “", after: "”", transcript: "hello.", fitted: "hello.", rules: []),
        Case(name: "a question mark before a sentence that continues", before: "", after: " he asked.", transcript: "Why?", fitted: "Why?", rules: []),
        Case(name: "an ellipsis before a sentence that continues", before: "I think ", after: " and more", transcript: "so...", fitted: "so...", rules: []),
        Case(name: "a decimal before a sentence that continues", before: "it costs ", after: "and more", transcript: "3.50.", fitted: "3.50 ", rules: [.periodDropped, .spacedAfter]),
        Case(name: "before a sentence that starts", before: "I think ", after: " And more", transcript: "so.", fitted: "so.", rules: []),
        Case(name: "before a new line that continues", before: "I think ", after: "\nand more", transcript: "so.", fitted: "so.", rules: []),
        Case(name: "a period alone is kept", before: "Yes", after: "and", transcript: ".", fitted: ". ", rules: [.spacedAfter]),
        Case(name: "after an opening bracket", before: "note (", after: "", transcript: "see", fitted: "see", rules: []),
        Case(name: "after an opening curly quote", before: "He said “", after: "", transcript: "go", fitted: "go", rules: []),
        Case(name: "after an opening straight quote", before: "He said \"", after: "", transcript: "go", fitted: "go", rules: []),
        Case(name: "after a sentence and an opening bracket", before: "Done. (", after: "", transcript: "see below", fitted: "See below", rules: [.capitalized]),
        Case(name: "after a sentence and an opening curly quote", before: "Hi. “", after: "", transcript: "go", fitted: "Go", rules: [.capitalized]),
        Case(name: "after a sentence and an opening straight quote", before: "Hi. \"", after: "", transcript: "go", fitted: "Go", rules: [.capitalized]),
        Case(name: "a bracket opening the field", before: "(", after: "", transcript: "see", fitted: "See", rules: [.capitalized]),
        Case(name: "a quote opening the field", before: "", after: "", transcript: "\"wow\"", fitted: "\"Wow\"", rules: [.capitalized]),
        Case(name: "an abbreviation before a sentence that continues", before: "We met at 9 ", after: "and left", transcript: "a.m.", fitted: "a.m. ", rules: [.spacedAfter]),
        Case(name: "after an initialism", before: "We met at 9 a.m. ", after: "", transcript: "and left", fitted: "and left", rules: []),
        Case(name: "after an initialism in brackets", before: "see the (U.S.) ", after: "", transcript: "then", fitted: "then", rules: []),
        Case(name: "after a sentence and an inverted question mark", before: "Hola. ¿", after: "", transcript: "qué", fitted: "Qué", rules: [.capitalized]),
        Case(name: "a negative number first", before: "it is", after: "", transcript: "-5 degrees", fitted: " -5 degrees", rules: [.spacedBefore]),
        Case(name: "before a joiner", before: "", after: "/or", transcript: "and", fitted: "And", rules: [.capitalized]),
        Case(name: "before a hash", before: "post ", after: "#general", transcript: "in", fitted: "in ", rules: [.spacedAfter]),
        Case(name: "a first word with a capital inside", before: "", after: "", transcript: "iPhone is great", fitted: "iPhone is great", rules: []),
        Case(name: "after a hyphen in a word", before: "e-", after: "", transcript: "mail", fitted: "mail", rules: []),
        Case(name: "after a dash between words", before: "well -", after: "", transcript: "maybe", fitted: " maybe", rules: [.spacedBefore]),
        Case(name: "after a closed-up em dash", before: "well—", after: "", transcript: "maybe", fitted: "maybe", rules: []),
        Case(name: "after a range's en dash", before: "pages 3–", after: "", transcript: "5", fitted: "5", rules: []),
        Case(name: "before an opening bracket", before: "Say ", after: "(below)", transcript: "see", fitted: "see ", rules: [.spacedAfter]),
        Case(name: "before a currency sign", before: "it ", after: "$5", transcript: "costs", fitted: "costs ", rules: [.spacedAfter]),
        Case(name: "before an opening straight quote", before: "he ", after: "\"hi\"", transcript: "said", fitted: "said ", rules: [.spacedAfter]),
        Case(name: "before a closing straight quote", before: "\"hello", after: "\" he said", transcript: "world", fitted: " world", rules: [.spacedBefore]),
        Case(name: "ending in a joiner before a word", before: "Open ", after: "main", transcript: "src/", fitted: "src/", rules: []),
        Case(name: "after a currency sign", before: "costs $", after: "", transcript: "5", fitted: "5", rules: []),
        Case(name: "after a slash", before: "src/", after: "", transcript: "main", fitted: "main", rules: []),
        Case(name: "after a hash", before: "in #", after: "", transcript: "general", fitted: "general", rules: []),
        Case(name: "between Chinese characters", before: "你好", after: "吗", transcript: "世界", fitted: "世界", rules: []),
        Case(name: "after Japanese kana", before: "今日は", after: "", transcript: "晴れ", fitted: "晴れ", rules: []),
        Case(name: "a ligature first, title-cased", before: "", after: "", transcript: "ﬁne", fitted: "Fine", rules: [.capitalized]),
        Case(name: "starting with a comma", before: "Well", after: "", transcript: ", then", fitted: ", then", rules: []),
        Case(name: "a number first", before: "", after: "", transcript: "3 apples", fitted: "3 apples", rules: []),
        Case(name: "already capital", before: "", after: "", transcript: "Hello", fitted: "Hello", rules: []),
        Case(name: "after an emoji", before: "👍", after: "", transcript: "nice", fitted: " nice", rules: [.spacedBefore]),
        Case(name: "blank", before: "Hi", after: "there", transcript: "  ", fitted: "", rules: [.trimmed]),
        Case(name: "after a sentence end and its space", before: "Hi. ", after: "", transcript: "there", fitted: "There", rules: [.capitalized]),
        Case(name: "mid-sentence between two words", before: "a", after: "dog", transcript: "small.", fitted: " small ", rules: [.periodDropped, .spacedBefore, .spacedAfter]),
    ]

    @Test(arguments: cases)
    func aTranscriptIsFittedToTheTextAroundIt(_ fitting: Case) {
        #expect(Fitting.fit(fitting.transcript, between: fitting.before, and: fitting.after) == Fitting(text: fitting.fitted, rules: fitting.rules))
    }

    /// Cut anywhere, a transcript fitted as words to commit and a marking after them is the
    /// transcript fitted whole: what a marking shows is what its words become committed.
    @Test(arguments: cases)
    func aMarkingFittedWithItsWordsJoinsToTheirWholeFit(_ fitting: Case) {
        let transcript = fitting.transcript
        for cut in transcript.indices + [transcript.endIndex] {
            let parts = Fitting.fit(String(transcript[..<cut]), marking: String(transcript[cut...]), between: fitting.before, and: fitting.after)
            let at = transcript.distance(from: transcript.startIndex, to: cut)
            #expect(parts.text + parts.marking == fitting.fitted, "cut at \(at)")
            #expect(parts.rules == fitting.rules, "cut at \(at)")
        }
    }

    @Test func theSpaceBeforeAMarkingWithNothingCommittedIsMarked() {
        #expect(Fitting.fit("", marking: "there", between: "Hi.", and: "") == Fitting(text: "", marking: " There", rules: [.capitalized, .spacedBefore]))
    }

    @Test func theSpaceAfterACommitWithNothingMarkedIsCommitted() {
        #expect(Fitting.fit("hello", marking: "", between: "", and: "world") == Fitting(text: "Hello ", marking: "", rules: [.capitalized, .spacedAfter]))
    }

    /// A capital that lengthens the first word moves where the marking begins with it.
    @Test func aCapitalLengtheningTheWordsMovesWhereTheMarkingBegins() {
        #expect(Fitting.fit("ﬁne", marking: " day", between: "", and: "") == Fitting(text: "Fine", marking: " day", rules: [.capitalized]))
    }

    /// Words shown marked and committed a pass later, the rest by the final, keep what the marking
    /// showed: the capital a sentence's end gives, the space between, and the closing period a new
    /// sentence after keeps.
    @Test func wordsCommittedLaterKeepWhatTheirMarkingShowed() {
        let shown = Fitting.fit("", marking: " hello there.", between: "Dear Sam.", and: " Bye")
        let committed = Fitting.fit(" hello", marking: " there.", between: "Dear Sam.", and: " Bye")
        let final = Fitting.fit(" there.", between: "Dear Sam." + committed.text, and: " Bye")

        #expect(shown.marking == " Hello there.")
        #expect(committed.text + committed.marking == shown.marking)
        #expect(committed.text + final.text == shown.marking)
    }
}
