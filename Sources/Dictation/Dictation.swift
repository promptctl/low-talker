import Foundation
import GrammaticalNumber
import Insertion
import LowTalkerCore
import Synchronization
import Uptime

/// The loop from a press of the hotkey to words at the cursor: key-down opens the microphone,
/// marking where the utterance begins on the ring, and the engine starts hearing it as it is
/// captured, committing words at the cursor as they are confirmed; key-up ends it and closes
/// the microphone again; and the rest of the transcript is inserted while the next press can
/// already begin.
///
/// [LAW:decomposition] Presses in, sessions out. The microphone, the engine and the
/// input method are values it is given, so the whole loop runs in a test
/// against a fake of each and the app's delegate only hands over the real ones. The
/// hotkey is not among them: it is fed `press`, and what starts it is not this loop's
/// concern. [LAW:composability]
///
/// [LAW:no-ambient-temporal-coupling] The engine hears each press after the press before
/// it, and each press's commits and its session are inserted on one serial queue, so two
/// presses in quick succession insert in the order they were spoken and never interleave,
/// however long the engine takes on either. Key-down and key-up reach this from the main queue, as the hotkey
/// hands them on.
///
/// With the microphone shut at rest, audio before the engine launches does not exist, so
/// a later launch is a longer head the microphone was not open for, and `beginSession`
/// reports that head. Held open at rest there is nothing to launch and the press is a mark
/// on a ring that is already turning. A press carries the moment its key went down and the
/// ring is read from there, so nothing already recorded is lost by arriving late. Sessions
/// are inserted on this same actor, so the insert awaits the input method's answer rather
/// than holding the actor for it: a press made in the middle of an insert is marked on the
/// ring when it is made.
@MainActor
public final class Dictation {
    /// One press the speaker ended, done: where it went, what was heard, how long after
    /// key-up, and what was inserted. An utterance with nothing said in it is a session
    /// that performed nothing, not a failure.
    ///
    /// [LAW:types-are-the-program] A press the hotkey stopped during never reaches one of
    /// these, and neither does one whose audio the ring could not hand over whole; those
    /// are reported as stopped by `PressLapsed` and `SpeechLost`. What is left is the press this
    /// type says it is: one the speaker ended, heard from every sample it covered.
    public struct Session: Sendable, CustomStringConvertible {
        public let press: PressKind
        public let transcription: Transcription
        /// From the key coming up to the transcript: `keyUpDelivery`, then the engine's share.
        public let keyUpToTranscript: Duration
        /// From the key coming up to this loop being told it had: the input method's hop to
        /// the app and the main queue's wait behind it, which `keyUpToTranscript` includes.
        public let keyUpDelivery: Duration
        /// What the press's hold put off of the engine's served callers.
        public let displaced: EngineHold.Displaced
        public let performed: [Executor.Performed]
        /// The words in its inserts that may have landed, which stand in the hold, or among the
        /// dismissed when the person dismissed them on their way.
        public let standing: Int

        /// The session in numbers, without the words: they are what the user
        /// dictated, and each surface decides for itself whether to show them.
        /// [LAW:one-source-of-truth] The app's log line is this, and
        /// where the words went is read off what was performed rather than off the app
        /// that happened to be in front at key-down: the person may have moved before the
        /// first words were ready. Every insert after the first goes only to the app the first
        /// went to, so the first names the one app all of them went to.
        public var description: String {
            let destination = performed.first.map { " into \($0.into.rawValue)" } ?? ""
            let quiet = transcription.quiet
            let room = quiet.room.map { String(format: "%.1f dBFS", 20 * log10($0)) } ?? "none heard"
            return "heard \(counted(transcription.transcript.words.count, "word", "words")) in a \(press) past \(String(format: "%.1f", quiet.letGo)) s of quiet (room \(room), \(String(format: "%.1f", quiet.refusedAsRoom)) s refused as room, \(counted(quiet.transients.count, "transient", "transients")) refused, the longest sounding \(String(format: "%.2f", quiet.transients.longest)) s) \(Int(keyUpToTranscript / .milliseconds(1))) ms after key-up (\(transcription.finalPass ? "a final pass" : "no final pass"), delivered \(Int(keyUpDelivery / .milliseconds(1))) ms after it; \(displaced)), \(counted(performed.count, "insert", "inserts"))\(destination), \(counted(standing, "word that may have been inserted", "words that may have been inserted"))"
        }
    }

    /// One press, done: how it came out, what it showed while the key was down, and what its
    /// microphone delivered for it.
    ///
    /// [LAW:nothing-unseen] Every press reaches `report` as one of these, in the order the
    /// presses came, whether it was inserted, refused, heard nothing, or was never dictation:
    /// the record of a press that captured nothing says which input it was, how much arrived
    /// and how loud, so the record alone says why.
    public struct Report: Sendable {
        /// How a press came out.
        ///
        /// [LAW:types-are-the-program] A press that was never dictation is neither a session
        /// nor a failure: nothing went wrong, and nobody is told anything went wrong.
        public enum Outcome: Sendable {
            case session(Session)
            /// The chord was a typed key's modifier, so the press was never dictation and
            /// nothing heard past its inserts is held or shown. `landed` is how many of its words were committed
            /// while the chord was down, `standing` how many are in its inserts that may have
            /// landed, and `discarded` how many heard after them were dropped.
            case usedAsModifier(landed: Int, standing: Int, discarded: Int)
            /// The person threw the press away with Escape: what it put at the cursor was taken
            /// back and nothing of it is held, offered or shown. A press whose words could not all
            /// be taken back is `failed` instead, as `CancelLeftWords`.
            case cancelled(Cancelled)
            case failed(Failed)
        }

        /// The mode whose chord began the press, whatever came of it.
        public let mode: Mode
        public let outcome: Outcome
        /// Nil for a press refused before a microphone opened for it, which its outcome
        /// says the reason for.
        public let opened: Opened?

        /// A press the microphone opened for: what it showed while the key was down, the passes
        /// the engine failed to read once its decode was over, none when it read every one, and
        /// what the microphone delivered for it.
        public struct Opened: Sendable {
            public let duringPress: DuringPress
            public let unread: Partial.Unread?
            public let capture: CapturedAudio.Reading
            /// What the press's words land after and how much of it the engine was told: nil when the
            /// field was never read, since the press had no engine or ended before its read.
            public let following: Following?
            /// What the press showed of its words not yet committed, as marked text, and how it ended.
            public let preview: Preview
            /// How many characters of the field's own its inserts took the place of, however it
            /// ended, a cancel that put them back included, less those another ending put back over
            /// its marking: what `stillReplaced` is read from.
            let replaced: Int
        }

        /// How many characters of the field's own the press's inserts took the place of that are
        /// still gone: every one, less those a cancel put back. Nil for a press no microphone
        /// opened for, which inserted nothing.
        public var stillReplaced: Int? {
            // A take-back that did not happen is `failed`, as `CancelLeftWords`, and put nothing back.
            let restored = switch outcome {
            case .cancelled(let cancelled): cancelled.restored
            case .session, .usedAsModifier, .failed: 0
            }
            return opened.map { $0.replaced - restored }
        }

        /// What the microphone delivered, as the press's record says it.
        public var microphone: String {
            opened.map { "\($0.capture)" } ?? "no microphone opened for it"
        }

        /// [LAW:nothing-unseen] What the press's line says however the press came out: what it
        /// showed while the key was down, the passes the engine failed to read, so a press that
        /// failed counts them as one inserted does, how much of the field's text it followed,
        /// and what its microphone delivered. A failure is told by its facts alone: a reading's
        /// failure can carry the words, and the field's text is the person's.
        public var record: String {
            let microphone = "microphone: \(self.microphone)"
            return opened.map { opened in
                let unread = opened.unread.map { "\(counted($0.passes, "pass", "passes")) the engine failed to read, the latest as \($0.latest.account.facts)" } ?? "0 passes the engine failed to read"
                return "\(opened.duringPress), \(unread), \(opened.following.map(\.description) ?? "followed nothing, the field never read"), \(opened.preview); \(microphone)"
            } ?? microphone
        }
    }

    /// What a press showed in the field of its words not yet committed, as marked text, and how
    /// the last of it ended: counts and reasons, never the words. [LAW:nothing-unseen]
    public enum Preview: Sendable, Equatable, CustomStringConvertible {
        /// None was shown: the field shows none, for its reason, or no words waited to be committed
        /// while the press committed.
        case none(unshown: String?)
        /// The field showed `partials` passes, and the last ended so.
        case shown(partials: Int, ended: Ending)

        public enum Ending: Sendable, Equatable, CustomStringConvertible {
            /// The press's own words went in over it: the final transcript's, or a commit's.
            case replaced
            /// The press took it away, putting back `restored` characters of the field's own text it
            /// alone took the place of.
            case removed(restored: Int)
            /// The press's cancel took it back with its words.
            case takenBack
            /// The app ended it itself, keeping it as typed text, or keeping or dropping it unsaid.
            case endedByApp(keptAsTyped: Bool)
            /// It is still marked, and why.
            case leftMarked(String)

            public var description: String {
                switch self {
                case .replaced: "replaced by its words"
                case .removed(let restored): "taken away, \(counted(restored, "character", "characters")) of the field's own put back"
                case .takenBack: "taken back with its words"
                case .endedByApp(let typed): typed ? "ended by the app, kept as typed text" : "ended by the app, which did not say what it kept"
                case .leftMarked(let why): "left marked: \(why)"
                }
            }
        }

        public var description: String {
            switch self {
            case .none(let unshown?): "no preview, because \(unshown)"
            case .none(nil): "no preview, no words waiting to be committed"
            case let .shown(partials, ended): "a preview of \(counted(partials, "pass", "passes")), \(ended)"
            }
        }
    }

    /// What a press's words land after and how much of it its engine was told, in counts, never
    /// the text: it is the person's words.
    public struct Following: Sendable, Equatable, CustomStringConvertible {
        /// What the words land after, in characters: the field's text before the cursor and the
        /// held words the press's first insert carries ahead of its own, and how many of them the
        /// engine tells every pass, from the first word told to the end: nil while the engine has
        /// not been told them, as when it refused the vocabulary first. Or why the field gave no
        /// text, and then the press follows nothing, held words included, as one was heard before
        /// the field was read.
        public enum Before: Sendable, Equatable {
            case read(field: Int, held: Int, followed: Int?)
            case unread(NoTextBefore)
        }

        public let before: Before
        /// From key-down to the decode having its engine, to the press's turn on the loop's queue
        /// beginning, and to the field's answer: a late first pass is late by whichever came late.
        public let engine: Duration
        public let turn: Duration
        public let answered: Duration

