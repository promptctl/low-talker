import Dictation
import DictationFakes
import Foundation
import Grants
import GrantsFakes
import Insertion
import InsertionFakes
import LowTalkerCore
import LowTalkerCoreFakes
import Synchronization
import Testing
import TestProbes
import Uptime

private struct NoEngine: Error {}
private struct BadBuffer: Error {}

/// The loop with a fake behind every seam: the microphone is fed by hand, the engine
/// answers as scripted, the input method keeps what it inserted, and every session's report is
/// awaited off a stream rather than polled for.
@MainActor
final class Rig {
    static let textEdit = BundleID(rawValue: "com.apple.TextEdit")
    static let dictation = Mode.dictation

    let hardware = FakeHardware()
    let capture: AudioCapture
    /// Where the fake microphone's clock starts; any moment would do, since a timeline
    /// is measured in differences.
    static let origin = HostTime(uptime: .zero)
    /// The host clock the fake microphone stamps its buffers with, and the clock the loop times
    /// every figure on. It starts where the capture's timeline does and advances by the audio
    /// the test feeds and the waits it makes, so a test can name the moment a key went down in
    /// the middle of speech already spoken, and state each figure of a press exactly.
    let clock = ManualHostClock(startingAt: Rig.origin)
    var now: HostTime { clock.now }
    let inputMethod = FakeInputMethod()
    let turns: EngineTurns
    let dictation: Dictation
    /// Moved whenever any effect a test waits on lands - an insert, audio heard, the hold
    /// changing, an activity shown, a report. A test awaits `until` rather than polling a clock.
    /// [LAW:no-ambient-temporal-coupling]
    let changes = Changes()
    private let reports: AsyncStream<Dictation.Report>
    /// Raised by the first outcome to be reported. The stream says what the next report
    /// is, this says whether one has come at all - the difference a `finish` that
    /// returned before its session was reported would show.
    let reported = Flag()
    /// Every activity the loop has shown, in order.
    let shown = Shown()
    /// The words no cursor took, which outlive the loop as they do in the app.
    let hold: Hold
    /// Where they are kept, which outlives the app.
    let store: FakeHeldStore
    /// The loop's one turn, shared with `recovery` as the app shares it.
    let sessions = SerialQueue()
    /// Where speech no engine heard is kept, which outlives the app.
    let unheard: FakeUnheardStore
    /// The consumer of that speech, for the life of the app as the hold is.
    let recovery: Recovery

    init(
        engine: @escaping @MainActor () throws(EngineUnavailable) -> Dictation.Engine,
        retaining: TimeInterval = AudioCapture.defaultRetention,
        atRest: MicrophoneAtRest = .shut,
        keeping store: FakeHeldStore = FakeHeldStore(),
        keepingSpeech unheard: FakeUnheardStore = FakeUnheardStore(),
        turns: EngineTurns = EngineTurns()
    ) async throws {
        self.turns = turns
        capture = AudioCapture(retaining: retaining, hardware: hardware, startingAt: Self.origin, reporting: { _ in })
        // Shut between presses unless a test says otherwise, which is the loop the app
        // runs when no config file asks for the microphone to be held.
        try await capture.start(try MicrophonePermission(authority: FakeMicrophoneAuthority()).current.grant(), atRest: atRest)
        let (stream, feed) = AsyncStream.makeStream(of: Dictation.Report.self)
        reports = stream
        let reported = reported
        let shown = shown
        let changes = changes
        inputMethod.noting(changes)
        self.store = store
        hold = Hold(
            store: store,
            failedToKeep: { shown.unkept.append($0); changes.note() },
            showing: { shown.states.append($0); changes.note() }
        )
        self.unheard = unheard
        recovery = Recovery(store: unheard, hold: hold, sessions: sessions, clock: clock.clock)
        dictation = Dictation(
            capture: capture,
            engine: engine,
            turns: turns,
            executor: Executor(insertingThrough: inputMethod, clock: clock.clock),
            field: inputMethod,
            hold: hold,
            sessions: sessions,
            recovery: recovery,
            report: { press in
                reported.raise()
                feed.yield(press)
                changes.note()
            },
            showing: { shown.activities.append($0); changes.note() }
        )
    }

    /// Await until `condition` holds, woken as the loop's effects land, not polled against a
    /// clock until a deadline. [LAW:no-ambient-temporal-coupling]
    func until(_ condition: () throws -> Bool) async rethrows {
        try await changes.settled(condition)
    }

    /// A loop whose every press is let in at key-down and waits on `transcriber` for its engine.
    convenience init(
        transcriber: @escaping Dictation.Engine,
        retaining: TimeInterval = AudioCapture.defaultRetention,
        atRest: MicrophoneAtRest = .shut,
        keeping store: FakeHeldStore = FakeHeldStore(),
        keepingSpeech unheard: FakeUnheardStore = FakeUnheardStore(),
        turns: EngineTurns = EngineTurns()
    ) async throws {
        try await self.init(engine: { transcriber }, retaining: retaining, atRest: atRest, keeping: store, keepingSpeech: unheard, turns: turns)
    }

    convenience init(
        hearing transcriber: FakeTranscriber,
        retaining: TimeInterval = AudioCapture.defaultRetention,
        atRest: MicrophoneAtRest = .shut,
        keeping store: FakeHeldStore = FakeHeldStore(),
        keepingSpeech unheard: FakeUnheardStore = FakeUnheardStore()
    ) async throws {
        try await self.init(transcriber: { transcriber }, retaining: retaining, atRest: atRest, keeping: store, keepingSpeech: unheard, turns: transcriber.turns)
        transcriber.noting(changes)
    }

    /// Audio captured from `now` on, stamped as the microphone would stamp it, into
    /// whichever engine is running: a replaced one is deaf, as it is on a real Mac. The buffer
    /// arrives once its samples have been said, as a real one does, so the engine's pass,
    /// which reads the clock on a thread of its own, reads it after the speaking.
    /// [LAW:no-ambient-temporal-coupling]
    func speak(_ samples: [Float]) {
        let said = now
        clock.advance(by: Self.spoken(samples.count))
        hardware.live.appending(samples, said)
    }

    /// How long `samples` samples take to say.
    static func spoken(_ samples: Int) -> Duration {
        .seconds(AudioClip.duration(for: samples))
    }

    /// Time passing with nothing appended: the speaker may be talking, and that is exactly
    /// what nothing is capturing. This is how a test says a key-down reached the loop late:
    /// the stamp is taken before the wait and the press is made after it.
    func wait(_ duration: TimeInterval) {
        clock.advance(by: .seconds(duration))
    }

    /// The input device changes: macOS stops the engine and posts the change, and capture
    /// launches a fresh one on the new device. Nothing is captured in between, and the
    /// test's clock does not advance over it either - the gap leaves no samples behind to
    /// be measured by, which is the whole of why it has to be marked when it happens.
    func changeDevice() {
        hardware.readied.onStale()
    }

    /// A hold of `mode`'s chord with `samples` captured during it, the key-down heard the
    /// moment it was made.
    func hold(in mode: Mode = Rig.dictation, speaking samples: [Float] = [1, 2, 3]) {
        dictation.press(.began(mode, at: now))
        speak(samples)
        keyUp()
    }

    /// The key of a hold coming up, its event stamped on the rig's clock, and told to the loop
    /// `late` after it was stamped.
    func keyUp(deliveredLate late: Duration = .zero) {
        dictation.press(.ended(.released(.hold, at: HostTime(uptime: now.uptime - late))))
    }

    /// A hold that opens no microphone, because something refused the press before one
    /// could open - no engine to hear it, or no device to record with. Nothing is spoken
    /// into it, which is not the test being coy: there is nothing listening, and that is
    /// the state being described.
    func refusedHold() {
        dictation.press(.began(Self.dictation, at: now))
        keyUp()
    }

    /// The same hold, ended by the hotkey stopping rather than by the speaker letting
    /// go: everything up to here was captured, and what came after it was not.
    func lapse(speaking samples: [Float] = [1, 2, 3]) {
        dictation.press(.began(Self.dictation, at: now))
        speak(samples)
        dictation.press(.ended(.lapsed))
    }

    /// The same hold, its chord the modifier of a key typed while it was down: Right Option
    /// held for a special character.
    func usedAsModifier(speaking samples: [Float] = [1, 2, 3]) {
        dictation.press(.began(Self.dictation, at: now))
        speak(samples)
        dictation.press(.ended(.usedAsModifier))
    }

    /// The chord pressed with `others` held with it, which begins no press, and let go.
    func blockedHold(by others: Set<Modifier> = [.function]) {
        dictation.press(.blocked(Self.dictation, by: others))
        keyUp()
    }

    /// The next session's outcome, in press order.
    func report() async -> Dictation.Report.Outcome {
        await pressReport().outcome
    }

    /// The next press's whole report: its outcome and what its microphone delivered.
    func pressReport() async -> Dictation.Report {
        for await report in reports { return report }
        preconditionFailure("the report stream ended while a test was still reading it")
    }

    func session() async throws -> Dictation.Session {
        try await report().get()
    }

    /// The next press's session, and what it showed while the key was down.
    func pressed() async throws -> (session: Dictation.Session, duringPress: Dictation.DuringPress) {
        let report = await pressReport()
        return (try report.outcome.get(), try #require(report.opened?.duringPress))
    }
}

@MainActor
final class Shown {
    var activities: [Dictation.Activity] = []
    /// What the hold has at the start, then every change of it, in order.
    var states: [HoldState] = []
    /// What is held in each.
    var held: [Held?] { states.map(\.held) }
    /// Every write of what is held that failed, in order.
    var unkept: [HeldUnkept] = []
}

/// Whether `cause` is the engine's own library failing with an error of type `error`.
private func engineFailed(_ cause: (any Accounted)?, with error: any Error.Type) -> Bool {
    guard case .engine(let thrown)? = cause as? TranscriptionFailure else { return false }
    return type(of: thrown) == error
}

/// A press that came to something other than a session or a failure.
struct NotASession: Error {
    let outcome: Dictation.Report.Outcome
}

extension Dictation.Report.Outcome {
    /// The session, or why there was none, thrown.
    func get() throws -> Dictation.Session {
        switch self {
        case .session(let session): return session
        case .failed(let failed): throw failed
        case .usedAsModifier, .cancelled: throw NotASession(outcome: self)
        }
    }

    /// What a cancelled press came to, or nothing when it was not one.
    var cancelled: Cancelled? {
        if case .cancelled(let cancelled) = self { return cancelled }
        return nil
    }

    /// What failed, when the press did.
    var failure: (any Accounted)? {
        if case .failed(let failed) = self { return failed.failure }
        return nil
    }

    /// The press stopped by a cause of type `Cause` and nothing else, and that cause.
    func stopped<Cause>(by: Cause.Type) -> (press: PressStopped, cause: Cause)? {
        guard let press = failure as? PressStopped, let cause = press.soleCause as? Cause else { return nil }
        return (press, cause)
    }
}

extension PressStopped {
    /// What stopped it, when one cause alone did.
    var soleCause: (any Accounted)? { causes.count == 1 ? causes[0] : nil }
}

/// One way an insert fails, and whether its words could be at a cursor anyway.
struct FailedInsert: Sendable, CustomTestStringConvertible {
    let failure: InsertFailure
    let mayHaveLanded: Bool

