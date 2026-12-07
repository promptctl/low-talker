import Foundation
@testable import InputMethod
import InputMethodFakes
import Insertion
import Testing

/// A press's composition in the input method: the words it shows marked after its commits, each
/// request continuing it, and every way it ends, read off the field and the answers.
/// [LAW:behavior-not-structure]
@Suite @MainActor struct CompositionTests {
    static let into = "com.example.editor"
    static let composition = Composition(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!)

    /// A field of `profile` holding `text`, `selected` of it selected, whose cursor a fresh process
    /// holds, and the record that process keeps of compositions.
    @MainActor struct Composing {
        let field: FakeTextInputClient
        let cursor: Client
        let focused: FocusedClient

        /// When the port gives up its one wait for the main actor.
        enum GivingUp {
            /// Once the main actor has answered.
            case never
            /// Before the main actor reaches the request.
            case beforeTheMainActor
            /// While the client takes the words.
            case whileInserting
        }

        /// `request` placed as the main actor places it, `frontmost` in front and the cursor in front
        /// `seen`, and what the port answers, giving up its wait as `givingUp` says.
        func send(_ request: InsertRequest, frontmost: String = into, seen: Result<Client, Refusal>? = nil,
                  givingUp: GivingUp = .never) -> InsertionAnswer {
            let turn = Turn<InsertRequest>()
            var outcome = givingUp == .beforeTheMainActor ? turn.wait(.zero) : nil
            if givingUp == .whileInserting { field.duringInsert = { outcome = turn.wait(.zero) } }
            _ = Committer.place(request, turn: turn, focused: focused, inFront: { InFront.seen(seen ?? .success(cursor), in: frontmost) })
            field.duringInsert = {}
            return (outcome ?? turn.wait(.zero)).answer
        }

        /// The field's marked text, "" where none stands.
        var marked: String { field.marked.map { (field.text as NSString).substring(with: $0) } ?? "" }
    }

    static func composing(_ profile: ClientProfile = .composing, holding text: String = "Dear Sam.", selecting selected: NSRange? = nil) throws -> Composing {
        let field = FakeTextInputClient(in: into, profile, holding: text)
        selected.map(field.select)
        let cursor = try field.cursor()
        let focused = FocusedClient(arrived: { _ in })
        focused.took(cursor)
        return Composing(field: field, cursor: cursor, focused: focused)
    }

    /// `text` committed, then `marking` shown after it, in the press's composition.
    static func show(_ marking: String, after text: String = "") -> InsertRequest {
        InsertRequest(text, showing: marking, into: .app(into), in: composition)
    }

    private static func answered(_ text: String, replaced: String? = "", _ marked: Marked) -> InsertionAnswer {
        .inserted(characters: text.count, into: into, landed: text, replaced: replaced, marked: marked)
    }

    @Test func eachPartialReplacesThePreviewInPlace() throws {
        let press = try Self.composing()

        #expect(press.send(Self.show(" hello")) == Self.answered("", .shown))
        #expect(press.send(Self.show(" hello there")) == Self.answered("", .shown))

        #expect(press.field.text == "Dear Sam. Hello there")
        #expect(press.marked == " Hello there")
        #expect(!press.field.calls.contains { if case .insertText = $0 { true } else { false } })
    }

    /// The words committed take the place of the marked text, so each stands once.
    @Test func aWordCommittedIsNoLongerMarked() throws {
        let press = try Self.composing()
        _ = press.send(Self.show(" hello there"))

        #expect(press.send(Self.show(" there", after: " hello")) == Self.answered(" Hello", .shown))

        #expect(press.field.text == "Dear Sam. Hello there")
        #expect(press.marked == " there")
    }

    @Test func theFinalReplacesThePreviewLeavingNoMarkedText() throws {
        let press = try Self.composing()
        _ = press.send(Self.show(" hello there"))
        _ = press.send(Self.show(" there", after: " hello"))

        #expect(press.send(Self.show("", after: " there.")) == Self.answered(" there.", .cleared))

        #expect(press.field.text == "Dear Sam. Hello there.")
        #expect(press.field.marked == nil)
    }

