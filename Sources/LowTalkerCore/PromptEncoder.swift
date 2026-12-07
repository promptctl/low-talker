import Foundation
import WhisperKit

/// What Whisper is told before it hears: a vocabulary's terms, then the last words of the text the
/// utterance follows, as the decoder's prompt tokens.
///
/// [LAW:single-enforcer] The one rule a vocabulary is held to for Whisper, at both borders it
/// crosses: the config file, where a mode's terms are read before any press can use
/// them, and the engine, where the server's prompt and the bench's terms arrive with
/// the audio. [LAW:no-silent-failure] Past the limit WhisperKit would keep the last of
/// the prompt and say nothing, losing the first terms without a word said; this refuses
/// the vocabulary with its size instead. The text followed is the field's, not the person's
/// configuration, so it is never refused: it gets the room the vocabulary leaves, up to
/// `followedTokens`, and only its last words are told.
public struct PromptEncoder: Sendable {
    private let limit: Int
    private let tokens: @Sendable (String) -> [Int]

    /// The most tokens of the text followed that a prompt carries. Every prompt token costs a
    /// decoder step on every pass, about 11 ms each on the turbo model, and a dozen words is
    /// the clause before the cursor: measured on low-voice-edit-1jf.41d (cmt-5ec0bc3c), Whisper
    /// continued the field's sentence, spelling and names from 4 to 24 tokens of it, and the
    /// full limit would add 1.2 s to every pass.
    static let followedTokens = 16

    /// An encoder over any tokenization, keeping at most `limit` tokens; a test hands it one
    /// it can count by eye.
    public init(limit: Int, tokens: @escaping @Sendable (String) -> [Int]) {
        self.limit = limit
        self.tokens = tokens
    }

    /// Whisper's: the tokens WhisperKit would keep, its special tokens filtered out as
    /// its decoder does, up to the most it prefills. Every prompt token also takes one of
    /// the decoder steps a window has (`Constants.maxTokenContext` less one, prefill
    /// included), so a long vocabulary leaves a 30 s window fewer words to read.
    init(whisper tokenizer: any WhisperTokenizer) {
        let tokenizer = Tokenizer(whisper: tokenizer)
        self.init(limit: SpeechAlignedSegmentSeeker.promptTokenLimit) { text in
            tokenizer.whisper.encode(text: text).filter { $0 < tokenizer.whisper.specialTokens.specialTokenBegin }
        }
    }

    /// `vocabulary`, then the last words of `following` that fit the room it leaves, as the
    /// decoder's prompt, or why the engine cannot be told the vocabulary.
    ///
    /// The text followed is spoken as a segment's text is, each word after one space, and cut at
    /// a word, so the prompt never opens on part of one. Whisper's tokenizer splits at the space
    /// before every word, so the two parts encode apart exactly as they would together, and
    /// fewer words never take more tokens: the cut is a binary search over where the words told
    /// begin.
    public func prompt(for vocabulary: Vocabulary, following: String) throws(VocabularyError) -> Prompt {
        let told = tokens(vocabulary.whisperPrompt)
        guard told.count <= limit else { throw .tooLong(tokens: told.count, limit: limit) }
        let room = min(Self.followedTokens, limit - told.count)
        let words = following.split(whereSeparator: \.isWhitespace)
        func spoken(from start: Int) -> String { words[start...].map { " " + $0 }.joined() }
        var (fits, over) = (words.count, -1)
        while fits - over > 1 {
            let middle = (fits + over) / 2
            if tokens(spoken(from: middle)).count <= room { fits = middle } else { over = middle }
        }
        let followed = words.indices.contains(fits) ? following[words[fits].startIndex...].count : 0
        return Prompt(tokens: told + tokens(spoken(from: fits)), followed: followed)
    }

    /// The encoder for an installed Whisper model, read from the store with no Core ML load, so a
    /// vocabulary can be checked long before the model is resident: its tokenizer alone.
    /// The size and the folders searched are WhisperKit's own, mirrored in
    /// `TokenizerChoice.swift`, so this reads the `tokenizer.json` the engine will.
    static func load(_ installed: InstalledModel) async throws(PromptsUnavailable) -> PromptEncoder {
        do {
            let variant = try ModelVariant(modelConfig: Data(contentsOf: installed.folder.appending(path: "config.json")))
            let tokenizer = try await ModelUtilities.loadTokenizer(
                for: variant,
                tokenizerFolder: installed.hub,
                additionalSearchPaths: variant.tokenizerSearchPaths(in: installed.folder)
            )
            return PromptEncoder(whisper: tokenizer)
        } catch {
            throw PromptsUnavailable(why: "\(error)")
        }
    }

    /// `@unchecked Sendable` because WhisperKit's tokenizer is a class the compiler cannot
    /// vouch for. Encoding reads it and writes nothing.
    private struct Tokenizer: @unchecked Sendable {
        let whisper: any WhisperTokenizer
    }
}

/// A decoder's prompt: its tokens, and how much of the text the utterance follows they tell.
public struct Prompt: Equatable, Sendable {
    public let tokens: [Int]
    /// The characters of the text followed from the first word told to its end, counted in the
    /// text as it was given: none when no word of it fit, or there was none.
    public let followed: Int
}

/// The tokenizer did not load, Whisper's or the spotter's, so no vocabulary can be checked
/// against the engine.
///
/// Not a `ConfigError`: the file may be fine. What failed is the model the app carries,
/// and the config is not read at all rather than read unchecked. [LAW:no-silent-failure]
public struct PromptsUnavailable: Error, Equatable, Sendable, CustomStringConvertible {
    public let why: String

    public init(why: String) {
        self.why = why
    }

    public var description: String {
        "the model's tokenizer did not load, so no mode's vocabulary can be checked: \(why)"
    }
}
