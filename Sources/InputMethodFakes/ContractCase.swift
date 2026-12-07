import Foundation
import InputMethod

/// One statement of the text client port's contract: a field set up as the case says, one call
/// made through the port, and what the client answers and the field holds after it.
///
/// Stated through the port's own calls plus what the field holds. A `measured` case is what a
/// profiled client was measured doing; a `possible` one is one answer a client nobody measured
/// could give.
/// [LAW:one-source-of-truth]
public nonisolated struct ContractCase: Sendable, CustomStringConvertible {
    /// A call the case makes through the port before the client is read.
    public enum Act: Sendable, CustomStringConvertible {
        /// None: the field is read as it was set up.
        case read
        case insert(String, replacementRange: NSRange)
        /// `setMarkedText` at the marked text or the selection, the selection put after it, as the
        /// input method sets it.
        case mark(String)

        public var description: String {
            switch self {
            case .read: "read"
            case let .insert(text, range): "insert \(text.debugDescription) at \(range.location == NSNotFound ? "the insertion point" : "\(range)")"
            case .mark(let text): "mark \(text.debugDescription)"
            }
        }
    }

    /// What the client answers once the calls are made: whether it gives document access, its
    /// selection, the text it says is in `reads`, and where it says its marked text is.
    public struct Answers: Sendable, Equatable {
        public let documentAccess: Bool
        public let selection: NSRange
        public let text: String?
        public let marked: NSRange

        init(documentAccess: Bool, selection: NSRange, text: String?, marked: NSRange = ContractCase.nothingMarked) {
            (self.documentAccess, self.selection, self.text, self.marked) = (documentAccess, selection, text, marked)
        }
    }

    public let profile: ClientProfile
    /// What the field holds before the calls, and what of it is selected.
    public let holding: String
    public let selected: NSRange
    public let maxLength: Int?
    public let acts: [Act]
    /// The range whose text the case reads back.
    public let reads: NSRange
    public let answers: Answers
    public let holds: String

    /// The range a case reads back unless it says otherwise: the field's first five UTF-16 units.
    public static let readRange = NSRange(location: 0, length: 5)
    /// What a client marking nothing answers for its marked text.
    public static let nothingMarked = NSRange(location: NSNotFound, length: 0)

    public var description: String {
        "\(profile), \(acts.map(\.description).joined(separator: ", then ")) into \(holding.debugDescription) with \(selected) selected"
            + (maxLength.map { " (maxlength \($0))" } ?? "") + ", reading \(reads)"
    }

    /// Makes the calls on `client` and says every way it disagreed with the case; nothing, when it
    /// agreed. `reading` reads what the field holds once the calls are made.
    @MainActor
    public func disagreements(of client: any TextInputClient, reading: () -> String) -> [String] {
        for act in acts {
            switch act {
            case .read: break
            case let .insert(text, range): client.insertText(text, replacementRange: range)
            case .mark(let text):
                client.setMarkedText(text, selectionRange: NSRange(location: text.utf16.count, length: 0), replacementRange: ContractCase.nothingMarked)
            }
        }
        let answered = Answers(documentAccess: client.givesDocumentAccess(), selection: client.selectedRange(), text: client.string(in: reads),
                               marked: client.markedRange())
        let held = reading()
        return (answered == answers ? [] : ["the client answered \(answered), and the case says \(answers)"])
            + (held == holds ? [] : ["the field holds \(held.debugDescription), and the case says \(holds.debugDescription)"])
    }

    /// The field the case is set up with, as the fake.
    @MainActor
    public func fake() -> FakeTextInputClient {
        let field = FakeTextInputClient(profile, holding: holding, maxLength: maxLength)
        field.select(selected)
        return field
    }
}

