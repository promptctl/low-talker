import Foundation
import InputMethod
import Testing

/// How the client in front of a field answers the input method: one row of what each app's text
/// client was measured answering over `IMKTextInput` on studious (low-voice-edit-1jf.bem,
/// cmt-8694d7d2), named after the row.
///
/// One type and its rows as values: two rows the port cannot tell apart today are still two rows,
/// because they part ways once the port reads more of the field than it does now.
/// [LAW:one-type-per-behavior]
public nonisolated struct ClientProfile: Sendable, Equatable, CustomStringConvertible {
    /// What the client gives the input method of the field behind it.
    public enum Access: Sendable {
        /// No document access: `selectedRange` answers NSNotFound and the text nil whatever the
        /// field holds, and a replacement range is ignored, the words going in at the cursor.
        case none
        /// Document access, and `selectedRange` answers NSNotFound and the text nil, as the none
        /// tier does.
        case withoutSelection
        /// Document access and a real selection, and no text over any range.
        case selectionOnly
        /// Document access, and the reads answer what the field holds.
        case toTheField
    }

    /// What the field does with words that do not fit its `maxlength`, where someone said; nil where
    /// nobody did, and the fake fails the case that overflows it rather than guess.
    public enum Overflow: Sendable {
        /// It keeps what fits.
        case keepsWhatFits
        /// It keeps them all, as though it had no `maxlength`.
        case keepsThemAll
        /// It keeps none of them, and the field is left as it was.
        case keepsNone
        /// It keeps what fits, and its reads answer as though it had kept them all.
        case keepsWhatFitsAnsweringAll
    }

    /// What a client with document access answers for a range that starts in the field and runs
    /// past its end. Nobody measured it: bem read no range past a field's end.
    public enum PastTheEnd: Sendable {
        /// Nothing: the read answers nil.
        case answersNothing
        /// The text that is there, from the range's start to the field's end.
        case answersWhatIsThere
    }

    /// What a client with document access answers where the words it took through `insertText`
    /// went.
    public enum Inserted: Sendable {
        /// The words, as the field holds them.
        case readBack
        /// One blank per UTF-16 unit, as a terminal reading its screen grid answers before the
        /// words are drawn there.
        case blank
    }

    /// What a client does with marked text, where someone said. bem measured a marking set at a caret
    /// shown and reported where it stands, and a commit at NSNotFound replacing it, on every client
    /// giving document access; nobody measured the rest, and the fake fails the case that reaches an
    /// answer that is nil rather than guess.
    public struct Marking: Sendable, Equatable {
        /// What `markedRange` answers while marked text stands.
        public enum Reports: Sendable {
            /// Where it stands.
            case whereItStands
            /// Nothing, as a client giving no document access answers.
            case nothing
        }

        /// What an empty marking does to the marked text standing.
        public enum Emptied: Sendable {
            /// Takes it away, the selection where it began.
            case takesItAway
            /// Leaves it standing.
            case leavesIt
        }

        public let reports: Reports
        /// Whether a marking set over the selection, or over marked text standing, replaces it, as
        /// Apple's NSTextInputClient says `setMarkedText` does. Nil: nobody measured it.
        public let replaces: Bool?
        public let emptied: Emptied?

        /// bem's cells: shown and reported where it stands, and nothing more said.
        public static let measured = Marking(reports: .whereItStands, replaces: nil, emptied: nil)
        /// Apple's NSTextInputClient contract for `setMarkedText`, which every composing input method
        /// relies on: it replaces the selection or the marked text, and an empty one takes it away.
        public static let composing = Marking(reports: .whereItStands, replaces: true, emptied: .takesItAway)
    }

    public let description: String
    public let access: Access
    public let overflow: Overflow?
    public let pastTheEnd: PastTheEnd
    public let inserted: Inserted
    /// Nil for a client nobody saw take marked text: every one giving no document access.
    public let marking: Marking?

    init(_ description: String, access: Access, overflow: Overflow? = nil, pastTheEnd: PastTheEnd = .answersNothing,
         inserted: Inserted = .readBack, marking: Marking? = nil) {
        self.description = description
        self.access = access
        self.overflow = overflow
        self.pastTheEnd = pastTheEnd
        self.inserted = inserted
        self.marking = marking
    }

    /// TextEdit and Notes: the full tier.
    public static let appKit = ClientProfile("an AppKit text view", access: .toTheField, marking: .measured)
    /// Safari's and Chrome's `<textarea>` and contenteditable: the partial tier. Its `length()` of 0
    /// is not a call the port makes, so it is not modelled.
    public static let webKitTextArea = ClientProfile("a WebKit <textarea>", access: .toTheField, marking: .measured)
    /// Safari's and Chrome's `<input>`, measured as `<input maxlength=10>`: the none tier, before and
    /// after an insert. What it keeps of words past its `maxlength` is unmeasured, and the profiles
    /// in `possible` give each answer.
    public static let webKitInput = ClientProfile("a WebKit <input>", access: .none)
    /// A window with no text field focused, which still hands the input method a client: Calculator,
    /// Installer, Activity Monitor with every window closed, a page whose body text was clicked
    /// (low-reliability-z2z.sk9).
    public static let noTextField = ClientProfile("a window with no text field focused", access: .none)

    /// The rows bem and sk9 measured alike.
    public static let measured: [ClientProfile] = [appKit, webKitTextArea, webKitInput, noTextField]

    // Each answer a client nobody measured could give, as a profile of its own.

    /// A WebKit `<input>` handed more than its `maxlength`, if it keeps what fits.
    public static let webKitInputKeepingWhatFits = ClientProfile("a WebKit <input> keeping what fits", access: .none, overflow: .keepsWhatFits)
    /// If it keeps it all.
    public static let webKitInputKeepingAll = ClientProfile("a WebKit <input> keeping all it is handed", access: .none, overflow: .keepsThemAll)
    /// If it keeps none of it.
    public static let webKitInputKeepingNone = ClientProfile("a WebKit <input> keeping none of what overflows it", access: .none, overflow: .keepsNone)
    /// A WebKit `<textarea>` with a `maxlength` (low-reliability-z2z.rgy), if it keeps what fits.
    public static let webKitLimitedTextArea = ClientProfile("a WebKit <textarea maxlength> keeping what fits", access: .toTheField,
                                                                   overflow: .keepsWhatFits)
    /// If it keeps it all.
    public static let webKitLimitedTextAreaKeepingAll = ClientProfile("a WebKit <textarea maxlength> keeping all it is handed", access: .toTheField,
                                                                      overflow: .keepsThemAll)
    /// If it keeps none of it.
    public static let webKitLimitedTextAreaKeepingNone = ClientProfile("a WebKit <textarea maxlength> keeping none of what overflows it",
                                                                       access: .toTheField, overflow: .keepsNone)
    /// If its `maxlength` takes its document access away, as the `<input>`'s is measured without.
    public static let webKitLimitedTextAreaBlind = ClientProfile("a WebKit <textarea maxlength> giving no document access", access: .none,
                                                                       overflow: .keepsWhatFits)
    /// If its reads answer what it was handed rather than what it kept.
    public static let webKitLimitedTextAreaAnsweringAll = ClientProfile("a WebKit <textarea maxlength> answering all it was handed",
                                                                        access: .toTheField, overflow: .keepsWhatFitsAnsweringAll)
    /// A client giving document access and then answering for its selection as one giving none does.
    public static let documentAccessWithoutSelection = ClientProfile("a client giving document access and no selection", access: .withoutSelection)
    /// An AppKit text view, if a read running past its end answers the text that is there.
    public static let appKitAnsweringWhatIsThere = ClientProfile("an AppKit text view answering what is there of a range past its end",
                                                                 access: .toTheField, pastTheEnd: .answersWhatIsThere)
    /// iTerm2's terminal, where words land in plain sight, as bem read it: no document access.
    /// Its `length()` of 0 (Committer) is not a call the port makes, so it is not modelled.
    public static let iTerm2Blind = ClientProfile("iTerm2's terminal giving no document access", access: .none)
    /// As sk9 read it, document access and a real selection, if it says no text is in a range.
    public static let iTerm2SelectionOnly = ClientProfile("iTerm2's terminal giving a selection and no text", access: .selectionOnly)
    /// As sk9 read it, saying what is in a range, which it reads off its screen grid
    /// (`attributedSubstringForProposedRange:` falling back to `screenTextInNSRange:`,
    /// `PTYTextView.m`): blank where the words it was just handed went. The input method's log of
    /// 2026-11-22 shows it so, its commits fitted after blanks where its own last words had gone
    /// (low-voice-edit-1jf.jwr).
    public static let iTerm2 = ClientProfile("iTerm2's terminal reading its screen, blank where words just went", access: .toTheField,
                                             inserted: .blank)
    /// An AppKit text view taking marked text as Apple's NSTextInputClient says: a marking replaces
    /// the selection or the marked text there, and an empty one takes it away. bem set marked text
    /// only at a caret, then committed over it.
    public static let composing = ClientProfile("an AppKit text view composing as NSTextInputClient says", access: .toTheField,
                                                marking: .composing)
    /// If a client giving document access showed marked text and did not report where.
    public static let composingUnreported = ClientProfile("a text view composing and not reporting its marked text", access: .toTheField,
                                                          marking: Marking(reports: .nothing, replaces: true, emptied: .takesItAway))
    /// If an empty marking left the marked text standing.
    public static let composingLeavingEmptied = ClientProfile("a text view composing and keeping marked text an empty marking was set over",
                                                              access: .toTheField, marking: Marking(reports: .whereItStands, replaces: true, emptied: .leavesIt))

    /// Every answer nobody measured, so a behavior run under all of them holds whichever the
    /// client gives.
    public static let possible: [ClientProfile] = [
        webKitInputKeepingWhatFits, webKitInputKeepingAll, webKitInputKeepingNone,
        webKitLimitedTextArea, webKitLimitedTextAreaKeepingAll, webKitLimitedTextAreaKeepingNone, webKitLimitedTextAreaBlind,
        webKitLimitedTextAreaAnsweringAll,
        iTerm2Blind, iTerm2SelectionOnly, iTerm2,
        documentAccessWithoutSelection, appKitAnsweringWhatIsThere,
        composing, composingUnreported, composingLeavingEmptied,
    ]

    /// Every profile, measured and possible: what a behavior that depends on a client's answers
    /// runs under.
    public static let all = measured + possible
}

