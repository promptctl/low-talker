import Foundation
import GrammaticalNumber
import Insertion
import os

/// Where an insert's words are committed, and how long its answer waits for them.
///
/// On the main actor, in the same turn that chose the cursor (IMK rule 4): the field is read
/// and `insertText` is made there, synchronously, and nowhere else. The insert port's queue
/// reaches it through one hop and waits at most `bound`, because the call into the app is
/// macOS's and not this process's to trust. Measured on studious (low-imk-rules-w3g.3ky), an
/// `insertText` into an app stalled while taking it holds the main actor 3.0 s and then returns
/// as if nothing were wrong; the words land when the app wakes. Keys typed into another app
/// meanwhile arrived as fast as when nothing was stalled (median 3.4 ms), because this source
/// asked for no keys. It asks for key-downs now, to hear Return, and IMK hands each to this
/// process on the same main thread, so they wait behind the stall as the words do: the premise
/// that a stalled app costs only its own insert is retired, and the live measurement of what a
/// stall costs the keyboard is low-dictation-keys-652.ogg's. A commit still running
/// when `bound` passes is answered `notYetTaken`, and the bound sits beneath both that 3 s and
/// one phase of the app's own wait.
///
/// [LAW:no-ambient-temporal-coupling] The main queue is serial, so words asked for in order
/// land in order. A commit holding the main actor holds every insert behind it, whichever app
/// those are for: past `bound` they are refused as the input method being busy, and a `Turn`
/// makes sure that a refused insert never commits once the main actor does reach it. Words
/// refused are words the app holds, so they are offered again rather than lost; words
/// committed after a refusal would be typed twice.
///
/// **What `inserted` claims, exactly: `insertText` returned on the main actor, into the client
/// of the app in front, which had answered that it gives document access with its caret on a
/// screen or nowhere it reported.** Not that a person saw them: the text input system offers
/// no delivery report, and measured on 2026-09-22 there is nothing to derive one from. iTerm2,
/// where the words land in plain sight, answers `length()` of 0 before and after, so a check
/// for "did the document grow" would refuse the terminal. The client's field is asked about
/// before the commit instead (`FocusedClient`). [LAW:no-silent-failure]
public nonisolated final class Committer: Sendable {
    /// One phase of the app's wait is 1.25 s, and IMK's own wait on a hung app is 3 s;
    /// `CommitterTests` holds this beneath both.
    public static let standardBound = Duration.seconds(1)

    private let bound: Duration
    /// How long a read of the text before the cursor waits for the main actor.
    private let reading: Duration
    /// Where each insert's turn waits for the main actor, which a held Return also runs while
    /// it waits for the words to land.
    private let turns: MainTurns
    /// Where each main-actor turn's end is said, once it has run: an `Ended` of the request's kind.
    private let told: @Sendable (any CustomStringConvertible & Sendable) -> Void
    /// [LAW:no-shared-mutable-globals] Owned here and advanced only by `ask`. Numbers the two
    /// lines each request writes, so the port's answer and the main actor's end can be read
    /// together.
    private let requests = OSAllocatedUnfairLock(initialState: 0)

    public init(bound: Duration = standardBound, reading: Duration = standardReadBound, turns: MainTurns = MainTurns(),
                told: @escaping @Sendable (any CustomStringConvertible & Sendable) -> Void) {
        self.bound = bound
        self.reading = reading
        self.turns = turns
        self.told = told
    }

    /// Answers `request` within `bound`, from what the main actor does with it: `focused` says there
    /// where a composition the request continues stands, `inFront` where any other goes, and the
    /// words are committed there. [LAW:no-silent-failure]
    public func insert(_ request: InsertRequest, focused: FocusedClient, inFront: @escaping @MainActor @Sendable () -> InFront) -> Placed {
        ask(request, within: bound) { turn in Self.place(request, turn: turn, focused: focused, inFront: inFront) }
    }

    /// `request`'s turn on the main actor, run by `run`, whose end is told once it has run; and the
    /// port's answer, once the main actor answers or `bound` passes. Blocks the caller for at most
    /// `bound`, so it belongs on a queue that is not the main one; on the main one it would wait out
    /// its own turn, and it stops there instead. [LAW:one-type-per-behavior] Every kind of request
    /// is asked here.
    private func ask<Request: PortRequest>(_ request: Request, within bound: Duration,
                                           run: @escaping @MainActor @Sendable (Turn<Request>) -> Request.Did) -> Answered<Request> {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let number = requests.withLock { count in
            count += 1
            return count
        }
        let turn = Turn<Request>()
        let asked = ContinuousClock.now
        turns.push { [told] in
            let waited = ContinuousClock.now - asked
            told(Ended<Request>(number: number, waited: waited, did: run(turn)))
        }
        return Answered(number: number, request: request, outcome: turn.wait(bound))
    }

    /// How long a read of the text before the cursor waits for the main actor: beneath the receive
    /// half of the app's read (`InputMethodInserter.standardReadTimeout`), so a held main actor is
    /// answered by name, and short, since a press's first pass waits on the read. The app reads in
    /// its press's turn, once every insert before it is answered, so no read waits behind an insert
    /// on the port's queue.
    public static let standardReadBound = Duration.milliseconds(100)

    /// The text before the cursor `inFront` finds on the main actor, read within `reading`: what a
    /// dictation there would be fitted after, why the field cannot be read, or the refusal an insert
    /// there would get. A main actor that has not read it in time is answered `inputMethodIsBusy`,
    /// and when it reaches the read after that it makes no call into any app.
    public func textBefore(inFront: @escaping @MainActor @Sendable () -> InFront) -> Read {
        ask(TextBeforeRequest(), within: reading) { turn in Self.read(turn: turn, inFront: inFront) }
    }

    /// One read's turn on the main actor: claimed, then the field in front read - or let go at the
    /// claim when the port has already answered, making no call into any app.
    @MainActor
    static func read(turn: Turn<TextBeforeRequest>, inFront: () -> InFront) -> TextBeforeRequest.Did {
        guard turn.claim() else { return .letGo }
        let clock = ContinuousClock()
        let started = clock.now
        let seen = inFront()
        let answer: TextBefore = switch seen.cursor {
        case .success(let cursor): cursor.textBefore()
        case .failure(let refusal): .refused(refusal)
        }
        let deciding = clock.now - started
        return .read(answer, deciding: deciding, late: turn.answer(answer, seen: seen.description))
    }

    /// One insert's turn on the main actor: claimed, decided, committed - or let go at
    /// whichever of those the port's answer reached first.
    ///
    /// Let go at the claim, it makes no call into any app, so an insert the port has given up
    /// on costs a hung app nothing more. Let go after deciding, it commits nothing: the port
    /// has answered that the words were not sent.
    ///
    /// Deciding is choosing the cursor, reading its field and fitting the words to it, so a port
    /// that gives up while the field is read has the words committed nowhere. A request continuing a
    /// composition goes to the client it stands in, and one the app ended is answered with what it
    /// kept, before any refusal of where new words go (`FocusedClient.continuing`).
    @MainActor
    static func place(_ request: InsertRequest, turn: Turn<InsertRequest>, focused: FocusedClient, inFront: () -> InFront) -> InsertRequest.Did {
        guard turn.claim() else { return .letGo }
        let clock = ContinuousClock()
        let started = clock.now
        let seen = inFront()
        let continuing = request.composition.map { focused.continuing($0, for: request.destination, whileInFrontIs: seen.frontmost) } ?? .begins
        let target: Result<Client, Turned> = switch continuing {
        case .begins: seen.cursor.mapError(Turned.refused)
        case .stands(let cursor): .success(cursor)
        case .ended(let ended): .failure(.compositionEnded(ended))
        }
        let decided = target.flatMap { cursor in cursor.decide(request).mapError(Turned.refused).map { (cursor, $0) } }
        let deciding = clock.now - started
        let line = seen.description
        switch decided {
        case .failure(.refused(let refusal)):
            let late = turn.answer(.refused(refusal), seen: line)
            return .refused(refusal, deciding: deciding, late: late)
        case .failure(.compositionEnded(let ended)):
            let late = turn.answer(.compositionEnded(ended), seen: line)
            return .compositionEnded(ended, deciding: deciding, late: late)
        case .success(let (cursor, commit)):
            let characters = commit.text.count
            guard turn.begin(InsertRequest.NotYetTaken(characters: characters, application: cursor.application), seen: line) else {
                return .letGoAfterDeciding(deciding: deciding, seen: line)
            }
            let committed = clock.now
            let marked = focused.commit(commit, into: cursor, for: request.composition)
            let committing = clock.now - committed
            let late = turn.answer(.inserted(characters: characters, into: cursor.application, landed: commit.text,
                                             replaced: commit.replaced(after: marked), marked: marked),
                                   seen: line)
            return .committed(characters: characters, into: cursor.application, placement: commit.placement, marked: marked,
                              deciding: deciding, committing: committing, late: late)
        }
    }

    /// Why a request's words have nowhere to go.
    private enum Turned: Error {
        case refused(Refusal)
        case compositionEnded(CompositionEnded)
    }
}

