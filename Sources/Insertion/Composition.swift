import Foundation
import GrammaticalNumber

/// A press's composition: the words it shows in the field as marked text, IMK's provisional text,
/// which each later request of the press commits over or replaces, named by the id the press minted
/// as its key went down.
///
/// [LAW:one-source-of-truth] The press names it, not the input method, so every request it makes
/// continues one composition whether or not an earlier answer reached it: a show whose answer the
/// port gave up on is continued by the press's next request all the same.
public struct Composition: Codable, Hashable, Sendable, CustomStringConvertible {
    public let id: UUID

    public init(id: UUID) {
        self.id = id
    }

    public var description: String { "composition \(id.uuidString.prefix(8))" }
}

/// What of a press's composition stands marked in the field once a request carrying it is done,
/// as the client itself reports it. Counts only: marked text is the person's words.
public enum Marked: Codable, Equatable, Sendable, CustomStringConvertible {
    /// The request's marking stands, where and as long as the client reports it.
    case shown
    /// Nothing of the press is marked: the request committed over its marked text, or removed it.
    case cleared
    /// The request asked for a marking the client does not show back, which leaves nothing of it
    /// marked: the input method's reason, in counts and its own words. A press asks for none again.
    case unshown(String)
    /// The request left nothing to mark, and the client still reports `length` UTF-16 units marked.
    case stranded(length: Int)

    public var description: String {
        switch self {
        case .shown: "its marking shown"
        case .cleared: "nothing of it marked"
        case .unshown(let reason): "its marking not shown, because \(reason)"
        case .stranded(let length): "\(counted(length, "UTF-16 unit", "UTF-16 units")) still marked"
        }
    }
}

/// What a composition the press did not end left in the field.
public enum Kept: Codable, Equatable, Sendable, CustomStringConvertible {
    /// The input method committed the marked text the client still showed, so it stands there as
    /// typed text. The person's words, so no line says it.
    case committed(String)
    /// No marked text stood where the composition was, and the input method committed none: the
    /// client ended it, keeping its words or dropping them, and nothing says which.
    case unknown

    public var description: String {
        switch self {
        case .committed(let text): "kept as typed text, \(counted(text.utf16.count, "UTF-16 unit", "UTF-16 units"))"
        case .unknown: "kept or dropped by the app, which did not say"
        }
    }
}

/// The app ended a press's composition itself, before the press did: it took a commit of it
/// (`commitComposition`), or focus moved off the client holding it, or the client no longer shows
/// it. Nothing of the request that learns it went in, and the press commits nothing more.
///
/// [LAW:types-are-the-program] Its own answer, not a refusal: it carries what the field kept,
/// which the press counts among the words the person is told landed, or stood.
public struct CompositionEnded: Error, Codable, Equatable, Sendable, InsertWarning {
    /// The app whose client held the composition.
    public let into: String
    public let kept: Kept

    public init(into: String, kept: Kept) {
        self.into = into
        self.kept = kept
    }

    public var reason: String { "\(into) ended your dictation's underlined words itself." }
    /// What became of the words is the press's to tell: those the app kept, and those held for the person.
    public var fate: String? { nil }
}
