import Foundation

/// What a client says of the text around its selection, or its own reason that it cannot be read.
///
/// [LAW:parse-dont-validate] `read(from:)` checks a client's answers about the text around its
/// selection. Past it, a `DocumentContext` is text the client said is there, at the place its own
/// selection puts it, and nothing downstream asks again.
public nonisolated enum FieldReading: Equatable, Sendable {
    case readable(DocumentContext)
    case unreadable(Unreadable)

    /// The most UTF-16 units read on each side of the selection. One read costs about the same
    /// whatever its range (~120-280 µs, low-voice-edit-1jf.bem), and this covers a paragraph each
    /// way, which is what fitting and spoken edits look at.
    public static let bound = 1_000
}

/// Where words go in a field and the text either side of it, in the client's own coordinates. Named
/// as UITextDocumentProxy names the same view of a field: the document context before and after
/// the input.
public nonisolated struct DocumentContext: Equatable, Sendable {
    public let place: Place
    /// The text ending where the place starts: `FieldReading.bound` units past as many as the read
    /// was asked to reach, or fewer only at the field's start.
    public let before: String
    /// The text starting where the place ends: `FieldReading.bound` units, or fewer only at the
    /// field's end.
    public let after: String

    public init(place: Place, before: String, after: String) {
        (self.place, self.before, self.after) = (place, before, after)
    }

    /// A field whose words go at its selection.
    public init(selection: NSRange, selected: String, before: String, after: String) {
        self.init(place: .selection(selection, selected: selected), before: before, after: after)
    }

    /// Where words put in a field go, which is what they replace: a commit at NSNotFound replaces
    /// the marked text where there is any, and the selection where there is none (bem).
    ///
    /// [LAW:types-are-the-program] Marked text is provisional, never the field's own: it is not
    /// selected text, so it is never what a cancel puts back, never text fitted against, and never
    /// words a take-back finds.
    public enum Place: Equatable, Sendable {
        /// In UTF-16 units, as `NSRange` counts them, a caret where its length is 0, and the text in it.
        case selection(NSRange, selected: String)
        /// Marked text, which the input method set.
        case marked(NSRange)

        /// Where words put there start.
        public var location: Int {
            switch self {
            case .selection(let selection, _): selection.location
            case .marked(let marked): marked.location
            }
        }

        /// The field's own text words put there take the place of.
        public var replaced: String {
            switch self {
            case .selection(_, let selected): selected
            case .marked: ""
            }
        }

        /// The caret that words before it are found back from: the selection, or where the marked
        /// text starts, which is the caret once it is gone.
        public var caret: NSRange {
            switch self {
            case .selection(let selection, _): selection
            case .marked(let marked): NSRange(location: marked.location, length: 0)
            }
        }
    }
}

/// Why a client cannot be read, in its own answers. Ranges and counts only: no text.
public nonisolated enum Unreadable: Error, Equatable, Sendable, CustomStringConvertible {
    /// It gives no document access.
    case noDocumentAccess
    /// It gives document access, and its `selectedRange` answered NSNotFound.
    case selectionNotFound
    /// Its `selectedRange` answered a range no field could hold: negative, or ending so near
    /// `Int.max` that the read after it is no range.
    case impossibleSelection(NSRange)
    /// Its answers disagree with each other: a range its own selection puts in the field answered
    /// nothing, or text of another length (`answered` units).
    case contradicted(asked: NSRange, answered: Int?)
    /// Its `markedRange` answered a range no field could hold.
    case impossibleMarkedRange(NSRange)

    public var description: String {
        switch self {
        case .noDocumentAccess: "it gives no document access"
        case .selectionNotFound: "its selection is NSNotFound"
        case let .impossibleSelection(selection): "its selection is \(selection), which no field could hold"
        case let .impossibleMarkedRange(marked): "its marked text is at \(marked), which no field could hold"
        case let .contradicted(asked, answered):
            "it answered \(answered.map { "\($0) units" } ?? "nothing") for \(asked), which its selection puts in the field"
        }
    }
}

public extension FieldReading {
    /// What a read says in the log: the reading without its text, and how many times the client
    /// was asked for text, which past the field's end can take a search. [LAW:nothing-unseen]
    nonisolated enum Event: Equatable, Sendable, CustomStringConvertible {
        /// Read around `range`, which is the selection, or marked text where `marked`.
        case readable(range: NSRange, marked: Bool, before: Int, after: Int, asks: Int)
        case unreadable(Unreadable, asks: Int)

        public var description: String {
            switch self {
            case let .readable(range, marked, before, after, asks):
                "readable: \(marked ? "marked text" : "selection") \(range), \(before) units before it and \(after) after, in \(asks) asks for text"
            case let .unreadable(reason, asks): "unreadable, after \(asks) asks for text: \(reason)"
            }
        }
    }