        /// The same reading, the engine told `followed` characters of it: of a field that gave no
        /// text, it was told nothing.
        func told(_ followed: Int) -> Following {
            switch before {
            case let .read(field, held, _): Following(before: .read(field: field, held: held, followed: followed), engine: engine, turn: turn, answered: answered)
            case .unread: self
            }
        }

        public var description: String {
            let timed = "its engine there \(Int(engine / .milliseconds(1))) ms after key-down, its turn at \(Int(turn / .milliseconds(1))) ms"
                + " and the field's answer at \(Int(answered / .milliseconds(1))) ms"
            return switch before {
            case let .read(field, held, followed):
                "followed \(followed.map(String.init) ?? "none") of the \(counted(field + held, "character", "characters")) before its words"
                    + (held == 0 ? "" : ", \(held) of them held") + (followed == nil ? ", as the engine was not told them" : "") + ", \(timed)"
            case .unread(let why): "followed nothing before its words, because \(why), \(timed)"
            }
        }
    }

    /// What a press showed while the key was still down: the passes its decode had run, how
    /// long after the key went down the first of them read any words, and the confirmed
    /// words already committed at the cursor.
    public struct DuringPress: Sendable, CustomStringConvertible {
        public let passes: Int
        /// Passes that changed the punctuation of a word two passes had agreed on.
        public let repunctuated: Int
        /// [LAW:types-are-the-program] Absent when no pass before key-up read a word,
        /// which a short tap or a slow engine leaves - not a zero, which would say the
        /// words were there at once.
        public let firstWords: Duration?
        /// The inserts acknowledged before key-up, and the words they carried.
        public let commits: Int
        public let wordsCommitted: Int
        /// Absent when nothing was committed before key-up, for the reason `firstWords` is.
        public let firstCommit: Duration?

        public var description: String {
            let words = firstWords.map { "first words \(Int($0 / .milliseconds(1))) ms after key-down" } ?? "no words before key-up"
            let committed = firstCommit.map { "\(counted(commits, "commit", "commits")) of \(counted(wordsCommitted, "word", "words")), the first \(Int($0 / .milliseconds(1))) ms after key-down" } ?? "nothing committed before key-up"
            return "\(counted(passes, "pass", "passes")) during the press, \(repunctuated) repunctuating a settled word, \(words), \(committed)"
        }
    }

    /// One press as its decode unfolds: the partials counted as they come, the confirmed
    /// words handed out as runs to commit while the press is open, and what landed.
    ///
    /// What the press showed is read once, at key-up: a pass or a commit that ends after it
    /// changes nothing that is read again.
    private final class Streaming: Held.Owner {
        /// The confirmed words not yet handed out, and the words past them the press shows marked
        /// after them, within its composition, while it shows one.
        struct Run {
            let words: Transcript
            let showing: Executor.Showing?
            let since: Executor.Since
        }

        /// Where the press is: its key down, or ended, and how. [LAW:one-source-of-truth] The one
        /// record of how a press ended, which an Escape changes to cancelled until the press is
        /// reported, so whether it commits and what its runs are timed from are read off it.
        enum Phase {
            case open
            /// The key is down and its audio already lacks speech, so it commits nothing more. A
            /// loss never heals (`AudioCapture.missing`), so a press that has one never ends released.
            case lost
            /// The key is down and the app ended the press's composition itself, so it commits
            /// nothing more: what it kept may already hold the words heard past its commits.
            case compositionEnded(CompositionEnded)
            case ended(Ending)

            /// Whether its confirmed words are still committed: while the key is down and its
            /// audio whole, and after a release until the decode is over.
            var commits: Bool {
                switch self {
                case .open, .ended(.released): true
                case .lost, .compositionEnded, .ended(.cut), .ended(.usedAsModifier), .ended(.cancelled): false
                }
            }
        }

        /// What the field shows of the press's words not yet committed, as each answer said.
        struct Shown: Sendable {
            /// Passes the field showed.
            var partials = 0
            /// The marking the field shows now, as the press asked it, how many words it is, and the
            /// app whose client shows it; nil where it shows none.
            var standing: (marking: String, words: Int, into: BundleID)?
            /// Why the field shows the press none, once an answer said: none is asked again.
            var unshown: String?
            /// How its composition ended, once it did.
            var ended: Preview.Ending?
            /// What the app kept of a composition it ended: how many of the press's words, and
            /// whether as typed text.
            var kept: (words: Int, typed: Bool)?
            /// Characters of the field's own text an ending put back over the marked text.
            var restored = 0

            /// What an answer to a request carrying the composition said is marked now.
            mutating func answered(_ marked: Marked?, asked marking: Transcript?, into: BundleID) {
                switch marked {
                case .shown?:
                    partials += 1
                    standing = marking.map { ($0.text, $0.words.count, into) }
                case .cleared?: (standing, ended) = (nil, .replaced)
                // A marking the client did not report back was taken away, the earlier one with it.
                case .unshown(let reason)?: (standing, unshown, ended) = (nil, reason, partials == 0 ? ended : .removed(restored: 0))
                case .stranded(let length)?: (standing, ended) = (nil, .leftMarked("\(counted(length, "UTF-16 unit", "UTF-16 units")) still marked"))
                case nil: break
                }
            }

            /// What the press's record says of it. [LAW:no-silent-failure] Every ending says how it
            /// ended, so one still standing, or ended by no ending, is marked text left behind.
            var preview: Preview {
                partials == 0 ? .none(unshown: unshown)
                    : .shown(partials: partials, ended: standing == nil ? ended ?? .leftMarked("never taken away") : .leftMarked("never taken away"))
            }
        }

        private struct State {
            var passes = 0
            /// What the latest pass read, nothing before the first.
            var partial = Partial(confirmed: Transcript(words: []), tentative: Transcript(words: []), repunctuated: 0, unread: nil)
            var firstWords: Duration?
            var phase = Phase.open
            var cursor = ConfirmedCursor()
            /// The capture's reading of what the press's audio already lacks: nil until the
            /// microphone is open, and for a press refused before it was.
            var missing: (@MainActor @Sendable () -> CapturedAudio.Loss?)?
            /// The inserts that landed text, the press's commits.
            var performed: [Executor.Performed] = []
            var words = 0
            /// The app the press's requests went to, once one was answered: where every later one goes.
            var into: BundleID?
            /// Characters of the field's own text its requests took the place of, its marking's included.
            var replaced = 0
            var shown = Shown()
            var provenance = Provenance()
            var reported = false
            /// What the press's words land after and how much of it the engine was told, set by the
            /// decode once the field is read and again once the engine is told it.
            var following: Following?
        }

        /// The press's composition: what it shows marked in the field, under the id it mints as its
        /// key goes down, so every request it makes names the same one (`Composition`).
        let composition = Composition(id: UUID())

        /// What the press's inserts did with its words, from facts recorded as each is answered, so
        /// that cancelling it can take back exactly what it put at the cursor. What it failed to put
        /// there is the hold's to tell, by the press. [LAW:one-source-of-truth]
        struct Provenance: Sendable {
            /// What its inserts that landed put before the caret, its own words and the earlier
            /// dictation they carried, and what taking its own back leaves.
            var takeBack = TakeBack()
            /// Words in inserts that may have landed, the press's own and the earlier ones they
            /// carried: the hold stands them, as it does for any such insert.
            var standingWords = 0
            /// The press's own words no cursor took that the hold let go once the person threw it
            /// away: held or dismissed at the throw, and handed back by an insert after it.
            var forgotten = 0
        }

        /// Whether the person threw the press away. [LAW:one-source-of-truth] Read off its phase, so
        /// the hold and the loop's activity leave it out from the moment the loop knows.
        var cancelled: Bool {
            state.withLock { state in
                if case .ended(.cancelled) = state.phase { true } else { false }
            }
        }

        /// Whether the loop reported the press, which takes it from every path an Escape reaches.
        var reported: Bool {
            state.withLock(\.reported)
        }

        /// The loop reported the press: no Escape reaches it again.
        func report() {
            state.withLock { $0.reported = true }
        }

        /// [LAW:one-source-of-truth] The key event's own stamp, on the clock every insert is
        /// timed by: a key-down told late is timed from where the key went down, by every
        /// line that times from it.
        private let keyDown: HostTime
        /// What a pass is timed on: the clock the key events are stamped on.
        private let clock: HostClock
        private let state: Mutex<State>
        private let wake: AsyncStream<Void>.Continuation
        /// A wake for each pass, which may or may not have confirmed more words; ends when no
        /// more can come. The newest is all that is kept, since each run takes every word
        /// confirmed so far.
        let wakes: AsyncStream<Void>
        private let read: AsyncStream<Void>.Continuation
        /// A wake for each pass, for whoever shows what the press has read; ends with `wakes`.
        let reads: AsyncStream<Void>
        /// The press's turn on the loop's queue: waited for by its decode, begun by its commit.
        private enum Turn {
            case waiting([CheckedContinuation<Void, Never>])
            case begun
        }

        private let turn = Mutex(Turn.waiting([]))

        init(since keyDown: HostTime, on clock: HostClock) {
            self.keyDown = keyDown
            self.clock = clock
            state = Mutex(State())
            (wakes, wake) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
            (reads, read) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        }

        /// The press's turn on the loop's queue has begun, which is once every earlier press's
        /// words are placed: where the field is read for the text this press follows.
        func inTurn() {
            let waiting = turn.withLock { turn -> [CheckedContinuation<Void, Never>] in
                defer { turn = .begun }
                guard case .waiting(let waiting) = turn else { return [] }
                return waiting
            }
            for waiter in waiting { waiter.resume() }
        }

        /// Returns once the press's turn has begun, and at no other moment.
        /// [LAW:no-ambient-temporal-coupling] Cancelling the caller does not end the wait: the
        /// commit that begins the turn is queued before the decode that waits for it is made, and
        /// every operation queued runs, so the turn always comes.
        func turnBegun() async {
            await withCheckedContinuation { waiter in
                let begun = turn.withLock { turn in
                    guard case .waiting(let waiting) = turn else { return true }
                    turn = .waiting(waiting + [waiter])
                    return false
                }
                if begun { waiter.resume() }
            }
        }

        /// How long after key-down it is now.
        var sinceKeyDown: Duration {
            clock.now - keyDown
        }

        /// Everything the latest pass read, confirmed then tentative.
        var reading: Transcript {
            state.withLock { $0.partial.reading }
        }

        /// The passes the engine failed to read so far. Unlike what the press showed, read when
        /// asked: a pass the key came up during is a pass the decode ran for the press.
        var unread: Partial.Unread? {
            state.withLock { $0.partial.unread }
        }

        /// The text the latest pass read, without its timings: a pass that rereads the same
        /// words has read nothing new.
        var heard: Transcript {
            Transcript(typed: state.withLock { $0.partial.text })
        }