/// A text field and the client in front of it, held in memory: the one fake of `TextInputClient`.
///
/// [LAW:one-source-of-truth] What the field holds is `text` and `selection`, and `insertText`
/// really changes them. What each call answers is the profile's reading of that state, never a
/// canned answer, so a field that keeps less than it was handed, or a client whose reads say
/// nothing of what is there, is seen by every suite built on this as it is. The field and its
/// reads part in two places only, each one a profile's answer: `shown`, and `unkept`.
public final class FakeTextInputClient: TextInputClient {
    public let application: String?
    /// How the client answers. Changed where the person moves focus within the client: a page whose
    /// body was clicked after its field had focus gives no document access from then on.
    public var profile: ClientProfile
    /// What the field holds, which is what a person would see in it.
    public private(set) var text: String
    /// The selection, in UTF-16 units as `NSRange` counts; a caret is a selection of length 0.
    public private(set) var selection: NSRange
    /// Where marked text stands in `text`, which holds it as an AppKit text view's storage does, or
    /// nil where none does.
    public private(set) var marked: NSRange?
    /// `text` as the reads show it where the profile's inserted words read blank: every unit
    /// `insertText` put in a blank, and what the field held before untouched. Changed by the same
    /// replacement as `text`, so the two always count the same units.
    private var shown: String
    /// What an overflow dropped that the client still answers as there, just after the caret, while
    /// its profile is the one that answers it; or nil. Nobody said what such a client does with a
    /// later selection or insert, so the fake fails the case that makes one.
    private var unkept: String?
    /// The most UTF-16 units the field holds, as an HTML `maxlength` counts them. What an insert past
    /// it keeps is the profile's `overflow`.
    public let maxLength: Int?
    /// Where the client says the caret's line is, in screen coordinates, or nil for a client that
    /// reports none.
    public var caretLine: CGRect?
    /// One call made on the client through the port, with what it was handed.
    public enum Call: Equatable, Sendable {
        case bundleIdentifier
        case uniqueClientIdentifierString
        case givesDocumentAccess
        case lineHeightRectangle(forCharacterIndex: Int)
        case selectedRange
        case string(in: NSRange)
        case insertText(String, replacementRange: NSRange)
        case markedRange
        case setMarkedText(String, selectionRange: NSRange, replacementRange: NSRange)
    }

