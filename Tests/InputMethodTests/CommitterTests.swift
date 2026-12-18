import Foundation
@testable import InputMethod
import InputMethodFakes
import Insertion
import os
import TestProbes
import Testing

/// Committing on the main actor, and how long an answer waits for it.
///
/// [LAW:behavior-not-structure] Held through the real `Client` over the fake field
/// (`FakeTextInputClient`), so what an answer claims is held against what the field holds. The
/// port giving up is played by waiting on the turn at the moment under test - before the main
/// actor reaches it, while it decides, while the app takes the words - so no case has to hold
/// the main thread to make an app look hung.
@Suite struct CommitterTests {
    private static let request = InsertRequest("🫠 hello", into: .cursorInFront)

    private static let seenLine = "with com.example.editor in front and the cursor in com.example.editor"

    /// The words go in, and the answer counts them as a person would: an emoji is one
    /// character to whoever dictated it.
    @MainActor
    @Test func wordsCommittedInTimeAreAnsweredInsertedWithTheirCount() throws {
        let field = FakeTextInputClient()
        let cursor = try field.cursor()
        let turn = Turn<InsertRequest>()

        let did = Committer.place(Self.request, turn: turn, inFront: { InFront.seen(.success(cursor)) })

        #expect(field.text == "🫠 hello")
        #expect(turn.wait(.zero) == .answered(.inserted(characters: 7, into: cursor.application, landed: "🫠 hello", replaced: ""), seen: Self.seenLine))
        let fitted = Commit.Fitted(replaced: "", before: .field, rules: [])
        guard case .committed(7, cursor.application, .fitted(fitted), _, _, _, late: false) = did else { Issue.record("\(did)"); return }
    }

    private static let atTheSelection = NSRange(location: NSNotFound, length: 0)

    /// At a caret the field can be read around, the words go in fitted to it, at the selection,
    /// and the answer and the turn say what fitting did.
    @MainActor
    @Test func wordsAtAReadableCaretAreFittedToTheTextAroundIt() throws {
        let field = FakeTextInputClient(holding: "Dear Sam.")
        let cursor = try field.cursor()
        let turn = Turn<InsertRequest>()

        let did = Committer.place(InsertRequest(" hello there.", into: .cursorInFront), turn: turn, inFront: { InFront.seen(.success(cursor)) })

        #expect(field.calls.last == .insertText(" Hello there.", replacementRange: Self.atTheSelection))
        #expect(field.text == "Dear Sam. Hello there.")
        #expect(turn.wait(.zero) == .answered(.inserted(characters: 13, into: cursor.application, landed: " Hello there.", replaced: ""), seen: Self.seenLine))
        let fitted = Commit.Fitted(replaced: "", before: .field, rules: [.trimmed, .capitalized, .spacedBefore])
        guard case .committed(13, cursor.application, .fitted(fitted), _, _, _, late: false) = did else {
            Issue.record("\(did)"); return
        }
    }

    /// Selected text is replaced by the words, fitted to the text either side of the selection, by
    /// the client's own rule at the selection; the answer says what was replaced.
    @MainActor
    @Test func aSelectionIsReplacedByTheWordsFittedToItsNeighbours() throws {
        let field = FakeTextInputClient(holding: "Call me tomorrow, please")
        field.select(NSRange(location: 8, length: 8))
        let cursor = try field.cursor()
        let turn = Turn<InsertRequest>()

        let did = Committer.place(InsertRequest(" today.", into: .cursorInFront), turn: turn, inFront: { InFront.seen(.success(cursor)) })

        #expect(field.calls.last == .insertText("today", replacementRange: Self.atTheSelection))
        #expect(field.text == "Call me today, please")
        #expect(turn.wait(.zero) == .answered(.inserted(characters: 5, into: cursor.application, landed: "today", replaced: "tomorrow"), seen: Self.seenLine))
        let fitted = Commit.Fitted(replaced: "tomorrow", before: .field, rules: [.trimmed, .periodDropped])
        guard case .committed(5, cursor.application, .fitted(fitted), _, _, _, late: false) = did else {
            Issue.record("\(did)"); return
        }
    }