        /// The microphone is open, and `missing` reads what its audio already lacks.
        func hearing(missing: @escaping @MainActor @Sendable () -> CapturedAudio.Loss?) {
            state.withLock { $0.missing = missing }
        }

        /// What the press's words land after and how much of it the engine was told: nil until the
        /// field is read.
        var following: Following? {
            state.withLock { $0.following }
        }

        func followed(_ following: Following) {
            state.withLock { $0.following = following }
        }

        func heard(_ partial: Partial) {
            let now = clock.now
            state.withLock { state in
                state.passes += 1
                state.firstWords = state.firstWords ?? (partial.text.isEmpty ? nil : now - keyDown)
                state.partial = partial
            }
            wake.yield()
            read.yield()
        }

        /// The decode is over: nothing more is confirmed. What the transcript adds past the
        /// confirmed words is `rest`'s.
        func decoded() {
            wake.finish()
            read.finish()
        }

        /// The words confirmed since the last run, which are now this run's, or no run when
        /// nothing was said in them. [LAW:types-are-the-program] A pass need not confirm
        /// anything, and a wake can find its words already taken by the run before it; neither
        /// is a run, so the words held for the next run are never inserted on their own.
        ///
        /// While the key is down, audio the capture already knows is missing stops the
        /// commits: what is confirmed from then on reads a fragment, which is still heard and
        /// held at key-up with the loss beside it. Its commits end there, so what waits its turn
        /// behind them, kept speech read into held words, does not wait for the key to come up.
        /// From key-up on, how the press ended says.
        /// [LAW:no-silent-failure] An insert that fails stops nothing: its words are held, and
        /// the next run carries them.
        @MainActor func take() -> Run? {
            let missing = state.withLock { state -> (@MainActor @Sendable () -> CapturedAudio.Loss?)? in
                switch state.phase {
                case .open: state.missing
                case .lost, .compositionEnded, .ended: nil
                }
            }
            if let missing, missing() != nil {
                enter { phase in
                    switch phase {
                    case .open: .lost
                    case .lost, .compositionEnded, .ended: phase
                    }
                }
            }
            return state.withLock { state in
                // A press that commits nothing more has no run, so the key-down it is timed from is moot.
                let since: Executor.Since = switch state.phase {
                case .ended(.released(_, let keyUp, _)): .keyUp(keyUp)
                case .open, .lost, .compositionEnded, .ended: .keyDown(keyDown)
                }
                let commits = state.phase.commits
                let run = state.cursor.advance(through: commits ? state.partial.confirmed.words : [])
                // The words past those handed out, which the press shows marked after them while the
                // field shows what it is asked.
                let marking = state.cursor.past(state.partial.reading.words)
                let previews = commits && state.shown.unshown == nil
                // A marking of nothing, or of what the field shows already, asks nothing on its own:
                // what stands stays until words replace it or the press ends, since it may stand
                // over the selection it replaced, which only an ending puts back.
                let shows = previews && !marking.isBlank && marking.text != state.shown.standing?.marking
                // The composition is carried by a request that marks words or commits over marked
                // ones; with neither, the request is the insert it always was.
                let composing = shows || previews && state.shown.standing != nil
                // [LAW:one-source-of-truth] Nothing said is the transcript's test, the one the
                // executor refuses an insert by.
                return run.isBlank && !shows ? nil : Run(words: run, showing: composing ? Executor.Showing(marking, in: composition) : nil, since: since)
            }
        }

        /// What the transcript holds past every word already handed out as a run.
        func rest(of transcript: Transcript) -> Transcript {
            state.withLock { $0.cursor.advance(through: transcript.words) }
        }

        /// An insert of `words` of the press's landed at the cursor, carrying the held runs of
        /// `placed` ahead of them, in that order, and `showing` marked after them. The press's own
        /// are those words and the held ones the hold says it said, which is what it would take
        /// back; the rest it carried is delivered earlier dictation.
        func landed(_ placed: Placed, _ words: Transcript, showing: Executor.Showing?) {
            state.withLock { state in
                if let performed = placed.performed {
                    if !performed.landed.isEmpty { state.performed.append(performed) }
                    state.into = performed.into
                    state.replaced += performed.replaced?.count ?? 0
                    state.provenance.takeBack.landed(performed, carrying: placed.carried, then: words, of: self)
                    state.shown.answered(performed.marked, asked: showing?.marking, into: performed.into)
                }
                state.words += placed.words
            }
        }

        /// An insert failed. One that may have landed covers everything it carried, which stands;
        /// one that cannot have landed left its words with the hold, which tells them by the press,
        /// or let them go, for a press thrown away. One the app's ended composition answered stops
        /// the press's commits, and what it kept of the press's marking counts as the press's.
        func failed(_ unplaced: Unplaced) {
            state.withLock { state in
                if unplaced.failure.wordsMayHaveLanded { state.provenance.standingWords += unplaced.carried }
                state.provenance.forgotten += unplaced.forgotten
            }
            guard case .compositionEnded(let ended) = unplaced.failure else { return }
            state.withLock { state in
                let typed = if case .committed = ended.kept { true } else { false }
                state.shown.kept = state.shown.standing.map { ($0.words, typed) }
                (state.shown.standing, state.shown.ended) = (nil, .endedByApp(keptAsTyped: typed))
            }
            enter { phase in
                switch phase {
                case .open: .compositionEnded(ended)
                // Ended after key-up, by the commits that run on to the end of the decode.
                case .ended(.released): .ended(.cut(.compositionEnded(ended)))
                case .lost, .compositionEnded, .ended: phase
                }
            }
        }

        /// The press's composition the field shows, and the app showing it; nil where it shows none.
        var standing: TakeBack.Standing? {
            state.withLock { state in state.shown.standing.map { TakeBack.Standing(composition: composition, into: $0.into) } }
        }

        /// The app the press's requests went to, once one was answered.
        var into: BundleID? {
            state.withLock(\.into)
        }

        /// The press ended its composition: the field answered `marked` after the request ending it,
        /// which put back `restored` characters of the field's own text, or the request failed.
        func endedComposition(_ answered: Result<Marked?, InsertFailure>, restored: Int, by ending: Preview.Ending) {
            state.withLock { state in
                state.shown.standing = nil
                state.shown.ended = switch answered {
                case .success(.stranded(let length)?): .leftMarked("\(counted(length, "UTF-16 unit", "UTF-16 units")) still marked")
                case .success: ending
                case .failure(let failure): .leftMarked("the request to take it away failed: \(failure.account.facts)")
                }
                if case .success = answered { state.shown.restored += restored }
            }
        }

        /// What the press's record says of its marked text.
        var preview: Preview {
            state.withLock(\.shown.preview)
        }

        /// The words of the press at the cursor: its commits', and those the app kept as typed text
        /// of a composition it ended. [LAW:one-source-of-truth] Every count of the press's words
        /// reads these.
        var landedWords: Int {
            state.withLock { $0.words + ($0.shown.kept.map { $0.typed ? $0.words : 0 } ?? 0) }
        }

        /// The words of the press that may be at a cursor: those in its inserts that may have
        /// landed, and those of a composition the app ended without the input method keeping it.
        var standingWords: Int {
            state.withLock { $0.provenance.standingWords + ($0.shown.kept.map { $0.typed ? 0 : $0.words } ?? 0) }
        }

        /// `count` more of the press's words stand, held as words that may be at a cursor.
        func stood(_ count: Int) {
            state.withLock { $0.provenance.standingWords += count }
        }

        /// Characters of the field's own text the press's requests took the place of that no
        /// ending of its composition put back.
        var replacedCharacters: Int {
            state.withLock { $0.replaced - $0.shown.restored }
        }

        /// The hold let go of `count` of the press's words no cursor took, since the person threw it away.
        func forgot(_ count: Int) {
            state.withLock { $0.provenance.forgotten += count }
        }

        /// What this press knows of its own words.
        var provenance: Provenance {
            state.withLock { $0.provenance }
        }

        /// The inserts that landed, and the words they carried.
        var landed: (performed: [Executor.Performed], words: Int) {
            state.withLock { ($0.performed, $0.words) }
        }

        /// What the press showed while it was open, read at key-up.
        var duringPress: DuringPress {
            state.withLock { state in
                DuringPress(passes: state.passes, repunctuated: state.partial.repunctuated, firstWords: state.firstWords, commits: state.performed.count, wordsCommitted: state.words, firstCommit: state.performed.first?.acknowledged)
            }
        }

        /// How the press ended, once its key-up has said, and an Escape since may have changed.
        /// [LAW:no-ambient-temporal-coupling] Read at each point the press is placed or let go,
        /// so an Escape that lands between them is read at the next.
        var ending: Ending {
            switch state.withLock({ $0.phase }) {
            case .ended(let ending): ending
            case .open, .lost, .compositionEnded: preconditionFailure("a press is heard once its key-up has ended it")
            }
        }

        /// The key-up ended the press as `ending`, unless an Escape reached it first: a cancel
        /// stands. A press whose composition the app ended is cut short by it, unless the chord was
        /// a typed key's modifier, which no ending outranks either. A press that commits nothing
        /// more stops its commits here; its decode goes on to the end of its audio, and each pass is
        /// still shown, so what it hears past the commits is held. [LAW:no-silent-failure] An ending
        /// that is a cancel is one, so it says whether this threw the press away, as `cancel` does.
        func end(_ ending: Ending) -> Bool {
            if case .cancelled = ending { return cancel() }
            enter { phase in
                switch (phase, ending) {
                case (.ended(.cancelled), _): phase
                case (.compositionEnded, .usedAsModifier): .ended(.usedAsModifier)
                case (.compositionEnded(let ended), _): .ended(.cut(.compositionEnded(ended)))
                case (.open, _), (.lost, _), (.ended, _): .ended(ending)
                }
            }
            return false
        }

        /// The person threw the press away with Escape, whether its key is down or it is on its
        /// way: it commits nothing more, and whatever reads its ending next reads cancelled. Says
        /// whether this threw it away, and not an Escape before it.
        func cancel() -> Bool {
            switch enter({ _ in .ended(.cancelled) }) {
            case .ended(.cancelled): false
            case .open, .lost, .compositionEnded, .ended: true
            }
        }

        /// Moves the press to the phase `next` makes of the one it is in, in one locked step,
        /// and ends its commits when it no longer commits. Returns the phase it left.
        @discardableResult private func enter(_ next: (Phase) -> Phase) -> Phase {
            let (left, commits) = state.withLock { state in
                let left = state.phase
                state.phase = next(left)
                return (left, state.phase.commits)
            }
            if !commits { wake.finish() }
            return left
        }
    }