    /// Every call made on the client, in order: each is a call into an app that may be hung.
    public private(set) var calls: [Call] = []
    /// How many times the client was asked whether it gives document access.
    public var documentAccessAsked: Int { calls.count { $0 == .givesDocumentAccess } }
    /// Runs inside each `insertText`, before the words go in, while the app is taking them.
    public var duringInsert: () -> Void = {}

    /// TextEdit's caret line, measured on studious: a field with its caret on the display.
    public nonisolated static let textEditLine = CGRect(x: 402, y: 565, width: 1, height: 13)

    /// A field of `application` holding `text`, with the caret at its end.
    public nonisolated init(in application: String? = "com.example.editor", _ profile: ClientProfile = .appKit, holding text: String = "",
                            maxLength: Int? = nil, caretLine: CGRect? = textEditLine) {
        self.application = application
        self.profile = profile
        self.text = text
        shown = text
        selection = NSRange(location: text.utf16.count, length: 0)
        self.maxLength = maxLength
        self.caretLine = caretLine
    }

    /// The person selects `range` of the field.
    public func select(_ range: NSRange) {
        guard unkept == nil else { return answeredAfterUnkept("select(\(range))") }
        selection = range
    }

    /// The client ends the composition on its own, keeping its marked text as the field's, as a
    /// client that unmarks it without asking the input method does.
    public func endComposition() {
        marked = nil
    }

