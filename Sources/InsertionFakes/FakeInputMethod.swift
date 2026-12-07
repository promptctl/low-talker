import Dispatch
import Foundation
import Insertion
import Synchronization
import TestProbes

/// An input method that records every request it was handed, answers that it reached the app it
/// is told, refuses an insert bound to another app as the real one does, and refuses or holds an
/// insert when a test says so. The one `Inserter` fake, since each behavior is a value; the
/// `InserterContract` holds it to the answers `InputMethodInserter` reads from a real port.
/// [LAW:composability] [LAW:one-type-per-behavior]
///
/// Asked on a thread of the executor's choosing: `Inserter`'s awaited overload puts the
/// blocking call on a thread of its own, which is also what lets a held insert block here
/// without holding the main actor.
public final class FakeInputMethod: Inserter, TextBeforeReader, Sendable {
    private struct State {
        var requests: [InsertRequest] = []
        /// How many times the text before the cursor was read.
        var reads = 0
        /// Why every read has no text before the cursor, or nil to read the document's.
        var noTextBefore: NoTextBefore?
        var inserted: [String] = []
        var into = "com.apple.TextEdit"
        var refusal: InsertFailure?
        var gate: DispatchSemaphore?
        var holding = 0
        /// What the app's document holds, its caret at the end: each commit's text where the text it
        /// replaced was, so what a cancel leaves in the field is read off it.
        var field = ""
        /// How many UTF-16 units at the document's end the person has selected, which the next
        /// dictation replaces.
        var selected = 0
        /// An insert that fails as the app not answering, whose words landed anyway.
        var landingDespiteFailure = false
        /// What a commit's text becomes as it lands: unchanged, unless a test stands in for the
        /// input method fitting it to the field.
        var landing: @Sendable (String) -> String = { $0 }
    }

    private let state = Mutex(State())
    /// A test's signal, moved whenever this fake's state changes so a test awaits the change
    /// instead of polling for it. [LAW:no-ambient-temporal-coupling]
    private let onChange = Mutex<Changes?>(nil)

    public init() {}

    public func noting(_ changes: Changes) { onChange.withLock { $0 = changes } }
    private func moved() { onChange.withLock { $0 }?.note() }

    /// Every text answered as put at the cursor, in order, the earlier words a take-back leaves
    /// among them. A held insert is not in it until it is let go.
    public var inserted: [String] { state.withLock { $0.inserted } }
    /// Where each request it was handed was bound, answered or refused, in order.
    public var destinations: [Destination] { state.withLock { $0.requests.map(\.destination) } }
    /// The document the inserts went into, as it stands: what a cancel is read against.
    public var field: String { state.withLock { $0.field } }
    /// The texts every request to take words back named, held, answered or refused.
    public var takeBacks: [String] { state.withLock { $0.requests.compactMap(\.takeBack?.replacing) } }
    /// How many inserts it was asked for, answered or refused.
    public var asked: Int { state.withLock { $0.requests.count } }
    /// How many inserts are held at the gate now.
    public var holding: Int { state.withLock { $0.holding } }
    /// How many times the text before the cursor was read.
    public var reads: Int { state.withLock { $0.reads } }

    /// Every read from now on has no text before the cursor, for `reason`, or reads the
    /// document's again when it is nil.
    public func noTextBefore(_ reason: NoTextBefore?) { state.withLock { $0.noTextBefore = reason } }

    /// The document before its selection, as the input method reads a field it can read with its
    /// caret where the fake keeps it; refused as an insert is refused; or the reason a test gave.
    /// `CommitContract` holds this to the input method's own read.
    public func textBefore() -> Result<String, NoTextBefore> { read() }

    /// Answered at once: the fake never blocks, so an awaited read has no suspension in it, and a
    /// test reads what the asking task did as soon as that task next waits.
    public func textBefore() async -> Result<String, NoTextBefore> { read() }

    private func read() -> Result<String, NoTextBefore> {
        defer { moved() }
        return state.withLock { state in
            state.reads += 1
            if let refused = state.refusal.flatMap(Self.read(failing:)) { return .failure(refused) }
            if let reason = state.noTextBefore { return .failure(reason) }
            let field = Array(state.field.utf16)
            return .success(String(decoding: field[..<(field.count - state.selected)], as: UTF16.self))
        }
    }

    /// What an insert's `failure` is to a read: the same refusal, which the input method decides
    /// from the cursor in front for both alike, or the same failure to reach it. Nil for words not
    /// yet taken, which a commit answers and a read never does.
    private static func read(failing failure: InsertFailure) -> NoTextBefore? {
        switch failure {
        case .refused(let refusal): .refused(refusal)
        case .refusedForAnUnknownReason(let code): .refusedForAnUnknownReason(code)
        case .unreachable(let unreachable): .unreachable(unreachable.wire)
        case .answererUnreadable(let unreadable): .answererUnreadable(unreadable)
        case .notYetTaken: nil
        }
    }