    /// What a dictation's answer says it replaced, sent back with a take-back of its words, leaves
    /// the field as it was before the dictation, in every client that reads back the words it took:
    /// a terminal reads blanks there until they are echoed, so its take-back is refused until then.
    @MainActor
    @Test(arguments: readToTheField.filter { $0.inserted == .readBack })
    func aTakeBackRestoringWhatTheAnswerSaidItReplacedLeavesTheFieldAsItWas(_ profile: ClientProfile) throws {
        let field = FakeTextInputClient(profile, holding: "Call me tomorrow, please")
        field.select(NSRange(location: 8, length: 8))
        let cursor = try field.cursor()
        let dictation = Turn<InsertRequest>()
        _ = Committer.place(InsertRequest(" today.", into: .cursorInFront), turn: dictation, inFront: { InFront.seen(.success(cursor)) })
        guard case .answered(.inserted(_, _, let landed?, let replaced?, _), _) = dictation.wait(.zero) else { Issue.record("not inserted"); return }

        let takeBack = Turn<InsertRequest>()
        _ = Committer.place(InsertRequest("", into: .app(cursor.application), takeBack: .init(replacing: landed, restoring: replaced)!), turn: takeBack,
                            inFront: { InFront.seen(.success(cursor)) })

        #expect(field.text == "Call me tomorrow, please")
        #expect(takeBack.wait(.zero) == .answered(.inserted(characters: 8, into: cursor.application, landed: "tomorrow", replaced: "today"), seen: Self.seenLine))
    }

    /// A client that cannot be read takes the words as they were heard, at the selection, and
    /// nothing says what was replaced; the turn says why they were not fitted.
    @MainActor
    @Test func aClientThatCannotBeReadTakesTheWordsUnfitted() throws {
        let field = FakeTextInputClient(.documentAccessWithoutSelection, holding: "say")
        let cursor = try field.cursor()
        let turn = Turn<InsertRequest>()

        let did = Committer.place(InsertRequest(" hello.", into: .cursorInFront), turn: turn, inFront: { InFront.seen(.success(cursor)) })

        #expect(field.calls.last == .insertText(" hello.", replacementRange: Self.atTheSelection))
        #expect(field.text == "say hello.")
        #expect(turn.wait(.zero) == .answered(.inserted(characters: 7, into: cursor.application, landed: " hello.", replaced: nil), seen: Self.seenLine))
        guard case .committed(7, cursor.application, .unfitted(.selectionNotFound), _, _, _, late: false) = did else {
            Issue.record("\(did)"); return
        }
    }

    /// Words a take-back leaves in place of the press's are fitted to the text around the words
    /// they replace, and go in at those words' range.
    @MainActor
    @Test func whatATakeBackLeavesIsFittedWhereTheWordsWere() throws {
        let field = FakeTextInputClient(holding: "Done. Earlier words and mine")
        let cursor = try field.cursor()
        let turn = Turn<InsertRequest>()

        let did = Committer.place(InsertRequest(" earlier words", into: .app(cursor.application), takeBack: .init(replacing: " Earlier words and mine")!), turn: turn,
                                  inFront: { InFront.seen(.success(cursor)) })

        #expect(field.calls.last == .insertText(" Earlier words", replacementRange: NSRange(location: 5, length: 23)))
        #expect(field.text == "Done. Earlier words")
        let fitted = Commit.Fitted(replaced: " Earlier words and mine", before: .field, rules: [.trimmed, .capitalized, .spacedBefore])
        guard case .committed(14, cursor.application, .fitted(fitted), _, _, _, late: false) = did else {
            Issue.record("\(did)"); return
        }
    }

    /// Each of `requests` placed through `cursor` in turn, as a press's commits, or successive
    /// presses', reach it.
    @MainActor
    private static func place(_ requests: [InsertRequest], into cursor: Client) -> [InsertRequest.Did] {
        requests.map { Committer.place($0, turn: Turn(), inFront: { InFront.seen(.success(cursor)) }) }
    }

    /// Where the text before a commit's words was taken from, or nil for anything but a commit
    /// into a field that was read.
    private static func before(_ did: InsertRequest.Did) -> Commit.Before? {
        guard case .committed(_, _, .fitted(let fitted), _, _, _, _) = did else { return nil }
        return fitted.before
    }