extension Commit {
    /// The field's own text this commit left replaced, once the client said what it marked: a
    /// marking it did not report back, which alone replaced that text, was put back over it.
    func replaced(after marked: Marked?) -> String? {
        if case .show = marking, case .unshown? = marked { unmarking.replaced } else { placement.replaced }
    }
}

/// One kind of request the insert port hands the main actor. [LAW:one-type-per-behavior] One
/// handshake, `Turn`, and one pair of lines, `Answered` and `Ended`, serve every kind; the kind
/// says what differs: what both lines call it, what the port answers, and what its turn did.
public nonisolated protocol PortRequest: Sendable {
    associatedtype Answer: PortAnswer
    /// What the port answers when its wait runs out while the main actor is changing the field:
    /// `Never` for a request that changes nothing, whose turn can begin no change.
    associatedtype Underway: Equatable & Sendable
    /// What the request's turn did on the main actor.
    associatedtype Did: Equatable & Sendable & CustomStringConvertible
    /// What both of the request's lines call it, before its number.
    static var kind: String { get }
    /// What the port's line says of the request after its number.
    var asked: String { get }
    static func answer(_ underway: Underway) -> Answer
}

/// One request's handshake between the port, which waits a bounded time, and the main actor,
/// which may reach the request after that time is up.
///
/// [LAW:no-ambient-temporal-coupling] The order the two sides reach it in is a state with one
/// owner, not a race: whichever moves first decides, and the other reads what it decided.
/// The main actor claims the turn before any call into an app, and begins it before a change
/// it makes there; the port, its wait over, abandons it. A turn abandoned before it was claimed
/// asks nothing of any app, and one abandoned before it began changes nothing there, so the
/// refusal the port answered stays true.
nonisolated final class Turn<Request: PortRequest>: Sendable {
    /// How the port's wait ends, if it ends now.
    enum Outcome: Equatable, Sendable {
        /// The main actor had not finished deciding in time - had not reached the request at
        /// all, or was still deciding what is in front - so nothing was changed in any app and
        /// nothing will be.
        case busy(reached: Bool)
        /// The main actor was changing the field when the wait ran out.
        case underway(Request.Underway, seen: String)
        /// The main actor answered in time.
        case answered(Request.Answer, seen: String)

        /// What the port answers. [LAW:one-source-of-truth] Read off the outcome, never kept
        /// beside it.
        var answer: Request.Answer {
            switch self {
            case .busy: .refused(.inputMethodIsBusy)
            case let .underway(underway, _): Request.answer(underway)
            case let .answered(answer, _): answer
            }
        }
    }

    /// While open, the state is the port's answer if its wait ended now, so the port's answer
    /// is read off the state and not mapped from it. [LAW:one-source-of-truth]
    private enum State: Sendable {
        case open(Outcome)
        /// The port's wait is over and it has answered.
        case abandoned
    }

    private let state = OSAllocatedUnfairLock(initialState: State.open(.busy(reached: false)))
    private let reached = DispatchSemaphore(value: 0)

    /// The main actor has reached the turn. False once the port has abandoned it, and then
    /// nothing is asked of any app.
    func claim() -> Bool {
        state.withLock { state in
            guard case .open(.busy(reached: false)) = state else { return false }
            state = .open(.busy(reached: true))
            return true
        }
    }

    /// The change is about to be made, answered `underway` if the wait ends while it is. False
    /// once the port has abandoned the turn, and then it is not made.
    func begin(_ underway: Request.Underway, seen: String) -> Bool {
        state.withLock { state in
            guard case .open(.busy(reached: true)) = state else { return false }
            state = .open(.underway(underway, seen: seen))
            return true
        }
    }

    /// The main actor's answer, which is late - true - when the port had already answered.
    func answer(_ answer: Request.Answer, seen: String) -> Bool {
        let late = state.withLock { state in
            if case .abandoned = state { return true }
            state = .open(.answered(answer, seen: seen))
            return false
        }
        reached.signal()
        return late
    }

    /// Waits up to `bound` for the main actor's answer, then abandons the turn, answering
    /// what the state held. Waited on once, by the request that made it.
    func wait(_ bound: Duration) -> Outcome {
        _ = reached.wait(timeout: .now() + bound / .seconds(1))
        let left = state.withLock { state in
            defer { state = .abandoned }
            return state
        }
        guard case .open(let outcome) = left else { preconditionFailure("a turn is waited on once, by the request that made it") }
        return outcome
    }
}