    /// A press's decode, begun at key-down: the transcription it came to, when, and what the
    /// press's hold put off. The hold is let go inside it the moment the transcription is out,
    /// so served callers wait for this press's engine and not for an earlier press's insert.
    private struct Decoded: Sendable {
        let transcription: Result<Transcription, Failed>
        let at: HostTime
        let displaced: EngineHold.Displaced
    }

    /// One insert the loop made: what was done, and how many words it carried, the held
    /// ones included.
    private struct Placed: Sendable {
        let performed: Executor.Performed?
        let words: Int
        /// What of the hold's it carried, and who said it.
        let carried: Held.Part?
    }

    /// One insert the loop made that failed: why, and how many words it carried, the held ones
    /// included.
    private struct Unplaced: Error {
        let failure: InsertFailure
        let carried: Int
        /// Of the words the press said, how many the hold let go, since the press was thrown away.
        let forgotten: Int
    }

    /// What key-down left for key-up: the mode its chord began it in, and the marks on the
    /// ring, the decode already hearing the press and the commits already queued behind it, or
    /// the reason nothing is hearing it: a press refused, or a chord blocked, which was no
    /// press at all.
    /// [LAW:types-are-the-program] One value, so an end can never find half a beginning.
    /// [LAW:one-source-of-truth] Key-up reads the mode here, so the press is reported in the
    /// mode its decode was told.
    private enum Press {
        case up
        case down(Mode, Open)
        case refused(Mode, Failed)
        case blocked(Mode)
    }

    private struct Open {
        let session: AudioCapture.StreamedSession
        let decode: Task<Decoded, Never>
        let streaming: Streaming
        /// What the latest failed insert of the commits was told, when none after it landed.
        let committing: Task<InsertFailure?, Never>
    }

    /// How a press that was heard ended. [LAW:types-are-the-program] Where the words past its
    /// commits go is the one thing an ending decides: the cursor, the hold, or nowhere.
    private enum Ending: Sendable {
        /// The key came up at `keyUp`, by its event's stamp, and this loop was told `delivery`
        /// after it.
        case released(PressKind, keyUp: HostTime, delivery: Duration)
        case cut(Cut)
        /// A key was typed while the chord was down, so the chord was that key's modifier and
        /// the person was typing, not dictating. Nothing past the commits is inserted, held, or
        /// shown: the person is not told anything about a keyboard they are using as intended.
        case usedAsModifier
        /// The person threw the press away with Escape. What it put at the cursor is taken back,
        /// what no cursor took is let go, and nothing is held, offered, or shown of it.
        case cancelled
    }

    /// Why a press's words past its commits are held rather than inserted. Each leaves the
    /// person something to see before the next insert carries the words: a press the hotkey
    /// stopped during, or audio with a stretch of the speech missing. [LAW:no-silent-failure]
    /// Words inserted at once would be in the person's editor before anything could say what
    /// they are.
    private enum Cut: Sendable {
        case lapsed
        case lost(CapturedAudio.Loss)
        /// The app ended the press's composition itself, keeping what it showed or not: what it
        /// kept may already hold the words heard past the press's commits, so they stand.
        case compositionEnded(CompositionEnded)

        /// What stopped the press, which the hold tells beside the words and the report tells
        /// beside what became of them.
        var cause: any WordFree {
            switch self {
            case .lapsed: PressLapsed()
            case .lost(let lost): SpeechLost(lost: lost)
            case .compositionEnded(let ended): ended
            }
        }

        /// Whether what the press heard past its commits may be at a cursor already, so it stands
        /// for the person rather than being offered: it may be among what the app kept. The
        /// insert the app's ending answered is the cut itself, so no earlier one is told beside it.
        var restMayHaveLanded: Bool {
            switch self {
            case .lapsed, .lost: false
            case .compositionEnded: true
            }
        }
    }

    /// A press the microphone opened for, until it is reported: what it showed while the key
    /// was down and what the microphone delivered, read then, and its streaming, which says
    /// what the decode failed to read once the decode is over.
    private struct Opening: Sendable {
        let duringPress: DuringPress
        let capture: CapturedAudio.Reading
        let streaming: Streaming

        var opened: Report.Opened {
            Report.Opened(duringPress: duringPress, unread: streaming.unread, capture: capture, following: streaming.following,
                          preview: streaming.preview, replaced: streaming.replacedCharacters)
        }
    }

    /// What key-up hands the queue: a press that was heard, or the outcome of one nothing heard.
    private enum Pending: Sendable {
        case heard(Heard)
        case unheard(Report.Outcome)
    }

    /// A press that was heard, handed to the queue: its commits, the decode that will say what
    /// was in it, and the press itself, which says how it ended.
    private struct Heard: Sendable {
        let decode: Task<Decoded, Never>
        let streaming: Streaming
        let committing: Task<InsertFailure?, Never>
    }

    private let capture: AudioCapture
    /// The engine a press decodes on, once it is resident: a press made while the model
    /// still loads waits here, and is inserted when it lands.
    public typealias Engine = @Sendable () async throws(EngineUnavailable) -> any Transcriber

    private let engine: @MainActor () throws(EngineUnavailable) -> Engine
    private let turns: EngineTurns
    private let executor: Executor
    /// [LAW:one-source-of-truth] The press is timed on the clock its inserts are acknowledged on,
    /// so no figure of a press subtracts a moment of one clock from a moment of another.
    var clock: HostClock { executor.clock }
    private let hold: Hold
    private let report: @Sendable @MainActor (Report) -> Void
    private let showing: @Sendable @MainActor (Activity) -> Void
    private var press: Press = .up
    /// What `showing` last heard.
    private var shown: Activity = .idle
    /// Presses heard, ended, and not yet reported, in the order they ended. A press nothing heard
    /// has nothing to transcribe, so it is not here and shows no panel on its way out.
    private var unreported: [Streaming] = []
    /// When a cursor last arrived while the open press was down, for the offer queued behind it.
    private var arrivedDuringPress: HostTime?
    /// Whether the person asked for the dismissed words back while the open press was down,
    /// for the bring-back queued behind it.
    private var broughtBackDuringPress = false
    /// The decode of the latest press, which the next press's decode waits out before it
    /// takes the engine. Nil until the first press.
    private var latestDecode: Task<Decoded, Never>?
    /// The loop's one turn: every commit, insert, offer and bring-back runs on it, and so does
    /// the hand-off of words read from kept speech, which is why it is given and not made here.
    private nonisolated let sessions: SerialQueue
    private let recovery: Recovery

    /// `engine` is asked at each key-down, before the microphone opens: it throws when no
    /// engine can hear the press, and the press is refused before anything is said into it.
    /// Otherwise it hands back the wait for the engine, so loading is not a state this loop
    /// has. `hold` keeps the words no cursor took, and every insert carries them
    /// ahead of its own. `turns` is the engine's owner, which every press holds from key-down
    /// until its transcript is out, so served callers wait for the speaker rather than the
    /// speaker for them. [LAW:dataflow-not-control-flow] `report` hears every press's
    /// outcome and what its microphone delivered on the main actor, in the order the presses came. `showing` hears the loop's
    /// activity each time it changes: a press beginning or ending, a pass reading the open
    /// press, an outcome reported. `sessions` is the loop's turn, shared with `recovery`, which
    /// keeps the speech of a press whose engine failed under it and hands the words it is read
    /// into to `hold` in that turn.
    public init(
        capture: AudioCapture,
        engine: @escaping @MainActor () throws(EngineUnavailable) -> Engine,
        turns: EngineTurns,
        executor: Executor,
        hold: Hold,
        sessions: SerialQueue,
        recovery: Recovery,
        report: @escaping @Sendable @MainActor (Report) -> Void,
        showing: @escaping @Sendable @MainActor (Activity) -> Void
    ) {
        self.capture = capture
        self.engine = engine
        self.turns = turns
        self.executor = executor
        self.hold = hold
        self.sessions = sessions
        self.recovery = recovery
        self.report = report
        self.showing = showing
    }

    /// [LAW:one-source-of-truth] Read off the open press, so a refused one is shown for as long
    /// as it is open, which a tap ends as its chord comes up, and the person learns it before speaking into it.
    /// A press the person threw away is not shown at all: it inserts nothing more, so nothing it
    /// does is theirs to see, and what is shown is what is still coming, which the next Escape
    /// throws away.
    private var activity: Activity {
        switch press {
        case .down(_, let open) where !open.streaming.cancelled: .listening(heard: open.streaming.heard)
        case .refused(_, let failed): .refused(why: failed.failure.account.facts)
        // A chord pressed over another held modifier is that modifier's own use, Shift and
        // Right Option for a special character, not dictation: it shows no panel, and once up
        // it names nothing in the menu either. An open press thrown away is only ever one whose
        // ending is still in delivery. [LAW:comments-carry-meaning]
        case .up, .blocked, .down: unreported.allSatisfy(\.cancelled) ? .idle : .transcribing
        }
    }

    /// The person threw away the dictation the box shows, with Escape or the circle, once the
    /// detector holds no press open: the press whose ending is still in delivery, or, once that is
    /// thrown away or with none open, every press on its way, which the box shows as one
    /// Transcribing. A refused press shows
    /// its refusal, so there is nothing to throw away. What each put at the cursor is taken back,
    /// and nothing of it is held, by its own path. Says how many presses it threw away that no
    /// Escape had before.
    /// [LAW:one-source-of-truth] Chosen off `press`, as `activity` is, so of the presses past the
    /// detector an Escape throws away what the box was showing. A press the detector holds open
    /// is newer than anything the box has shown yet, and `KeySteering.escape` gives it the Escape.
    func cancel() -> Int {
        let shown: [Streaming] = switch press {
        case .down(_, let open) where !open.streaming.cancelled: [open.streaming]
        case .refused: []
        case .up, .blocked, .down: unreported
        }
        let thrown = shown.filter { $0.cancel() }
        // The activity first, so what the hold shows as it lets go is drawn over what is still coming.
        show()
        thrown.forEach(threwAway)
        return thrown.count
    }

    /// The person threw `streaming` away: its words no cursor took leave the hold now, held or
    /// dismissed, in the turn the loop learns of it, so no one is offered them while it drains,
    /// and the press counts them for its report. [LAW:single-enforcer] Every throw passes here.
    private func threwAway(_ streaming: Streaming) {
        streaming.forgot(hold.forget(streaming))
    }

    /// Tells `showing` the activity when it differs from what it last heard. Every change
    /// passes through here, so a pass that read nothing new, or that read a press no longer
    /// open, shows nothing twice. [LAW:single-enforcer]
    private func show() {
        let now = activity
        guard now != shown else { return }
        shown = now
        showing(now)
    }