    /// An insert refused with a failure that may have landed lands in the document anyway, which is
    /// what the failure means: the words are somewhere nobody was told.
    public func landingDespiteFailure(_ lands: Bool = true) { state.withLock { $0.landingDespiteFailure = lands } }
    /// Every commit from now on lands as `change` makes its text, and is answered so, as the input
    /// method answers words it fitted to the field.
    public func landing(as change: @escaping @Sendable (String) -> String) { state.withLock { $0.landing = change } }
    /// The person types `text` at the caret, so words before it are no longer at the caret.
    public func typing(_ text: String) {
        state.withLock { state in
            state.field += text
            state.selected = 0
        }
    }
    /// The person selects the document's last `count` characters.
    public func selecting(_ count: Int) { state.withLock { $0.selected = $0.field.suffix(count).utf16.count } }
    /// The app the next inserts say they reached, by bundle identifier.
    public func reaching(_ app: String) { state.withLock { $0.into = app } }
    /// Every insert from now on, a take-back among them, is refused with `refusal`, and every read
    /// as an insert there would be, or none is when it is nil.
    public func refusing(_ refusal: InsertFailure?) { state.withLock { $0.refusal = refusal } }
    /// Every insert from now on waits until `letGo`, the way a real one waits for the app to
    /// answer - held at a gate rather than for a duration. [LAW:no-ambient-temporal-coupling]
    public func hold() { state.withLock { $0.gate = DispatchSemaphore(value: 0) } }
    /// Lets the held insert through, and holds none after it.
    public func letGo() {
        let gate = state.withLock { state in
            defer { state.gate = nil }
            return state.gate
        }
        gate?.signal()
    }

    public func insert(_ request: InsertRequest) throws(InsertFailure) -> Inserted {
        // Every exit - the text landing, a refusal thrown, a take-back - moves the signal, so a
        // test awaits the insert resolving. The hold below moves it separately, before it blocks.
        defer { moved() }
        state.withLock { $0.requests.append(request) }
        if let gate = state.withLock({ $0.gate }) {
            state.withLock { $0.holding += 1 }
            moved()
            gate.wait()
            state.withLock { $0.holding -= 1 }
        }
        return try state.withLock { state throws(InsertFailure) in
            // A refusal is answered before anything is committed, as the input method's cursor
            // in front is decided before its commit, for a take-back as for any insert.
            if let refusal = state.refusal {
                // Landing anyway, the commit was made and its answer lost, so what it answered
                // is not told: the failure is.
                if state.landingDespiteFailure, refusal.wordsMayHaveLanded { _ = Self.commit(request, in: &state) }
                throw refusal
            }
            let inserted = try Self.commit(request, in: &state).get()
            if !inserted.text.isEmpty { state.inserted.append(inserted.text) }
            return inserted
        }
    }

    /// One commit, as the input method makes it: words bound to another app are refused, a
    /// dictation replaces the selection, and the text a take-back replaces is found before the
    /// caret by the input method's own rule, over the document read as a client with its selection
    /// at the end. Either is replaced by the request's text as the field lands it, then the text a
    /// take-back restores, and the answer says what it replaced. [LAW:one-source-of-truth]
    /// `CommitContract` holds this to the input method's own commit.
    private static func commit(_ request: InsertRequest, in state: inout State) -> Result<Inserted, InsertFailure> {
        guard request.destination.admits(state.into) else { return .failure(.refused(.dictationIsInAnotherApp)) }
        let field = Array(state.field.utf16)
        let selection = NSRange(location: field.count - state.selected, length: state.selected)
        let (found, restoring): (Result<NSRange, Replacement.Unfound>, String) = switch request.takeBack {
        case nil: (.success(selection), "")
        case let takeBack?:
            (Replacement.range(of: takeBack.replacing, caret: selection, before: String(decoding: field[..<selection.location], as: UTF16.self)),
             takeBack.restoring)
        }
        guard case .success(let range) = found else { return .failure(.refused(.wordsCannotBeTakenBack)) }
        let landed = state.landing(request.text) + restoring
        let replaced = String(decoding: field[range.location..<NSMaxRange(range)], as: UTF16.self)
        state.field = String(decoding: field[..<range.location], as: UTF16.self) + landed + String(decoding: field[NSMaxRange(range)...], as: UTF16.self)
        state.selected = 0
        return .success(Inserted(text: landed, into: state.into, replaced: replaced))
    }
}