    private static let readToTheField = ClientProfile.all.filter { $0.access == .toTheField }

    /// Words continued from where the input method's last words end are spaced from them, and not
    /// capitalized mid-sentence, whether the field reads them back or, as iTerm2 does, reads
    /// blanks where they went: within one dictation, and in the next one begun there.
    @MainActor
    @Test(arguments: readToTheField, [Destination.app("com.example.editor"), .cursorInFront])
    func wordsContinuedFromTheRunAreSpacedFromItsWords(_ profile: ClientProfile, next: Destination) throws {
        let field = FakeTextInputClient(profile, holding: "Dear Sam.")
        let cursor = try field.cursor()

        let did = Self.place([InsertRequest(" hello", into: .cursorInFront), InsertRequest(" there", into: next)], into: cursor)

        #expect(field.text == "Dear Sam. Hello there")
        #expect(did.first.map(Self.before) == .field)
        guard case .run(NSRange(location: 9, length: 6), _) = did.last.flatMap(Self.before) else { Issue.record("\(did)"); return }
    }

    /// Text the person puts over the input method's last words, to the same length, is what the
    /// next words are fitted after: the caret is where the words left it, and the field decides.
    @MainActor
    @Test func anEditOverTheRunIsWhatTheNextWordsFollow() throws {
        let field = FakeTextInputClient(holding: "Dear Sam.")
        let cursor = try field.cursor()
        _ = Self.place([InsertRequest(" hello.", into: .cursorInFront)], into: cursor)
        field.insertText(",", replacementRange: NSRange(location: 15, length: 1))

        let did = Self.place([InsertRequest(" there", into: .app(cursor.application))], into: cursor)

        #expect(field.text == "Dear Sam. Hello, there")
        #expect(did.map(Self.before) == [.fieldOverRun(NSRange(location: 9, length: 7))])
    }

    /// The run's own sentence end starts a sentence, so the words after it are capitalized
    /// wherever the field reads blank.
    @MainActor
    @Test(arguments: readToTheField)
    func aCapitalStillComesAfterTheRunsSentenceEnd(_ profile: ClientProfile) throws {
        let field = FakeTextInputClient(profile, holding: "Dear Sam.")
        let cursor = try field.cursor()

        _ = Self.place([InsertRequest(" hello there.", into: .cursorInFront), InsertRequest(" how are you", into: .app(cursor.application))],
                       into: cursor)

        #expect(field.text == "Dear Sam. Hello there. How are you")
    }

    /// Once the person moves the caret off where the last words left it, the field decides: the
    /// words are fitted to the text at the new caret, here the field's start.
    @MainActor
    @Test func aMovedCaretIsFittedToTheTextAtIt() throws {
        let field = FakeTextInputClient(holding: "Dear Sam.")
        let cursor = try field.cursor()
        _ = Self.place([InsertRequest(" hello", into: .cursorInFront)], into: cursor)
        field.select(NSRange(location: 0, length: 0))

        let did = Self.place([InsertRequest(" my", into: .app(cursor.application))], into: cursor)

        #expect(field.text == "My Dear Sam. Hello")
        #expect(did.map(Self.before) == [.field])
    }

    /// " hello" dictated after "say", then taken back, into a field of `profile`.
    @MainActor
    private static func takingBackWhatWasJustSaid(into profile: ClientProfile) throws -> (field: FakeTextInputClient, did: [InsertRequest.Did]) {
        let field = FakeTextInputClient(profile, holding: "say")
        let cursor = try field.cursor()
        let did = place([InsertRequest(" hello", into: .cursorInFront), InsertRequest("", into: .app(cursor.application), takeBack: .init(replacing: "hello")!)],
                        into: cursor)
        return (field, did)
    }

    /// A take-back is proved against what the field reads, never the input method's last words:
    /// iTerm2, reading blanks where the words went, refuses it and keeps them.
    @MainActor
    @Test func aTakeBackFromAFieldReadingBlanksIsRefused() throws {
        let (field, did) = try Self.takingBackWhatWasJustSaid(into: .iTerm2)
        #expect(field.text == "say hello")
        guard case .refused(.wordsCannotBeTakenBack, _, late: false) = did.last else { Issue.record("\(did)"); return }
    }

