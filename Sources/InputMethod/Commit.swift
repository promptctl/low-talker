import Foundation
import Insertion

/// One commit decided against the field: the words as they go in, the range they go in at, and
/// how they were placed there.
///
/// [LAW:effects-at-boundaries] Pure over one reading of the field and the run of words the input
/// method last put before a caret there. `Client` reads the field, keeps the run, and makes the
/// `insertText` this decides.
public nonisolated struct Commit: Equatable, Sendable {
    public let text: String
    /// NSNotFound for a dictation: at the client's selection, or its marked text, which the client
    /// replaces by its own rule, a client without document access included. For a take-back, the
    /// range the words to take back were proved to fill, which only a client that was read is sent.
    let replacementRange: NSRange
    public let placement: Placement
    /// The input method's words before the caret this commit leaves, its own last among them: what
    /// the client keeps for the next commit, and never part of an event, being the person's words.
    /// It ends where `text` ends, which is where any marking after it begins.
    let run: Run?
    /// What of a press's composition the commit leaves marked.
    let marking: Marking

    /// What a commit does with marked text, which a press shows after the words it commits.
    ///
    /// [LAW:types-are-the-program] Decided here with the words, against the one reading they are
    /// fitted to, so the client calls that make it (`edits`) come out of a value and are never a
    /// branch in the effect.
    enum Marking: Equatable, Sendable {
        /// None after the commit, and none it must take away first: the field shows none there, or
        /// the commit's own text replaces what it shows.
        case none
        /// Its text marked after the commit's, where it lands (`at`, UTF-16), over what of the
        /// press's composition stands there.
        case show(String, at: NSRange)
        /// The marked text that stands there taken away, before the commit's text goes in: words go
        /// at an explicit range, or none go in its place.
        case remove
        /// A marking asked of a field that cannot be read, which is shown nowhere: no marked text
        /// could be read back from it, or told apart from the field's own.
        case unshown(Unreadable)
    }

    /// One call into the client, in the order the commit makes them.
    enum Edit: Equatable, Sendable {
        case insert(String, replacementRange: NSRange)
        /// `setMarkedText` at the marked text or the selection, the selection put after it; "" takes
        /// the marked text away.
        case mark(String)
    }

    /// The calls into the client that make this commit: the marked text taken away, then the words
    /// in, then the marking shown after them. Words that are none at the selection are no call.
    var edits: [Edit] {
        let removal: [Edit] = marking == .remove ? [.mark("")] : []
        let words: [Edit] = text.isEmpty && replacementRange.location == NSNotFound ? [] : [.insert(text, replacementRange: replacementRange)]
        let shown: [Edit] = if case .show(let marked, _) = marking { [.mark(marked)] } else { [] }
        return removal + words + shown
    }

    /// What puts the field back as the commit left it before its marking, for a client that does
    /// not report that marking back: the marking taken away, or, where it alone took the place of
    /// the field's own text, that text committed back over it. And what the commit then replaced.
    var unmarking: (edits: [Edit], replaced: String?) {
        guard text.isEmpty, let replaced = placement.replaced, !replaced.isEmpty else { return ([.mark("")], placement.replaced) }
        return ([.insert(replaced, replacementRange: NSRange(location: NSNotFound, length: 0))], "")
    }

    /// How the words were placed: fitted to a field that was read, or as the engine wrote them,
    /// because the field could not be read.
    ///
    /// [LAW:types-are-the-program] One fact, so one value: a commit fitted to a field that was not
    /// read, or unfitted in a field that was, cannot be made.
    public enum Placement: Equatable, Sendable, CustomStringConvertible {
        case fitted(Fitted)
        case unfitted(Unreadable)

        /// The field's own text the words take the place of, where the field was read: the
        /// selection, or the words a take-back names. The person's words, so said only as a count.
        public var replaced: String? {
            switch self {
            case .fitted(let fitted): fitted.replaced
            case .unfitted: nil
            }
        }

        /// As an event says it. No text, which is the person's words.
        public var description: String {
            switch self {
            case .fitted(let fitted): "\(fitted)"
            case .unfitted(let reason): "unfitted, because \(reason)"
            }
        }
    }

    /// A commit fitted to a field that was read.
    public struct Fitted: Equatable, Sendable, CustomStringConvertible {
        let replaced: String
        let before: Before
        let rules: Set<Fitting.Rule>

        public var description: String {
            let fitted = rules.isEmpty ? "fitted, unchanged"
                : "fitted: \(Fitting.Rule.allCases.filter(rules.contains).map(\.description).joined(separator: ", "))"
            return "\(fitted); \(before)"
        }
    }

    /// Where the text the words were fitted after came from. Ranges and counts, never text.
    public enum Before: Equatable, Sendable, CustomStringConvertible {
        /// No run of the input method's words ends where these go.
        case field
        /// The run ends where these go, over its range, and the field shows each of its units as
        /// the run wrote it or blank, `blanks` of them blank where the run wrote otherwise: the run
        /// stands there.
        case run(NSRange, blanks: Int)
        /// The run ends where these go, over its range, and the field shows other text in it: the
        /// field's text stands.
        case fieldOverRun(NSRange)

        public var description: String {
            switch self {
            case .field: "the text before it from the field"
            case let .run(range, blanks):
                "the text before it from the input method's run, its \(range.length) units at \(range), \(blanks) of them read blank"
            case .fieldOverRun(let range):
                "the text before it from the field, which reads other text over the input method's run, its \(range.length) units at \(range)"
            }
        }
    }

    /// The words the input method put before a caret, over as many of its commits as followed one
    /// another there, ending at the caret they left: the last `FieldReading.bound` units of them,
    /// as many as a read reaches back. Never empty: commits that left nothing leave no run.
    public struct Run: Equatable, Sendable {
        let words: String
        /// The caret they left, in UTF-16 units.
        let end: Int

        init?(_ words: String, endingAt end: Int) {
            guard !words.isEmpty else { return nil }
            var (start, excess) = (words.startIndex, words.utf16.count - FieldReading.bound)
            while excess > 0 {
                excess -= words[start].utf16.count
                start = words.index(after: start)
            }
            (self.words, self.end) = (String(words[start...]), end)
        }

        var range: NSRange { NSRange(location: end - words.utf16.count, length: words.utf16.count) }
    }

    /// Why a take-back is not committed: the field could not be read, or the words are not there.
    enum Untaken: Error, Equatable, CustomStringConvertible {
        case unreadable(Unreadable)
        case unfound(Replacement.Unfound)
        /// It names no words, which only the marked text it ends could place, and none stands.
        case nothingMarked

        var description: String {
            switch self {
            case .unreadable(let reason): "the field could not be read, because \(reason)"
            case .unfound(let unfound): "\(unfound)"
            case .nothingMarked: "it names no words, and no marked text stands to say where the dictation was"
            }
        }
    }

    /// Where a commit's words go in a field that was read: the text either side, where they start
    /// and the range the client is sent, and where the text before came from.
    private struct Place {
        let before: String
        let after: String
        let location: Int
        let range: NSRange
        let replaced: String
        /// The field's own text that goes back after the words: a take-back's, none for a dictation.
        let restoring: String
        let source: Before
        /// The run's words these continue, or none.
        let continuing: String
        /// Whether marked text stands there, which words at NSNotFound replace and an explicit range
        /// must not land beside.
        let overMarkedText: Bool
    }

    /// `request` against `reading`, after `run`, the input method's last words in this client. A
    /// dictation goes in at the selection, or the marked text, fitted with its marking to the text
    /// either side of it. A take-back goes in at the words it names, which must be immediately
    /// before the caret or the marked text it ends, and the earlier dictation it leaves there is
    /// fitted to the text either side of those words. A field that cannot be read takes a dictation
    /// as the engine wrote it, shows no marking, and refuses a take-back.
    ///
    /// [LAW:dataflow-not-control-flow] Both are the same commit over a different place: the
    /// client's own selection or marked text, or the words to take back standing as one.
    static func decide(_ request: InsertRequest, against reading: FieldReading, after run: Run?) -> Result<Commit, Untaken> {
        switch (request.takeBack, reading) {
        case (nil, .unreadable(let reason)):
            .success(Commit(text: request.text, replacementRange: NSRange(location: NSNotFound, length: 0), placement: .unfitted(reason), run: nil,
                            marking: request.marking.isEmpty ? .none : .unshown(reason)))
        case (_?, .unreadable(let reason)):
            .failure(.unreadable(reason))
        case (nil, .readable(let context)):
            .success(fitted(request.text, marking: request.marking, at: dictating(at: context, after: run)))
        case (let takeBack?, .readable(let context)):
            takingBack(takeBack, from: context).map { fitted(request.text, marking: "", at: $0) }
        }
    }

    /// The text before the selection in `reading`, after `run`: the text a dictation there would be
    /// fitted after, the run's words where they stand over the field's blanks, or why the field
    /// cannot be read. [LAW:one-source-of-truth] Read by the rule a dictation is placed by, so the
    /// field's text the engine follows is the text a dictation there is fitted after.
    static func textBefore(against reading: FieldReading, after run: Run?) -> Result<String, Unreadable> {
        switch reading {
        case .readable(let context): .success(standing(run, at: context).before)
        case .unreadable(let reason): .failure(reason)
        }
    }

    /// `transcript` and `marking` fitted as one between the text before `place` and what follows
    /// it, the restored text first, which goes in after it as it was. The marking is shown after
    /// the committed text; with none to show, marked text standing there is taken away where the
    /// words do not replace it.
    private static func fitted(_ transcript: String, marking: String, at place: Place) -> Commit {
        let fitting = Fitting.fit(transcript, marking: marking, between: place.before, and: place.restoring + place.after)
        let text = fitting.text + place.restoring
        let explicit = place.range.location != NSNotFound
        let marked: Marking = !fitting.marking.isEmpty
            ? .show(fitting.marking, at: NSRange(location: place.location + text.utf16.count, length: fitting.marking.utf16.count))
            : place.overMarkedText && (explicit || text.isEmpty) ? .remove : .none
        return Commit(text: text, replacementRange: place.range,
                      placement: .fitted(Fitted(replaced: place.replaced, before: place.source, rules: fitting.rules)),
                      run: Run(place.continuing + text, endingAt: place.location + text.utf16.count), marking: marked)
    }

    /// A dictation's place: the selection or the marked text, after the field's text, or after
    /// `run` where it ends there and the field shows each of its units as the run wrote it or
    /// blank. iTerm2 answers its screen, which is blank where the words just went until the program
    /// in it echoes them (`screenTextInNSRange:`, `PTYTextView.m`), and the words the input method
    /// put there are the authority on what they are. Text the field shows there that is neither is
    /// not theirs - an edit over them, or another field with its caret at the same place - and the
    /// field decides.
    private static func dictating(at context: DocumentContext, after run: Run?) -> Place {
        let standing = standing(run, at: context)
        return Place(before: standing.before, after: context.after, location: context.place.location,
                     range: NSRange(location: NSNotFound, length: 0), replaced: context.place.replaced, restoring: "", source: standing.source,
                     continuing: standing.continuing, overMarkedText: context.place.isMarked)
    }

    /// The text that stands before the place, where it came from, and the run's words it is
    /// continued from.
    private static func standing(_ run: Run?, at context: DocumentContext) -> (before: String, source: Before, continuing: String) {
        guard let run, run.end == context.place.location else { return (context.before, .field, "") }
        let (shown, written) = (Array(context.before.utf16.suffix(run.words.utf16.count)), Array(run.words.utf16))
        guard shown.count == written.count, zip(shown, written).allSatisfy({ $0 == $1 || $0 == blank }) else {
            return (context.before, .fieldOverRun(run.range), "")
        }
        let blanks = zip(shown, written).count { $0 != $1 }
        return (context.before.droppingLast(units: written.count) + run.words, .run(run.range, blanks: blanks), run.words)
    }

    private static let blank = UTF16.CodeUnit(UInt8(ascii: " "))

    /// A take-back's place: the words it names, standing as the selection, immediately before the
    /// caret or the marked text it ends. Proved against the field alone, never a run: iTerm2 turns a
    /// replacement range into one delete per character, so only words the field says are there may
    /// be taken back. Proved before anything is taken away, so a take-back that fails changes nothing.
    ///
    /// Naming no words, it is the press's marked text alone, which the field's own text it took the
    /// place of goes back over at NSNotFound: a commit over marked text, as bem measured one.
    private static func takingBack(_ takeBack: InsertRequest.TakeBack, from context: DocumentContext) -> Result<Place, Untaken> {
        let marked = context.place.isMarked
        guard !takeBack.replacing.isEmpty else {
            return marked
                ? .success(Place(before: context.before, after: context.after, location: context.place.location, range: NSRange(location: NSNotFound, length: 0),
                                 replaced: "", restoring: takeBack.restoring, source: .field, continuing: "", overMarkedText: true))
                : .failure(.nothingMarked)
        }
        return Replacement.range(of: takeBack.replacing, caret: context.place.caret, before: context.before).mapError(Untaken.unfound).map { range in
            Place(before: context.before.droppingLast(units: range.length), after: context.after, location: range.location, range: range,
                  replaced: takeBack.replacing, restoring: takeBack.restoring, source: .field, continuing: "", overMarkedText: marked)
        }
    }
}

private nonisolated extension String {
    /// The text without the last `units` UTF-16 units: what stands before the words that end it.
    func droppingLast(units: Int) -> String { String(decoding: utf16.dropLast(units), as: UTF16.self) }
}
