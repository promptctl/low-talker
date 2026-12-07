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
    /// [LAW:one-source-of-truth] The one input method words go to and the text they land after is
    /// read from.
    private let inserter: any Inserter & TextBeforeReader
    private let log: Logger
    /// What an insert's acknowledgement is timed on, and the press that made it: the clock the
    /// key events it is timed from are stamped on, which is why it has no default.
    public let clock: HostClock

    /// Words that do not reach the cursor are a failure and are thrown as one: the input
    /// method's refusal or the channel's, by name. Nothing puts them anywhere else.
    /// [LAW:no-silent-failure]
    public init(insertingThrough inserter: any Inserter & TextBeforeReader, clock: HostClock, log: Logger = Executor.log) {
        self.inserter = inserter
        self.clock = clock
        self.log = log
    }

    /// The text the next words would land after, as the input method they go to reads it, or why
    /// there is none.
    public func textBefore() async -> Result<String, NoTextBefore> {
        await inserter.textBefore()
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
        /// finds there. Never said: it is the person's words. Empty for a request that only
        /// changed what the press shows marked.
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
        /// What of the press's composition the field shows marked after it, nil for a request
        /// carrying none.
        public let marked: Marked?
        public let acknowledged: Duration
        public let since: Since.Key

        public var description: String {
            "inserted \(counted(characters, "character", "characters")) at the cursor in \(into.rawValue), "
                + (replaced.map { "in place of \(counted($0.count, "character", "characters")), " } ?? "in place of what the input method did not say, ")
                + (marked.map { "\($0), " } ?? "")
                + "\(since.rawValue) to acknowledged \(Int(acknowledged / .milliseconds(1))) ms"
        }
    }

    /// The words a press shows marked after an insert's own, within its composition.
    public struct Showing: Sendable {
        public let marking: Transcript
        public let composition: Composition

        public init(_ marking: Transcript, in composition: Composition) {
            (self.marking, self.composition) = (marking, composition)
        }
    }

    /// Inserts the transcript's text as one insert, `showing` marked after it where a press shows
    /// its composition, logged as it completes, and answers with what was done: nil for a blank
    /// transcript showing nothing, which is nothing said and changes nothing. Throws the input
    /// method's refusal or the channel's failure as it is.
    ///
    /// `bound` is the app the same dictation's requests went to, if any was answered. The insert
    /// goes only there, so a dictation's words all land in one app, and the first goes to the
    /// cursor in front.
    @discardableResult
    public func insert(_ transcript: Transcript, showing: Showing? = nil, into bound: BundleID?, since: Since) async throws(InsertFailure) -> Performed? {
        guard !transcript.isBlank || showing != nil else { return nil }
        let destination = bound.map { Destination.app($0.rawValue) } ?? .cursorInFront
        let request = showing.map { InsertRequest(transcript.text, showing: $0.marking.text, into: destination, in: $0.composition) }
            ?? InsertRequest(transcript.text, into: destination)
        // Awaited, so the round trip runs on a thread of its own: this is the main actor, and
        // `Inserter` says in its own contract that the blocking call must not pump it.
        // [LAW:no-ambient-temporal-coupling]
        let inserted = try await inserter.insert(request)
        let done = Performed(landed: inserted.text, replaced: inserted.replaced, into: BundleID(rawValue: inserted.into), marked: inserted.marked,
                             acknowledged: clock.now - since.instant, since: since.key)
        log.info("\(done.description, privacy: .public)")
        return done
    }

    /// Takes back what a cancelled dictation's own inserts put at the cursor, as `request` says,
    /// and the composition it shows with them, answering what of it stands marked after.
    /// The input method reads the field before it changes it, and refuses, changing nothing,
    /// when the stretch it names is not there.
    ///
    /// Not an insert of words, so not `insert`: nothing is carried ahead of it. Throws as `insert`
    /// does, and a failure that may have landed is not retried: a second take-back could remove
    /// words that are not this dictation's. [LAW:no-silent-failure]
    func takeBack(_ request: TakeBack.Request) async throws(InsertFailure) -> Marked? {
        let started = clock.now
        // What stays is counted as the input method answered it landed: the earlier dictation
        // fitted again where it now sits, then the restored text as it was.
        let inserted = try await inserter.insert(request.insert)
        let left = inserted.text.utf16.count
        let restored = request.restoring.utf16.count
        log.info("took back \(request.replacing.utf16.count, privacy: .public) UTF-16 units before the caret in \(request.into.rawValue, privacy: .public), leaving \(left - restored, privacy: .public) of earlier dictation and putting back \(restored, privacy: .public) of the field's own text\(inserted.marked.map { ", \($0)" } ?? "", privacy: .public), in \(Int((clock.now - started) / .milliseconds(1)), privacy: .public) ms")
        return inserted.marked
    }

    /// Ends a press's composition as `request` says, which carries no words of the press's: its
    /// marked text taken away, or the field's own text it took the place of put back over it.
    /// Answers what of it stands marked after, and throws as `insert` does. Not retried, for the
    /// reason a take-back is not. [LAW:no-silent-failure]
    func end(_ request: InsertRequest) async throws(InsertFailure) -> Marked? {
        let inserted = try await inserter.insert(request)
        log.info("ended a dictation's composition in \(inserted.into, privacy: .public), putting back \(request.takeBack?.restoring.utf16.count ?? 0, privacy: .public) UTF-16 units of the field's own text\(inserted.marked.map { ", \($0)" } ?? "", privacy: .public)")
        return inserted.marked
    }
}