    var testDescription: String { "\(failure)" }
}

/// Held words as typed, which say something, so the part is made.
func part(_ typed: String, _ warning: String) -> Held.Part {
    Held.Part(words: Transcript(typed: typed), warning: warning)!
}

private let port = "ai.promptctl.low-talker.test.insert"
private let stranger = PeerIdentity.signed(identifier: "someone.else", certificate: String(repeating: "0", count: 40))

/// Every refusal, a later build's included, every way the channel fails, words not yet taken,
/// and an answerer this end could not name.
let failedInserts: [FailedInsert] = Refusal.allCases.map { FailedInsert(failure: .refused($0), mayHaveLanded: false) } + [
    FailedInsert(failure: .unreachable(Unreachable(.nobodyIsListening(port: port), at: .greeting)), mayHaveLanded: false),
    FailedInsert(failure: .unreachable(Unreachable(.notTaken(port: port, after: .seconds(1)), at: .greeting)), mayHaveLanded: false),
    FailedInsert(failure: .unreachable(Unreachable(.noAnswer(port: port, after: .seconds(1)), at: .words)), mayHaveLanded: true),
    FailedInsert(failure: .unreachable(Unreachable(.noAnswer(port: port, after: .seconds(1)), at: .greeting)), mayHaveLanded: false),
    FailedInsert(failure: .unreachable(Unreachable(.abandoned(port: port), at: .words)), mayHaveLanded: true),
    FailedInsert(failure: .unreachable(Unreachable(.answeredByAStranger(port: port, pid: 7, because: .someoneElse(stranger), required: stranger), at: .greeting)), mayHaveLanded: false),
    FailedInsert(failure: .unreachable(Unreachable(.answeredByAStranger(port: port, pid: 7, because: .someoneElse(stranger), required: stranger), at: .words)), mayHaveLanded: true),
    FailedInsert(failure: .unreachable(Unreachable(.failedToSend(port: port, status: KERN_FAILURE), at: .greeting)), mayHaveLanded: false),
    FailedInsert(failure: .unreachable(Unreachable(.failedToReceive(port: port, status: KERN_FAILURE), at: .words)), mayHaveLanded: true),
    FailedInsert(failure: .unreachable(Unreachable(.notReadable(port: port, bytes: 3), at: .greeting)), mayHaveLanded: false),
    FailedInsert(failure: .unreachable(Unreachable(.notReadable(port: port, bytes: 3), at: .words)), mayHaveLanded: true),
    FailedInsert(failure: .notYetTaken(NotYetTaken(characters: 11, into: "com.apple.TextEdit")), mayHaveLanded: true),
    FailedInsert(failure: .answererUnreadable(.noCertificate), mayHaveLanded: false),
    FailedInsert(failure: .refusedForAnUnknownReason("aReasonFromALaterBuild"), mayHaveLanded: false),
]

@MainActor
@Suite struct DictationTests {
    @Test func aHoldInsertsWhatWasSaidAtTheCursorInFront() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "hi") }
        let rig = try await Rig(hearing: engine)
        rig.hold(speaking: [1, 2, 3])
        let session = try await rig.session()
        #expect(engine.clips.map(\.samples) == [[1, 2, 3]])
        #expect(session.transcription.transcript.text == "hi")
        #expect(session.press == .hold)
        #expect(session.performed.count == 1)
        #expect(session.performed[0].into == Rig.textEdit)
        #expect(session.keyUpToTranscript >= .zero)
        #expect(rig.inputMethod.inserted == ["hi"])
    }

    /// The press's line says the room its quiet was judged against, what that room refused, and
    /// the transients refused.
    @Test func aPressLineSaysTheRoomItsQuietWasJudgedAgainst() async throws {
        let rig = try await Rig(hearing: FakeTranscriber(quiet: Quiet(letGo: 2, room: 0.001, refusedAsRoom: 1.5, transients: Transients(count: 2, longest: 0.03))) { _ in Transcript(typed: "hi") })
        rig.hold(speaking: [1, 2, 3])
        let line = try await rig.session().description
        #expect(line.contains("past 2.0 s of quiet (room -60.0 dBFS, 1.5 s refused as room, 2 transients refused, the longest sounding 0.03 s)"), "\(line)")
    }

    /// Confirmed words land while the key is still down, each run once and in order, and
    /// key-up commits only what follows them. The press's line counts the commits acknowledged
    /// while it was open, the words they carried, and when the first landed.
    ///
    /// [LAW:no-ambient-temporal-coupling] The third run is held at the input method's gate
    /// across the key-up: the runs go one at a time, so a third insert waiting there is the
    /// proof the second has been counted, where the fake having taken the second's text is not.
    @Test func confirmedWordsAreCommittedInOrderWhileThePressIsOpenAndKeyUpCommitsTheRest() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 6 ? "hello there my" : samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there my friend") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.speak([3])
        rig.speak([4])
        await rig.until { rig.inputMethod.inserted == ["hello", " there"] }
        rig.inputMethod.hold()
        rig.speak([5, 6])
        await rig.until { rig.inputMethod.holding == 1 }
        rig.keyUp()
        rig.inputMethod.letGo()
        let (session, duringPress) = try await rig.pressed()
        #expect(rig.inputMethod.inserted == ["hello", " there", " my", " friend"])
        #expect(session.transcription.transcript.text == "hello there my friend")
        #expect(session.performed.count == 4)
        #expect(duringPress.commits == 2)
        #expect(duringPress.wordsCommitted == 2)
        // Acknowledged once the two samples that confirmed it were said, and before the commit
        // the fourth confirmed could run.
        let firstCommit = try #require(duringPress.firstCommit)
        #expect((Rig.spoken(2)...Rig.spoken(4)).contains(firstCommit))
        #expect("\(duringPress)".contains("2 commits of 2 words, the first \(Int(firstCommit / .milliseconds(1))) ms after key-down"))
        #expect("\(session.performed[2])".contains("key-down to acknowledged"))
        #expect("\(session.performed[3])".contains("key-up to acknowledged"))
    }

    /// A refusal while the press is open inserts nothing anywhere else: the words from it on,
    /// the key-up's rest included, are held with what refused them, and the report says how
    /// many words landed before it.
    @Test func aRefusalDuringThePressHoldsTheRestAndSaysHowManyLanded() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there friend") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.inputMethod.refusing(.refused(.cursorIsInAnotherApp))
        rig.speak([3, 4])
        await rig.until { engine.hearing == [1, 2, 3, 4] }
        rig.keyUp()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.landed == 1)
        #expect(stopped.soleCause as? InsertFailure == .refused(.cursorIsInAnotherApp))
        #expect(failureLine(stopped) == "WARNING: \(Refusal.cursorIsInAnotherApp.reason) 1 word of your dictation was inserted before it. 2 words are held. No others were inserted or held.")
        #expect(rig.inputMethod.inserted == ["hello"])
        #expect(rig.hold.held == .unplaced(part(" there friend", "\(Refusal.cursorIsInAnotherApp)")))
    }

    /// The person moves to another app with a text client while the press is open - the
    /// Finder, on studious - and the words after the move are refused there, never typed
    /// into it: they are held, and the report says how many landed in the app they began in.
    @Test func movingToAnotherAppMidPressHoldsTheRest() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there friend") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        // The move is a cursor arriving in the Finder, which the input method tells the app.
        rig.inputMethod.reaching("com.apple.finder")
        rig.dictation.cursorArrived()
        rig.speak([3, 4])
        await rig.until { engine.hearing == [1, 2, 3, 4] }
        rig.keyUp()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.landed == 1)
        #expect(stopped.soleCause as? InsertFailure == .refused(.dictationIsInAnotherApp))
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == ["hello"])
        #expect(rig.hold.held?.words == Transcript(typed: " there friend"))
    }

    /// The same move with nothing confirmed after it: what key-up inserts is the press's rest,
    /// and it is bound to the app the press's words went to like every commit before it.
    @Test func movingToAnotherAppBeforeKeyUpKeepsTheRestOutOfIt() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there friend") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.inputMethod.reaching("com.apple.finder")
        rig.keyUp()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.landed == 1)
        #expect(stopped.soleCause as? InsertFailure == .refused(.dictationIsInAnotherApp))
        #expect(failureLine(stopped) == "WARNING: \(Refusal.dictationIsInAnotherApp.reason) 1 word of your dictation was inserted before it. 2 words are held. No others were inserted or held.")
        #expect(rig.inputMethod.inserted == ["hello"])
        #expect(rig.hold.held?.words == Transcript(typed: " there friend"))
    }

    /// A press stopped after some of its words landed says one thing about each word: those
    /// inserted before what stopped it, those in inserts that may have landed, mid-press and at
    /// key-up alike, and those held. What stopped it gives its reason alone, since
    /// its fate would be about the same words; the hold keeps the whole warning beside them.
    /// Each is told for one word past the commit and for two, so each agrees with its count.
    @Test(arguments: failedInserts, [
        (decode: "hello there", mayHaveLanded: "1 word may have been inserted; do not dictate it again.", held: "1 word is held", offered: "it is"),
        (decode: "hello there friend", mayHaveLanded: "2 words may have been inserted; do not dictate them again.", held: "2 words are held", offered: "they are"),
    ])
    func aPressStoppedAfterWordsLandedTellsEachWordOnce(
        failed: FailedInsert, past: (decode: String, mayHaveLanded: String, held: String, offered: String)
    ) async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: past.decode) }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.inputMethod.refusing(failed.failure)
        rig.speak([3, 4])
        await rig.until { engine.hearing == [1, 2, 3, 4] }
        rig.keyUp()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        let told = failed.mayHaveLanded
            ? "1 word of your dictation was inserted before it. \(past.mayHaveLanded) No others were inserted or held."
            : "1 word of your dictation was inserted before it. \(past.held)\(failed.failure.remedy.map { "; \($0) and \(past.offered) offered again" } ?? ""). No others were inserted or held."
        #expect("\(stopped)" == "WARNING: \(failed.failure.reason) \(told)")
        #expect(failureLine(stopped) == "\(stopped)")
        let rest = part(String(past.decode.dropFirst("hello".count)), "\(failed.failure)")
        #expect(rig.hold.held == (failed.mayHaveLanded ? .unaccounted(rest) : .unplaced(rest)))
    }

    /// A refusal while the press is open stops nothing: the press keeps listening, and once
    /// a cursor takes words again the next run carries the held ones ahead of its own, as one
    /// insert, and nothing is held after it.
    @Test func aPressRefusedMidwayKeepsListeningAndLandsTheHeldWordsWithTheNextRun() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 6 ? "hello there my" : samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there my friend") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.hold.held?.words == Transcript(typed: "hello") }
        rig.speak([3, 4])
        await rig.until { rig.hold.held?.words == Transcript(typed: "hello there") }
        rig.inputMethod.refusing(nil)
        rig.speak([5, 6])
        // The hold empties on the main actor in the step that counts the words, after the
        // input method has them.
        await rig.until { rig.inputMethod.inserted == ["hello there my"] && rig.hold.held == nil }
        rig.keyUp()
        let (_, duringPress) = try await rig.pressed()
        #expect(rig.inputMethod.inserted == ["hello there my", " friend"])
        #expect(duringPress.wordsCommitted == 3)
        #expect(rig.hold.held == nil)
        #expect(rig.shown.held.last == .some(nil))
    }

    /// A press cut after words landed and a refusal held the rest gives the hold the cut's
    /// warning, so the press itself tells what offers the held words again.
    @Test func aCutAfterARefusalTellsTheRefusalsRemedyBesideTheHeldWords() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there friend") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.inputMethod.refusing(.refused(.cursorIsNotSettled))
        rig.speak([3, 4])
        await rig.until { rig.hold.held != nil }
        rig.dictation.press(.ended(.lapsed))
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(rig.hold.held == .unplaced(part(" there friend", "WARNING: The hotkey stopped listening during your dictation.")))
        #expect(failureLine(stopped) == "WARNING: \(Refusal.cursorIsNotSettled.reason) WARNING: The hotkey stopped listening during your dictation. 1 word of your dictation was inserted before it. 2 words are held; press an arrow key where you want it and they are offered again. No others were inserted or held.")
    }

    /// A refusal while the press is open is named first when the press then lapses, and alone when
    /// it turns out to be a typed key's modifier: it is what left spoken words unplaced, and the
    /// ending came after it. A lapse is named beside it, since it says what the refusal cannot,
    /// that what was said after it was not heard. A pass between them that confirms nothing new
    /// is no run, so the held words are not inserted on their own, before the ending or after it.
    @Test(arguments: [
        (HotkeyDetector.Ending.lapsed, " WARNING: The hotkey stopped listening during your dictation."),
        (.usedAsModifier, ""),
    ])
    func aRefusalBeforeAnEndingIsNamedFirst(ending: HotkeyDetector.Ending, told: String) async throws {
        let engine = FakeTranscriber(confirming: { samples in Transcript(typed: samples.count >= 2 ? "hello" : "") }) { _ in Transcript(typed: "hello") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.hold.held != nil }
        rig.inputMethod.refusing(nil)
        rig.speak([3])
        await rig.until { engine.hearing.count == 3 }
        rig.dictation.press(.ended(ending))
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.causes.first as? InsertFailure == .refused(.noTextFieldHasFocus))
        #expect(stopped.causes.count == (told.isEmpty ? 1 : 2))
        #expect(failureLine(stopped) == "\(Refusal.noTextFieldHasFocus)" + told)
        #expect(rig.inputMethod.inserted == [])
        // The ending heard nothing past the refused run, so the warning stays the refusal's.
        #expect(rig.hold.held == .unplaced(part("hello", "\(Refusal.noTextFieldHasFocus)")))
    }

    /// A pass that confirms only whitespace confirms nothing said, so it is no run either:
    /// the held words wait for key-up rather than going in with a space after them.
    @Test func aPassConfirmingOnlyWhitespaceIsNoRun() async throws {
        let blank = Transcript(words: Transcript(typed: "hello").words + [Transcript.Word(text: " ", time: 0...0, confidence: 1.0)])
        let engine = FakeTranscriber(confirming: { samples in samples.count >= 3 ? blank : Transcript(typed: samples.count >= 2 ? "hello" : "") }) { _ in blank }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.hold.held != nil }
        rig.inputMethod.refusing(nil)
        rig.speak([3])
        rig.keyUp()
        _ = try await rig.session()
        #expect(rig.inputMethod.inserted == ["hello"])
    }

    /// A decode that fails after words were committed says how many are at the cursor
    /// rather than that nothing was placed.
    @Test func aDecodeThatFailsAfterCommitsSaysHowManyLanded() async throws {
        let engine = FakeTranscriber(confirming: { samples in Transcript(typed: samples.count >= 2 ? "hello there" : "") }) { _ throws(TranscriptionFailure) in throw .engine(NoEngine()) }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello there"] }
        rig.keyUp()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(engineFailed(stopped.soleCause, with: NoEngine.self))
        #expect(stopped.landed == 2)
        #expect(failureLine(stopped) == "Your last dictation stopped: NoEngine(). 2 words of your dictation were inserted before it. No others were inserted or held.")
    }

    /// [LAW:no-silent-failure] A press whose microphone opened after the words it was pressed
    /// for commits nothing: the engine reads the fragment it was given as a fluent sentence
    /// with the first words gone, and the capture knew the head was lost before any of it was
    /// confirmed. What it read is held beside the loss.
    @Test func aPressMissingItsHeadCommitsNothingAndHoldsWhatItHeard() async throws {
        let engine = FakeTranscriber(confirming: { samples in Transcript(typed: samples.count >= 2 ? "there" : "") }) { _ in Transcript(typed: "there") }
        let rig = try await Rig(hearing: engine)
        let keyWentDown = rig.now
        rig.wait(AudioCapture.warmUpAllowance + 0.4)
        rig.dictation.press(.began(Rig.dictation, at: keyWentDown))
        rig.speak([1, 2])
        await rig.until { engine.hearing == [1, 2] }
        rig.keyUp()
        let (stopped, press) = try #require(await rig.report().stopped(by: SpeechLost.self))
        #expect(press.lost.unopened == .startedLate)
        #expect(stopped.landed == 0)
        #expect(stopped.held == 1)
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.hold.held == .unplaced(part("there", "WARNING: Your microphone took more than 2 s to start after you pressed the key, so the first part of what you said was not recorded.")))
    }

    /// A press that lapses after some of its words were committed keeps them, commits
    /// nothing more, holds what it heard after them, and says how many of each.
    @Test func aLapseAfterCommitsKeepsThemAndHoldsTheRest() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 2 ? "hello there" : "")
        }) { _ in Transcript(typed: "hello there friend") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello there"] }
        rig.dictation.press(.ended(.lapsed))
        let (stopped, _) = try #require(await rig.report().stopped(by: PressLapsed.self))
        #expect(stopped.landed == 2)
        #expect(stopped.held == 1)
        #expect("\(stopped)" == "WARNING: The hotkey stopped listening during your dictation. 2 words of your dictation were inserted before it. 1 word is held. No others were inserted or held.")
        #expect(failureLine(stopped) == "\(stopped)")
        #expect(rig.inputMethod.inserted == ["hello there"])
        #expect(rig.hold.held == .unplaced(part(" friend", "WARNING: The hotkey stopped listening during your dictation.")))
    }

    /// A press whose second commit may have landed and whose third did: " hello" and " my" are
    /// at the cursor, " there" stands in the hold, and " friend" is heard after them.
    private func pressPastAnInsertThatMayHaveLanded() async throws -> Rig {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 6 ? " hello there my" : samples.count >= 4 ? " hello there" : samples.count >= 2 ? " hello" : "")
        }) { _ in Transcript(typed: " hello there my friend") }
        let rig = try await Rig(hearing: engine)
        let unanswered = InsertFailure.unreachable(Unreachable(.noAnswer(port: "port", after: .seconds(1)), at: .words))
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == [" hello"] }
        rig.inputMethod.refusing(unanswered)
        rig.speak([3, 4])
        await rig.until { rig.hold.held == .unaccounted(part(" there", "\(unanswered)")) }
        rig.inputMethod.refusing(nil)
        rig.speak([5, 6])
        await rig.until { rig.inputMethod.inserted == [" hello", " my"] }
        return rig
    }

    /// Every report of a press counts the words in a mid-press insert that may have landed, though
    /// a later commit landed and no failed insert stopped it (low-reliability-z2z.m3j).
    @Test func aCutPressCountsTheWordsOfAnInsertThatMayHaveLanded() async throws {
        let rig = try await pressPastAnInsertThatMayHaveLanded()
        rig.dictation.press(.ended(.lapsed))
        let (stopped, _) = try #require(await rig.report().stopped(by: PressLapsed.self))
        #expect(failureLine(stopped) == "WARNING: The hotkey stopped listening during your dictation. 2 words of your dictation were inserted before it. 1 word may have been inserted; do not dictate it again. 1 word is held. No others were inserted or held.")
    }

    @Test func aModifierPressCountsTheWordsOfAnInsertThatMayHaveLanded() async throws {
        let rig = try await pressPastAnInsertThatMayHaveLanded()
        rig.dictation.press(.ended(.usedAsModifier))
        guard case .usedAsModifier(landed: 2, standing: 1, discarded: 1) = await rig.report() else { Issue.record("expected a modifier press counting each of its words"); return }
    }

    @Test func aReleasedPressCountsTheWordsOfAnInsertThatMayHaveLanded() async throws {
        let rig = try await pressPastAnInsertThatMayHaveLanded()
        rig.keyUp()
        let session = try await rig.session()
        #expect(session.standing == 1)
        #expect(session.description.hasSuffix("3 inserts into com.apple.TextEdit, 1 word that may have been inserted"))
    }

    /// The input device changes while the key is down, after a commit: the commits stop at
    /// once, since what is confirmed past the gap reads a fragment, but the decode hears on
    /// across the gap to key-up, and everything it read past the commit is held.
    @Test func aLossWhileTheKeyIsDownStopsTheCommitsAndTheDecodeHearsOn() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there friend") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.changeDevice()
        rig.speak([3, 4])
        await rig.until { engine.hearing == [1, 2, 3, 4] }
        rig.keyUp()
        let (stopped, press) = try #require(await rig.report().stopped(by: SpeechLost.self))
        #expect(press.lost.interrupted)
        #expect(stopped.landed == 1)
        #expect(stopped.held == 2)
        #expect(engine.clips.map(\.samples) == [[1, 2, 3, 4]])
        #expect(rig.inputMethod.inserted == ["hello"])
        #expect(rig.hold.held?.words == Transcript(typed: " there friend"))
    }

    /// The press's refused word is dismissed, the commits stop at a device change, and kept speech
    /// is read into one held word while the key is still down: the hold then offers one word ahead
    /// of what key-up holds, as it did before the dismissal, but it is not the press's, so the
    /// press says it holds only what key-up held.
    @Test func wordsAnotherDictationHeldMidPressAreNotCountedAsThePresss() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there friend") }
        let kept = FakeUnheardStore()
        _ = try kept.keep(UnheardSpeech(said: .now, vocabulary: [], samples: [7]))
        let rig = try await Rig(hearing: engine, keepingSpeech: kept)
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.hold.held != nil }
        rig.hold.dismiss()
        rig.changeDevice()
        rig.speak([3, 4])
        rig.recovery.landed(FakeTranscriber { _ in Transcript(typed: " first") })
        await rig.recovery.settled()
        await rig.until { engine.hearing == [1, 2, 3, 4] }
        rig.keyUp()

        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.held == 2)
        #expect(rig.hold.held?.words == Transcript(typed: " first there friend"))
    }

    /// The press's refused word stays held, the commits stop at a device change, and kept speech is
    /// read into one held word after it while the key is still down: the press's words on either
    /// side of the recovered one are all its own, and the press counts them.
    @Test func thePresssWordsAroundWordsAnotherDictationHeldMidPressAreCountedAsThePresss() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there friend") }
        let kept = FakeUnheardStore()
        _ = try kept.keep(UnheardSpeech(said: .now, vocabulary: [], samples: [7]))
        let rig = try await Rig(hearing: engine, keepingSpeech: kept)
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.hold.held != nil }
        rig.changeDevice()
        rig.speak([3, 4])
        rig.recovery.landed(FakeTranscriber { _ in Transcript(typed: " first") })
        await rig.recovery.settled()
        await rig.until { engine.hearing == [1, 2, 3, 4] }
        rig.keyUp()

        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.held == 3)
        #expect(rig.hold.held?.words == Transcript(typed: "hello first there friend"))
    }

    /// A press cut short whose decode fails names both, with how many words had landed: the
    /// words it heard could not be read, so there is nothing to hold, and the cut says that
    /// what was said after it was not heard.
    @Test func aCutPressWhoseDecodeFailsNamesTheFailureAndTheCut() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ throws(TranscriptionFailure) in throw .engine(NoEngine()) })
        rig.lapse()
        guard case .failed(let failed) = await rig.report(), let stopped = failed.failure as? PressStopped else { Issue.record("expected the press to stop"); return }
        guard case .cut(is PressLapsed, after: nil, unread: let unread?) = stopped.cause else { Issue.record("stopped by \(stopped.causes)"); return }
        #expect(engineFailed(unread, with: NoEngine.self))
        #expect(failed.kind == "PressStopped(PressLapsed, TranscriptionFailure)")
        // The cut comes first, as in the hold's warning: the decode's audio ends at it.
        #expect(failureLine(stopped) == "WARNING: The hotkey stopped listening during your dictation. Your last dictation was not placed: NoEngine(). No words of this dictation were inserted or held.")
        #expect(rig.hold.held == nil)
    }

    /// A cut press whose last reading fails holds what the passes before it read past the
    /// commits, under the cut's warning and one saying the words after them are missing, and
    /// is reported as the failure (low-reliability-z2z.5s1).
    @Test func aCutPressWhoseLastReadingFailsHoldsWhatThePassesRead() async throws {
        let engine = FakeTranscriber(reading: { Transcript(typed: $0.count >= 2 ? " there friend" : "") }, confirming: { Transcript(typed: $0.count >= 2 ? "hello" : "") }) { _ throws(TranscriptionFailure) in throw .unreadable(.whisperKit(.speechWithoutWords(text: " friend"))) }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.dictation.press(.ended(.lapsed))
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.landed == 1)
        guard case .cut(is PressLapsed, after: nil, unread: let unread?) = stopped.cause, case .unreadable(.whisperKit(.speechWithoutWords))? = unread as? TranscriptionFailure else { Issue.record("stopped by \(stopped.causes)"); return }
        #expect(failureLine(stopped) == "WARNING: The hotkey stopped listening during your dictation. Your last dictation stopped: \(unread). 1 word of your dictation was inserted before it. 2 words are held. No others were inserted or held.")
        #expect(stopped.account == Account(facts: "1 word inserted, 0 that may have been, 2 held, before: WARNING: The hotkey stopped listening during your dictation.; \(unread.account.facts)", dictated: " friend"))
        #expect(rig.hold.held == .unplaced(part(" there friend", "WARNING: The hotkey stopped listening during your dictation. WARNING: The engine failed before it finished reading your dictation, so words said after its earlier readings are missing.")))
    }

    /// A released press whose last reading fails holds every word the passes before it read
    /// past the commits, saying the words after them are missing, and is reported as the
    /// failure: the words read during the hold are not thrown away with the last reading. The
    /// failed press's line counts the passes the engine failed to read before it, as an
    /// inserted press's does (low-reliability-z2z.5s1).
    @Test func aReleasedPressWhoseLastReadingFailsHoldsWhatThePassesRead() async throws {
        let engine = FakeTranscriber(reading: { Transcript(typed: $0.count >= 2 ? " there friend" : "") }, confirming: { Transcript(typed: $0.count >= 2 ? "hello" : "") }, unreading: { $0.count >= 2 ? Partial.Unread(passes: 1, latest: .unreadable(.whisperKit(.speechWithoutWords(text: " friend")))) : nil }) { _ throws(TranscriptionFailure) in throw .unreadable(.whisperKit(.speechWithoutWords(text: " friend"))) }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.keyUp()
        let report = await rig.pressReport()
        let stopped = try #require(report.outcome.failure as? PressStopped)
        #expect(stopped.landed == 1)
        #expect(report.opened?.unread?.passes == 1)
        #expect(report.record.contains("1 pass the engine failed to read, the latest as WhisperKit returned a segment of 7 characters without word timings"))
        #expect(!report.record.contains("friend"))
        guard case .unreadable(.whisperKit(.speechWithoutWords))? = stopped.soleCause as? TranscriptionFailure else { Issue.record("stopped by \(stopped.causes)"); return }
        #expect(rig.inputMethod.inserted == ["hello"])
        #expect(rig.hold.held == .unplaced(part(" there friend", "WARNING: The engine failed before it finished reading your dictation, so words said after its earlier readings are missing.")))
    }

    /// The engine hears a press while it is still going on: the audio reaches it as it is
    /// captured, and what it reads comes back before the key does. The press's line carries
    /// the passes run by key-up, how many re-punctuated a settled word, how many the engine
    /// failed to read, and how long after key-down the first words came.
    @Test func aPressIsHeardWhileTheKeyIsStillDown() async throws {
        let engine = FakeTranscriber(reading: { Transcript(typed: $0.isEmpty ? "" : "hello") }, repunctuating: { $0.isEmpty ? 0 : 2 }, unreading: { $0.isEmpty ? nil : Partial.Unread(passes: 1, latest: .unreadable(.whisperKit(.speechWithoutWords(text: " hello")))) }) { _ in Transcript(typed: "hello") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.wait(0.25)
        rig.speak([1, 2])
        await rig.until { engine.hearing == [1, 2] }
        #expect(engine.clips.isEmpty)
        rig.keyUp()
        let report = await rig.pressReport()
        _ = try report.outcome.get()
        let duringPress = try #require(report.opened?.duringPress)
        #expect(engine.clips.map(\.samples) == [[1, 2]])
        #expect(duringPress.passes >= 1)
        #expect(duringPress.repunctuated == 2)
        #expect(report.opened?.unread?.passes == 1)
        #expect(!report.record.contains("hello"))
        #expect(duringPress.firstWords == .milliseconds(250) + Rig.spoken(2))
        #expect(report.record.contains("passes during the press, 2 repunctuating a settled word, first words 250 ms after key-down"))
        #expect(report.record.contains("1 pass the engine failed to read, the latest as WhisperKit returned a segment of 6 characters without word timings, followed 0 of the 0 characters before the cursor; microphone: "))
        #expect(rig.inputMethod.inserted == ["hello"])
    }

    /// A pass the key came up during that the engine failed to read is counted on the press's
    /// line: the count is read once the decode is over, not with what the press showed while
    /// the key was down (low-reliability-z2z.5s1).
    @Test func aPassThatFailsAfterKeyUpIsCounted() async throws {
        let engine = FakeTranscriber(missedAtKeyUp: Partial.Unread(passes: 1, latest: .unreadable(.whisperKit(.speechWithoutWords(text: " hello"))))) { _ in Transcript(typed: "hello") }
        let rig = try await Rig(hearing: engine)
        rig.hold(speaking: [1, 2])
        let report = await rig.pressReport()
        #expect(try report.outcome.get().transcription.transcript.text == "hello")
        #expect(report.opened?.unread?.passes == 1)
        #expect(report.record.contains("1 pass the engine failed to read"))
    }

    /// A released press whose commit was refused and whose last reading then fails names both,
    /// the refusal first since it came first, as a cut press does (low-reliability-z2z.5s1).
    @Test func aRefusedCommitIsReportedBeforeAFailedLastReading() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ throws(TranscriptionFailure) in throw .unreadable(.whisperKit(.speechWithoutWords(text: " friend"))) }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello"] }
        rig.inputMethod.refusing(.refused(.cursorIsInAnotherApp))
        rig.speak([3, 4])
        await rig.until { engine.hearing == [1, 2, 3, 4] }
        rig.keyUp()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.landed == 1)
        guard case .reading(let reading, after: .refused(.cursorIsInAnotherApp)?) = stopped.cause, case .unreadable(.whisperKit(.speechWithoutWords))? = reading as? TranscriptionFailure else { Issue.record("stopped by \(stopped.causes)"); return }
        #expect(failureLine(stopped) == "WARNING: \(Refusal.cursorIsInAnotherApp.reason) Your last dictation stopped: \(reading). 1 word of your dictation was inserted before it. 1 word is held. No others were inserted or held.")
        #expect(stopped.account == Account(facts: "1 word inserted, 0 that may have been, 1 held, before: \(InsertFailure.refused(.cursorIsInAnotherApp)); \(reading.account.facts)", dictated: " friend"))
    }

    /// A refusal that tells no fate of its own leaves the press to tell what became of the words
    /// it held, though none reached a cursor.
    @Test func aRefusalWithNoFateOfItsOwnLeavesTheWordsToThePress() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "hello") })
        rig.inputMethod.refusing(.refused(.dictationIsInAnotherApp))
        rig.hold()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.soleCause as? InsertFailure == .refused(.dictationIsInAnotherApp))
        #expect(failureLine(stopped) == "WARNING: \(Refusal.dictationIsInAnotherApp.reason) 1 word is held. No others were inserted or held.")
    }

    /// A press none of whose words reached a cursor tells their fate once, in the refusal that
    /// held them: a reading that then fails is told as what stopped it, not as words not placed.
    @Test func aFailedReadingAfterARefusalThatHeldEveryWordIsWhatStoppedIt() async throws {
        let engine = FakeTranscriber(confirming: { Transcript(typed: $0.count >= 2 ? "hello" : "") }) { _ throws(TranscriptionFailure) in throw .engine(NoEngine()) }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.hold.held != nil }
        rig.keyUp()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        guard case .reading(let reading, after: .refused(.noTextFieldHasFocus)?) = stopped.cause else { Issue.record("stopped by \(stopped.causes)"); return }
        #expect(engineFailed(reading, with: NoEngine.self))
        #expect(failureLine(stopped) == "\(Refusal.noTextFieldHasFocus) Your last dictation stopped: NoEngine().")
    }

    /// Every figure of a press is a subtraction on the clock the test sets: first words from
    /// key-down, each insert from the key it is timed from to the input method's answer, and a
    /// key-up told late timed from where the key came up, as a key-down is. The input method's
    /// hop to the app and the main queue's wait behind it are inside every key-up figure, and the
    /// session names how long the telling took.
    @Test func everyFigureOfAPressIsTimedOnTheClockTheTestSets() async throws {
        let engine = FakeTranscriber(confirming: { Transcript(typed: $0.count >= 2 ? "hello" : "") }) { _ in Transcript(typed: "hello there") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.wait(0.1)
        rig.inputMethod.hold()
        rig.speak([1, 2])
        // The first words are read and their commit waits on the input method.
        await rig.until { rig.inputMethod.holding == 1 }
        rig.wait(0.05)
        // [LAW:no-ambient-temporal-coupling] The clock stands still from here to the key-up's
        // insert waiting, so the commit is acknowledged at this moment however late the loop
        // counts it, and the transcript is out at the moment the key-up is told.
        rig.inputMethod.letGo()
        rig.inputMethod.hold()
        rig.keyUp(deliveredLate: .milliseconds(30))
        // Inserts run one at a time, so the key-up's waiting is the proof the commit was counted.
        await rig.until { rig.inputMethod.inserted == ["hello"] && rig.inputMethod.holding == 1 }
        rig.wait(0.02)
        rig.inputMethod.letGo()
        let (session, duringPress) = try await rig.pressed()
        #expect(duringPress.firstWords == .milliseconds(100) + Rig.spoken(2))
        #expect(session.keyUpDelivery == .milliseconds(30))
        #expect(session.keyUpToTranscript == .milliseconds(30))
        #expect(session.performed.map(\.since) == [.down, .up])
        #expect(session.performed.map(\.acknowledged) == [.milliseconds(150) + Rig.spoken(2), .milliseconds(50)])
        #expect("\(session)".contains("30 ms after key-up (delivered 30 ms after it;"))
    }

    /// A press whose engine read nothing before the key came up says so, rather than
    /// timing words it never showed.
    @Test func aPressThatShowedNoWordsBeforeKeyUpSaysSo() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "hi") })
        rig.hold()
        let report = await rig.pressReport()
        _ = try report.outcome.get()
        #expect(report.opened?.duringPress.firstWords == nil)
        #expect(report.record.contains("no words before key-up"))
    }

    /// The audio is what the ring held between the marks, and the microphone opens for
    /// the press, so there is nothing in front of them: the pre-roll reaches back over the
    /// moment the engine started and stops there. A press hears what was said into it and
    /// never the tail of the press before it - those words were said a minute ago, and a
    /// clip that began with them would transcribe to a sentence nobody just spoke.
    @Test func aPressHearsWhatWasSaidIntoItAndNotThePressBeforeIt() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "") }
        let rig = try await Rig(hearing: engine)
        rig.hold(speaking: [1, 2])
        _ = try await rig.session()
        rig.hold(speaking: [7, 8])
        _ = try await rig.session()
        #expect(engine.clips.map(\.samples) == [[1, 2], [7, 8]])
    }

    /// The other side of that trade, driven through the same loop: a microphone the resting
    /// mode has held open since `start()` has audio behind the key, so a press made a word
    /// into a sentence carries the word it was pressed a moment too late for. The test above
    /// pins what `shut` gives the indicator up for; this one pins what `open` buys back.
    @Test func aPressMadeWhileTheMicrophoneIsHeldOpenHearsTheWordsBeforeIt() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "") }
        let rig = try await Rig(hearing: engine, atRest: .open)
        rig.speak([1, 2])
        rig.hold(speaking: [7, 8])
        _ = try await rig.session()
        #expect(engine.clips.map(\.samples) == [[1, 2, 7, 8]])
    }

    /// The mark still comes from the key event's own stamp rather than from the moment
    /// the handler ran, and what that buys has changed with the microphone's lifetime:
    /// there is no audio behind an engine that has just started for the mark to reach
    /// into, so the stamp's remaining job is the other half - keeping a key-down stamped
    /// back among an earlier press's samples from beginning this press among them.
    @Test func aKeyDownDeliveredLateDoesNotReachIntoThePressBeforeIt() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "") }
        let rig = try await Rig(hearing: engine)
        let duringTheFirstPress = rig.now
        rig.hold(speaking: [1, 2, 3])
        _ = try await rig.session()

        rig.dictation.press(.began(Rig.dictation, at: duringTheFirstPress))
        rig.speak([4, 5])
        rig.keyUp()
        _ = try await rig.session()
        #expect(engine.clips.map(\.samples) == [[1, 2, 3], [4, 5]])
    }

    @Test func nothingSaidIsASessionThatInsertsNothing() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "") })
        rig.hold()
        let session = try await rig.session()
        #expect(session.performed.isEmpty)
        #expect(rig.inputMethod.inserted.isEmpty)
    }

    /// A press before the model is resident waits for it; loading is not a refusal.
    @Test func aPressWhileTheEngineLoadsWaitsForIt() async throws {
        let gate = Gate()
        let engine = FakeTranscriber { _ in Transcript(typed: "a") }
        let rig = try await Rig { await gate.wait(); return engine }
        rig.hold()
        await gate.changed.settled { gate.waiting == 1 }
        #expect(rig.inputMethod.inserted.isEmpty)
        gate.open()
        _ = try await rig.session()
        #expect(rig.inputMethod.inserted == ["a"])
    }

    /// A press holds the engine from key-down, before anything is heard, until its
    /// transcript is out, and lets go of it before the insert: served callers wait for the
    /// speaker and no longer. A refused press takes and lets go of it the same way.
    @Test func aPressHoldsTheEngineFromKeyDownUntilItsTranscriptIsOut() async throws {
        let gate = Gate()
        let rig = try await Rig(hearing: FakeTranscriber { _ in await gate.wait(); return Transcript(typed: "a") })
        rig.inputMethod.hold()
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        #expect(rig.turns.reading.holds == 1)
        rig.speak([1, 2, 3])
        rig.keyUp()
        await gate.changed.settled { gate.waiting == 1 }
        #expect(rig.turns.reading.holds == 1)
        gate.open()
        await rig.until { rig.inputMethod.holding == 1 }
        #expect(rig.turns.reading.holds == 0)
        rig.inputMethod.letGo()
        let displaced = try await rig.session().displaced
        #expect(!displaced.preempted && displaced.waiting == 0)

        rig.hardware.failingToLaunch = BadBuffer()
        rig.refusedHold()
        #expect(await rig.report().failure is NoMicrophone)
        #expect(rig.turns.reading.holds == 0)
    }

    /// Two presses are heard and inserted in the order they were spoken: the second press's
    /// decode takes the engine once the first has its transcript, so its passes cannot hold
    /// up the first's last one, and the words of one can never land inside the other's.
    @Test func sessionsAreHeardAndInsertedInOrder() async throws {
        let gate = Gate()
        let engine = FakeTranscriber { clip in
            // The first hold says "a" and waits; the second says "b" at once.
            if clip.samples == [1] { await gate.wait() }
            return Transcript(typed: clip.samples == [1] ? "a" : "b")
        }
        let rig = try await Rig(hearing: engine)
        rig.hold(speaking: [1])
        rig.hold(speaking: [2])
        await gate.changed.settled { gate.waiting == 1 }
        #expect(engine.clips.count == 1)
        #expect(engine.hearing == [1])
        #expect(rig.inputMethod.inserted.isEmpty)
        gate.open()
        let first = try await rig.session()
        let second = try await rig.session()
        #expect(first.transcription.transcript.text == "a")
        #expect(second.transcription.transcript.text == "b")
        #expect(rig.inputMethod.inserted == ["a", "b"])
    }

    /// [LAW:no-silent-failure] The key-down reached the loop long after the key went down,
    /// and the microphone opens when the loop hears it: the speaker had been talking for
    /// 0.4 s to a microphone that was shut, and no engine can be started in the past. What
    /// is left is the back of an utterance, and nothing in those samples or in the text
    /// they transcribe to says the front is missing - which is the whole reason the press
    /// says it rather than inserting it.
    ///
    /// This is the cost the epic traded the look-back for, and the door it has to leave by.
    /// Under continuous capture the pre-roll covered a late key-down by reaching back over
    /// audio already on the ring; with the microphone opening per press there is nothing
    /// behind the mark to reach into, so a loss that used to be repaired is now reported.
    @Test func aPressWhoseMicrophoneOpenedAfterTheWordsItWasPressedForIsHeldNotInserted() async throws {
        let engine = FakeTranscriber { clip in Transcript(typed: clip.samples == [4, 5] ? " b" : "a") }
        let rig = try await Rig(hearing: engine)

        let keyWentDown = rig.now
        // The speaker starts talking as they press. The loop hears the press later than the
        // warm-up an engine is allowed, so none of those words was captured.
        rig.wait(AudioCapture.warmUpAllowance + 0.4)
        rig.dictation.press(.began(Rig.dictation, at: keyWentDown))
        rig.speak([1, 2, 3])
        rig.keyUp()

        let (stopped, press) = try #require(await rig.report().stopped(by: SpeechLost.self))
        #expect(press.lost.unopened == .startedLate)
        #expect("\(stopped)" == "WARNING: Your microphone took more than 2 s to start after you pressed the key, so the first part of what you said was not recorded. 1 word is held. No others were inserted or held.")
        #expect(!press.lost.interrupted)
        #expect(press.lost.scrolledOff == 0)
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.hold.held?.words == Transcript(typed: "a"))

        // The next press is heard the moment it is made, so its microphone is open for all
        // of it and it inserts, carrying the held words ahead of its own.
        rig.hold(speaking: [4, 5])
        #expect(try await rig.session().transcription.transcript.text == " b")
        #expect(engine.clips.last?.samples == [4, 5])
        #expect(rig.inputMethod.inserted == ["a b"])
    }

    /// The epic's contract, as one run: speech spoken into a press appears in that
    /// press's clip, whatever the loop is doing at the time. [LAW:behavior-not-structure]
    /// It asserts the audio each session was given and the text each one inserted - not
    /// which actor ran what, which is how the loop keeps the promise and not the promise.
    ///
    /// The run is the one that was reported from live use: a press says a sentence, and
    /// while that sentence is still being inserted the speaker starts the next utterance and
    /// presses the key again. The insert is held where a real one waits for the app to
    /// answer. Held at a gate rather than for a duration: a loop that only kept its words
    /// when the app answered fast enough would be the same bug wearing a stopwatch.
    /// [LAW:no-ambient-temporal-coupling]
    ///
    /// What the second press needs is for its key-down to be handled while the insert is
    /// still running, because that is where the microphone opens now: a key-down queued
    /// behind the insert would open the microphone after the words it was pressed for had
    /// been said, and the clip would show it. Every sample of the second utterance is in
    /// the second clip and none of the first is, which is both halves of the promise.
    @Test func everyWordSpokenIntoAPressMadeDuringAnInsertIsInThatPressesClip() async throws {
        let sentence = "the quick brown fox jumps over the lazy dog"
        // Each press is spoken in a sample value of its own, so a clip says which press's
        // words it is holding and speech that landed in the wrong one cannot pass for the
        // right one. Nothing is spoken between them: the microphone is shut there, and a
        // test that fed it would be describing a Mac that does not exist.
        let said = [Float](repeating: 1, count: AudioClip.sampleCount(for: 0.5))
        let andThen = [Float](repeating: 2, count: AudioClip.sampleCount(for: 0.8))
        let engine = FakeTranscriber { clip in Transcript(typed: clip.samples.contains(1) ? sentence : "b") }
        let rig = try await Rig(hearing: engine)
        rig.inputMethod.hold()

        rig.hold(speaking: said)
        await rig.until { rig.inputMethod.holding == 1 }
        #expect(rig.inputMethod.inserted.isEmpty)

        rig.hold(speaking: andThen)
        #expect(rig.inputMethod.inserted.isEmpty)

        rig.inputMethod.letGo()
        #expect(try await rig.session().transcription.transcript.text == sentence)
        #expect(try await rig.session().transcription.transcript.text == "b")
        #expect(engine.clips.map(\.samples) == [said, andThen])
        #expect(rig.inputMethod.inserted == [sentence, "b"])
    }

    /// A blocked chord has nothing to hear, so it is the one outcome that could
    /// be ready before an earlier press's.
    /// It waits its turn all the same: outcomes are reported in the order the presses
    /// came, whatever each one costs.
    @Test func aBlockedChordIsReportedAfterAnEarlierPressStillBeingHeard() async throws {
        let gate = Gate()
        let rig = try await Rig(transcriber: {
            FakeTranscriber { _ in
                await gate.wait()
                return Transcript(typed: "a")
            }
        })
        rig.hold()
        await gate.changed.settled { gate.waiting == 1 }
        rig.blockedHold()
        gate.open()
        let first = await rig.report()
        let second = await rig.report()
        #expect(try first.get().transcription.transcript.text == "a")
        guard case .usedAsModifier(landed: 0, standing: 0, discarded: 0) = second else { Issue.record("a blocked chord is never dictation, so it is reported as neither a session nor a failure"); return }
    }

    /// What the app awaits before it quits. A surface that went while a session was still in
    /// flight would lose words the speaker has already said. The session is held at the
    /// engine with nothing inserted yet, so a `finish` that did not wait is caught by the
    /// empty list of inserts - and by the report not having landed, which is the other half
    /// of what `finish` promises.
    @Test func finishReturnsOnlyAfterASessionStillInFlightHasInsertedAndBeenReported() async throws {
        let gate = Gate()
        let rig = try await Rig(transcriber: {
            FakeTranscriber { _ in
                await gate.wait()
                return Transcript(typed: "a")
            }
        })
        rig.hold()
        await gate.changed.settled { gate.waiting == 1 }
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(!rig.reported.raised)
        gate.open()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == ["a"])
        #expect(rig.reported.raised)
    }

    /// The other half of the same contract, at the loop: `press(.ended)` puts the session
    /// on the queue before it returns, so a `finish` with nothing awaited between it and
    /// the key-up is still owed that session's wait. What this pins is that guarantee, not
    /// the window it closed - after submission became synchronous there is no window left
    /// here to reach, and a test that claimed to reproduce one would be claiming more than
    /// it does. [LAW:behavior-not-structure]
    @Test func finishRightAfterAKeyUpWaitsForThatPressWithNothingAwaitedInBetween() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.hold()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == ["a"])
        #expect(rig.reported.raised)
    }

    /// The session's own line, which the app's log reads. Where the words went is read off
    /// what was performed, so the app the input method says it reached is named, and not the
    /// one that happened to be in front at key-down.
    @Test func aSessionsLineNamesTheAppTheWordsReachedNotTheOneInFront() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.inputMethod.reaching("com.apple.Safari")
        rig.hold()
        #expect(try await rig.session().description.hasSuffix("1 insert into com.apple.Safari, 0 words that may have been inserted"))
    }

    /// Each press is heard expecting the vocabulary of the mode whose chord began it, and its
    /// report names that mode: two modes pressed in turn, each decode told its own terms.
    @Test func aPressOnAModesChordDecodesExpectingThatModesTerms() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "a") }
        let rig = try await Rig(hearing: engine)
        rig.hold(in: Self.notes)
        let first = await rig.pressReport()
        #expect(first.mode == Self.notes)
        _ = try first.outcome.get()
        rig.hold()
        #expect(await rig.pressReport().mode == Rig.dictation)
        #expect(engine.expected == [Self.notes.vocabulary, .empty])
    }

    /// A press whose engine refused the mode's vocabulary is reported in that mode, so the
    /// record says whose terms to cut.
    @Test func aFailedPressIsReportedInTheModeItBeganIn() async throws {
        let rig = try await Rig(hearing: FakeTranscriber(refusing: { _ throws(VocabularyError) in throw .tooLong(tokens: 300, limit: 224) }) { _ in Transcript(typed: "a") })
        rig.hold(in: Self.notes)
        let report = await rig.pressReport()
        #expect(report.mode == Self.notes)
        #expect(throws: Dictation.Failed.self) { try report.outcome.get() }
    }

    private static let notes = Mode(name: "notes", chord: KeyChord(modifiers: .rightCommand),
                                    vocabulary: Vocabulary([try! Vocabulary.Term("Brynleigh Fryslie"), try! Vocabulary.Term("Kubernetes")]))

    /// Nothing said is a session that performed nothing, and a destination it never had
    /// is left unsaid rather than rendered as an empty one.
    @Test func aSessionThatPerformedNothingNamesNoDestination() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "") })
        rig.hold()
        #expect(try await rig.session().description.hasSuffix("0 inserts, 0 words that may have been inserted"))
    }

    @Test func anEngineThatFailsIsReportedAndTheNextPressInserts() async throws {
        let failing = Mutex(true)
        let rig = try await Rig(hearing: FakeTranscriber { _ throws(TranscriptionFailure) in
            if failing.withLock({ $0 }) { throw .engine(NoEngine()) }
            return Transcript(typed: "a")
        })
        rig.hold()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(engineFailed(stopped.soleCause, with: NoEngine.self))
        #expect(stopped.landed == 0)
        #expect(failureLine(stopped) == "Your last dictation was not placed: NoEngine(). No words of this dictation were inserted or held.")
        failing.withLock { $0 = false }
        rig.hold()
        _ = try await rig.session()
        #expect(rig.inputMethod.inserted == ["a"])
    }

    /// An input method that refuses stops the session with what was done, and the next press
    /// lands the refused words with its first insert, ahead of its own.
    @Test func aRefusedInsertIsReportedAndTheNextPressCarriesItsWords() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.soleCause as? InsertFailure == .refused(.noTextFieldHasFocus))
        #expect(stopped.landed == 0)
        #expect(failureLine(stopped) == "\(Refusal.noTextFieldHasFocus)")
        rig.inputMethod.refusing(nil)
        rig.hold(speaking: [4])
        _ = try await rig.session()
        #expect(rig.inputMethod.inserted == ["a b"])
        #expect(rig.hold.held == nil)
    }

    /// Every way an insert can fail leaves the panel saying so, and keeps every word it
    /// carried. Words at no cursor wait for one to take them. Words that may have landed -
    /// handed to an app that had not taken them, or sent with no answer - are not offered
    /// to a cursor, since that is the one way to type them twice, and stand until the person
    /// places them with one ask or dismisses them.
    @Test(arguments: failedInserts)
    func aFailedInsertHoldsEveryWordItCarried(failed: FailedInsert) async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "hello there") })
        rig.inputMethod.refusing(failed.failure)
        rig.hold()
        let stopped = try #require(await rig.report().failure as? PressStopped)
        #expect(stopped.landed == 0)
        #expect(stopped.standing == (failed.mayHaveLanded ? 2 : 0))
        let kept: Held = failed.mayHaveLanded
            ? .unaccounted(part("hello there", "\(failed.failure)")) : .unplaced(part("hello there", "\(failed.failure)"))
        #expect(rig.hold.held == kept)
        #expect(rig.store.kept == kept)
        rig.inputMethod.refusing(nil)
        rig.dictation.cursorArrived()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == (failed.mayHaveLanded ? [] : ["hello there"]))
        #expect(rig.hold.held == (failed.mayHaveLanded ? kept : nil))
        rig.dictation.insertHeld()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == ["hello there"])
        #expect(rig.hold.held == nil)
        #expect(rig.store.kept == nil)
    }

    /// Words that may have landed are let go of when the person dismisses them.
    @Test(arguments: failedInserts.filter(\.mayHaveLanded))
    func wordsThatMayHaveLandedAreDismissed(failed: FailedInsert) async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "hello there") })
        rig.inputMethod.refusing(failed.failure)
        rig.hold()
        _ = await rig.report()
        rig.hold.dismiss()
        rig.inputMethod.refusing(nil)
        rig.dictation.insertHeld()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.hold.held == nil)
        #expect(rig.store.kept == nil)
    }

    /// Words held, then words of a press whose insert carrying both may have landed, all stand.
    @Test func anInsertThatMayHaveLandedKeepsTheHeldWordsItCarried() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        let notYetTaken = NotYetTaken(characters: 3, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.hold(speaking: [4])
        _ = await rig.report()
        #expect(rig.hold.held == .unaccounted(part("a b", "\(notYetTaken)")))
    }

    /// An ask whose insert is refused leaves every word as words no cursor took, which the next
    /// cursor is offered.
    @Test func anAskThatIsRefusedLeavesTheWordsForTheNextCursor() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        let notYetTaken = NotYetTaken(characters: 1, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.dictation.insertHeld()
        try await rig.dictation.finish()
        #expect(rig.hold.held == .unplaced(part("a", "\(Refusal.noTextFieldHasFocus)")))
        rig.inputMethod.refusing(nil)
        rig.dictation.cursorArrived()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == ["a"])
        #expect(rig.hold.held == nil)
    }

    /// An ask made while an insert of the held words is on its way is taken in its own turn:
    /// that insert's landing does not settle the words that may have landed, which it never
    /// carried, and until it is answered the store still says they may have been typed.
    @Test func anAskDuringAnInsertPlacesWhatThatInsertDidNotCarry() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        let notYetTaken = NotYetTaken(characters: 1, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold(speaking: [4])
        _ = await rig.report()
        rig.inputMethod.refusing(nil)
        rig.inputMethod.hold()
        rig.dictation.cursorArrived()
        await rig.until { rig.inputMethod.holding == 1 }
        rig.dictation.insertHeld()
        #expect(rig.store.kept == .unaccounted(part("a b", "LowTalker ended while inserting held words, so they may have been typed")))
        rig.inputMethod.letGo()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == [" b", "a"])
        #expect(rig.hold.held == nil)
        #expect(rig.store.kept == nil)
    }

    /// An ask made as a press begins is let go, and words that may have landed still stand for
    /// one made once it ends.
    @Test func anAskAsAPressBeginsIsLetGo() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        let notYetTaken = NotYetTaken(characters: 1, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(nil)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([4])
        rig.dictation.insertHeld()
        rig.keyUp()
        _ = try await rig.session()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == [" b"])
        #expect(rig.hold.held == .unaccounted(part("a", "\(notYetTaken)")))
        rig.dictation.insertHeld()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == [" b", "a"])
    }

    /// An ask vouches for the words that may have landed as the person saw them: an insert
    /// queued ahead of it whose own words may have landed folds them in, and the ask is let go
    /// rather than type those a second time.
    @Test func anAskIsLetGoWhenWhatMayHaveLandedChangesBeforeItsTurn() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        let notYetTaken = NotYetTaken(characters: 1, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold(speaking: [4])
        _ = await rig.report()
        rig.inputMethod.hold()
        rig.dictation.cursorArrived()
        await rig.until { rig.inputMethod.holding == 1 }
        rig.dictation.insertHeld()
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.inputMethod.letGo()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.hold.held == .unaccounted(part("a b", "\(notYetTaken)")))
    }

    /// A second ask made before the first is answered vouches for what the first set out to
    /// insert, so when the first's words may have landed, the second is let go and inserts
    /// nothing, though the same words stand under the same warning.
    @Test func anAskMadeAgainBeforeTheFirstIsAnsweredIsLetGo() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        let notYetTaken = NotYetTaken(characters: 1, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.hold()
        rig.dictation.insertHeld()
        await rig.until { rig.inputMethod.holding == 1 }
        rig.dictation.insertHeld()
        rig.inputMethod.letGo()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.asked == 2)
        #expect(rig.hold.held == .unaccounted(part("a", "\(notYetTaken)")))
    }

    /// An ask let go places nothing, though by its turn words a cursor is offered are held:
    /// two asks queued behind an insert vouch for the same words, the first takes them, and
    /// when its insert is refused the words it carried wait for a cursor.
    @Test func anAskLetGoPlacesNothing() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.notYetTaken(NotYetTaken(characters: 1, into: "com.apple.TextEdit")))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold(speaking: [4])
        _ = await rig.report()
        rig.inputMethod.hold()
        rig.dictation.cursorArrived()
        await rig.until { rig.inputMethod.holding == 1 }
        rig.dictation.insertHeld()
        rig.dictation.insertHeld()
        rig.inputMethod.letGo()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.asked == 4)
        #expect(rig.hold.held == .unplaced(part("a b", "\(Refusal.noTextFieldHasFocus)")))
    }

    /// Held words the person dismisses while an insert carrying only them is on its way stay
    /// dismissed when its answer says they may have landed: nothing is held, and no warning
    /// stands over nothing.
    @Test func wordsDismissedDuringAnInsertThatMayHaveLandedStayDismissed() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(.notYetTaken(NotYetTaken(characters: 1, into: "com.apple.TextEdit")))
        rig.inputMethod.hold()
        rig.dictation.cursorArrived()
        await rig.until { rig.inputMethod.holding == 1 }
        rig.hold.dismiss()
        rig.inputMethod.letGo()
        try await rig.dictation.finish()
        #expect(rig.hold.held == nil)
        #expect(rig.shown.held.last == .some(nil))
        #expect(rig.store.kept == nil)
        // Kept as words that may have been typed, so bringing them back offers them to no cursor.
        #expect(rig.store.state == HoldState(dismissed: .unaccounted(part("a", "\(NotYetTaken(characters: 1, into: "com.apple.TextEdit"))"))))
    }

    /// Nothing said is no part of what is held.
    @Test func blankWordsAreNoPartOfTheHold() {
        #expect(Held.Part(words: Transcript(words: []), warning: "w") == nil)
        #expect(Held.Part(words: Transcript(typed: " "), warning: "w") == nil)
    }

    /// A cursor that arrives while a press is open offers it nothing: the press places what
    /// is held ahead of its own words, into the app those go to.
    @Test func aCursorArrivingDuringAPressLeavesTheHeldWordsToIt() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(nil)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.dictation.cursorArrived()
        rig.speak([4])
        rig.keyUp()
        _ = try await rig.session()
        #expect(rig.inputMethod.inserted == ["a b"])
    }

    /// Words dismissed are let go of: a cursor arriving after is offered nothing.
    @Test func dismissedWordsAreNotOffered() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.hold.dismiss()
        rig.inputMethod.refusing(nil)
        rig.dictation.cursorArrived()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.shown.held == [nil, .unplaced(part("a", "\(Refusal.noTextFieldHasFocus)")), nil])
        #expect(rig.store.kept == nil)
    }

    /// Words dismissed come back in one step, as they were held, and are offered again.
    @Test func dismissedWordsComeBack() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        let held = Held.unplaced(part("a", "\(Refusal.noTextFieldHasFocus)"))
        rig.hold.dismiss()
        #expect(rig.hold.dismissed == held)
        #expect(rig.store.state == HoldState(dismissed: held))
        rig.dictation.bringBackDismissed()
        try await rig.dictation.finish()
        #expect(rig.hold.state == HoldState(held: held))
        #expect(rig.store.state == HoldState(held: held))
        rig.inputMethod.refusing(nil)
        rig.dictation.cursorArrived()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == ["a"])
        #expect(rig.hold.state == HoldState())
    }

    /// Words brought back go ahead of words held since, which were said after them.
    @Test func broughtBackWordsGoAheadOfWordsHeldSince() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.hold.dismiss()
        rig.hold(speaking: [4])
        _ = await rig.report()
        rig.dictation.bringBackDismissed()
        try await rig.dictation.finish()
        #expect(rig.hold.state == HoldState(held: .unplaced(part("a b", "\(Refusal.noTextFieldHasFocus)"))))
    }

    /// Words brought back ahead of words that may have landed join them, since words that may
    /// have landed come first and these were said before them.
    @Test func broughtBackWordsJoinWordsThatMayHaveLandedSince() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.hold.dismiss()
        let notYetTaken = NotYetTaken(characters: 2, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.hold(speaking: [4])
        _ = await rig.report()
        rig.dictation.bringBackDismissed()
        try await rig.dictation.finish()
        #expect(rig.hold.state == HoldState(held: .unaccounted(part("a b", "\(notYetTaken)"))))
    }

    /// A dismissal replaces the one before it.
    @Test func aDismissalReplacesTheOneBefore() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.hold.dismiss()
        rig.hold(speaking: [4])
        _ = await rig.report()
        rig.hold.dismiss()
        let latest = HoldState(dismissed: .unplaced(part(" b", "\(Refusal.noTextFieldHasFocus)")))
        #expect(rig.hold.dismissed == latest.dismissed)
        #expect(rig.store.state == latest)
    }

    /// Words dismissed while an insert carrying them is on its way are kept, as an end of the
    /// process would leave them, until it is answered, and once it lands nothing it typed
    /// comes back.
    @Test func wordsDismissedDuringAnInsertThatLandsDoNotComeBack() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(nil)
        rig.inputMethod.hold()
        rig.dictation.cursorArrived()
        await rig.until { rig.inputMethod.holding == 1 }
        let sent = Held.unaccounted(part("a", "LowTalker ended while inserting held words, so they may have been typed"))
        #expect(rig.store.state == HoldState(held: sent))
        rig.hold.dismiss()
        #expect(rig.store.state == HoldState(dismissed: sent))
        rig.inputMethod.letGo()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == ["a"])
        #expect(rig.hold.state == HoldState())
        #expect(rig.store.state == HoldState())
    }

    /// Words brought back while an insert is on its way come back once it is answered, so it
    /// places only the words it carried.
    @Test func wordsBroughtBackDuringAnInsertComeBackOnceItIsAnswered() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.hold.dismiss()
        rig.hold(speaking: [4])
        _ = await rig.report()
        rig.inputMethod.refusing(nil)
        rig.inputMethod.hold()
        rig.dictation.cursorArrived()
        await rig.until { rig.inputMethod.holding == 1 }
        rig.dictation.bringBackDismissed()
        #expect(rig.store.state == HoldState(held: .unaccounted(part(" b", "LowTalker ended while inserting held words, so they may have been typed")), dismissed: .unplaced(part("a", "\(Refusal.noTextFieldHasFocus)"))))
        rig.inputMethod.letGo()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == [" b"])
        #expect(rig.hold.state == HoldState(held: .unplaced(part("a", "\(Refusal.noTextFieldHasFocus)"))))
    }

    /// Words dismissed while an insert carrying them is on its way, and asked back, are placed
    /// by it: the bring-back waits for its answer, and finds nothing left to bring back.
    @Test func wordsDismissedAndBroughtBackDuringAnInsertArePlaced() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(nil)
        rig.inputMethod.hold()
        rig.dictation.cursorArrived()
        await rig.until { rig.inputMethod.holding == 1 }
        rig.hold.dismiss()
        rig.dictation.bringBackDismissed()
        #expect(rig.store.state == HoldState(dismissed: .unaccounted(part("a", "LowTalker ended while inserting held words, so they may have been typed"))))
        rig.inputMethod.letGo()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == ["a"])
        #expect(rig.hold.state == HoldState())
    }

    /// Words asked back while an insert whose words may have landed is on its way come back
    /// after its answer, joining its words as words said before them.
    @Test func wordsBroughtBackDuringAnInsertThatMayHaveLandedJoinItsWords() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.hold.dismiss()
        let notYetTaken = NotYetTaken(characters: 2, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.inputMethod.hold()
        rig.hold(speaking: [4])
        await rig.until { rig.inputMethod.holding == 1 }
        rig.dictation.bringBackDismissed()
        rig.inputMethod.letGo()
        _ = await rig.report()
        try await rig.dictation.finish()
        #expect(rig.hold.state == HoldState(held: .unaccounted(part("a b", "\(notYetTaken)"))))
    }

    /// Words asked back while a press is down come back once it is inserted, since the press's
    /// inserts would carry them amid its own words.
    @Test func bringingBackDuringAPressWaitsForItsKeyUp() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.hold.dismiss()
        rig.inputMethod.refusing(nil)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.dictation.bringBackDismissed()
        rig.speak([4])
        rig.keyUp()
        _ = try await rig.session()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == [" b"])
        #expect(rig.hold.state == HoldState(held: .unplaced(part("a", "\(Refusal.noTextFieldHasFocus)"))))
    }

    /// Words asked back once a press's key is up come back after its key-up insert, which
    /// carries none of them.
    @Test func bringingBackAsAPressIsInsertedWaitsForIt() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.hold.dismiss()
        rig.inputMethod.refusing(nil)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([4])
        rig.keyUp()
        rig.dictation.bringBackDismissed()
        _ = try await rig.session()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == [" b"])
        #expect(rig.hold.state == HoldState(held: .unplaced(part("a", "\(Refusal.noTextFieldHasFocus)"))))
    }

    /// The hold's log line counts words and never says them.
    @Test func theHoldsReadoutCountsWords() {
        #expect("\(HoldState())" == "nothing; dismissed: nothing")
        let state = HoldState(held: .unplaced(part(" there friend", "refused"), unaccounted: part("hello", "sent")), dismissed: .unaccounted(part("a", "u")))
        #expect("\(state)" == "3 words, 1 of which may have been typed, sent refused; dismissed: 1 word")
    }

    /// Words dismissed while an insert carrying them is on its way stay dismissed when that
    /// insert fails: only its own words are held.
    @Test func wordsDismissedDuringAFailingInsertStayDismissed() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.hold()
        rig.hold(speaking: [4])
        await rig.until { rig.inputMethod.holding == 1 }
        rig.hold.dismiss()
        rig.inputMethod.letGo()
        _ = await rig.report()
        #expect(rig.hold.held == .unplaced(part(" b", "\(Refusal.noTextFieldHasFocus)")))
        // The dismissed words were placed nowhere, so they come back to be offered.
        #expect(rig.hold.dismissed == .unplaced(part("a", "\(Refusal.noTextFieldHasFocus)")))
        rig.dictation.bringBackDismissed()
        try await rig.dictation.finish()
        #expect(rig.hold.held == .unplaced(part("a b", "\(Refusal.noTextFieldHasFocus)")))
    }

    /// Words that may have landed are not accounted for by a later insert that lands: the
    /// warning stands until the person dismisses it.
    @Test func aLaterLandingLeavesWordsThatMayHaveLandedUnaccounted() async throws {
        let engine = FakeTranscriber(confirming: { samples in
            Transcript(typed: samples.count >= 4 ? "hello there" : samples.count >= 2 ? "hello" : "")
        }) { _ in Transcript(typed: "hello there friend") }
        let rig = try await Rig(hearing: engine)
        let notYetTaken = NotYetTaken(characters: 5, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.hold.held != nil }
        rig.inputMethod.refusing(nil)
        rig.speak([3, 4])
        rig.keyUp()
        _ = try await rig.session()
        #expect(rig.inputMethod.inserted == [" there", " friend"])
        #expect(rig.hold.held == .unaccounted(part("hello", "\(notYetTaken)")))
    }

    /// Words an insert failed on are held beside a warning that says why, and what became of them:
    /// not inserted or not sent where the failure came before any cursor held them, and not to be
    /// said again where they may have landed. Only a take-back meets `wordsCannotBeTakenBack`, and
    /// moving to another app is told by the press it stopped.
    @Test(arguments: failedInserts.filter { ![.refused(.wordsCannotBeTakenBack), .refused(.dictationIsInAnotherApp)].contains($0.failure) })
    func heldWordsSayWhyAndWhatBecameOfThem(failed: FailedInsert) async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.inputMethod.refusing(failed.failure)
        rig.hold()
        _ = await rig.report()
        let warning = try #require(rig.hold.held?.warnings.first)
        #expect(warning.contains(failed.failure.reason), "\(warning)")
        let fates = failed.mayHaveLanded ? ["do not dictate"] : ["not inserted", "not sent"]
        #expect(fates.contains { warning.contains($0) }, "\(warning)")
    }

    /// A later failure whose words went nowhere is held beside a warning that stands, and
    /// when its words land the warning still stands.
    @Test func aWarningThatStandsOutlivesALaterRefusalAndItsLanding() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [1, 2, 3] ? "a" : " b") })
        let notYetTaken = NotYetTaken(characters: 1, into: "com.apple.TextEdit")
        rig.inputMethod.refusing(.notYetTaken(notYetTaken))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold(speaking: [4])
        _ = await rig.report()
        #expect(rig.hold.held == .unplaced(part(" b", "\(Refusal.noTextFieldHasFocus)"), unaccounted: part("a", "\(notYetTaken)")))
        #expect(rig.hold.held?.warnings == ["\(notYetTaken)", "\(Refusal.noTextFieldHasFocus)"])
        #expect(rig.hold.held?.allWords == Transcript(typed: "a b"))
        rig.inputMethod.refusing(nil)
        rig.dictation.cursorArrived()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == [" b"])
        #expect(rig.hold.held == .unaccounted(part("a", "\(notYetTaken)")))
    }

    /// Words held when the app ends are held again at its next launch, and offered to the
    /// cursor that arrives first.
    @Test func wordsHeldWhenTheAppEndsAreOfferedAfterItsNextLaunch() async throws {
        let store = FakeHeldStore()
        let before = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") }, keeping: store)
        before.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        before.hold()
        _ = await before.report()
        let held = Held.unplaced(part("a", "\(Refusal.noTextFieldHasFocus)"))
        #expect(store.kept == held)
        let after = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: " b") }, keeping: store)
        #expect(after.shown.held == [held])
        after.dictation.cursorArrived()
        try await after.dictation.finish()
        #expect(after.inputMethod.inserted == ["a"])
        #expect(store.kept == nil)
    }

    /// A store that cannot be read at launch holds nothing, offers nothing, and says why.
    @Test func anUnreadableStoreHoldsNothingAndSaysWhy() async throws {
        let store = FakeHeldStore(keeping: .unplaced(part("a", "\(Refusal.noTextFieldHasFocus)")))
        let unreadable = store.spoil(why: "torn", movedTo: "/kept.json")
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "b") }, keeping: store)
        #expect(rig.hold.held == nil)
        #expect(rig.hold.unrestored == unreadable)
        rig.dictation.cursorArrived()
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted.isEmpty)
    }

    /// A write that fails is told and leaves what is held as it was, until a write succeeds.
    @Test func aFailedWriteIsToldAndTheWordsStayHeld() async throws {
        let store = FakeHeldStore()
        store.failing = .lost(why: "disk full")
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") }, keeping: store)
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        let held = Held.unplaced(part("a", "\(Refusal.noTextFieldHasFocus)"))
        #expect(rig.hold.held == held)
        #expect(rig.hold.unkept == .lost(why: "disk full"))
        #expect(rig.shown.unkept.contains(.lost(why: "disk full")))
        store.failing = nil
        rig.hold.dismiss()
        #expect(rig.hold.unkept == nil)
        #expect(store.written.last == HoldState(dismissed: held))
    }

    /// Held words that land while the write saying so fails are not offered after the next launch.
    @Test func wordsThatLandedWhileTheWriteFailedAreNotOfferedAgain() async throws {
        let store = FakeHeldStore()
        let before = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") }, keeping: store)
        before.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        before.hold()
        _ = await before.report()
        store.failing = .lost(why: "disk full")
        before.inputMethod.refusing(nil)
        before.dictation.cursorArrived()
        try await before.dictation.finish()
        #expect(before.inputMethod.inserted == ["a"])
        let after = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "b") }, keeping: store)
        #expect(after.hold.held == nil)
    }

    /// Held words handed to an app that may yet take them while the write saying so fails are
    /// not offered after the next launch, which would be the one way to type them twice.
    @Test func wordsThatMayHaveLandedWhileTheWriteFailedAreNotOfferedAgain() async throws {
        let store = FakeHeldStore()
        let before = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") }, keeping: store)
        before.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        before.hold()
        _ = await before.report()
        store.failing = .lost(why: "disk full")
        let notYetTaken = NotYetTaken(characters: 1, into: "com.apple.TextEdit")
        before.inputMethod.refusing(.notYetTaken(notYetTaken))
        before.dictation.cursorArrived()
        try await before.dictation.finish()
        #expect(before.hold.held == .unaccounted(part("a", "\(notYetTaken)")))
        let after = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "b") }, keeping: store)
        #expect(after.hold.held?.words.words.isEmpty ?? true)
    }

    /// Held words on their way to an app when the app ends are not offered after its next
    /// launch, since they may have been typed, and that launch says so and keeps them for the
    /// person to place.
    @Test func wordsOnTheirWayWhenTheAppEndsAreNotOfferedAgain() async throws {
        let store = FakeHeldStore()
        let before = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") }, keeping: store)
        before.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        before.hold()
        _ = await before.report()
        before.inputMethod.refusing(nil)
        before.inputMethod.hold()
        before.dictation.cursorArrived()
        await before.until { before.inputMethod.holding == 1 }
        let after = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "b") }, keeping: store)
        #expect(after.hold.held == .unaccounted(part("a", "LowTalker ended while inserting held words, so they may have been typed")))
        after.dictation.cursorArrived()
        try await after.dictation.finish()
        #expect(after.inputMethod.inserted.isEmpty)
        after.dictation.insertHeld()
        try await after.dictation.finish()
        #expect(after.inputMethod.inserted == ["a"])
        before.inputMethod.letGo()
        try await before.dictation.finish()
    }

    /// Held words an insert is refused for again, as they were before, are still kept once it
    /// is answered, not left as words that may have been typed.
    @Test func heldWordsRefusedAgainAreStillKept() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.dictation.cursorArrived()
        try await rig.dictation.finish()
        #expect(rig.store.kept == .unplaced(part("a", "\(Refusal.noTextFieldHasFocus)")))
    }

    /// A cursor that arrives while a press is open is offered what is held once that press
    /// ends, when the press placed nothing of its own. What a lapsed press heard is held
    /// behind what was, so the offer carries both.
    @Test func aCursorArrivingDuringAPressThatLapsesIsOfferedTheHeldWordsAfterIt() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip in Transcript(typed: clip.samples == [4, 5] ? " b" : "a") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.inputMethod.refusing(nil)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([4, 5])
        rig.dictation.cursorArrived()
        rig.dictation.press(.ended(.lapsed))
        let (stopped, _) = try #require(await rig.report().stopped(by: PressLapsed.self))
        // The earlier press's word is told by its own line, not as this one's.
        #expect("\(stopped)" == "WARNING: The hotkey stopped listening during your dictation. 1 word is held. No others were inserted or held.")
        try await rig.dictation.finish()
        #expect(rig.inputMethod.inserted == ["a b"])
        #expect(rig.hold.held == nil)
    }

    /// A press cut short that heard nothing tells nothing of its own as held, though words an
    /// earlier press left are, since no insert of it carried them.
    @Test func aCutPressThatHeardNothingDoesNotTellEarlierHeldWordsAsItsOwn() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { clip throws(TranscriptionFailure) in
            guard clip.samples == [1, 2, 3] else { throw .nothingSpoken(peak: 0, quiet: .none) }
            return Transcript(typed: "a b c")
        })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        rig.lapse(speaking: [0, 0])
        let (stopped, _) = try #require(await rig.report().stopped(by: PressLapsed.self))
        #expect(failureLine(stopped) == "WARNING: The hotkey stopped listening during your dictation. No words of this dictation were inserted or held.")
        #expect(rig.hold.held?.words == Transcript(typed: "a b c"))
    }

    /// A failed press is reported by its kind and with its cause in the clear: as readable in
    /// the log as a dictation that happened.
    @Test func aFailedPressIsReportedByKindWithItsCauseInTheClear() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ throws(TranscriptionFailure) in throw .engine(NoEngine()) })
        rig.hold()
        guard case .failed(let failed) = await rig.report() else { Issue.record("expected the press to fail"); return }
        #expect(failed.kind == "PressStopped(TranscriptionFailure)")
        #expect(failed.failure.account == Account(facts: "0 words inserted, 0 that may have been, 0 held, before: NoEngine()"))
    }

    /// The hold is the app's, not the loop's: a loop rebuilt over a new config offers what
    /// the old one could not place.
    @Test func heldWordsOutliveTheLoopThatHeldThem() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.inputMethod.refusing(.refused(.noTextFieldHasFocus))
        rig.hold()
        _ = await rig.report()
        try await rig.dictation.finish()
        let rebuilt = Dictation(
            capture: rig.capture, engine: { { FakeTranscriber { _ in Transcript(typed: "") } } }, turns: rig.turns,
            executor: Executor(insertingThrough: rig.inputMethod, clock: rig.clock.clock), field: rig.inputMethod, hold: rig.hold,
            sessions: rig.sessions, recovery: rig.recovery,
            report: { _ in }, showing: { _ in })
        rig.inputMethod.refusing(nil)
        rebuilt.cursorArrived()
        try await rebuilt.finish()
        #expect(rig.inputMethod.inserted == ["a"])
    }

    /// A press cut short while the model it is heard by is still loading waits for it, as a
    /// released one does: what it heard is what the hold keeps, so it is reported once heard.
    @Test func aPressCutShortWhileTheEngineLoadsWaitsForItAndHoldsWhatItHeard() async throws {
        let gate = Gate()
        let rig = try await Rig { await gate.wait(); return FakeTranscriber { _ in Transcript(typed: "a") } }
        rig.lapse()
        await gate.changed.settled { gate.waiting == 1 }
        #expect(!rig.reported.raised)
        gate.open()
        let (stopped, _) = try #require(await rig.report().stopped(by: PressLapsed.self))
        #expect(stopped.held == 1)
        #expect(rig.hold.held?.words == Transcript(typed: "a"))
    }

    /// The app quits, or is sent SIGTERM, mid-press: the hotkey comes down, which lapses the
    /// press, and the quit waits on `finish`. By the time it returns, what the press heard is
    /// in the store the next launch reads.
    @Test func aPressCutShortByAQuitLeavesItsWordsInTheStore() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.lapse(speaking: [1, 2, 3])
        try await rig.dictation.finish()
        #expect(rig.store.kept == .unplaced(part("a", "WARNING: The hotkey stopped listening during your dictation.")))
    }

    /// The chord was a typed key's modifier - Option held for a special character: the person
    /// was typing, so the press inserts nothing, holds nothing, and shows no warning. It is
    /// reported as what it was rather than as a failure, with the words it dropped counted.
    @Test func aPressUsedAsAModifierGetsOutOfTheWayAndIsNoFailure() async throws {
        let engine = FakeTranscriber { clip in Transcript(typed: clip.samples == [4, 5] ? " b" : "a") }
        let rig = try await Rig(hearing: engine)
        rig.usedAsModifier(speaking: [1, 2, 3])
        guard case .usedAsModifier(let landed, 0, let discarded) = await rig.report() else { Issue.record("expected a press used as a modifier"); return }
        #expect(landed == 0)
        #expect(discarded == 1)
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.hold.held == nil)
        // The next press is dictation as if it had never happened: nothing is carried ahead of it.
        rig.hold(speaking: [4, 5])
        #expect(try await rig.session().transcription.transcript.text == " b")
        #expect(rig.inputMethod.inserted == [" b"])
    }

    /// Words committed while the chord was down stay where they went in, and are counted; the
    /// words heard after them are dropped, not held, and nothing is shown for either.
    @Test func aPressUsedAsAModifierAfterCommitsCountsThemAndDropsTheRest() async throws {
        let engine = FakeTranscriber(confirming: { samples in Transcript(typed: samples.count >= 2 ? "hello there" : "") }) { _ in Transcript(typed: "hello there friend") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        await rig.until { rig.inputMethod.inserted == ["hello there"] }
        rig.dictation.press(.ended(.usedAsModifier))
        guard case .usedAsModifier(let landed, 0, let discarded) = await rig.report() else { Issue.record("expected a press used as a modifier"); return }
        #expect(landed == 2)
        #expect(discarded == 1)
        #expect(rig.inputMethod.inserted == ["hello there"])
        #expect(rig.hold.held == nil)
    }

    /// A chord used as a modifier with nothing said into it is a typed key and nothing else:
    /// no failure, and nothing held.
    @Test func aChordUsedAsAModifierWithNothingSaidHoldsNothing() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ throws(TranscriptionFailure) in
            throw .nothingSpoken(peak: 0, quiet: .none)
        })
        rig.usedAsModifier(speaking: [0, 0, 0])
        guard case .usedAsModifier(let landed, 0, let discarded) = await rig.report() else { Issue.record("expected a press used as a modifier"); return }
        #expect(landed == 0 && discarded == 0)
        #expect(rig.hold.held == nil)
    }

    /// [LAW:no-silent-failure] Two presses the speaker made identically, told apart by
    /// nothing but how listening stopped. The hotkey stops partway through the first, so
    /// what it captured runs to the stop and not to the release: it is reported as lapsed
    /// and held rather than inserted, because a fragment inserted into the user's editor
    /// arrives unmarked as a fragment and cannot be marked there. The second is released
    /// and inserts, carrying the held words ahead of its own.
    @Test func aPressTheHotkeyLapsedOutOfIsHeldAndTheNextPressCarriesIt() async throws {
        let engine = FakeTranscriber { clip in Transcript(typed: clip.samples == [4, 5] ? " b" : "a") }
        let rig = try await Rig(hearing: engine)

        rig.lapse(speaking: [1, 2, 3])
        let (stopped, _) = try #require(await rig.report().stopped(by: PressLapsed.self))
        #expect("\(stopped)" == "WARNING: The hotkey stopped listening during your dictation. 1 word is held. No others were inserted or held.")
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.hold.held?.words == Transcript(typed: "a"))

        rig.hold(speaking: [4, 5])
        #expect(try await rig.session().transcription.transcript.text == " b")
        #expect(rig.inputMethod.inserted == ["a b"])
    }

    /// The speaker held the key for longer than the ring retains. The ring overwrote the
    /// first of what was said with the last of it, but the engine had already heard every
    /// buffer as it landed, so the press is whole and inserts.
    @Test func aPressLongerThanTheRingRetainsIsHeardWholeAndInserts() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "a") }
        let rig = try await Rig(hearing: engine, retaining: 0.5)
        let said = [Float](repeating: 1, count: AudioClip.sampleCount(for: 0.8))
        rig.hold(speaking: said)
        #expect(try await rig.session().transcription.transcript.text == "a")
        #expect(engine.clips.last?.samples == said)
        #expect(rig.inputMethod.inserted == ["a"])
    }

    /// [LAW:no-silent-failure] The input device changed in the middle of a press - AirPods
    /// connecting mid-sentence, the everyday case. macOS stops the engine and capture
    /// launches a new one on the new device, and the speech in between is not captured by
    /// either. What the ring holds is the words before the change butted straight against
    /// the words after it, with nothing in the samples marking the join: ring positions
    /// advance only on capture, so the stretch that was lost left nothing behind, not even
    /// a hole. The audio on both sides is heard, and what it reads is held beside the loss
    /// rather than inserted, because what a splice transcribes to is a sentence - just not
    /// the one that was said.
    @Test func aPressTheInputDeviceChangedDuringIsHeardAcrossTheGapAndHeld() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "a") }
        let rig = try await Rig(hearing: engine)

        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        rig.changeDevice()
        rig.speak([3, 4])
        rig.keyUp()

        let (stopped, press) = try #require(await rig.report().stopped(by: SpeechLost.self))
        #expect(press.lost.interrupted)
        #expect(press.lost.scrolledOff == 0)
        #expect(stopped.held == 1)
        #expect(engine.clips.first?.samples == [1, 2, 3, 4])
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.hold.held == .unplaced(part("a", "WARNING: Your microphone restarted while you were dictating.")))

        // The next press is whole: it opens a microphone of its own and reaches back over
        // nothing, so the seam is behind it however close to it the key went down.
        rig.hold(speaking: [5, 6])
        #expect(try await rig.session().transcription.transcript.text == "a")
        #expect(engine.clips.last?.samples == [5, 6])
    }

    /// A device change that really took time is still only a splice: the head of the press
    /// was captured, so what it lost is its middle and nothing else.
    ///
    /// The reconnect is what the other splice tests leave out. They stamp the audio either
    /// side of the change as if no time passed, and a press that loses a third of a second
    /// to AirPods is the everyday shape of one. The distinction matters because the two
    /// losses are different sentences: this press is spliced, and telling its speaker the
    /// microphone was not open for it would be false - it was open, on time, and heard the
    /// first word.
    @Test func aPressSplicedAcrossARealReconnectIsNotAlsoReportedAsUnopened() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "a") }
        let rig = try await Rig(hearing: engine)

        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        rig.changeDevice()
        // The outage itself: real time in which no engine is running, so nothing is
        // captured over it and the positions either side of it are adjacent.
        rig.wait(0.3)
        rig.speak([3, 4])
        rig.keyUp()

        let (_, press) = try #require(await rig.report().stopped(by: SpeechLost.self))
        #expect(press.lost.interrupted)
        #expect(press.lost.unopened == nil)
        #expect(press.lost.scrolledOff == 0)
        #expect(press.lost.description == "Your microphone restarted while you were dictating")
    }

    /// [LAW:no-silent-failure] There is no microphone to open - the device cannot feed the
    /// pipeline - so the press is refused at the key and reported. A loop that carried on
    /// would hand the engine the empty clip a shut microphone leaves behind, and an empty
    /// clip transcribes exactly like a quiet room.
    ///
    /// The press is made without speaking into it, because there is nothing to speak into:
    /// with the microphone opening per press, a capture with no working device has no
    /// engine at all rather than a failed one.
    @Test func aPressWithNoMicrophoneToOpenIsReportedNotHeardAsSilence() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "a") }
        let rig = try await Rig(hearing: engine)
        rig.hardware.failingToLaunch = BadBuffer()
        rig.refusedHold()
        let failure = try #require(await rig.report().failure as? NoMicrophone)
        guard case .failed(let error) = failure else { Issue.record("expected the capture's failure, got \(failure)"); return }
        #expect(error is BadBuffer)
        #expect(engine.clips.isEmpty)

        // The device comes back, and the next press opens a microphone and inserts.
        rig.hardware.failingToLaunch = nil
        rig.hold(speaking: [1, 2])
        #expect(try await rig.session().transcription.transcript.text == "a")
        #expect(rig.inputMethod.inserted == ["a"])
    }

    // MARK: - what a press's microphone delivered

    /// [LAW:nothing-unseen] Every press's report carries what its microphone delivered, so a
    /// press that was heard says through which input, how much and how loud.
    @Test func aHeardPressReportsWhatItsMicrophoneDelivered() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.hold(speaking: [0.5, -0.25])
        let report = await rig.pressReport()
        #expect(try report.outcome.get().transcription.transcript.text == "a")
        #expect(report.opened?.capture == CapturedAudio.Reading(inputs: [FakeHardware.microphone], samples: 2, peak: 0.5, firstSample: .zero))
        #expect(report.microphone == "\"Device 1\" (device 1, 48000 Hz, 1 channel, heard on channel 1) delivered 0.0 s (2 samples) peaking at -6.0 dBFS, the first 0 ms after the key went down")
    }

    /// The press the ticket was filed for: the microphone opened and delivered nothing, and
    /// the record says so beside the refusal, rather than leaving nothing to read.
    @Test func aPressWhoseMicrophoneDeliveredNothingReportsItWithTheLoss() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.refusedHold()
        let report = await rig.pressReport()
        let (_, lost) = try #require(report.outcome.stopped(by: SpeechLost.self))
        #expect(lost.lost.unopened == .noAudio)
        #expect(report.opened?.capture == CapturedAudio.Reading(inputs: [FakeHardware.microphone], samples: 0, peak: 0, firstSample: nil))
        #expect(report.microphone == "\"Device 1\" (device 1, 48000 Hz, 1 channel, heard on channel 1) delivered nothing after the key went down")
    }

    /// A press refused before any microphone opened has no reading, and its record says that
    /// beside the reason it was refused.
    @Test func aPressRefusedBeforeItsMicrophoneOpenedReportsNoReading() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.hardware.failingToLaunch = BadBuffer()
        rig.refusedHold()
        let report = await rig.pressReport()
        #expect(report.outcome.failure is NoMicrophone)
        #expect(report.opened == nil)
        #expect(report.microphone == "no microphone opened for it")
        #expect(report.record == "microphone: no microphone opened for it")
    }

    /// A press made after the model failed to load is refused at its key-down, before its
    /// microphone opens, so nothing the person goes on to say is heard and then dropped.
    @Test func aPressNoEngineCanHearIsRefusedBeforeItsMicrophoneOpens() async throws {
        struct LoadFailed: Error {}
        let rig = try await Rig(engine: { () throws(EngineUnavailable) -> Dictation.Engine in throw EngineUnavailable(LoadFailed()) })
        rig.refusedHold()
        let report = await rig.pressReport()
        #expect((report.outcome.failure as? EngineUnavailable)?.cause is LoadFailed)
        #expect(report.opened == nil)
        #expect(rig.hardware.engines.isEmpty)
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.shown.activities == [.refused(why: "LoadFailed()"), .idle])
    }

    /// [LAW:no-silent-failure] The engine failed under an open press - a driver going down
    /// mid-sentence, with no device change and nothing to recover onto before the key came
    /// up. The microphone was gone for the tail of the press, so what the ring holds ends
    /// somewhere inside the sentence, and a fragment that transcribes fluently is the one
    /// thing that must not be inserted: what was heard before the failure is held instead.
    ///
    /// This is the door the loop's own `.stopped`/`.failed` branches used to hold open.
    /// They are gone: a press that lost its microphone is held because its audio comes back
    /// partial, the same as any other loss, so the report rests entirely on capture marking
    /// it - which is what this press checks.
    @Test func aPressWhoseMicrophoneFailedMidHoldIsHeldInsteadOfInserted() async throws {
        let engine = FakeTranscriber { clip in Transcript(typed: clip.samples == [3, 4] ? " b" : "a") }
        let rig = try await Rig(hearing: engine)

        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1, 2])
        rig.hardware.live.onFailure(BadBuffer())
        rig.keyUp()

        let (stopped, press) = try #require(await rig.report().stopped(by: SpeechLost.self))
        #expect(press.lost.unopened == .stopped)
        #expect(!press.lost.interrupted)
        #expect(stopped.held == 1)
        #expect(rig.inputMethod.inserted.isEmpty)
        #expect(rig.hold.held?.words == Transcript(typed: "a"))

        // The failed engine was let go with the press, so the next one opens a microphone
        // of its own rather than finding capture wedged on the engine that died.
        rig.hold(speaking: [3, 4])
        #expect(try await rig.session().transcription.transcript.text == " b")
        #expect(rig.inputMethod.inserted == ["a b"])
    }

    /// The status item's activity: listening from key-down, transcribing from key-up, and
    /// idle once the outcome is reported, never before it.
    @Test func aPressShowsListeningThenTranscribingThenIdleOnceReported() async throws {
        let gate = Gate()
        let rig = try await Rig(hearing: FakeTranscriber { _ in await gate.wait(); return Transcript(typed: "a") })
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        #expect(rig.shown.activities == [.listening(heard: Transcript(words: []))])
        rig.speak([1, 2, 3])
        rig.keyUp()
        #expect(rig.shown.activities == [.listening(heard: Transcript(words: [])), .transcribing])
        gate.open()
        _ = try await rig.session()
        #expect(rig.shown.activities == [.listening(heard: Transcript(words: [])), .transcribing, .idle])
    }

    /// While the key is down, what the press's passes read is shown as they read it, and a
    /// pass that rereads the same words, however it times them, shows nothing again.
    @Test func aPressShowsWhatItsPassesReadWhileTheKeyIsDown() async throws {
        let engine = FakeTranscriber(reading: { heard in
            heard.count < 2 ? Transcript(words: [])
                : Transcript(words: [.init(text: " hello", time: 0...Double(heard.count), confidence: 0.9)])
        }) { _ in Transcript(typed: "hello") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.speak([1])
        rig.speak([2])
        rig.speak([3])
        rig.speak([4])
        await rig.until { engine.hearing == [1, 2, 3, 4] }
        await rig.until { rig.shown.activities.last == .listening(heard: Transcript(typed: " hello")) }
        rig.keyUp()
        _ = try await rig.session()
        #expect(rig.shown.activities == [.listening(heard: Transcript(words: [])), .listening(heard: Transcript(typed: " hello")), .transcribing, .idle])
    }

    /// A press refused its microphone is shown refused from its key-down, before anything is
    /// said into it, never as listening, and its failure, once reported, leaves the loop idle.
    @Test func aPressRefusedItsMicrophoneIsShownRefusedWhileItsKeyIsDown() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.hardware.failingToLaunch = BadBuffer()
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        let refused = Dictation.Activity.refused(why: NoMicrophone.failed(BadBuffer()).account.facts)
        #expect(rig.shown.activities == [refused])
        rig.keyUp()
        #expect(await rig.report().failure is NoMicrophone)
        #expect(rig.shown.activities == [refused, .idle])
    }

    /// The chord pressed with Fn held and let go without a key typed under it begins no press:
    /// it shows no panel, down or up, opens no microphone, takes no turn of the engine, and
    /// surfaces nothing once it comes up. A chord over a held modifier was never dictation, so
    /// its outcome is neither a session nor a failure, and nothing reaches the menu to name it.
    @Test func aChordBlockedByAnotherKeySurfacesNothing() async throws {
        let engine = FakeTranscriber { _ in Transcript(typed: "a") }
        let rig = try await Rig(hearing: engine)
        rig.dictation.press(.blocked(Rig.dictation, by: [.function]))
        #expect(rig.shown.activities.isEmpty)
        #expect(rig.turns.reading.holds == 0)
        rig.keyUp()
        let report = await rig.pressReport()
        guard case .usedAsModifier(landed: 0, standing: 0, discarded: 0) = report.outcome else { Issue.record("a blocked chord is never dictation, so its outcome is neither a session nor a failure"); return }
        #expect(report.opened == nil)
        #expect(rig.hardware.engines.isEmpty)
        #expect(engine.clips.isEmpty)
        #expect(rig.shown.activities.isEmpty)

        // Let go and pressed alone, the chord is heard.
        rig.hold()
        #expect(try await rig.session().transcription.transcript.text == "a")
    }

    /// A blocked chord that turns out to be a typed key's modifier - Shift and Right Option
    /// held for a special character - was never dictation, so it turned nothing away and
    /// nothing is reported as failed.
    @Test func aBlockedChordUsedAsAModifierIsNoFailure() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.dictation.press(.blocked(Rig.dictation, by: [.leftShift]))
        rig.dictation.press(.ended(.usedAsModifier))
        guard case .usedAsModifier(landed: 0, standing: 0, discarded: 0) = await rig.report() else { Issue.record("expected a press used as a modifier"); return }
        #expect(rig.hold.held == nil)
        #expect(rig.shown.activities.isEmpty)
    }

    /// A press refused its microphone stays a failure when a key is typed under its chord:
    /// the microphone failed whatever the chord was for, and the report says so.
    @Test func aPressRefusedItsMicrophoneUsedAsAModifierIsStillItsFailure() async throws {
        let rig = try await Rig(hearing: FakeTranscriber { _ in Transcript(typed: "a") })
        rig.hardware.failingToLaunch = BadBuffer()
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        rig.dictation.press(.ended(.usedAsModifier))
        #expect(await rig.report().failure is NoMicrophone)
    }

    /// A press made while an earlier one is still on its way is shown listening, and the
    /// loop stays transcribing until the last outcome is reported.
    @Test func thePressBeingSpokenIsShownOverOneStillOnItsWay() async throws {
        let gate = Gate()
        let rig = try await Rig(hearing: FakeTranscriber { _ in await gate.wait(); return Transcript(typed: "a") })
        rig.hold()
        rig.dictation.press(.began(Rig.dictation, at: rig.now))
        #expect(rig.shown.activities == [.listening(heard: Transcript(words: [])), .transcribing, .listening(heard: Transcript(words: []))])
        rig.speak([4, 5])
        rig.keyUp()
        gate.open()
        _ = try await rig.session()
        _ = try await rig.session()
        #expect(rig.shown.activities == [.listening(heard: Transcript(words: [])), .transcribing, .listening(heard: Transcript(words: [])), .transcribing, .idle])
    }

    /// An activity logs without the words it carries, counting them as the transcript does.
    @Test func anActivityDescribesItselfWithoutTheWords() {
        #expect("\(Dictation.Activity.listening(heard: Transcript(typed: "hello there")))" == "listening, 2 words heard")
        #expect("\(Dictation.Activity.transcribing)" == "transcribing")
        #expect("\(Dictation.Activity.refused(why: "no microphone"))" == "refused: no microphone")
    }

    /// The word box over a press ended while the model loads, or after it failed, says nothing
    /// of the press and offers neither a click nor Insert for held words, so the box goes away
    /// at the key's release unless words are held; every other activity reads as the box always
    /// drew it.
    @Test func aPressWaitingOnTheLoadHasNoLineInTheBoxAndOffersNothing() {
        let preparing = EngineReadiness.preparing(.loading, since: Rig.origin)
        let failed = EngineReadiness.failed("no model")
        let ready = EngineReadiness.ready(.default, after: .seconds(2))
        typealias Box = Dictation.Activity.Box
        let heard = Transcript(typed: "hi")
        #expect(Dictation.Activity.transcribing.box(over: preparing) == Box(state: nil, offersClick: false, offersInsert: false))
        #expect(Dictation.Activity.transcribing.box(over: failed) == Box(state: nil, offersClick: false, offersInsert: false))
        #expect(Dictation.Activity.transcribing.box(over: ready) == Box(state: "Transcribing", offersClick: false, offersInsert: true))
        for readiness in [preparing, failed, ready] {
            #expect(Dictation.Activity.idle.box(over: readiness) == Box(state: nil, offersClick: true, offersInsert: true))
            #expect(Dictation.Activity.listening(heard: heard).box(over: readiness) == Box(state: "Listening", heard: heard, offersClick: false, offersInsert: false))
            #expect(Dictation.Activity.refused(why: "x").box(over: readiness) == Box(state: "Not listening", refusal: "x", offersClick: false, offersInsert: false))
        }
    }

    /// Copy takes every word held, those that may have landed first, without the whitespace the
    /// engine put before the first.
    @Test func copyTakesEveryHeldWordAsALine() throws {
        let landed = try #require(Held.Part(words: Transcript(typed: " may have"), warning: "may have landed"))
        let refused = try #require(Held.Part(words: Transcript(typed: " landed."), warning: "refused"))
        #expect(Held.unplaced(refused, unaccounted: landed).clipboardText == "may have landed.")
        #expect(Held.unaccounted(landed).clipboardText == "may have")
    }

    /// Copy is offered only with no press on its way, since a press on its way carries the held
    /// words in its own insert and a copy taken then could be pasted beside them.
    @Test func copyIsOfferedOnlyWithNoPressOnItsWay() {
        let heard = Transcript(typed: "hi")
        for readiness in [EngineReadiness.preparing(.loading, since: Rig.origin), .failed("no model"), .ready(.default, after: .seconds(2))] {
            #expect(Dictation.Activity.idle.box(over: readiness).offersCopy, "idle over \(readiness)")
            for activity in [Dictation.Activity.transcribing, .refused(why: "x"), .listening(heard: heard)] {
                #expect(!activity.box(over: readiness).offersCopy, "\(activity) over \(readiness)")
            }
        }
    }

    /// The icon is the press's while there is one and the engine's otherwise, except that a
    /// press ended before the engine is ready shows the wait it is in.

    @Test func theIconIsTheActivityOverTheEnginesReadiness() {
        let ready = EngineReadiness.ready(.default, after: .seconds(2))
        let preparing = EngineReadiness.preparing(.loading, since: Rig.origin)
        let failed = EngineReadiness.failed("no model")
        #expect(Dictation.Activity.idle.glyph(over: failed) == failed.statusGlyph())
        #expect(Dictation.Activity.idle.iconDescription(for: "L", over: failed) == failed.iconDescription(for: "L"))
        #expect(Dictation.Activity.listening(heard: Transcript(typed: "hi")).glyph(over: failed) == .symbol("waveform"))
        #expect(Dictation.Activity.listening(heard: Transcript(typed: "hi")).iconDescription(for: "L", over: preparing) == "L: listening")
        #expect(Dictation.Activity.refused(why: "no microphone").glyph(over: preparing) == .symbol("exclamationmark.triangle"))
        #expect(Dictation.Activity.refused(why: "no microphone").iconDescription(for: "L", over: ready) == "L: not listening")
        #expect(Dictation.Activity.transcribing.glyph(over: ready) == .symbol("text.cursor"))
        #expect(Dictation.Activity.transcribing.iconDescription(for: "L", over: ready) == "L: transcribing")
        #expect(Dictation.Activity.transcribing.glyph(over: preparing) == .symbol("hourglass"))
        #expect(Dictation.Activity.transcribing.iconDescription(for: "L", over: preparing) == "L: preparing the model")
        #expect(Dictation.Activity.transcribing.glyph(over: failed) == failed.statusGlyph())
    }
}