    /// A field that reads the words back has them taken out.
    @MainActor
    @Test func aTakeBackFromAFieldReadingTheWordsBackTakesThemOut() throws {
        let (field, did) = try Self.takingBackWhatWasJustSaid(into: .appKit)
        #expect(field.text == "say ")
        #expect(did.map(Self.before) == [.field, .field])
    }

    /// A take-back longer than a read reaches is proved whole, and what it leaves is fitted to the
    /// text before the words, not taken for the field's start.
    @MainActor
    @Test func aTakeBackLongerThanAReadIsProvedWhole() throws {
        let words = String(repeating: " word", count: 300)
        let field = FakeTextInputClient(holding: "Start, the" + words)
        let cursor = try field.cursor()

        _ = Committer.place(InsertRequest("earlier", into: .app(cursor.application), takeBack: .init(replacing: words)!), turn: Turn(),
                            inFront: { InFront.seen(.success(cursor)) })

        #expect(field.text == "Start, the earlier")
    }

    /// The words a request names to replace are taken out of the field, and an insert at a caret
    /// takes nothing out.
    @MainActor
    @Test func theTextAnInsertReplacesIsTakenOutOfTheField() throws {
        let field = FakeTextInputClient(holding: "say ")
        let cursor = try field.cursor()

        _ = Committer.place(Self.request, turn: Turn(), inFront: { InFront.seen(.success(cursor)) })
        #expect(field.text == "say 🫠 hello")
        _ = Committer.place(InsertRequest("", into: .app(cursor.application), takeBack: .init(replacing: "🫠 hello")!), turn: Turn(), inFront: { InFront.seen(.success(cursor)) })
        #expect(field.text == "say ")
    }

    /// Words that are not before the caret are not taken back: the field is unchanged, and the
    /// answer says so as the refusal it is, not as an insert.
    @MainActor
    @Test func aTakeBackOfWordsTheFieldDoesNotHoldIsAnsweredRefused() throws {
        let field = FakeTextInputClient(holding: "say goodbye")
        let cursor = try field.cursor()
        let turn = Turn<InsertRequest>()

        let did = Committer.place(InsertRequest("", into: .app(cursor.application), takeBack: .init(replacing: "hello")!), turn: turn, inFront: { InFront.seen(.success(cursor)) })

        #expect(field.text == "say goodbye")
        #expect(turn.wait(.zero) == .answered(.refused(.wordsCannotBeTakenBack), seen: Self.seenLine))
        guard case .refused(.wordsCannotBeTakenBack, _, late: false) = did else { Issue.record("\(did)"); return }
    }

    @MainActor
    @Test func aRefusalIsAnsweredAndNothingIsCommitted() {
        let turn = Turn<InsertRequest>()

        let did = Committer.place(Self.request, turn: turn, inFront: { InFront.seen(.failure(.noTextFieldHasFocus)) })

        #expect(turn.wait(.zero) == .answered(.refused(.noTextFieldHasFocus), seen: Self.seenLine))
        guard case .refused(.noTextFieldHasFocus, _, late: false) = did else { Issue.record("\(did)"); return }
    }

    /// The port gave up before the main actor reached the insert: it answered busy, so the
    /// main actor makes no call into any app - not even to read the field of one that may be
    /// hung - and commits nothing.
    @MainActor
    @Test func anInsertGivenUpBeforeItIsReachedAsksNoApp() throws {
        let field = FakeTextInputClient()
        let cursor = try field.cursor()
        let turn = Turn<InsertRequest>()
        var decided = 0

        #expect(turn.wait(.zero) == .busy(reached: false))
        let did = Committer.place(Self.request, turn: turn, inFront: {
            decided += 1
            return InFront.seen(.success(cursor))
        })

        #expect(did == .letGo)
        #expect(decided == 0)
        #expect(field.text.isEmpty)
    }

    /// The port gave up while the main actor was asking which cursor is in front: it answered
    /// busy, so the words are not committed once the answer arrives.
    @MainActor
    @Test func anInsertGivenUpWhileDecidingIsNotCommitted() throws {
        let field = FakeTextInputClient()
        let cursor = try field.cursor()
        let turn = Turn<InsertRequest>()
        var answered: Placed.Outcome?

        let did = Committer.place(Self.request, turn: turn, inFront: {
            answered = turn.wait(.zero)
            return InFront.seen(.success(cursor))
        })

        #expect(answered == .busy(reached: true))
        #expect(field.text.isEmpty)
        guard case .letGoAfterDeciding(_, Self.seenLine) = did else { Issue.record("\(did)"); return }
    }