    /// Reports a press, and then shows that a heard one is no longer on its way. Whether a
    /// microphone opened is `opening`'s to say — nil for a press that heard nothing — and the
    /// report is built from it, so the press leaving `unreported` and its report are one value.
    /// [LAW:one-source-of-truth] The press learns it is reported here too, as it leaves the
    /// presses an Escape reaches, so what the hold reads off it is that membership.
    private func settle(_ mode: Mode, _ outcome: Report.Outcome, _ opening: Opening?) {
        report(Report(mode: mode, outcome: outcome, opened: opening?.opened))
        unreported.removeAll { $0 === opening?.streaming }
        opening?.streaming.report()
        show()
    }

    /// The hotkey's handler. The detector pairs every `began` or `blocked` with one `ended`, a
    /// lapse included, and this loop counts on that pairing rather than repairing it: a
    /// press out of order is a broken detector, not a session.
    ///
    /// Answers a refusal when the press that began was refused at key-down, so the hotkey does
    /// not latch a tap that nothing listens to. Every other transition answers nil.
    @discardableResult
    public func press(_ transition: HotkeyDetector.Transition) -> PressRefusal? {
        var refusal: PressRefusal?
        switch transition {
        case .began(let mode, let moment):
            guard case .up = press else { preconditionFailure("a press began while one was open; the detector pairs every began with an ended") }
            // First, so a served decode in flight is cancelled before the microphone opens,
            // and taken by every press, refused or not: a refused press lets go of it at once,
            // and a heard one when its decode stops. [LAW:dataflow-not-control-flow]
            let hold = turns.hold()
            let streaming = Streaming(since: moment, on: clock)
            do throws(Failed) {
                // The engine before the microphone, so a press nothing can hear is refused
                // before the person speaks into it. [LAW:no-silent-failure]
                let hearing: Engine
                do throws(EngineUnavailable) { hearing = try engine() } catch { throw Failed(error) }
                // Queued before the microphone opens, so the one failure left after it is
                // none: the commits take their turn behind every session before this press,
                // and the session after it takes its turn behind them.
                let committing: Task<InsertFailure?, Never>
                do throws(SerialQueueError) { committing = try sessions.submit { await self.commit(streaming) } } catch { throw Failed(error) }
                // The mark comes from the event's own stamp, so a key-down told late
                // marks the ring where the key went down. What it reaches
                // back over is the resting mode's to say: nothing behind a microphone that
                // opens here, and the look-back behind one held open since `start()`.
                let session: AudioCapture.StreamedSession
                do throws(NoMicrophone) { session = capture.stream(try capture.beginSession(at: moment)) } catch { throw Failed(error) }
                let decode = decode(session.audio, on: hearing, expecting: mode.vocabulary, into: streaming, releasing: hold)
                streaming.hearing { [capture] in capture.missing(from: session) }
                press = .down(mode, Open(session: session, decode: decode, streaming: streaming, committing: committing))
                // Each pass is shown on the main actor, where the press is read, until the
                // decode is over or the press stops.
                Task { for await _ in streaming.reads { show() } }
            } catch {
                // Nothing will be decoded, so the commits queued for it end at once.
                streaming.decoded()
                hold.release()
                press = .refused(mode, error)
                refusal = PressRefusal()
            }
            show()
        case .blocked(let mode, _):
            guard case .up = press else { preconditionFailure("a chord was blocked while a press was open; the detector pairs every began with an ended") }
            // No microphone and no turn of the engine: nothing is listening, so nothing is
            // taken from a served caller for it. The detector logs the blocked chord; nothing
            // in the app shows it. [LAW:no-silent-failure]
            press = .blocked(mode)
            show()
        case .ended(let ending):
            let told = clock.now
            // [LAW:one-source-of-truth] The key event's own stamp, as key-down's is: a key-up
            // told late is timed from where the key came up, by every figure timed from it.
            // A lapse had no key-up, and a chord used as a modifier inserts nothing to time
            // from one, so neither is given one.
            let released: (kind: PressKind, keyUp: HostTime)? = switch ending {
            case .released(let kind, let moment): (kind, moment)
            case .lapsed, .usedAsModifier, .cancelled: nil
            }
            let open = press
            press = .up
            if case .down(_, let down) = open { unreported.append(down.streaming) }
            // What there is to hear, or what came of a press nothing heard. One value, so a
            // press that was refused at key-down and one that was heard leave here by
            // the same path: the outcome is told inside the queued operation, which
            // is what makes it wait its turn instead of overtaking a session still
            // being inserted. [LAW:dataflow-not-control-flow]
            let mode: Mode
            let pending: Pending
            let opening: Opening?
            switch open {
            case .up:
                preconditionFailure("a press ended that never began; the detector pairs every ended with a began")
            case .refused(let began, let error):
                // The microphone or the engine failed whatever the chord turned out to be.
                mode = began
                pending = .unheard(.failed(error))
                opening = nil
            case .blocked(let began):
                // A chord pressed over another held modifier was the modifier's own use, Shift
                // and Right Option for a special character, not dictation: it opened no
                // microphone and heard nothing, so it is never a failure, whether or not a key
                // was typed under it. [LAW:types-are-the-program] A press that was never
                // dictation is neither a session nor a failure. [LAW:dataflow-not-control-flow]
                // One outcome, not a fork on whether a key landed.
                mode = began
                pending = .unheard(.usedAsModifier(landed: 0, standing: 0, discarded: 0))
                opening = nil
            case .down(let began, let down):
                mode = began
                // Read before the session ends, so it holds only what the press showed
                // while it was open.
                let duringPress = down.streaming.duringPress
                // The marks are closed and the microphone with them, however the press
                // ended, so a session left open cannot carry its beginning into the next
                // press's clip and cannot leave the device held after the key came up.
                // Its audio ends here too, which is what lets the decode finish.
                let end = capture.endSession(down.session)
                opening = Opening(duringPress: duringPress, capture: end.reading, streaming: down.streaming)
                // How the press ended, read once. [LAW:no-silent-failure] A hotkey that
                // stopped and audio the capture could not stream whole each cut the press
                // short, and a chord used as a modifier ends it as no dictation at all. Those
                // are asked first: a press the hotkey stopped during says so rather than
                // describing the clip it left behind, which was never the whole utterance
                // anyway. A microphone that was not there at all was refused at key-down, so
                // it never reaches here.
                let ended: Ending = switch (ending, released, end.lost) {
                case (.cancelled, _, _): .cancelled
                case (.usedAsModifier, _, _): .usedAsModifier
                case (_, nil, _): .cut(.lapsed)
                case (_, let released?, nil): .released(released.kind, keyUp: released.keyUp, delivery: told - released.keyUp)
                case (_, _?, let lost?): .cut(.lost(lost))
                }
                // A press cut short commits nothing more, and its decode hears it to the end of
                // its audio for the hold. What it already committed stays: the person watched
                // it arrive. Ended here on the main actor, where every run is taken, so a
                // pass the ended audio lets the engine finish is never committed.
                if down.streaming.end(ended) { threwAway(down.streaming) }
                pending = .heard(Heard(decode: down.decode, streaming: down.streaming, committing: down.committing))
            }
            // Once the press knows how it ended, so one thrown away is not shown on its way.
            show()
            do throws(SerialQueueError) {
                // Handed over before key-up returns, so a `finish` that comes next
                // cannot miss this press. Reported from inside the operation, so the
                // queue that orders the inserts orders the telling of it too, and a
                // drain that waited for the one has waited for the other.
                // [LAW:no-ambient-temporal-coupling] [LAW:single-enforcer]
                //
                // On the main actor, as `hear` is, so its last read of how the press ended and
                // `settle` are one stretch with no turn between them: an Escape is read by the
                // press, or lands after it has left `unreported`.
                try sessions.submit { @MainActor in
                    let outcome: Report.Outcome
                    switch pending {
                    case .heard(let heard):
                        do throws(Failed) { outcome = try await self.hear(heard) } catch { outcome = .failed(error) }
                    case .unheard(let unheard): outcome = unheard
                    }
                    self.settle(mode, outcome, opening)
                }
            } catch {
                // The operation reports its own outcome; only the queue's own refusal
                // to accept it reaches here, and then nothing will ever read the decode, so
                // it is stopped and lets go of the engine as it does. [LAW:no-silent-failure]
                if case .heard(let heard) = pending { heard.decode.cancel() }
                settle(mode, .failed(Failed(error)), opening)
            }
            arrivedDuringPress.map { offer(since: .cursorArrived($0)) }
            arrivedDuringPress = nil
            if broughtBackDuringPress { bringBack() }
            broughtBackDuringPress = false
        }
        return refusal
    }

    /// Returns once every session already begun has been inserted and reported.
    ///
    /// [LAW:no-ambient-temporal-coupling] A process that exits while a session is in flight
    /// loses words the speaker has already said. This is what a surface awaits before it
    /// goes, and the wait is on the sessions themselves rather than on a grace period long
    /// enough to probably cover them.
    public func finish() async throws(SerialQueueError) {
        try await sessions.drain()
    }

    /// Whether words are owed to a cursor: a press is open, or one that ended has inserts not yet
    /// acknowledged. A press puts its commits on the sessions queue at key-down and everything
    /// it inserts after goes behind them, so open, decoding and inserting are one fact, the
    /// queue's, readable from any thread. [LAW:one-source-of-truth]
    public nonisolated var owes: Bool { sessions.isBusy }

    /// Says when everything owed has settled, once a Return has `steered` the press: `landed` when
    /// every word the loop accepted reached a cursor, `notLanded` when some are held for want of
    /// one, or when the chord is still down and the press with it, so nothing would settle for as
    /// long as it takes the chord to come up and a keyboard held for that long is held for nothing.
    ///
    /// [LAW:no-ambient-temporal-coupling] The hotkey's delivery of a press it just ended is on
    /// the main queue ahead of this wait, so the wait is queued after the press's tail and not
    /// before it. The verdict is read off the hold, the one record of words that reached no cursor,
    /// so it cannot disagree with what the panel shows. [LAW:one-source-of-truth]
    public func settled(after steered: HotkeyDetector.Steered) async -> Settlement {
        switch steered {
        case .chordDown:
            return .notLanded
        case .ended, .nothingOpen:
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            do throws(SerialQueueError) { try await sessions.drain() } catch {
                // Draining from the main actor, which no operation runs on, cannot be a wait on itself.
                preconditionFailure("the loop's queue could not be drained from the main actor: \(error)")
            }
            return hold.held == nil ? .landed : .notLanded
        }
    }