    /// The marking alone takes the place of the selection, and says what it was, for a cancel to put back.
    @Test func aPreviewOverASelectionSaysWhatItReplaced() throws {
        let press = try Self.composing(selecting: NSRange(location: 5, length: 3))

        #expect(press.send(Self.show(" pat")) == Self.answered("", replaced: "Sam", .shown))

        #expect(press.field.text == "Dear pat.")
        #expect(press.marked == "pat")
    }

    /// A field that cannot be read shows no marking, and nothing is set there that a read could not
    /// tell from the field's own text: the words go in as heard, every one once.
    @Test(arguments: [ClientProfile.webKitInput, .iTerm2Blind, .iTerm2SelectionOnly, .documentAccessWithoutSelection])
    func anUnreadableClientShowsNoPreviewAndTakesEveryWordOnce(_ profile: ClientProfile) throws {
        let press = try Self.composing(profile, holding: "say ")

        let answer = press.send(Self.show(" there", after: " hello"))

        guard case .inserted(_, _, " hello", nil, .unshown?) = answer else { Issue.record("\(answer)"); return }
        #expect(press.field.text == "say  hello")
        #expect(!press.field.calls.contains { if case .setMarkedText = $0 { true } else { false } })
    }

    /// A client that does not report the marking it was set is put back as it was: the selection the
    /// marking replaced is committed back over it, and the answer says nothing was replaced.
    @Test func aShowTheClientDoesNotReportIsUndone() throws {
        let press = try Self.composing(.composingUnreported, selecting: NSRange(location: 5, length: 3))

        let answer = press.send(Self.show(" pat"))

        guard case .inserted(_, _, "", "", .unshown?) = answer else { Issue.record("\(answer)"); return }
        #expect(press.field.text == "Dear Sam.")
        #expect(press.field.marked == nil)
    }

