import Dictation
import Insertion
import InsertionFakes
import LowTalkerCore
import LowTalkerCoreFakes
import Synchronization
import Testing
import TestProbes

/// A press is heard following the text its words will land after, and its record says how much of
/// that text the engine was told, never the text.
@MainActor
@Suite struct FollowingTests {
    /// The text before the cursor reaches the engine, and the record counts it.
    @Test func aPressFollowsTheTextBeforeTheCursor() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "please move it") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.typing("Thanks for the notes, and ")
        rig.hold()
        let report = await rig.pressReport()
        _ = try report.outcome.get()
        #expect(engine.followed == ["Thanks for the notes, and "])
        #expect(report.opened?.following?.before == .read(field: 26, held: 0, followed: 26))
        #expect(report.record.contains("followed 26 of the 26 characters before its words, its engine there "))
        #expect(!report.record.contains("Thanks"))
    }

    /// The text before a selection is what the press follows, since its words replace the selection.
    @Test func aPressOverASelectionFollowsTheTextBeforeIt() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "Thursday") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.typing("Move it to Friday")
        rig.inputMethod.selecting(6)
        rig.hold()
        _ = try await rig.session()
        #expect(engine.followed == ["Move it to "])
    }

    /// A field the input method cannot read is heard as today, following nothing, and the record
    /// says why.
    @Test func aPressWhoseFieldCannotBeReadFollowsNothingAndSaysWhy() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "hello") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.typing("Dear Sam.")
        rig.inputMethod.noTextBefore(.unreadable("it gives no document access"))
        rig.hold()
        let report = await rig.pressReport()
        _ = try report.outcome.get()
        #expect(engine.followed == [""])
        #expect(report.record.contains("followed nothing before its words, because the field cannot be read: it gives no document access, its engine there "))
    }

    /// A field the input method refuses an insert into, it refuses to read, so the press follows
    /// nothing and the record says why.
    @Test func aPressWhoseFieldIsRefusedFollowsNothingAndSaysWhy() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "hello") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.typing("Dear Sam.")
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        let report = await rig.pressReport()
        #expect(engine.followed == [""])
        #expect(report.opened?.following?.before == .unread(.refused(.noTextFieldHasFocus)))
        #expect(report.record.contains("followed nothing before its words, because the input method refused: \(Refusal.noTextFieldHasFocus.reason)"))
    }

    /// An engine that takes none of the text, as Parakeet takes no prompt, is still told it, and the
    /// record says it followed none of it.
    @Test func anEngineThatTakesNoPromptFollowsNoneOfIt() async throws {
        let engine = FakeTranscriber(following: { _ in 0 }) { _ in Transcript(typed: "hello") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.typing("Dear Sam.")
        rig.hold()
        let report = await rig.pressReport()
        #expect(report.opened?.following?.before == .read(field: 9, held: 0, followed: 0))
    }

    /// What the engine is told is in the record however the decode ends.
    @Test func aPressWhoseDecodeFailsSaysWhatTheEngineWasTold() async throws {
        let engine = FakeTranscriber { _ throws(TranscriptionFailure) in throw .unreadable(.whisperKit(.speechWithoutWords(text: " hello"))) }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.typing("Dear Sam.")
        rig.hold()
        let report = await rig.pressReport()
        guard case .failed = report.outcome else { Issue.record("\(report.outcome)"); return }
        #expect(report.opened?.following?.before == .read(field: 9, held: 0, followed: 9))
    }

    /// A field read before the engine refused the vocabulary is still in the record, which says the
    /// engine was told none of it, apart from a press whose field was never read.
    @Test func aPressWhoseVocabularyIsRefusedSaysWhatItReadAndThatNoneWasTold() async throws {
        let engine = FakeTranscriber(refusing: { _ throws(VocabularyError) in throw .tooLong(tokens: 2, limit: 1) }) { _ in Transcript(typed: "hello") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.typing("Dear Sam.")
        rig.hold()
        let report = await rig.pressReport()
        guard case .failed = report.outcome else { Issue.record("\(report.outcome)"); return }
        #expect(report.opened?.following?.before == .read(field: 9, held: 0, followed: nil))
        #expect(report.record.contains("followed none of the 9 characters before its words, as the engine was not told them, its engine there "))
    }

    /// Words held for want of a cursor go in ahead of the next press's own, so that press follows
    /// them too, and its record counts them apart from the field's.
    @Test func aPressFollowsTheHeldWordsItsFirstInsertCarries() async throws {
        let engine = FakeTranscriber { clip in Transcript(typed: clip.samples.first == 1 ? "hello there" : " and more") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold(speaking: [1, 2, 3])
        _ = await rig.report()
        rig.inputMethod.refusing(nil)
        rig.inputMethod.typing("Dear Sam. ")
        rig.hold(speaking: [4, 5, 6])
        let report = await rig.pressReport()
        _ = try report.outcome.get()
        #expect(engine.followed.last == "Dear Sam. hello there")
        #expect(report.record.contains("followed 21 of the 21 characters before its words, 11 of them held, its engine there "))
        #expect(rig.inputMethod.field == "Dear Sam. hello there and more")
    }

    /// A press made while the one before it is still placing its last words reads the field only
    /// once they are placed, and follows them: the read waits for the press's turn on the loop's
    /// queue. The fake answers a read at once, so a decode that read before its turn would have
    /// read by the time the test next runs.
    @Test func aPressReadsTheFieldAfterThePressBeforeItsWords() async throws {
        let engine = FakeTranscriber { clip in Transcript(typed: clip.samples.first == 1 ? "hello there" : "and more") }
        let asked = Mutex(0)
        let asking = Changes()
        let rig = try await Rig(transcriber: {
            asked.withLock { $0 += 1 }
            asking.note()
            return engine
        }, turns: engine.turns)
        rig.inputMethod.typing("Dear Sam. ")
        rig.inputMethod.hold()
        rig.hold(speaking: [1, 2, 3])
        await rig.until { rig.inputMethod.holding == 1 }
        rig.hold(speaking: [4, 5, 6])
        await asking.settled { asked.withLock { $0 } == 2 }
        #expect(rig.inputMethod.reads == 1)
        rig.inputMethod.letGo()
        _ = try await rig.session()
        _ = try await rig.session()
        #expect(engine.followed == ["Dear Sam. ", "Dear Sam. hello there"])
    }
}