    /// A refusal decided after the port gave up is still said, and said as late.
    @MainActor
    @Test func aRefusalDecidedAfterThePortGaveUpIsLate() {
        let turn = Turn<InsertRequest>()

        let did = Committer.place(Self.request, turn: turn, inFront: {
            _ = turn.wait(.zero)
            return InFront.seen(.failure(.noTextFieldHasFocus))
        })

        guard case .refused(.noTextFieldHasFocus, _, late: true) = did else { Issue.record("\(did)"); return }
    }

    /// The port gave up while the app was taking the words: it answered that the app has not
    /// taken them yet, naming the app, and the commit finishes - once - and says it finished late.
    @MainActor
    @Test func aCommitOutlastingThePortsWaitIsNotYetTakenAndFinishesOnce() throws {
        let field = FakeTextInputClient()
        let cursor = try field.cursor()
        let turn = Turn<InsertRequest>()
        var answered: Placed.Outcome?
        field.duringInsert = { answered = turn.wait(.zero) }

        let did = Committer.place(Self.request, turn: turn, inFront: { InFront.seen(.success(cursor)) })

        #expect(answered == .underway(InsertRequest.NotYetTaken(characters: 7, application: cursor.application), seen: Self.seenLine))
        #expect(answered?.answer == .notYetTaken(characters: 7, into: cursor.application))
        #expect(field.text == "🫠 hello")
        guard case .committed(7, cursor.application, _, _, _, _, late: true) = did else { Issue.record("\(did)"); return }
    }

    /// Through the main queue, as the insert port asks: answered in time, the words land in
    /// the order they were asked for, and each turn's end is said.
    @Test func insertsThroughTheMainActorAreAnsweredAndLandInOrder() async throws {
        let field = FakeTextInputClient()
        let cursor = try await field.cursor()
        let ends = Ends()
        let committer = Committer(bound: .seconds(20), told: ends.tell)

        let answers = await onAThreadOfItsOwn {
            ["one", "two", "three"].map { word in
                committer.insert(InsertRequest(word, into: .cursorInFront)) { InFront.seen(.success(cursor)) }.answer
            }
        }

        #expect(answers == ["One", " two", " three"].map { .inserted(characters: $0.count, into: "com.example.editor", landed: $0, replaced: "") })
        #expect(await field.text == "One two three")
        let said = try ends.said(InsertRequest.self)
        #expect(said.map(\.number) == [1, 2, 3])
        #expect(said.allSatisfy { if case .committed(_, _, _, _, _, _, late: false) = $0.did { true } else { false } })
    }

    /// Through the main queue while something else holds it - another app's stalled commit, or
    /// anything at all: the port answers busy at its bound, and the main actor, reaching the
    /// insert after that, lets it go without asking any app and says how long it waited.
    @Test func anInsertTheMainActorDoesNotReachInTimeIsBusyAndAsksNoApp() async throws {
        let field = FakeTextInputClient()
        let cursor = try await field.cursor()
        let decided = OSAllocatedUnfairLock(initialState: 0)
        let ends = Ends()
        let committer = Committer(bound: .milliseconds(50), told: ends.tell)
        let held = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            held.signal()
            released.wait()
        }

        let placed = await onAThreadOfItsOwn {
            held.wait()
            defer { released.signal() }
            return committer.insert(Self.request) {
                decided.withLock { $0 += 1 }
                return InFront.seen(.success(cursor))
            }
        }
        await MainActor.run {}