/// What the port answered one request, and what it knew when it did: the line the insert port
/// logs for every request. [LAW:nothing-unseen]
public nonisolated struct Answered<Request: PortRequest>: Sendable, CustomStringConvertible {
    typealias Outcome = Turn<Request>.Outcome

    let number: Int
    let request: Request
    let outcome: Outcome

    public var answer: Request.Answer { outcome.answer }

    /// A main actor that did not decide is said as not knowing, never as nothing in front.
    /// [LAW:no-silent-failure]
    public var description: String {
        let context = switch outcome {
        case .busy(reached: false): "without knowing what is in front, since the main thread did not reach the \(Request.kind) in time"
        case .busy(reached: true): "without knowing what is in front, since the main thread was still deciding what is in front when time ran out"
        case let .underway(_, seen): "\(seen), still committing when time ran out"
        case let .answered(_, seen): seen
        }
        return "\(Request.kind) \(number) \(request.asked): \(answer), \(context)"
    }
}

public typealias Placed = Answered<InsertRequest>
public typealias Read = Answered<TextBeforeRequest>

/// What one request's turn did on the main actor and how long it waited for it: the line said
/// once the turn has run, which is the only account of a commit that outlasted the port's answer,
/// and of a read the port had stopped waiting for. [LAW:nothing-unseen]
public nonisolated struct Ended<Request: PortRequest>: Sendable, CustomStringConvertible {
    let number: Int
    /// From the port's ask to the main actor reaching the turn: time spent behind whatever
    /// held the main actor, another insert's commit included.
    let waited: Duration
    let did: Request.Did

    public var description: String {
        "\(Request.kind) \(number) on the main thread, reached after \(milliseconds(waited)): \(did)"
    }
}

