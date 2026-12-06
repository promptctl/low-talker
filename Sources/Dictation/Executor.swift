import Foundation
import GrammaticalNumber
import Insertion
import LowTalkerCore
import os
import Uptime

/// Inserts what was heard: text at the focus asked of the input method, which commits it at
/// the cursor through the text input system - no key posted, no pasteboard touched, and no
/// grant asked of an administrator.
///
/// [LAW:effects-at-boundaries] The edge where a transcript becomes an insert. The inserter is
/// a value it is given - the input method's port in the app, a fake in a test - so the
/// executor itself decides only whether there is anything to insert and where it goes.
@MainActor
public struct Executor {
    private let inserter: any Inserter
    private let log: Logger
    /// What an insert's acknowledgement is timed on, and the press that made it: the clock the
    /// key events it is timed from are stamped on, which is why it has no default.
    public let clock: HostClock

    /// Words that do not reach the cursor are a failure and are thrown as one: the input
    /// method's refusal or the channel's, by name. Nothing puts them anywhere else.
    /// [LAW:no-silent-failure]
    public init(insertingThrough inserter: any Inserter, clock: HostClock, log: Logger = Executor.log) {
        self.inserter = inserter
        self.clock = clock
        self.log = log
    }

    nonisolated public static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "lowtalker", category: "insert")

    /// The event an insert is timed from: key-down for words committed while the press is
    /// still open, key-up for what is inserted once it is over, and a cursor arriving or the
    /// person asking for words held since no cursor took them.
    public struct Since: Sendable {
        public enum Key: String, Sendable {
            case down = "key-down"
            case up = "key-up"
            case cursorArrived = "a cursor arriving"
            case asked = "the person asking"
        }

        public let key: Key
        public let instant: HostTime

        public static func keyDown(_ instant: HostTime) -> Since { Since(key: .down, instant: instant) }
        public static func keyUp(_ instant: HostTime) -> Since { Since(key: .up, instant: instant) }
        public static func cursorArrived(_ instant: HostTime) -> Since { Since(key: .cursorArrived, instant: instant) }
        public static func asked(_ instant: HostTime) -> Since { Since(key: .asked, instant: instant) }
    }

    /// One insert, done. The time is from the key event it is timed from to the input
    /// method's answer.
    public struct Performed: CustomStringConvertible, Sendable {
        /// The text as it landed, which the input method fitted to the field: what a take-back
        /// finds there. Never said: it is the person's words.
        public let landed: String
        /// The field's own text it took the place of, what a cancel puts back, nil where the input
        /// method did not say: it could not read the field, or is of a build before it said. Never
        /// said, as `landed` is not.
        public let replaced: String?
        public var characters: Int { landed.count }
        /// The app whose cursor took the words, as the input method names it - not
        /// necessarily the one in front at key-down: the person can move between the chord
        /// and the dictation's first words being ready, and those go where the cursor is then.
        /// [FRAMING:representation]
        public let into: BundleID
        public let acknowledged: Duration
        public let since: Since.Key

        public var description: String {
            "inserted \(counted(characters, "character", "characters")) at the cursor in \(into.rawValue), "
                + (replaced.map { "in place of \(counted($0.count, "character", "characters")), " } ?? "in place of what the input method did not say, ")
                + "\(since.rawValue) to acknowledged \(Int(acknowledged / .milliseconds(1))) ms"
        }
    }

    /// Inserts the transcript's text as one insert, logged as it completes, and answers with
    /// what was done: nil for a blank transcript, which is nothing said and inserts nothing.
    /// Throws the input method's refusal or the channel's failure as it is.
    ///
    /// `last` is the same dictation's latest insert, if it made one. The insert goes only to
    /// the app that one went to, so a dictation's words all land in one app, and the first
    /// goes to the cursor in front. [LAW:one-source-of-truth] Derived here from what landed,
    /// the one record of where that was.
    @discardableResult
    public func insert(_ transcript: Transcript, following last: Performed?, since: Since) async throws(InsertFailure) -> Performed? {
        guard !transcript.isBlank else { return nil }
        let destination = last.map { Destination.app($0.into.rawValue) } ?? .cursorInFront
        // Awaited, so the round trip runs on a thread of its own: this is the main actor, and
        // `Inserter` says in its own contract that the blocking call must not pump it.
        // [LAW:no-ambient-temporal-coupling]
        let inserted = try await inserter.insert(transcript.text, into: destination)
        let done = Performed(landed: inserted.text, replaced: inserted.replaced, into: BundleID(rawValue: inserted.into),
                             acknowledged: clock.now - since.instant, since: since.key)
        log.info("\(done.description, privacy: .public)")
        return done
    }

    /// Takes back what a cancelled dictation's own inserts put at the cursor, from the app the
    /// latest of them went to: the stretch from its first word to the caret is replaced by the
    /// earlier dictation inside it, then the field's own text those inserts took the place of.
    /// The input method reads the field before it changes it, and refuses, changing nothing,
    /// when that stretch is not there.
    ///
    /// Not an insert of words, so not `insert`: nothing is carried ahead of it, and a press none
    /// of whose own words landed is not asked at all, since replacing nothing is not a request.
    /// Throws as `insert` does, and a failure that may have landed is not retried: a second
    /// take-back could remove words that are not this dictation's. [LAW:no-silent-failure]
    func takeBack(_ landed: TakeBack, from last: Performed) async throws(InsertFailure) {
        guard !landed.replacing.isEmpty else { return }
        let started = clock.now
        // What stays is counted as the input method answered it landed: the earlier dictation
        // fitted again where it now sits, then the restored text as it was.
        let left = try await inserter.insert(InsertRequest(landed.leaving, into: .app(last.into.rawValue), replacing: landed.replacing,
                                                           restoring: landed.restoring)).text.utf16.count
        let restored = landed.restoring.utf16.count
        log.info("took back \(landed.replacing.utf16.count, privacy: .public) UTF-16 units before the caret in \(last.into.rawValue, privacy: .public), leaving \(left - restored, privacy: .public) of earlier dictation and putting back \(restored, privacy: .public) of the field's own text, in \(Int((clock.now - started) / .milliseconds(1)), privacy: .public) ms")
    }
}