public nonisolated extension ContractCase {
    /// Every cell of bem's table (cmt-8694d7d2) the port's calls reach, for each row measured.
    static let measured: [ContractCase] = [ClientProfile.appKit, .webKitTextArea].flatMap(theFullField) + [
        // The none tier, measured as `<input maxlength=10>`: blind, and an explicit range ignored.
        ContractCase(profile: .webKitInput, holding: "", maxLength: 10, act: .read, answers: blind, holds: ""),
        ContractCase(profile: .webKitInput, holding: "alpha", maxLength: 10, act: .insert("RNG", replacementRange: NSRange(location: 0, length: 3)),
                     answers: blind, holds: "alphaRNG"),
        ContractCase(profile: .noTextField, holding: "", act: .read, answers: blind, holds: ""),
    ]

    /// What a client does with marked text that bem did not measure: a marking set over a
    /// selection, over marked text, an empty one, and one a client does not report.
    static let possibleMarking: [ContractCase] = [
        ContractCase(profile: .composing, holding: "alpha bravo", selected: NSRange(location: 6, length: 5), acts: [.mark("RN")],
                     answers: reads(caret: 8, text: "alpha", marked: NSRange(location: 6, length: 2)), holds: "alpha RN"),
        ContractCase(profile: .composing, holding: "alpha bravo", acts: [.mark("RN"), .mark("RNG")],
                     answers: reads(caret: 14, text: "alpha", marked: NSRange(location: 11, length: 3)), holds: "alpha bravoRNG"),
        ContractCase(profile: .composing, holding: "alpha bravo", acts: [.mark("RN"), .mark("")], answers: reads(caret: 11, text: "alpha"),
                     holds: "alpha bravo"),
        ContractCase(profile: .composingLeavingEmptied, holding: "alpha bravo", acts: [.mark("RN"), .mark("")],
                     answers: reads(caret: 13, text: "alpha", marked: NSRange(location: 11, length: 2)), holds: "alpha bravoRN"),
        ContractCase(profile: .composingUnreported, holding: "alpha bravo", acts: [.mark("RN")], answers: reads(caret: 13, text: "alpha"),
                     holds: "alpha bravoRN"),
    ]

    /// What each profile in `ClientProfile.possible` answers to the question nobody measured: a
    /// measurement settles which of a question's profiles the client is, and the rest are deleted.
    static let possible: [ContractCase] = [
        // bem's `<input maxlength=10>` row has no insert: what the field keeps of 30.
        overflowing(.webKitInputKeepingWhatFits, answers: blind, holds: "alpha brav"),
        overflowing(.webKitInputKeepingAll, answers: blind, holds: thirty),
        overflowing(.webKitInputKeepingNone, answers: blind, holds: ""),
        // bem measured the textarea without `maxlength`: whether one with it still gives document
        // access, and what its reads answer once it has kept 10 of 30.
        overflowing(.webKitLimitedTextArea, answers: reads(caret: 10, text: "alpha"), holds: "alpha brav"),
        overflowing(.webKitLimitedTextAreaKeepingAll, answers: reads(caret: 30, text: "alpha"), holds: thirty),
        overflowing(.webKitLimitedTextAreaKeepingNone, answers: reads(caret: 0, text: nil), holds: ""),
        overflowing(.webKitLimitedTextAreaBlind, answers: blind, holds: "alpha brav"),
        overflowing(.webKitLimitedTextAreaAnsweringAll, answers: reads(caret: 30, text: "alpha"), holds: "alpha brav"),
        // bem read no document access where sk9 read it with a real selection. Under document
        // access, the input method's log of 2026-11-22 shows its reads blank where its own words
        // had just gone (low-voice-edit-1jf.jwr).
        typed(into: .iTerm2Blind, answers: blind),
        typed(into: .iTerm2SelectionOnly, answers: Answers(documentAccess: true, selection: NSRange(location: 13, length: 0), text: nil)),
        // Read across the words it was just handed, which its screen shows blank.
        typed(into: .iTerm2, reads: NSRange(location: 9, length: 4), answers: reads(caret: 13, text: "vo  ")),
        // Nobody measured a client giving document access and answering NSNotFound for its selection.
        typed(into: .documentAccessWithoutSelection,
              answers: Answers(documentAccess: true, selection: NSRange(location: NSNotFound, length: NSNotFound), text: nil)),
        // bem read no range past a field's end: whether a client answers nothing for one, or the
        // text that is there.
        pastTheEnd(of: .appKit, answers: nil),
        pastTheEnd(of: .webKitTextArea, answers: nil),
        pastTheEnd(of: .appKitAnsweringWhatIsThere, answers: "vo"),
    ] + possibleMarking

    /// Five units read from three before the end of a field.
    private static func pastTheEnd(of profile: ClientProfile, answers text: String?) -> ContractCase {
        ContractCase(profile: profile, holding: "alpha bravo", act: .read, reads: NSRange(location: 9, length: 5),
                     answers: reads(caret: 11, text: text), holds: "alpha bravo")
    }

    /// Thirty characters inserted at the point of an empty field with a `maxlength` of 10.
    private static func overflowing(_ profile: ClientProfile, answers: Answers, holds: String) -> ContractCase {
        ContractCase(profile: profile, holding: "", maxLength: 10, act: .insert(thirty, replacementRange: atThePoint), answers: answers, holds: holds)
    }

    /// Words typed at the end of a terminal's line.
    private static func typed(into profile: ClientProfile, reads: NSRange = readRange, answers: Answers) -> ContractCase {
        ContractCase(profile: profile, holding: "alpha bravo", act: .insert(" x", replacementRange: atThePoint), reads: reads, answers: answers,
                     holds: "alpha bravo x")
    }

    private init(profile: ClientProfile, holding: String, selected: NSRange? = nil, maxLength: Int? = nil, act: Act, reads: NSRange = readRange,
                 answers: Answers, holds: String) {
        self.init(profile: profile, holding: holding, selected: selected, maxLength: maxLength, acts: [act], reads: reads, answers: answers, holds: holds)
    }

    private init(profile: ClientProfile, holding: String, selected: NSRange? = nil, maxLength: Int? = nil, acts: [Act], reads: NSRange = readRange,
                 answers: Answers, holds: String) {
        self.init(profile: profile, holding: holding, selected: selected ?? NSRange(location: holding.utf16.count, length: 0), maxLength: maxLength,
                  acts: acts, reads: reads, answers: answers, holds: holds)
    }

    private static let atThePoint = NSRange(location: NSNotFound, length: 0)
    private static let thirty = "alpha bravo charlie delta echo"
    private static let blind = Answers(documentAccess: false, selection: NSRange(location: NSNotFound, length: NSNotFound), text: nil)

    private static func reads(caret: Int, text: String?, marked: NSRange = nothingMarked) -> Answers {
        Answers(documentAccess: true, selection: NSRange(location: caret, length: 0), text: text, marked: marked)
    }

    /// The full and partial tiers alike: reads answer the field, an insert at the insertion point
    /// replaces the selection, an explicit range is honoured, and marked text set at the caret is
    /// reported where it stands and replaced by a commit at the insertion point.
    private static func theFullField(_ profile: ClientProfile) -> [ContractCase] {
        [
            ContractCase(profile: profile, holding: "alpha bravo", act: .read, answers: reads(caret: 11, text: "alpha"), holds: "alpha bravo"),
            typed(into: profile, answers: reads(caret: 13, text: "alpha")),
            ContractCase(profile: profile, holding: "alpha bravo", selected: NSRange(location: 6, length: 5), act: .insert("delta", replacementRange: atThePoint),
                         answers: reads(caret: 11, text: "alpha"), holds: "alpha delta"),
            ContractCase(profile: profile, holding: "alpha bravo", act: .insert("RNG", replacementRange: NSRange(location: 0, length: 3)),
                         answers: reads(caret: 3, text: "RNGha"), holds: "RNGha bravo"),
            ContractCase(profile: profile, holding: "alpha bravo", act: .mark("RN"),
                         answers: reads(caret: 13, text: "alpha", marked: NSRange(location: 11, length: 2)), holds: "alpha bravoRN"),
            ContractCase(profile: profile, holding: "alpha bravo", acts: [.mark("RN"), .insert("RNG", replacementRange: atThePoint)],
                         answers: reads(caret: 14, text: "alpha"), holds: "alpha bravoRNG"),
        ]
    }
}