nonisolated extension InsertRequest: PortRequest {
    public static let kind = "insert"

    public var asked: String {
        "of \(counted(text.count + (takeBack?.restoring.count ?? 0), "character", "characters")) into \(destination)"
            + (composition.map { ", then \(counted(marking.count, "character", "characters")) marked, in \($0)" } ?? "")
    }

    /// The words, handed to the client, that it had not taken when the port's wait ran out.
    public struct NotYetTaken: Equatable, Sendable {
        let characters: Int
        let application: String
    }

    public static func answer(_ underway: NotYetTaken) -> InsertionAnswer {
        .notYetTaken(characters: underway.characters, into: underway.application)
    }

    /// What an insert's turn did on the main actor, and how long it held it.
    public enum Did: Equatable, Sendable, CustomStringConvertible {
        /// Reached after the port answered: no call was made into any app.
        case letGo
        /// The port answered while the cursor was being decided, so nothing was committed.
        case letGoAfterDeciding(deciding: Duration, seen: String)
        case refused(Refusal, deciding: Duration, late: Bool)
        /// The request continues a composition the app ended, and commits nothing.
        case compositionEnded(CompositionEnded, deciding: Duration, late: Bool)
        /// `placement` says how the words went in: the characters they took the place of, how they
        /// were fitted and where the text before them came from, or why the field could not be read.
        /// `marked` says what of the request's composition the client reports marked after them.
        case committed(characters: Int, into: String, placement: Commit.Placement, marked: Marked?, deciding: Duration, committing: Duration, late: Bool)

        public var description: String {
            switch self {
            case .letGo:
                letGoBeforeAnyCall
            case let .letGoAfterDeciding(deciding, seen):
                "let go after \(milliseconds(deciding)) deciding \(seen), since the port had already answered that the input method is busy; nothing was committed"
            case let .refused(refusal, deciding, late):
                "refused \(refusal.rawValue) after \(milliseconds(deciding)) deciding" + (late ? afterBusy : "")
            case let .compositionEnded(ended, deciding, late):
                "committed nothing after \(milliseconds(deciding)) deciding: the composition was ended by \(ended.into), \(ended.kept)" + (late ? afterBusy : "")
            case let .committed(characters, application, placement, marked, deciding, committing, late):
                "\(milliseconds(deciding)) deciding, then \(milliseconds(committing)) committing \(counted(characters, "character", "characters")) into \(application)"
                    + (placement.replaced.map { " in place of \(counted($0.count, "character", "characters"))" } ?? "") + ", \(placement)"
                    + (marked.map { ", \($0)" } ?? "")
                    + (late ? ", finishing after the port had answered that they were not yet taken" : "")
            }
        }
    }
}

