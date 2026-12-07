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
        let turn = Turn<InsertionAnswer>()
        _ = Committer.place(request, turn: turn, inFront: { InFront.seen(.success(cursor), in: Self.into) })
        let waited = turn.wait(.zero)
        guard case .answered(let answer, _) = waited else { Issue.record("\(waited)"); return }

        let inputMethod = FakeInputMethod()
        inputMethod.reaching(Self.into)
        _ = try inputMethod.insert(InsertRequest(before, into: .app(Self.into)))

        #expect(Result { () throws(InsertFailure) in try inputMethod.insert(request) } == Result { () throws(InsertFailure) in try answer.outcome(of: request) })
        #expect(inputMethod.field == client.text)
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