        #expect(placed.outcome == .busy(reached: false))
        #expect(placed.answer == .refused(.inputMethodIsBusy))
        let said = try ends.said(InsertRequest.self)
        #expect(said.map(\.did) == [.letGo])
        #expect(said.allSatisfy { $0.waited >= .milliseconds(50) })
        #expect(decided.withLock { $0 } == 0)
        #expect(await field.text.isEmpty)
    }

    /// Through the main queue, as the insert port asks: the text before the selection, as a
    /// dictation there would be fitted after it, said in counts, and nothing in the field changed.
    @Test func aReadAnswersTheTextBeforeTheSelection() async throws {
        let field = FakeTextInputClient(holding: "Dear Sam. Hello")
        await field.select(NSRange(location: 10, length: 5))
        let cursor = try await field.cursor()
        let ends = Ends()
        let committer = Committer(reading: .seconds(20), told: ends.tell)

        let read = await onAThreadOfItsOwn { committer.textBefore { InFront.seen(.success(cursor)) } }
        await MainActor.run {}

        #expect(read.answer == .read("Dear Sam. "))
        #expect(read.description == "read 1 of the text before the cursor: read 10 units, \(Self.seenLine)")
        let said = try ends.said(TextBeforeRequest.self)
        #expect(said.map(\.number) == [1])
        guard case .read(.read("Dear Sam. "), _, late: false) = said.first?.did else { Issue.record("\(said)"); return }
        #expect(await field.text == "Dear Sam. Hello")
    }

    /// A read is refused where an insert would be, by the one decision of what is in front.
    @Test func aReadIsRefusedWhereAnInsertWouldBe() async {
        let committer = Committer(reading: .seconds(20)) { _ in }
        let read = await onAThreadOfItsOwn { committer.textBefore { InFront.seen(.failure(.noTextFieldHasFocus)) } }
        #expect(read.answer == .refused(.noTextFieldHasFocus))
    }

    /// While something else holds the main queue, the port answers busy at the read's bound, and the
    /// main actor, reaching the read after that, asks no app and says it let the read go.
    @Test func aReadTheMainActorDoesNotReachInTimeIsBusyAndAsksNoApp() async throws {
        let decided = OSAllocatedUnfairLock(initialState: 0)
        let ends = Ends()
        let committer = Committer(reading: .milliseconds(50), told: ends.tell)
        let held = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            held.signal()
            released.wait()
        }

        let read = await onAThreadOfItsOwn {
            held.wait()
            defer { released.signal() }
            return committer.textBefore {
                decided.withLock { $0 += 1 }
                return InFront.seen(.failure(.noTextFieldHasFocus))
            }
        }
        await MainActor.run {}

        #expect(read.answer == .refused(.inputMethodIsBusy))
        #expect(read.description == "read 1 of the text before the cursor: refused inputMethodIsBusy, without knowing what is in front, since the main thread did not reach the read in time")
        #expect(try ends.said(TextBeforeRequest.self).map(\.did) == [.letGo])
        #expect(decided.withLock { $0 } == 0)
    }

    // MARK: under every profile, measured and possible

    /// `request` sent to `field` through an assembled process, as an insert arriving on the port
    /// is, with the field's app in front on studious's one display.
    @MainActor
    private static func send(_ request: InsertRequest, to field: FakeTextInputClient) async throws -> InsertionAnswer {
        let assembled = AssembledProcess()
        assembled.frontmost = try field.cursor().application
        assembled.screens = [CGRect(x: 0, y: 0, width: 1600, height: 900)]
        let controller = assembled.controller()
        controller.activate(field)
        let process = assembled.process!
        let answer = await onAThreadOfItsOwn { process.insert(request).answer }
        withExtendedLifetime(controller) {}
        return answer
    }

    /// A dictation, under every profile: a client giving no document access is no cursor, so the
    /// words are refused before any commit and the app holds them; one giving it takes them all,
    /// and says what they replaced only where it says what the field holds.
    @MainActor
    @Test(arguments: ClientProfile.all)
    func aDictationIsAnsweredByWhetherTheClientGivesDocumentAccess(_ profile: ClientProfile) async throws {
        let field = FakeTextInputClient(in: "com.apple.Safari", profile, holding: "say")

        let answer = try await Self.send(InsertRequest(" hello", into: .cursorInFront), to: field)

        switch profile.access {
        case .none:
            #expect(answer == .refused(.noTextFieldHasFocus))
            #expect(field.text == "say")
        case .withoutSelection, .selectionOnly:
            #expect(answer == .inserted(characters: 6, into: "com.apple.Safari", landed: " hello", replaced: nil))
            #expect(field.text == "say hello")
        case .toTheField:
            #expect(answer == .inserted(characters: 6, into: "com.apple.Safari", landed: " hello", replaced: ""))
            #expect(field.text == "say hello")
        }
    }

    /// Words dictated past a field's `maxlength`, under each stated answer of what the field keeps.
    /// A client giving document access is answered inserted with all of them, whatever the field
    /// kept: under a profile keeping less, the rest never reached the field and nothing holds them.
    @MainActor
    @Test(arguments: ContractCase.possible.filter { $0.maxLength != nil && $0.profile.access != .none })
    func anOverflowingDictationIsAnsweredInsertedWhateverTheFieldKept(_ statement: ContractCase) async throws {
        guard case let .insert(words, _)? = statement.acts.first else { Issue.record("\(statement) dictates nothing"); return }
        let field = statement.fake()

        let answer = try await Self.send(InsertRequest(words, into: .cursorInFront), to: field)

        guard case let .inserted(characters, into, landed?, _, _) = answer else { Issue.record("\(answer)"); return }
        #expect(characters == words.count)
        #expect(landed.count == words.count)
        #expect(into == field.application)
        // What the field kept of the words as they landed, handed to it directly.
        let direct = statement.fake()
        direct.insertText(landed, replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(field.text == direct.text)
    }

    /// Taking back the words a dictation put before the caret: only a client that says what text
    /// is there has them taken out. One with no selection, or a selection and no text, is refused, the field left
    /// as it was, and one giving no document access is no cursor at all.
    @MainActor
    @Test(arguments: ClientProfile.all)
    func aTakeBackIsAnsweredByWhetherTheClientSaysWhatPrecedesTheCaret(_ profile: ClientProfile) async throws {
        let field = FakeTextInputClient(in: "com.apple.Safari", profile, holding: "say hello")

        let answer = try await Self.send(InsertRequest("", into: .app("com.apple.Safari"), takeBack: .init(replacing: "hello")!), to: field)

        switch profile.access {
        case .none:
            #expect(answer == .refused(.noTextFieldHasFocus))
            #expect(field.text == "say hello")
        case .withoutSelection, .selectionOnly:
            #expect(answer == .refused(.wordsCannotBeTakenBack))
            #expect(field.text == "say hello")
        case .toTheField:
            #expect(answer == .inserted(characters: 0, into: "com.apple.Safari", landed: "", replaced: "hello"))
            #expect(field.text == "say ")
        }
    }

    /// The port's line for each way its wait can end, numbered as the main actor's line is.
    @Test func thePortsLineSaysWhatItKnewWhenItAnswered() {
        func line(_ outcome: Placed.Outcome) -> String { Placed(number: 4, request: Self.request, outcome: outcome).description }
        let head = "insert 4 of 7 characters into the cursor in front: "

        let inserted = InsertionAnswer.inserted(characters: 7, into: "com.apple.TextEdit", landed: "🫠 Hello", replaced: "")
        let notYet = InsertionAnswer.notYetTaken(characters: 7, into: "com.apple.TextEdit")
        let busy = InsertionAnswer.refused(.inputMethodIsBusy)

        #expect(line(.answered(inserted, seen: Self.seenLine)) == head + "\(inserted), " + Self.seenLine)
        #expect(line(.underway(InsertRequest.NotYetTaken(characters: 7, application: "com.apple.TextEdit"), seen: Self.seenLine))
            == head + "\(notYet), " + Self.seenLine + ", still committing when time ran out")
        #expect(line(.busy(reached: false))
            == head + "\(busy), without knowing what is in front, since the main thread did not reach the insert in time")
        #expect(line(.busy(reached: true))
            == head + "\(busy), without knowing what is in front, since the main thread was still deciding what is in front when time ran out")
        #expect(Placed(number: 4, request: Self.request, outcome: .busy(reached: true)).answer == .refused(.inputMethodIsBusy))
    }

    /// The main actor's line for each thing a turn can do there, with how long it waited for
    /// it and how long it held it.
    @Test func theMainActorsLineSaysWhatTheTurnDidAndForHowLong() {
        func line(_ did: InsertRequest.Did) -> String { Ended<InsertRequest>(number: 4, waited: .microseconds(800), did: did).description }
        let main = "insert 4 on the main thread, reached after 0.8 ms: "

        #expect(line(.letGo) == main + "let go before any call into an app, since the port had already answered that the input method is busy")
        #expect(line(.letGoAfterDeciding(deciding: .milliseconds(2900), seen: Self.seenLine))
            == main + "let go after 2900.0 ms deciding \(Self.seenLine), since the port had already answered that the input method is busy; nothing was committed")
        #expect(line(.refused(.noTextFieldHasFocus, deciding: .microseconds(1500), late: false)) == main + "refused noClientHasFocus after 1.5 ms deciding")
        #expect(line(.refused(.noTextFieldHasFocus, deciding: .microseconds(1500), late: true))
            == main + "refused noClientHasFocus after 1.5 ms deciding, after the port had answered that the input method is busy")
        let fitted = Commit.Fitted(replaced: "hello", before: .run(NSRange(location: 0, length: 3), blanks: 3), rules: [.capitalized, .spacedBefore])
        #expect(line(.committed(characters: 7, into: "com.apple.TextEdit", placement: .fitted(fitted), marked: nil,
                                deciding: .milliseconds(2), committing: .milliseconds(12), late: false))
            == main + "2.0 ms deciding, then 12.0 ms committing 7 characters into com.apple.TextEdit in place of 5 characters, fitted: capitalized, space before; the text before it from the input method's run, its 3 units at {0, 3}, 3 of them read blank")
        #expect(line(.committed(characters: 7, into: "com.apple.TextEdit", placement: .unfitted(.noDocumentAccess), marked: nil,
                                deciding: .milliseconds(2), committing: .milliseconds(2950), late: true))
            == main + "2.0 ms deciding, then 2950.0 ms committing 7 characters into com.apple.TextEdit, unfitted, because it gives no document access, finishing after the port had answered that they were not yet taken")
    }

    /// A read's main-actor line: its answer in counts, and whether the port had stopped waiting.
    @Test func theMainActorsLineForAReadSaysWhatItReadAndForHowLong() {
        func line(_ did: TextBeforeRequest.Did) -> String { Ended<TextBeforeRequest>(number: 5, waited: .microseconds(800), did: did).description }
        let main = "read 5 on the main thread, reached after 0.8 ms: "

        #expect(line(.read(.read("Dear Sam. "), deciding: .microseconds(1500), late: false)) == main + "read 10 units after 1.5 ms deciding")
        #expect(line(.read(.refused(.noTextFieldHasFocus), deciding: .microseconds(1500), late: true))
            == main + "refused noClientHasFocus after 1.5 ms deciding, after the port had answered that the input method is busy")
        #expect(line(.letGo) == main + "let go before any call into an app, since the port had already answered that the input method is busy")
    }

    /// The answer naming a hung app has to reach the app before the app stops listening, which
    /// it does after one of its four phases; and it has to come before IMK's own wait on a hung
    /// app runs out, 3 s on the main thread (measured on low-input-method-s71.c7d), since past
    /// that `insertText` returns as if the words were taken.
    @Test func theWaitEndsBeforeTheAppsPhaseAndBeforeIMKGivesUp() {
        #expect(Committer.standardBound < InputMethodInserter.standardTimeout / 4)
        #expect(Committer.standardBound < .seconds(3))
    }

    /// A busy input method's answer to a read has to reach the app before the app stops listening,
    /// which it does after the receive half of its read.
    @Test func theReadsWaitEndsBeforeTheAppStopsListening() {
        #expect(Committer.standardReadBound < InputMethodInserter.standardReadTimeout / 2)
    }
}

/// The main actor's lines a committer tells, read back as the ends of one kind of request.
private final class Ends: Sendable {
    private let told = OSAllocatedUnfairLock(initialState: [any CustomStringConvertible & Sendable]())

    var tell: @Sendable (any CustomStringConvertible & Sendable) -> Void {
        { [told] ended in told.withLock { $0.append(ended) } }
    }

    /// Every line told, each the end of a `Request`: a line of another kind fails the case.
    func said<Request: PortRequest>(_: Request.Type) throws -> [Ended<Request>] {
        try told.withLock { $0 }.map { line in try #require(line as? Ended<Request>) }
    }
}
