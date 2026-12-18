import Foundation
import Insertion
import InsertionFakes
import LowTalkerCore
import os
import Testing
import TestProbes
@testable import Dictation

/// What a cancel takes back, built from the inserts that landed in the order the field holds
/// them, as each was answered landing, and asked of the fake input method, which proves it against
/// the field by the input method's own rule (`Replacement`). [LAW:behavior-not-structure] Read off
/// the field it leaves.
@Suite @MainActor struct TakeBackTests {
    /// Inserts `texts` at the cursor, as a press's inserts put them, and answers each as it landed.
    private static func field(_ inputMethod: FakeInputMethod, _ texts: String...) async throws -> [Executor.Performed] {
        let executor = Executor(insertingThrough: inputMethod, clock: .system)
        var performed: [Executor.Performed] = []
        for text in texts {
            performed.append(try #require(try await executor.insert(Transcript(typed: text), into: performed.last?.into, since: .keyUp(.now))))
        }
        return performed
    }

    /// A held part of runs said by each owner, as the hold carries it ahead of an insert's words.
    private static func carried(_ runs: (String, (any Held.Owner)?)...) -> Held.Part? {
        Held.Part(runs: runs.map { Held.Run(words: Transcript(typed: $0.0).words, warning: "held", by: $0.1) })
    }

    /// An insert the input method answered landing as `landed`, in place of `replaced`.
    private static func performed(_ landed: String, replacing replaced: String? = "") -> Executor.Performed {
        Executor.Performed(landed: landed, replaced: replaced, into: BundleID(rawValue: "com.apple.TextEdit"), marked: nil, acknowledged: .zero, since: .up)
    }

    /// The press's first commit lands, and a later insert carries earlier dictation and the
    /// press's own held words ahead of its next ones, so its words sit on both sides of the
    /// earlier dictation: all of them are taken back, and the earlier dictation is left where
    /// it was delivered, fitted again.
    @Test func thePresssWordsOnBothSidesOfEarlierDictationAreTakenBack() async throws {
        let press = Speaker(), earlier = Speaker()
        let inputMethod = FakeInputMethod()
        let performed = try await Self.field(inputMethod, " hello", " first again there")
        var landed = TakeBack()
        landed.landed(performed[0], carrying: nil, then: Transcript(typed: " hello"), of: press)
        landed.landed(performed[1], carrying: Self.carried((" first", earlier), (" again", press)), then: Transcript(typed: " there"), of: press)
        inputMethod.landing { $0 + "." }

        _ = try await Executor(insertingThrough: inputMethod, clock: .system).takeBack(try #require(landed.request(ending: nil)))

        #expect(inputMethod.field == " first.")
        #expect(landed.request(ending: nil)?.words == 3)
        #expect(landed.earlierWords == 1)
    }

    /// Words the input method fitted to nothing went in over the selection and left nothing before
    /// the caret to find a take-back by, wherever the caret has gone since, so none is asked. Words
    /// that land after them are found, and the selection goes back in their place.
    @Test func wordsLandingAsNothingLeaveNothingToTakeBackBy() async throws {
        let press = Speaker()
        let inputMethod = FakeInputMethod()
        inputMethod.typing("Good morning")
        inputMethod.selecting(7)
        inputMethod.landing { _ in "" }
        var landed = TakeBack()
        landed.landed(try await Self.field(inputMethod, " hello")[0], carrying: nil, then: Transcript(typed: " hello"), of: press)
        #expect(landed.request(ending: nil) == nil)

        inputMethod.landing { $0 }
        landed.landed(try await Self.field(inputMethod, " there")[0], carrying: nil, then: Transcript(typed: " there"), of: press)
        _ = try await Executor(insertingThrough: inputMethod, clock: .system).takeBack(try #require(landed.request(ending: nil)))

        #expect(inputMethod.takeBacks == [" there"])
        #expect(inputMethod.field == "Good morning")
    }

    /// What the press's insert took the place of goes back after the earlier dictation it carried,
    /// as it was, and the line counts what was taken back, the earlier dictation as it landed
    /// fitted again, and the field's own text put back. The fake lands each commit's dictation with
    /// a space after it, as the input method spaces it from the text that follows.
    @Test func whatThePresssInsertReplacedGoesBackAfterTheEarlierDictation() async throws {
        let press = Speaker()
        let inputMethod = FakeInputMethod()
        inputMethod.typing("Good morning")
        inputMethod.selecting(7)
        inputMethod.landing { $0 + " " }
        let performed = try await Self.field(inputMethod, "old words hello")
        var landed = TakeBack()
        landed.landed(performed[0], carrying: Self.carried(("old words", nil)), then: Transcript(typed: " hello"), of: press)
        let since = Date.now

        _ = try await Executor(insertingThrough: inputMethod, clock: .system, log: Logger(subsystem: "lowtalker", category: "take-back-restoring"))
            .takeBack(try #require(landed.request(ending: nil)))

        #expect(inputMethod.field == "Good old words morning")
        let lines = try await loggedLines(category: "take-back-restoring", since: since)
        #expect(lines.contains {
            $0.hasPrefix("took back 16 UTF-16 units before the caret in com.apple.TextEdit, leaving 10 of earlier dictation and putting back 7 of the field's own text, in ")
        })
    }

    /// An insert ahead of the press's first word is not taken back, so what it went in over stays
    /// replaced: the earlier dictation took the selection, not the press.
    @Test func whatAnInsertAheadOfThePresssFirstWordReplacedStaysReplaced() async throws {
        let press = Speaker()
        let inputMethod = FakeInputMethod()
        inputMethod.typing("Good morning")
        inputMethod.selecting(7)
        let performed = try await Self.field(inputMethod, "old words", " hello")
        var landed = TakeBack()
        landed.landed(performed[0], carrying: Self.carried(("old words", nil)), then: Transcript(words: []), of: press)
        landed.landed(performed[1], carrying: nil, then: Transcript(typed: " hello"), of: press)

        _ = try await Executor(insertingThrough: inputMethod, clock: .system).takeBack(try #require(landed.request(ending: nil)))

        #expect(inputMethod.field == "Good old words")
    }

    /// Earlier dictation ahead of the press's first word, in the same insert, is taken back with it
    /// and put back in its place: the input method fitted the insert whole, so where the earlier
    /// words end inside it is not known here.
    @Test func earlierDictationInThePresssFirstInsertIsPutBack() async throws {
        let press = Speaker()
        let inputMethod = FakeInputMethod()
        let performed = try await Self.field(inputMethod, "old words hello")
        var landed = TakeBack()
        landed.landed(performed[0], carrying: Self.carried(("old words", nil)), then: Transcript(typed: " hello"), of: press)

        _ = try await Executor(insertingThrough: inputMethod, clock: .system).takeBack(try #require(landed.request(ending: nil)))

        #expect(inputMethod.takeBacks == ["old words hello"])
        #expect(inputMethod.field == "old words")
        #expect(landed.earlierWords == 2)
    }

    /// What is taken back is what the input method answered landed, not what was sent: words it
    /// fitted to the field are found there as they were fitted.
    @Test func wordsAreTakenBackAsTheyLanded() async throws {
        let press = Speaker()
        let inputMethod = FakeInputMethod()
        inputMethod.landing { $0.capitalized }
        let performed = try await Self.field(inputMethod, " hello there")
        var landed = TakeBack()
        landed.landed(performed[0], carrying: nil, then: Transcript(typed: " hello there"), of: press)

        _ = try await Executor(insertingThrough: inputMethod, clock: .system).takeBack(try #require(landed.request(ending: nil)))

        #expect(inputMethod.takeBacks == [" Hello There"])
        #expect(inputMethod.field == "")
    }

    /// A field that no longer holds the stretch as the press put it is refused, and changes nothing.
    @Test func aStretchTheFieldNoLongerHoldsIsRefused() async throws {
        let press = Speaker()
        let inputMethod = FakeInputMethod()
        _ = try await Self.field(inputMethod, " hello", " first", " typed", " there")
        var landed = TakeBack()
        landed.landed(Self.performed(" hello"), carrying: nil, then: Transcript(typed: " hello"), of: press)
        landed.landed(Self.performed(" first there"), carrying: Self.carried((" first", nil)), then: Transcript(typed: " there"), of: press)
        let request = try #require(landed.request(ending: nil))

        await #expect(throws: InsertFailure.refused(.wordsCannotBeTakenBack)) {
            _ = try await Executor(insertingThrough: inputMethod, clock: .system).takeBack(request)
        }
        #expect(inputMethod.field == " hello first typed there")
    }

    /// An insert that landed only earlier dictation put none of the press's words in the field,
    /// so there is nothing to take back.
    @Test func onlyEarlierDictationLandedCallsForNoTakeBack() async throws {
        let inputMethod = FakeInputMethod()
        let performed = try await Self.field(inputMethod, "old words")
        var landed = TakeBack()
        landed.landed(performed[0], carrying: Self.carried(("old words", nil)), then: Transcript(words: []), of: Speaker())

        #expect(landed.request(ending: nil) == nil)
        #expect(landed.earlierWords == 2)
    }
}