    /// Hears the press while it is still going on: the session's audio is handed to the
    /// engine as it is captured, told to expect `vocabulary`, each pass is shown to
    /// `streaming`, and the transcript is what the engine makes of it once the key comes up
    /// and the audio ends.
    /// [LAW:one-type-per-behavior] A held press and a toggled one are heard the same way;
    /// how the press was made is the context's to say.
    ///
    /// [LAW:no-ambient-temporal-coupling] It takes the engine once the press before it has
    /// its transcript, so a press made while the last one's final pass is still to run
    /// cannot put its own passes ahead of it; its audio waits on the stream meanwhile.
    ///
    /// The hold ends with the transcript, whatever became of it: the insert that follows is
    /// not the engine's, and served callers wait for this press and no longer.
    ///
    /// [LAW:no-silent-failure] An engine that fails while the press waits on it leaves the press's
    /// audio unheard, which is all that is left of what was said: it is read to the end of the
    /// press and handed back in the failure as `PressUnheard`, for `hear` to keep, and not dropped
    /// with the stream. The hold is let go first, since there is no engine to serve anyone with.
    ///
    /// The press is heard following the text its words will land after: the field's before the
    /// cursor, then the held words its first insert carries ahead of its own. The field is read
    /// once the engine is there and the press's turn on the loop's queue has begun, so every
    /// earlier press's words are in it, and no insert the app asked for is on its way to the input
    /// method as it answers. The held words go in as heard, since fitting moves only where they
    /// begin and Whisper carries on from where they end. A field with no text to follow is
    /// heard as an empty one, and the press's record says why.
    /// [LAW:no-ambient-temporal-coupling]
    private func decode(_ audio: AsyncStream<AudioClip>, on hearing: @escaping Engine, expecting vocabulary: Vocabulary, into streaming: Streaming, releasing hold: EngineHold) -> Task<Decoded, Never> {
        let before = latestDecode
        let clock = clock
        let executor = executor
        let holding = self.hold
        let decode = Task {
            _ = await before?.value
            let engine: any Transcriber
            do throws(EngineUnavailable) { engine = try await hearing() } catch {
                let displaced = hold.release()
                var samples: [Float] = []
                for await clip in audio { samples += clip.samples }
                streaming.decoded()
                let unheard = PressUnheard(cause: error, speech: UnheardSpeech(said: .now, vocabulary: vocabulary.terms.map(\.text), samples: samples))
                return Decoded(transcription: .failure(Failed(unheard)), at: clock.now, displaced: displaced)
            }
            let engineThere = streaming.sinceKeyDown
            await streaming.turnBegun()
            let turnBegun = streaming.sinceKeyDown
            let field = await executor.textBefore()
            let answered = streaming.sinceKeyDown
            let held = holding.held?.words.text ?? ""
            // [LAW:dataflow-not-control-flow] One reading of the field makes both the text the
            // engine follows and what the record says of it, said as soon as it is read.
            let (following, landing): (String, Following.Before) = switch field {
            case .success(let field): (field + held, .read(field: field.count, held: held.count, followed: nil))
            case .failure(let why): ("", .unread(why))
            }
            let read = Following(before: landing, engine: engineThere, turn: turnBegun, answered: answered)
            streaming.followed(read)
            let transcription = await Result { () async throws(Failed) in
                do throws(TranscriptionFailure) {
                    let prompted = try await engine.prompted(expecting: vocabulary, following: following)
                    streaming.followed(read.told(prompted.followed))
                    return try await prompted.transcribe(audio) { streaming.heard($0) }
                } catch { throw Failed(error) }
            }
            streaming.decoded()
            return Decoded(transcription: transcription, at: clock.now, displaced: hold.release())
        }
        latestDecode = decode
        return decode
    }

    /// Commits a press's confirmed words as they come, each run as one insert, until its
    /// decode is over or the press stops committing. Runs in the press's turn on the
    /// queue, so the words land after every press before it and before every press after it.
    ///
    /// [LAW:no-silent-failure] An insert that fails leaves its words held and the press
    /// listening, and what it was told is what this returns, unless a later insert landed.
    /// Words that one could not account for stay the hold's to warn of.
    private func commit(_ streaming: Streaming) async -> InsertFailure? {
        streaming.inTurn()
        var unplaced: InsertFailure?
        for await _ in streaming.wakes {
            guard let run = streaming.take() else { continue }
            do throws(InsertFailure) {
                let placed = try await place(run.words, showing: run.showing, for: streaming, since: run.since)
                unplaced = placed.performed == nil ? unplaced : nil
            } catch {
                unplaced = error
            }
        }
        return unplaced
    }

    /// Places `words` for the press `streaming` hears, `showing` marked after them, and counts
    /// what became of them. [LAW:single-enforcer] Every insert a press makes passes here, its
    /// commits and what key-up leaves alike, so its counts of words landed and words that may have
    /// landed are of all of them, and what it shows marked is recorded from every answer.
    private func place(_ words: Transcript, showing: Executor.Showing? = nil, for streaming: Streaming, since: Executor.Since) async throws(InsertFailure) -> Placed {
        do throws(Unplaced) {
            let placed = try await place(words, showing: showing, by: streaming, into: streaming.into, since: since)
            streaming.landed(placed, words, showing: showing)
            return placed
        } catch {
            streaming.failed(error)
            throw error.failure
        }
    }

    /// Inserts what is held, then `words`, which `owner` said, as one insert, `showing` marked
    /// after them, into `bound`, the app the same dictation's requests went to.
    /// [LAW:single-enforcer] Every insert the loop makes passes through here, so held words land
    /// ahead of every word said after them, and a failed insert's words are held rather than lost.
    /// Throws as the executor does.
    private func place(_ words: Transcript, showing: Executor.Showing? = nil, by owner: (any Held.Owner)?, into bound: BundleID?,
                       since: Executor.Since) async throws(Unplaced) -> Placed {
        let carried = hold.sending()
        let offered = Transcript(words: (carried?.words.words ?? []) + words.words)
        do throws(InsertFailure) {
            let performed = try await executor.insert(offered, showing: showing, into: bound, since: since)
            // An insert of nothing is no proof a cursor takes words, so a warning stands.
            performed.map { _ in hold.landed() }
            return Placed(performed: performed, words: performed.map { _ in offered.words.count } ?? 0, carried: carried)
        } catch {
            let forgotten = hold.failed(words, by: owner, with: error)
            throw Unplaced(failure: error, carried: offered.words.count, forgotten: forgotten)
        }
    }

    /// A cursor was given focus, and what is held is offered to it, in its turn on the queue.
    /// An open press has its commits on the queue and not yet what key-up inserts, so an offer
    /// queued now could land between them: one that arrives then is queued behind the press's
    /// key-up, whose own insert carries what is held, so the offer is for a press that ends
    /// placing nothing. It is for words held when the cursor arrived: the cursor a person
    /// moves to mid-press arrives before the words refused there for it, and those are not
    /// typed into the app they moved to unless a cursor arrives after they are held.
    public func cursorArrived() {
        let arrived = clock.now
        switch press {
        case .down: arrivedDuringPress = hold.held.map { _ in arrived } ?? arrivedDuringPress
        case .up, .refused, .blocked: offer(since: .cursorArrived(arrived))
        }
    }

    /// The person asked for every held word at the cursor in front, saying the words that may
    /// have landed, as they stood when they asked, were not typed. The panel offers it only
    /// once a press is closed: one made as a press begins is let go, and the panel offers
    /// Insert again once the press is over.
    public func insertHeld() {
        let asked = clock.now
        let vouched = hold.standingGeneration
        switch press {
        case .down: Executor.log.notice("an ask to insert the held words came as a press began and was let go")
        case .up, .refused, .blocked:
            queue("an ask to insert the held words") {
                // [LAW:no-ambient-temporal-coupling] Taken in its own turn, once every insert
                // queued before it is answered, so none of those settles words it never carried
                // or leaves the store offering words on their way.
                guard await self.hold.asked(vouching: vouched) else {
                    return Executor.log.notice("an ask to insert the held words was let go: what may have landed was set anew before its turn")
                }
                // A failure is the hold's to show, and `place` has told it.
                _ = try? await self.place(Transcript(words: []), by: nil, into: nil, since: .asked(asked))
            }
        }
    }

    /// The person asked for the words they dismissed last back. A press's inserts carry what is
    /// held ahead of their own words, so words brought back amid them would land amid what it
    /// heard: they come back in their turn on the queue, after every press before. One asked
    /// while a press is down is queued at its key-up, since queued now it would take its turn
    /// between the press's commits and its key-up insert.
    public func bringBackDismissed() {
        switch press {
        case .down: broughtBackDuringPress = true
        case .up, .refused, .blocked: bringBack()
        }
    }

    private func bringBack() {
        queue("bringing back the dismissed words") { await self.hold.bringBack() }
    }

    /// Offers what is held to the cursor in front.
    private func offer(since: Executor.Since) {
        queue("an offer of the held words, for \(since.key.rawValue)") {
            // A failure is the hold's to show, and `place` has told it.
            _ = try? await self.place(Transcript(words: []), by: nil, into: nil, since: since)
        }
    }

    /// Runs `operation` in its turn on the queue.
    private func queue(_ what: String, _ operation: @escaping @Sendable () async -> Void) {
        do throws(SerialQueueError) {
            try sessions.submit(operation)
        } catch {
            // The queue refuses only a wait from inside itself, which the main actor is not.
            preconditionFailure("\(what) could not be queued: \(error)")
        }
    }

    /// What a decode heard past the commits `streaming` made: the transcript's rest, or what the
    /// passes during the press read when the decode failed.
    private func words(past streaming: Streaming, in decoded: Decoded) -> Transcript {
        switch decoded.transcription {
        case .success(let transcription): streaming.rest(of: transcription.transcript)
        case .failure: streaming.rest(of: streaming.reading)
        }
    }

    /// Throws a cancelled press away, as soon as its commits have drained.
    ///
    /// What it put at the cursor is taken back by one request through the executor, never through
    /// `place`, which would carry held words into it: the request replaces the stretch from its
    /// first word to the caret with the earlier dictation inside it, and puts back what those
    /// inserts went in over (`TakeBack`). What no cursor
    /// took of its own words the hold let go at the throw (`threwAway`), held or dismissed, since
    /// a cancel discards what is not in the field, and the report counts it. What was said past
    /// the commits is dropped, as for a chord that was a typed key's modifier. Words an insert
    /// may have landed stand with the hold's warning, and earlier dictation the press's inserts
    /// carried stays in the field: the report counts both.
    ///
    /// [LAW:no-silent-failure] A take-back that did not happen is a failure saying how many words
    /// stay at the cursor, and it is never retried: a second one could remove words that are not
    /// this dictation's.
    private func cancel(_ heard: Heard) async throws(Failed) -> Report.Outcome {
        let own = heard.streaming.provenance
        // The composition the field shows, which the take-back ends with the press's words.
        let standing = heard.streaming.standing
        // [LAW:one-source-of-truth] What the take-back did, which the counts are read off: none to
        // make, or the request and why the input method did not carry it out, if it did not.
        var tookBack: (request: TakeBack.Request, refused: InsertFailure?)?
        if let request = own.takeBack.request(ending: standing) {
            let answered = await Result { () async throws(InsertFailure) in try await executor.takeBack(request) }
            if standing != nil { heard.streaming.endedComposition(answered, restored: 0, by: .takenBack) }
            tookBack = switch answered {
            case .success: (request, nil)
            case .failure(let error): (request, error)
            }
        }
        let done: TakeBack.Request? = if case (let request, nil)? = tookBack { request } else { nil }
        // The engine's turn passes on only when the decode ends, so it is waited out, and what it
        // heard past the commits is counted as dropped.
        let dropped = words(past: heard.streaming, in: await heard.decode.value)
        let cancelled = Cancelled(
            takenBack: done?.words ?? 0, restored: done?.restoring.count ?? 0,
            earlierWordsLanded: own.takeBack.earlierWords,
            forgotten: own.forgotten,
            standing: own.standingWords, discarded: dropped.isBlank ? 0 : dropped.words.count)
        if case let (request, cause?)? = tookBack {
            throw Failed(CancelLeftWords(left: request.words, app: request.into, cause: cause, cancelled: cancelled))
        }
        return .cancelled(cancelled)
    }