/// The app's asking for the text before the cursor, which carries nothing beside the asking.
public nonisolated struct TextBeforeRequest: PortRequest {
    public static let kind = "read"

    public var asked: String { "of the text before the cursor" }

    /// A read changes nothing in the field, so its turn begins no change.
    public static func answer(_ underway: Never) -> TextBefore {
        switch underway {}
    }

    /// What a read's turn did on the main actor.
    public enum Did: Equatable, Sendable, CustomStringConvertible {
        /// Reached after the port answered: no call was made into any app.
        case letGo
        /// The read's answer, the time spent deciding what is in front and reading its field included.
        case read(TextBefore, deciding: Duration, late: Bool)

        public var description: String {
            switch self {
            case .letGo: letGoBeforeAnyCall
            case let .read(answer, deciding, late): "\(answer) after \(milliseconds(deciding)) deciding" + (late ? afterBusy : "")
            }
        }
    }
}

private nonisolated let letGoBeforeAnyCall = "let go before any call into an app, since the port had already answered that the input method is busy"
private nonisolated let afterBusy = ", after the port had answered that the input method is busy"

/// Spelled the same in every locale, so a line reads the same on every Mac.
private nonisolated func milliseconds(_ duration: Duration) -> String {
    String(format: "%.1f ms", Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15)
}