    /// The person types `typed` into the field, which goes in over the marked text where some
    /// stands, as a key the input method declined does, and over the selection where none does.
    public func type(_ typed: String) {
        replace(marked ?? selection, with: typed, shown: typed)
        marked = nil
    }

    public func bundleIdentifier() -> String? {
        calls.append(.bundleIdentifier)
        return application
    }

    public func uniqueClientIdentifierString() -> String? {
        calls.append(.uniqueClientIdentifierString)
        return nil
    }

    public func givesDocumentAccess() -> Bool {
        calls.append(.givesDocumentAccess)
        return profile.access != .none
    }

    public func lineHeightRectangle(forCharacterIndex index: Int) -> NSRect {
        calls.append(.lineHeightRectangle(forCharacterIndex: index))
        return caretLine ?? .zero
    }

    public func selectedRange() -> NSRange {
        calls.append(.selectedRange)
        return switch profile.access {
        case .none, .withoutSelection: NSRange(location: NSNotFound, length: NSNotFound)
        case .selectionOnly, .toTheField: answered.selection
        }
    }

    public func string(in range: NSRange) -> String? {
        calls.append(.string(in: range))
        switch profile.access {
        case .none, .withoutSelection, .selectionOnly: return nil
        case .toTheField:
            let field = answered.field as NSString
            if Self.holds(range, in: field as String) { return field.substring(with: range) }
            let runsPastTheEnd = range.location >= 0 && range.length >= 0 && range.location <= field.length
            return switch profile.pastTheEnd {
            case .answersNothing: nil
            case .answersWhatIsThere: runsPastTheEnd ? field.substring(from: range.location) : nil
            }
        }
    }

    /// The field and selection the client's reads answer: what it holds, or what it shows, with any
    /// unkept words put back at the caret and the caret after them.
    private var answered: (field: String, selection: NSRange) {
        let field = switch profile.inserted {
        case .readBack: text
        case .blank: shown
        }
        guard let unkept, profile.overflow == .keepsWhatFitsAnsweringAll else { return (field, selection) }
        return ((field as NSString).replacingCharacters(in: selection, with: unkept),
                NSRange(location: selection.location + unkept.utf16.count, length: 0))
    }

    /// Whether `range` lies within `field`, asked without `NSMaxRange`, which overflows on a
    /// location of NSNotFound.
    private static func holds(_ range: NSRange, in field: String) -> Bool {
        range.location >= 0 && range.location <= field.utf16.count && range.length <= field.utf16.count - range.location
    }

    private func answeredAfterUnkept(_ call: String) {
        Issue.record("\(call) on \(profile) after it answered words it did not keep, and nobody said what it does then")
    }

    /// Fails the case at an answer nobody gave, saying which, rather than guess one.
    private func unsaid(_ what: String) {
        Issue.record("\(what)")
    }

    /// Where the marked text stands, as the profile reports it: nowhere, for a client reporting none.
    public func markedRange() -> NSRange {
        calls.append(.markedRange)
        return switch (profile.marking?.reports, marked) {
        case let (.whereItStands?, marked?): marked
        default: NSRange(location: NSNotFound, length: 0)
        }
    }

