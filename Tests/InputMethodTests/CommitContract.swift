import Foundation
@testable import InputMethod
import InputMethodFakes
import Insertion
import InsertionFakes
import Testing

/// What a commit does to the field, and what it answers: the input method's `Committer` over the
/// fake field, and the `FakeInputMethod` every loop test asks, handed the same field and the same
/// request. A fake that took back, or put in, other text than the input method does would fail
/// here before a cancel test built on it could pass. [LAW:behavior-not-structure]
///
/// The fake lands text as sent, so each case is one fitting leaves as it is: what fitting does is
/// `FittingTests`', and a loop test that needs words changed as they land tells the fake how.
@Suite struct CommitContract {
    static let into = "com.example.editor"

    /// A field holding `before`, its caret at the end, then `request` committed into it.
    static let cases: [(before: String, request: InsertRequest)] = [
        ("say ", InsertRequest("🫠 hello", into: .app(into))),
        ("say 🫠 hello", InsertRequest("", into: .app(into), takeBack: .init(replacing: "🫠 hello")!)),
        ("Say old words hello", InsertRequest("old words", into: .app(into), takeBack: .init(replacing: "old words hello")!)),
        ("say goodbye", InsertRequest("", into: .app(into), takeBack: .init(replacing: "hello")!)),
        ("hi", InsertRequest("", into: .app(into), takeBack: .init(replacing: "hello there")!)),
        ("say hello", InsertRequest("", into: .app(into), takeBack: .init(replacing: "hello", restoring: "🫠 morning")!)),
        ("Say old words hello", InsertRequest("old words", into: .app(into), takeBack: .init(replacing: "old words hello", restoring: " morning")!)),
    ]

    @MainActor
    @Test(arguments: cases)
    func theFakeAndTheInputMethodCommitTheSame(before: String, request: InsertRequest) throws {
        let client = FakeTextInputClient(in: Self.into, holding: before)
        let cursor = try client.cursor()
        let turn = Turn<InsertRequest>()
        _ = Committer.place(request, turn: turn, focused: FocusedClient(arrived: { _ in }), inFront: { InFront.seen(.success(cursor), in: Self.into) })
        let waited = turn.wait(.zero)
        guard case .answered(let answer, _) = waited else { Issue.record("\(waited)"); return }

        let inputMethod = FakeInputMethod()
        inputMethod.reaching(Self.into)
        _ = try inputMethod.insert(InsertRequest(before, into: .app(Self.into)))

        #expect(Result { () throws(InsertFailure) in try inputMethod.insert(request) } == Result { () throws(InsertFailure) in try answer.outcome(of: request) })
        #expect(inputMethod.field == client.text)
    }

    static let composition = Composition(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000C")!)

    /// One step of a press's composition: a request, or the app ending the composition itself.
    enum Step: Sendable, CustomStringConvertible {
        case request(InsertRequest)
        case appEndsIt

        var description: String {
            switch self {
            case .request(let request): "the request \(request.asked)"
            case .appEndsIt: "the app ending the composition"
            }
        }

        /// `text` committed, then `marking` shown after it.
        static func show(_ marking: String, after text: String = "") -> Step {
            .request(InsertRequest(text, showing: marking, into: .app(into), in: composition))
        }

        /// The composition ended with what the press put before it taken back.
        static func takeBack(_ replacing: String, restoring: String) -> Step {
            .request(InsertRequest("", into: .app(into), replacing: replacing, restoring: restoring, ending: composition))
        }
    }

    /// A field holding `before`, its last `selected` characters selected, and a press's steps.
    struct Composing: Sendable, CustomTestStringConvertible {
        let before: String
        let selected: Int
        let steps: [Step]

        var testDescription: String { "\(steps.map(\.description).joined(separator: ", then ")) into \(before.debugDescription)" }
    }

    /// Words fitting leaves as they are, as the fake lands them.
    static let compositions = [
        Composing(before: "say ", selected: 0, steps: [.show("hello"), .show("hello there"), .show(" there", after: "hello"), .show("", after: " there")]),
        Composing(before: "say goodbye", selected: 7, steps: [.show("hello"), .takeBack("", restoring: "goodbye")]),
        Composing(before: "say ", selected: 0, steps: [.show("hello there"), .show(" there", after: "hello"), .takeBack("hello", restoring: "")]),
        Composing(before: "say ", selected: 0, steps: [.show("hello"), .appEndsIt, .show(" there", after: "hello")]),
        Composing(before: "say ", selected: 0, steps: [.show("hello"), .show("")]),
    ]

    /// What a press's composition does to the field, step by step, and what each request answers:
    /// the input method's over the fake field composing as NSTextInputClient says, and the
    /// `FakeInputMethod`'s, handed the same document.
    @MainActor
    @Test(arguments: compositions)
    func theFakeAndTheInputMethodComposeTheSame(_ composing: Composing) throws {
        let client = FakeTextInputClient(in: Self.into, .composing, holding: composing.before)
        let units = String(composing.before.suffix(composing.selected)).utf16.count
        client.select(NSRange(location: composing.before.utf16.count - units, length: units))
        let cursor = try client.cursor()
        let focused = FocusedClient(arrived: { _ in })
        focused.took(cursor)
        let inputMethod = FakeInputMethod()
        inputMethod.reaching(Self.into)
        _ = try inputMethod.insert(InsertRequest(composing.before, into: .app(Self.into)))
        inputMethod.selecting(composing.selected)

        for step in composing.steps {
            switch step {
            case .appEndsIt:
                _ = focused.keepComposition(of: cursor)
                inputMethod.appEndingComposition()
            case .request(let request):
                let turn = Turn<InsertRequest>()
                _ = Committer.place(request, turn: turn, focused: focused, inFront: { InFront.seen(.success(cursor), in: Self.into) })
                let answer = turn.wait(.zero).answer
                #expect(Result { () throws(InsertFailure) in try inputMethod.insert(request) } == Result { () throws(InsertFailure) in try answer.outcome(of: request) },
                        "\(step)")
            }
            #expect(inputMethod.shown == client.text, "\(step)")
            #expect(inputMethod.marking == client.marked.map { (client.text as NSString).substring(with: $0) } ?? "", "\(step)")
        }
    }

    /// What a read of the text before the cursor answers: the input method's over the fake field,
    /// and the `FakeInputMethod`'s, handed the same document with its last `selected` characters
    /// selected.
    @MainActor
    @Test(arguments: [("", 0), ("Dear Sam. Hello", 0), ("Dear Sam. Hello", 5), ("say 🫠 cafe\u{301}", 2)])
    func theFakeAndTheInputMethodReadTheSameTextBefore(document: String, selected: Int) throws {
        let client = FakeTextInputClient(in: Self.into, holding: document)
        let units = String(document.suffix(selected)).utf16.count
        client.select(NSRange(location: document.utf16.count - units, length: units))
        guard case .read(let read) = try client.cursor().textBefore() else { Issue.record("the input method did not read the field"); return }

        let inputMethod = FakeInputMethod()
        inputMethod.reaching(Self.into)
        _ = try inputMethod.insert(InsertRequest(document, into: .app(Self.into)))
        inputMethod.selecting(selected)

        #expect(inputMethod.textBefore() == .success(read))
    }
}
