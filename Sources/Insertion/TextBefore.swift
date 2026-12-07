import Darwin
import Foundation
import GrammaticalNumber
import Identity

/// What the input method answers when asked for the text before the cursor: the text a dictation
/// there would be fitted after, why the field cannot be read, or the refusal an insert there would
/// get. The text is the person's words, so nothing says it: `description` counts it.
///
/// [LAW:types-are-the-program] Three answers and no fourth. An input method from before this was
/// asked reads the question as no request and refuses it `requestWasNotReadable`, in the shape a
/// refusal here crosses in, so the app reads that as a refusal by name (`Wire.textBefore(of:)`).
public enum TextBefore: Codable, Equatable, Sendable, CustomStringConvertible {
    case read(String)
    /// The input method's reason, in counts and ranges.
    case unreadable(String)
    case refused(Refusal)

    public var description: String {
        switch self {
        case .read(let text): "read \(counted(text.count, "character", "characters"))"
        case .unreadable(let reason): "the field cannot be read: \(reason)"
        case .refused(let refusal): "refused \(refusal.rawValue)"
        }
    }
}

/// Why the app has no text before the cursor: the input method's answer when it gave none, or why
/// none came back.
///
/// [LAW:no-silent-failure] A press transcribes without the field either way, so each case is
/// what its record says rather than anything the press does differently.
public enum NoTextBefore: Error, Equatable, Sendable, CustomStringConvertible {
    case unreadable(String)
    case refused(Refusal)
    /// Refused for a reason this build has no name for, which only an input method of another
    /// build can give.
    case refusedForAnUnknownReason(String)
    case unreachable(WireFailure)
    /// This end could not write down who may answer, so it asked nobody.
    case answererUnreadable(PeerIdentity.Unreadable)

    public var description: String {
        switch self {
        case .unreadable(let reason): "the field cannot be read: \(reason)"
        case .refused(let refusal): "the input method refused: \(refusal.reason)"
        case .refusedForAnUnknownReason(let code): "the input method refused for a reason this app does not know (\(code))"
        case .unreachable(let failure): "\(failure)"
        case .answererUnreadable(let unreadable): "the app could not say which input method may answer it: \(unreadable)"
        }
    }
}

/// Something that reads the text before the cursor from the input method: `InputMethodInserter`
/// across the insert port, `FakeInputMethod` from its document.
///
/// **Blocking, and not to be called on the main actor or from a task**, as `Inserter` is not: the
/// one that crosses to the input method holds its thread in the kernel for up to its bound.
public protocol TextBeforeReader: Sendable {
    /// The text before the cursor in front, as a dictation there would be fitted after it, or why
    /// there is none.
    func textBefore() -> Result<String, NoTextBefore>
    /// The same read asked for from inside a task.
    func textBefore() async -> Result<String, NoTextBefore>
}

public extension TextBeforeReader {
    /// The blocking call on a thread of its own, so nothing holds a cooperative thread or the main
    /// one for the length of the bound. [LAW:single-enforcer] Kept here once, as `Inserter`'s
    /// awaited overload is; a reader that never blocks answers at once instead.
    func textBefore() async -> Result<String, NoTextBefore> {
        await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: textBefore()) }.start()
        }
    }
}

extension TextBefore {
    /// What this answer comes to for the app: the text, or why there is none.
    /// [LAW:parse-dont-validate] The wire's sum ends here.
    var outcome: Result<String, NoTextBefore> {
        switch self {
        case .read(let text): .success(text)
        case .unreadable(let reason): .failure(.unreadable(reason))
        case .refused(let refusal): .failure(.refused(refusal))
        }
    }
}