    /// Reads `client`: whether it gives document access, its selection, its marked text, then the
    /// text of the selection where nothing is marked, and the text before and after where words go.
    /// Before reaches back `bound` units past `reaching`: the words a take-back proves are there,
    /// and a paragraph before them to fit what it leaves to.
    ///
    /// The marked text itself is never read: it is the input method's own, and its range is all
    /// that says where it is. A marked range of length 0 marks nothing, whatever its location.
    ///
    /// Never sized off the client's `length()`, which the partial tier answers 0 (bem). Before
    /// and the selection lie where the client's own selection says text is, so each must answer
    /// in full. After runs to `bound`, which can be past the field's end, and what a client answers
    /// there nobody measured: the text that is there is taken as it comes, and nothing at all is
    /// followed by a search for the longest range that answers, which is the text up to the end.
    ///
    /// An empty range is "" and is never asked: its text is empty by definition, and what a
    /// client answers for one nobody measured.
    @MainActor
    static func read(from client: any TextInputClient, reaching: Int = 0) -> (reading: FieldReading, event: Event) {
        var asks = 0
        func text(_ range: NSRange) -> String? {
            guard range.length > 0 else { return "" }
            asks += 1
            return client.string(in: range)
        }
        func exactly(_ range: NSRange) -> Result<String, Unreadable> {
            let answer = text(range)
            guard let answer, answer.utf16.count == range.length else {
                return .failure(.contradicted(asked: range, answered: answer?.utf16.count))
            }
            return .success(answer)
        }
        func after(_ end: Int) -> Result<String, Unreadable> {
            let whole = NSRange(location: end, length: bound)
            if let answer = text(whole) {
                return answer.utf16.count <= bound ? .success(answer) : .failure(.contradicted(asked: whole, answered: answer.utf16.count))
            }
            // Galloping search: `known` answers in full, and a range `past` units long answers
            // nothing. Doubling out from the selection's end settles a caret at the field's end,
            // where dictation mostly is, in one more ask, and asks a client that has stopped
            // answering once more rather than log2(bound) times; past the first nothing, it bisects.
            var known = "", past = bound
            while past - known.utf16.count > 1 {
                let probe = NSRange(location: end, length: min(max(1, 2 * known.utf16.count), (known.utf16.count + past) / 2))
                switch text(probe) {
                case nil: past = probe.length
                case let answer? where answer.utf16.count == probe.length: known = answer
                case let answer?: return .failure(.contradicted(asked: probe, answered: answer.utf16.count))
                }
            }
            return .success(known)
        }
        /// The end of `range`, where no read past it overflows, or nil where no field could hold it.
        func end(of range: NSRange) -> Int? {
            let (end, overflowed) = range.location.addingReportingOverflow(range.length)
            return range.location >= 0 && range.length >= 0 && !overflowed && end <= Int.max - bound ? end : nil
        }
        func place() -> Result<DocumentContext.Place, Unreadable> {
            guard client.givesDocumentAccess() else { return .failure(.noDocumentAccess) }
            let selection = client.selectedRange()
            guard selection.location != NSNotFound, selection.length != NSNotFound else { return .failure(.selectionNotFound) }
            guard end(of: selection) != nil else { return .failure(.impossibleSelection(selection)) }
            let marked = client.markedRange()
            guard marked.location != NSNotFound, marked.length > 0 else {
                return exactly(selection).map { .selection(selection, selected: $0) }
            }
            return end(of: marked) != nil ? .success(.marked(marked)) : .failure(.impossibleMarkedRange(marked))
        }
        func context() -> Result<DocumentContext, Unreadable> {
            place().flatMap { place in
                let range = place.range
                let start = max(0, range.location - bound - reaching)
                return exactly(NSRange(location: start, length: range.location - start)).flatMap { before in
                    after(range.location + range.length).map { DocumentContext(place: place, before: before, after: $0) }
                }
            }
        }
        return switch context() {
        case let .success(context):
            (.readable(context), .readable(range: context.place.range, marked: context.place.isMarked, before: context.before.utf16.count,
                                           after: context.after.utf16.count, asks: asks))
        case let .failure(reason): (.unreadable(reason), .unreadable(reason, asks: asks))
        }
    }
}

nonisolated extension DocumentContext.Place {
    /// The range words put there replace.
    var range: NSRange {
        switch self {
        case .selection(let selection, _): selection
        case .marked(let marked): marked
        }
    }

    var isMarked: Bool {
        if case .marked = self { true } else { false }
    }
}