    /// As the profile's marking says: the marking goes in over the marked text, or the selection
    /// where none stands, and is marked there, the selection put where `selectionRange` says within
    /// it. An empty one takes the marked text away, or leaves it, as the profile says. Over text
    /// that is there - selected or marked - and wherever nobody said, the fake fails the case.
    public func setMarkedText(_ text: String, selectionRange: NSRange, replacementRange: NSRange) {
        calls.append(.setMarkedText(text, selectionRange: selectionRange, replacementRange: replacementRange))
        guard let marking = profile.marking else { return unsaid("setMarkedText on \(profile), which nobody saw take marked text") }
        guard replacementRange.location == NSNotFound else { return unsaid("setMarkedText on \(profile) was given \(replacementRange)") }
        let target = marked ?? selection
        if text.isEmpty, marked != nil {
            switch marking.emptied {
            case .takesItAway?: break
            case .leavesIt?: return
            case nil: return unsaid("an empty marking was set over the marked text of \(profile), and nobody said what it does")
            }
        }
        guard target.length == 0 || marking.replaces == true else {
            return unsaid("a marking was set over \(target.length) units of \(profile), and nobody measured it replacing them")
        }
        replace(target, with: text)
        marked = text.isEmpty ? nil : NSRange(location: target.location, length: text.utf16.count)
        selection = NSRange(location: target.location + selectionRange.location, length: selectionRange.length)
    }

    /// `range` of the field holding `words` in place of what it held, the caret after them: shown
    /// blank where the input method put them, as its inserted words are, unless `shown` says otherwise.
    private func replace(_ range: NSRange, with words: String, shown typed: String? = nil) {
        text = (text as NSString).replacingCharacters(in: range, with: words)
        shown = (shown as NSString).replacingCharacters(in: range, with: typed ?? String(repeating: " ", count: words.utf16.count))
        selection = NSRange(location: range.location + words.utf16.count, length: 0)
    }

    /// As the measured clients take it: at NSNotFound the words replace the marked text, or the
    /// selection where none stands, an explicit range is honoured only with document access, and the
    /// field keeps of what its `maxLength` has no room for what the profile's overflow says, leaving
    /// the caret after what it kept.
    public func insertText(_ words: String, replacementRange range: NSRange) {
        calls.append(.insertText(words, replacementRange: range))
        duringInsert()
        guard unkept == nil else { return answeredAfterUnkept("insertText(\(words.debugDescription), \(range))") }
        // Nobody measured an explicit range given beside marked text, so the fake answers none.
        guard range.location == NSNotFound || marked == nil else {
            return unsaid("insertText into \(profile) was given \(range) while marked text stands, and nobody measured it")
        }
        let replaced = range.location == NSNotFound || profile.access == .none ? marked ?? selection : range
        marked = nil
        // No client giving document access with less than the field's text was measured taking an
        // explicit range, so the fake answers none.
        guard range.location == NSNotFound || profile.access == .none || profile.access == .toTheField else {
            Issue.record("insertText into \(profile) was given \(range), and nobody measured such a client taking one")
            return
        }
        // No client was measured answering a range past the end of its field, so the fake answers
        // none: it fails the case that handed it one, naming the range, rather than guess.
        guard Self.holds(replaced, in: text) else {
            Issue.record("insertText into \(profile) holding \(text.utf16.count) units was given \(replaced), past the field")
            return
        }
        let room = maxLength.map { $0 - (text.utf16.count - replaced.length) } ?? .max
        let kept: String
        var dropped: String?
        if words.utf16.count <= room {
            kept = words
        } else {
            switch profile.overflow {
            case .keepsWhatFits: kept = Self.prefix(of: words, fitting: room)
            case .keepsThemAll: kept = words
            case .keepsNone: return
            case .keepsWhatFitsAnsweringAll:
                kept = Self.prefix(of: words, fitting: room)
                dropped = String(words.dropFirst(kept.count))
            case nil:
                Issue.record("insertText into \(profile) overflowed its maxlength, and nobody said what it keeps")
                return
            }
        }
        text = (text as NSString).replacingCharacters(in: replaced, with: kept)
        shown = (shown as NSString).replacingCharacters(in: replaced, with: String(repeating: " ", count: kept.utf16.count))
        selection = NSRange(location: replaced.location + kept.utf16.count, length: 0)
        unkept = dropped
    }

    /// The most whole characters of `words` that fit in `room` UTF-16 units.
    private static func prefix(of words: String, fitting room: Int) -> String {
        var left = room
        return String(words.prefix { character in
            left -= character.utf16.count
            return left >= 0
        })
    }
}