    /// A failure that left the press's audio unheard, once that audio is kept, and any other
    /// failure as it was. What the press says is what became of the audio: kept to be read when
    /// an engine lands, or lost, with the reason, since a keep that failed is no keep.
    /// [LAW:no-silent-failure]
    private func keeping(_ failure: any Accounted) -> any Accounted {
        guard let unheard = failure as? PressUnheard else { return failure }
        do throws(UnheardFault) {
            try recovery.keep(unheard.speech)
            return AudioKept(cause: unheard.cause, seconds: unheard.speech.seconds, trouble: nil)
        } catch {
            return AudioKept(cause: unheard.cause, seconds: unheard.speech.seconds, trouble: error)
        }
    }

    /// Waits for the press's commits and its decode, then places what was heard and not yet
    /// committed: at the cursor for a press the speaker released, in the hold for one cut
    /// short, and nowhere for a chord that was a typed key's modifier. Every press waits for
    /// its decode, the model's load included, rather than cancelling it: the engine's turn
    /// passes on only when the decode ends, and a modifier press's report counts its words.
    ///
    /// [LAW:no-ambient-temporal-coupling] An Escape can cancel the press at any of its waits, so
    /// how it ended is read after each, before anything a cancel could not undo: after its
    /// commits, after its decode, before any word is held or speech kept, and after the one
    /// insert past that, whose words a cancel takes back.
    ///
    /// [LAW:no-silent-failure] Marked text the press leaves in the field is its failure, whatever
    /// else it came to, which that failure tells after it.
    private func hear(_ heard: Heard) async throws(Failed) -> Report.Outcome {
        let outcome = await Result { () async throws(Failed) in try await hearing(heard) }
        guard case .shown(_, .leftMarked(let why)) = heard.streaming.preview, let into = heard.streaming.into else { return try outcome.get() }
        let then: (any Accounted)? = if case .failure(let failed) = outcome { failed.failure } else { nil }
        throw Failed(PreviewLeftMarked(app: into, why: why, then: then))
    }

    /// Ends the press's composition where the field still shows it, before anything of the press is
    /// held: its marked text taken away, and the field's own text it alone took the place of put
    /// back over it (`TakeBack.ending`). What becomes of it is the press's to report.
    private func endComposition(of streaming: Streaming) async {
        guard let standing = streaming.standing else { return }
        let request = streaming.provenance.takeBack.ending(standing)
        let restored = request.takeBack?.restoring.count ?? 0
        let answered = await Result { () async throws(InsertFailure) in try await executor.end(request) }
        streaming.endedComposition(answered, restored: restored, by: .removed(restored: restored))
    }

    private func hearing(_ heard: Heard) async throws(Failed) -> Report.Outcome {
        let unplaced = await heard.committing.value
        // A cancelled press takes its words back as soon as its commits have drained, which is
        // when it is cancelled and not after a decode that may be loading a model.
        if case .cancelled = heard.streaming.ending { return try await cancel(heard) }
        let decoded = await heard.decode.value
        // [LAW:no-silent-failure] Whatever stopped the press, the report says how many of its
        // words are already at the cursor, how many may be, and how many the hold offers.
        func stopped(_ cause: PressStopped.Cause) -> Failed {
            Failed(PressStopped(landed: heard.streaming.landedWords, standing: heard.streaming.standingWords, held: hold.held?.offered?.count(by: heard.streaming) ?? 0, cause: cause))
        }
        // [LAW:single-enforcer] What the press heard and never sent is held here, and counted as
        // its own: at no cursor, or standing where it may be at one already. A press that heard
        // nothing more leaves the hold's warning on the words it already holds, which that
        // warning is about.
        func holdBack(_ rest: Transcript, warning: String, mayHaveLanded: Bool = false) {
            if rest.isBlank { return }
            if mayHaveLanded {
                hold.stand(rest, by: heard.streaming, warning: warning)
                heard.streaming.stood(rest.words.count)
            } else {
                heard.streaming.forgot(hold.heldBack(rest, by: heard.streaming, warning: warning))
            }
        }
        switch heard.streaming.ending {
        case .released(let press, let keyUp, let delivery):
            let transcription: Transcription
            switch decoded.transcription {
            case .success(let decodedTranscription): transcription = decodedTranscription
            case .failure(let failed):
                // [LAW:no-silent-failure] The decode failed, and what the passes during the hold
                // read past the commits is held, the words said after them missing.
                await endComposition(of: heard.streaming)
                let rest = heard.streaming.rest(of: heard.streaming.reading)
                holdBack(rest, warning: PressStopped.readingFailed)
                // The audio is kept whether or not a commit was refused.
                throw stopped(.reading(keeping(failed.failure), after: unplaced))
            }
            let rest = heard.streaming.rest(of: transcription.transcript)
            // The rest goes in over the press's composition, which leaves nothing marked; a rest of
            // nothing ends it, as any other ending does.
            let standing = heard.streaming.standing
            if rest.isBlank { await endComposition(of: heard.streaming) }
            let placing = await Result { () async throws(InsertFailure) in
                try await place(rest, showing: rest.isBlank ? nil : standing.map { Executor.Showing(Transcript(words: []), in: $0.composition) },
                                for: heard.streaming, since: .keyUp(keyUp))
            }
            // An Escape while the rest went in takes it back, and lets go of it if it is held.
            if case .cancelled = heard.streaming.ending { return try await cancel(heard) }
            let placed: Placed
            do throws(InsertFailure) { placed = try placing.get() } catch {
                await endComposition(of: heard.streaming)
                throw stopped(.insert(error))
            }
            // A rest of nothing leaves what the commits could not place where it was.
            if placed.performed == nil, let unplaced { throw stopped(.insert(unplaced)) }
            return .session(Session(press: press, transcription: transcription, keyUpToTranscript: decoded.at - keyUp, keyUpDelivery: delivery, displaced: decoded.displaced, performed: heard.streaming.landed.performed, standing: heard.streaming.standingWords))
        case .usedAsModifier:
            // [LAW:types-are-the-program] The person was typing, so what the microphone heard
            // is not theirs to be shown and not theirs to be warned of: it is dropped, and the
            // report counts it. [LAW:nothing-unseen] A refused commit still names itself, since
            // words it carried are at no cursor whatever the chord turned out to be.
            await endComposition(of: heard.streaming)
            let dropped = words(past: heard.streaming, in: decoded)
            let discarded = dropped.isBlank ? 0 : dropped.words.count
            if let unplaced { throw stopped(.insert(unplaced)) }
            return .usedAsModifier(landed: heard.streaming.landedWords, standing: heard.streaming.standingWords, discarded: discarded)
        case .cancelled:
            // An Escape while the decode was waited on, read before anything of the press is held.
            return try await cancel(heard)
        case .cut(let cut):
            // What the decode heard past the commits, and what kept it from reading them: a failed
            // decode leaves what the passes during the hold read. Nothing spoken is nothing more
            // to hold rather than a failure.
            await endComposition(of: heard.streaming)
            let rest = words(past: heard.streaming, in: decoded)
            let unread: (any Accounted)?
            switch decoded.transcription {
            case .success: unread = nil
            case .failure(let failed):
                if case .nothingSpoken? = failed.failure as? TranscriptionFailure { unread = nil } else { unread = keeping(failed.failure) }
            }
            // Words a failed decode leaves are told as missing what was said after them, beside the cut.
            holdBack(rest, warning: unread == nil ? "\(cut.cause)" : "\(cut.cause) \(PressStopped.readingFailed)", mayHaveLanded: cut.restMayHaveLanded)
            throw stopped(.cut(cut.cause, after: cut.restMayHaveLanded ? nil : unplaced, unread: unread))
        }
    }
}

/// What became of a cancelled press's words, by count and never by the words: each ended in
/// exactly one place. [LAW:nothing-unseen]
public struct Cancelled: Sendable, Equatable, CustomStringConvertible {
    /// Its own words that had landed, taken back out of the field.
    public let takenBack: Int
    /// Characters of the field's own text the inserts taken back had replaced, put back.
    public let restored: Int
    /// Earlier dictation its inserts carried into the field: delivered, not this press's, so it stays.
    public let earlierWordsLanded: Int
    /// Its own words no cursor took, let go from the hold, held or dismissed.
    public let forgotten: Int
    /// Words in inserts that may have landed, its own and the earlier ones they carried: they stand with its warning, in the hold, or among the dismissed when the person dismissed them on their way.
    public let standing: Int
    /// What was said past the commits, dropped.
    public let discarded: Int

    public init(takenBack: Int, restored: Int, earlierWordsLanded: Int, forgotten: Int, standing: Int, discarded: Int) {
        self.takenBack = takenBack
        self.restored = restored
        self.earlierWordsLanded = earlierWordsLanded
        self.forgotten = forgotten
        self.standing = standing
        self.discarded = discarded
    }

    public var description: String {
        "\(counted(takenBack, "word", "words")) taken back, \(counted(restored, "replaced character", "replaced characters")) put back, "
            + "\(counted(forgotten, "held word", "held words")) let go, \(discarded) heard after the commits dropped; "
            + "\(counted(earlierWordsLanded, "earlier word delivered with its inserts stays", "earlier words delivered with its inserts stay")), "
            + "\(counted(standing, "word that may have landed stands", "words that may have landed stand"))"
    }
}

/// A cancelled press whose words at the cursor could not be taken back: the app in front would not
/// give them back, they are no longer where they were left, or the answer never came. Its other
/// words were still dealt with, as `cancelled` says.
///
/// [LAW:no-silent-failure] Says how many words stay, in which app, and why, and that nothing more
/// was done.
public struct CancelLeftWords: WordFree {
    /// The press's own words that landed, which the take-back was to remove.
    public let left: Int
    public let app: BundleID
    public let cause: InsertFailure
    public let cancelled: Cancelled