    /// Asked by the client to end the composition, the input method commits what it shows, and the
    /// press's next request learns what was kept before any refusal of where new words go.
    @Test func aCompositionTheAppEndedIsAnsweredEndedBeforeAnyRefusal() throws {
        let press = try Self.composing()
        _ = press.send(Self.show(" hello"))

        #expect(press.focused.keepComposition(of: press.cursor) == .committed(" Hello"))
        #expect(press.field.text == "Dear Sam. Hello")
        #expect(press.field.marked == nil)

        #expect(press.send(Self.show(" there", after: " hello"), seen: .failure(.cursorIsNotSettled))
            == .compositionEnded(CompositionEnded(into: Self.into, kept: .committed(" Hello"))))
        #expect(press.field.text == "Dear Sam. Hello")
    }

    /// Typed over, the marking is gone, and what the client kept of it nobody said.
    @Test func aCompositionTheClientNoLongerShowsEndedSomeOtherWay() throws {
        let press = try Self.composing()
        _ = press.send(Self.show(" hello"))
        press.field.type("!")

        #expect(press.send(Self.show(" there")) == .compositionEnded(CompositionEnded(into: Self.into, kept: .unknown)))
        #expect(press.field.text == "Dear Sam.!")
    }

    /// Focus moving off the client, to an app that may never become a client, ends the composition
    /// as a deactivation does: what it showed stays as typed text, and no new word goes in.
    @Test func focusMovingOffTheClientKeepsWhatItShowed() throws {
        let press = try Self.composing()
        _ = press.send(Self.show(" hello"))

        #expect(press.send(Self.show(" there", after: " hello"), frontmost: "com.example.other")
            == .compositionEnded(CompositionEnded(into: Self.into, kept: .committed(" Hello"))))
        #expect(press.field.text == "Dear Sam. Hello")
        #expect(press.field.marked == nil)
    }

    /// An app quitting takes its client with it, and nothing says what became of the marking.
    @Test func anAppQuittingEndsItsCompositionUnknown() throws {
        let press = try Self.composing()
        _ = press.send(Self.show(" hello"))
        let made = press.field.calls.count

        press.focused.applicationQuit(Self.into)

        #expect(press.send(Self.show(" there")) == .compositionEnded(CompositionEnded(into: Self.into, kept: .unknown)))
        #expect(press.field.calls.count == made)
    }

    /// A cancel takes back the words committed and the marking after them, and puts back the
    /// selection the marking replaced, character for character.
    @Test func aCancelOverACompositionLeavesTheFieldAsItWas() throws {
        let press = try Self.composing(selecting: NSRange(location: 5, length: 3))
        _ = press.send(Self.show(" hello"))
        _ = press.send(Self.show(" there", after: " hello"))
        #expect(press.field.text == "Dear hello there.")

        #expect(press.send(InsertRequest("", into: .app(Self.into), replacing: "hello", restoring: "Sam", ending: Self.composition))
            == Self.answered("Sam", replaced: "hello", .cleared))

        #expect(press.field.text == "Dear Sam.")
        #expect(press.field.marked == nil)
    }

    /// An ending that took back none of the press's words, since none landed, commits the selection
    /// its marking replaced back over it.
    @Test func endingACompositionThatLandedNothingPutsBackWhatItReplaced() throws {
        let press = try Self.composing(selecting: NSRange(location: 5, length: 3))
        _ = press.send(Self.show(" pat"))

        #expect(press.send(InsertRequest("", into: .app(Self.into), replacing: "", restoring: "Sam", ending: Self.composition))
            == Self.answered("Sam", replaced: "", .cleared))

        #expect(press.field.text == "Dear Sam.")
        #expect(press.field.marked == nil)
    }

    /// A take-back naming words that are not before the marking changes nothing, the marking included.
    @Test func aTakeBackNotFoundBeforeTheMarkingChangesNothing() throws {
        let press = try Self.composing()
        _ = press.send(Self.show(" hello"))

        #expect(press.send(InsertRequest("", into: .app(Self.into), replacing: "bye", restoring: "", ending: Self.composition))
            == .refused(.wordsCannotBeTakenBack))

        #expect(press.field.text == "Dear Sam. Hello")
        #expect(press.marked == " Hello")
    }

    /// Marked text the client keeps after it was taken away is said, by its length.
    @Test func aRemovalTheClientIgnoresIsAnsweredStranded() throws {
        let press = try Self.composing(.composingLeavingEmptied)
        _ = press.send(Self.show(" hello"))

        #expect(press.send(Self.show("")) == Self.answered("", .stranded(length: 6)))
        #expect(press.marked == " Hello")
    }

    /// A show the port gave up on before the main actor reached it shows nothing.
    @Test func aShowGivenUpBeforeItIsReachedShowsNothing() throws {
        let press = try Self.composing()

        #expect(press.send(Self.show(" hello"), givingUp: .beforeTheMainActor) == .refused(.inputMethodIsBusy))

        #expect(press.field.text == "Dear Sam.")
        #expect(!press.field.calls.contains { if case .setMarkedText = $0 { true } else { false } })
    }

    /// A show the port gave up on while it was underway still sets the composition it names, which
    /// the press's next request continues, though the press never learned that it stood.
    @Test func aShowUnderwayWhenThePortGivesUpIsContinuedByTheNextRequest() throws {
        let press = try Self.composing()

        guard case .notYetTaken = press.send(Self.show(" there", after: " hello"), givingUp: .whileInserting) else {
            Issue.record("the commit was answered before the port gave up")
            return
        }

        #expect(press.send(Self.show(" there friend")) == Self.answered("", .shown))
        #expect(press.field.text == "Dear Sam. Hello there friend")
        #expect(press.marked == " there friend")
    }
}