    public var description: String {
        let stay = cause.wordsMayHaveLanded
            ? "\(left) of its words may have been taken back, or may still be"
            : counted(left, "of its words is still", "of its words are still")
        return "WARNING: You cancelled a dictation, but \(stay) in \(app.rawValue), and nothing more was done. \(cause.reason) (\(cancelled))"
    }
}

/// A press the hotkey stopped hearing partway through, its words past the commits held
/// rather than inserted.
///
/// The hotkey stopped while the key was down - the app rebuilding its loop, or quitting -
/// so what was captured runs from the press to the stop rather than to the release, and
/// whether the speaker had even finished is unknown.
///
/// [LAW:no-silent-failure] Nothing more is inserted once it stops. Half a sentence inserted
/// at the end arrives unmarked as half, and it cannot be marked: the destination is the
/// user's editor, not this app's, and once the words are in it nothing here can say which
/// ones were missing. So what was heard is held, shown beside this, and the next insert
/// carries it unless the person lets it go first. Words committed while the press was open
/// stay: the person watched them arrive, so they are not unmarked. The press it stopped,
/// `PressStopped`, says what became of each word. [LAW:one-source-of-truth]
public struct PressLapsed: WordFree {
    public var description: String { "WARNING: The hotkey stopped listening during your dictation." }
}

/// A press whose audio the capture could not hand over whole, its words past the commits
/// held rather than inserted.
///
/// Every door leaves the same thing in the user's editor, which is why they arrive here
/// as one failure rather than several. Which doors there are is `CapturedAudio.Loss`'s to
/// say, and `lost` carries the ones this press took. [LAW:one-source-of-truth]
///
/// [LAW:no-silent-failure] The audio on both sides of a gap is heard, and nothing more is
/// inserted once the gap is known, for the reason `PressLapsed` gives: what a fragment
/// transcribes to is a sentence, just not the one that was said. It is held beside the
/// loss. Words committed while the press was open stay, and the press it stopped,
/// `PressStopped`, says what became of each word.
public struct SpeechLost: WordFree {
    public let lost: CapturedAudio.Loss

    public var description: String { "WARNING: \(lost)." }
}

/// A press the engine failed under while it waited on the model's load, which left its audio
/// unheard. Carries the speech to `hear`, which keeps it; reported only as `AudioKept`.
struct PressUnheard: WordFree {
    let cause: EngineUnavailable
    let speech: UnheardSpeech

    var description: String { "\(cause), so \(Int(speech.seconds.rounded())) s of speech went unheard" }
}

/// What became of the audio of a press the engine failed under: kept, to be read into held words
/// once the model has loaded, or lost because it could not be kept.
///
/// Word-free: it is a count of seconds and the load's own reason, and the engine read none of the
/// audio.
public struct AudioKept: WordFree {
    public let cause: EngineUnavailable
    public let seconds: TimeInterval
    /// Why it could not be kept, when it could not.
    public let trouble: UnheardFault?

    public var description: String {
        let said = "\(Int(seconds.rounded())) s"
        return switch trouble {
        case nil: "WARNING: The model failed to load (\(cause)), so nothing could hear what you said. The \(said) of it is kept, and will be held as words once the model has loaded."
        case let trouble?: "WARNING: The model failed to load (\(cause)), so nothing could hear what you said, and the \(said) of it could not be kept (\(trouble)), so it is lost."
        }
    }
}

/// A press that stopped after it began: an insert refused, the engine failed, the hotkey
/// stopped, the audio came apart, or what was left at key-up would not go in. The words before
/// it are at the cursor, those in inserts that may have landed stand, and the rest the hold
/// offers until a cursor takes them. [LAW:no-silent-failure]
/// [LAW:one-source-of-truth] The one account of a stopped press's words: whatever stopped it,
/// they are told here and nowhere else.
///
/// Its description is the person's, and carries any words its cause read; the log reads its
/// account.
public struct PressStopped: Accounted {
    /// The words committed before it stopped.
    public let landed: Int
    /// The words in its inserts that may have landed, which stand in the hold, or among the
    /// dismissed when the person dismissed them on their way.
    public let standing: Int
    /// Its words the hold offers when it stopped: earlier ones no insert of it carried are told
    /// by the press that left them.
    public let held: Int
    public let cause: Cause

    /// What stopped it, and what came before it that the person must also be told.
    /// [LAW:types-are-the-program] Each ending carries the causes it can have, in the order the
    /// press met them: a commit refused during the hold, the ending, and a reading the decode
    /// then failed. [LAW:no-silent-failure] Each tells what the others cannot.
    public enum Cause: Sendable {
        /// An insert left its words held: key-up's, which carried what any refused commit left,
        /// so its failure is the one told, as in the hold, or a commit's that nothing after carried.
        case insert(InsertFailure)
        /// The decode failed at key-up.
        case reading(any Accounted, after: InsertFailure?)
        /// The hotkey stopped or the audio came apart, so what was said after it was not heard,
        /// and the decode may then have failed to read what was.
        case cut(any WordFree, after: InsertFailure?, unread: (any Accounted)?)
    }

    /// Each cause, in the order the press met them.
    public var causes: [any Accounted] { (insert.map { [$0] } ?? []) + ending }

    /// What ended it, after any insert that left its words held.
    private var ending: [any Accounted] {
        switch cause {
        case .insert: []
        case .reading(let reading, _): [reading]
        case .cut(let cut, _, let unread): unread.map { [cut, $0] } ?? [cut]
        }
    }

    /// What the hold shows beside the words the passes during the hold read, when the decode failed.
    static let readingFailed = "WARNING: The engine failed before it finished reading your dictation, so words said after its earlier readings are missing."

    /// What stopped it, one sentence for each cause. [LAW:one-source-of-truth] Once any of its
    /// words are or may be at a cursor, an insert's fate would be a second account of them, so the
    /// press tells them and the insert its reason. The hold's warning can be a later one, a cut's
    /// or a failed reading's, so the press tells the remedy beside the words it offers. Until then,
    /// an insert's fate is the account: none of the press's words is at a cursor, and the fate says
    /// that and how the hold offers them again, which a cut or a failed reading holding more words
    /// after it leaves true. What ended it is told as having stopped it: the insert is why none
    /// of its words was placed.
    var stoppedBy: String {
        let unplaced = insert.map { reached ? "WARNING: \($0.reason)" : "\($0)" }
        let ending = ending.map { framed("\($0)", whyNothingWasPlaced: !reached && insert == nil) }
        return ((unplaced.map { [$0] } ?? []) + ending).joined(separator: " ")
    }

    /// The insert that left its words held, when one did.
    var insert: InsertFailure? {
        switch cause {
        case .insert(let insert): insert
        case .reading(_, let unplaced), .cut(_, let unplaced, _): unplaced
        }
    }

    /// Whether any of its words are or may be at a cursor.
    var reached: Bool { landed + standing > 0 }

    /// What became of its words: one account of each, those neither inserted nor held, unread or
    /// let go, last. An insert that held them before any reached a cursor tells their fate
    /// instead, where it tells one.
    var told: String {
        guard reached || insert?.fate == nil else { return "" }
        let offered = insert?.remedy.map { (one: "word is held; \($0) and it is offered again.", many: "words are held; \($0) and they are offered again.") }
            ?? (one: "word is held.", many: "words are held.")
        let fates = [
            (landed, "word of your dictation was inserted before it.", "words of your dictation were inserted before it."),
            (standing, "word may have been inserted; do not dictate it again.", "words may have been inserted; do not dictate them again."),
            (held, offered.one, offered.many),
        ]
        let each = fates.filter { $0.0 > 0 }.map { " \(counted($0.0, $0.1, $0.2))" }
        return each.isEmpty ? " No words of this dictation were inserted or held." : each.joined() + " No others were inserted or held."
    }

    public var description: String { stoppedBy + told }
    /// What it left at the cursor, which is counts, and then each cause's account, the words any
    /// carries kept apart as the facts are.
    public var account: Account {
        let accounts = causes.map(\.account)
        let dictated = accounts.compactMap(\.dictated)
        return Account(
            facts: "\(counted(landed, "word", "words")) inserted, \(standing) that may have been, \(held) held, before: \(accounts.map(\.facts).joined(separator: "; "))",
            dictated: dictated.isEmpty ? nil : dictated.joined(separator: "; "))
    }
}

/// A press that left marked text in the field, which no ending may: the request taking its
/// composition away failed, or the field still showed it after. What else the press came to,
/// when it failed, is told after it. [LAW:no-silent-failure]
public struct PreviewLeftMarked: Accounted {
    public let app: BundleID
    /// Why it stays, in counts and a failure's facts: never the words.
    public let why: String
    public let then: (any Accounted)?

    public var description: String {
        "WARNING: Your last dictation left underlined text in \(app.rawValue) (\(why)); select it to keep or delete it."
            + (then.map { " \(failureLine($0))" } ?? "")
    }

    public var account: Account {
        Account(facts: "left marked text in \(app.rawValue): \(why)" + (then.map { "; then: \($0.account.facts)" } ?? ""), dictated: then?.account.dictated)
    }
}

extension Dictation {
    /// A press that failed, as the loop reports it.
    ///
    /// [LAW:types-are-the-program] Made only from an `Accounted`, so every failure the loop
    /// can report has declared which part of its account is words dictated before it compiles.
    public struct Failed: Error {
        public let failure: any Accounted

        public init(_ failure: any Accounted) { self.failure = failure }

        /// Which failure it is, by its type's name; a stopped press's names what stopped it too, as
        /// `PressStopped(InsertFailure, PressLapsed)`, so the log tells one cause from another.
        /// [LAW:nothing-unseen]
        public var kind: String { Self.kind(of: failure) }

        private static func kind(of failure: any Accounted) -> String {
            let name = String(describing: type(of: failure))
            return (failure as? PressStopped).map { "\(name)(\($0.causes.map(kind(of:)).joined(separator: ", ")))" } ?? name
        }
    }
}

/// What the menu tells the person who dictated about a press that failed: what stopped it,
/// in full, since only they read it, and what became of their words.
public func failureLine(_ failure: any Accounted) -> String {
    (failure as? PressStopped)?.description ?? framed("\(failure)", whyNothingWasPlaced: true)
}

/// One cause, as a sentence the person reads: one that opens with WARNING already is, and a bare
/// technical line is told what it is: why none of the press's words was placed, when it is, and
/// otherwise what stopped the press.
private func framed(_ cause: String, whyNothingWasPlaced: Bool) -> String {
    cause.hasPrefix("WARNING:") ? cause : "Your last dictation \(whyNothingWasPlaced ? "was not placed" : "stopped"): \(cause)."
}
