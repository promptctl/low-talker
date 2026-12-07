import Foundation
@testable import LowTalkerCore
import LowTalkerCoreFakes
import TestProbes
import Testing

extension PromptEncoder {
    /// One token per word, so a test counts the prompt by eye; the limit is the most
    /// any test's vocabulary is told unless it says otherwise.
    static func countingWords(limit: Int = 1000) -> PromptEncoder {
        PromptEncoder(limit: limit) { text in text.split(separator: " ").map { _ in 0 } }
    }
}

extension Prompting {
    /// Every model a test's config names, told through `PromptEncoder.countingWords`.
    static func countingWords(limit: Int = 1000) -> Prompting {
        .counting(limit: limit)
    }
}

@Suite struct PromptEncoderTests {
    @Test func aVocabularyPastTheLimitIsRefusedWithItsSize() throws {
        let vocabulary = Vocabulary(try ["Brynleigh", "Fryslie", "Jaxxon"].map(Vocabulary.Term.init))
        #expect(throws: VocabularyError.tooLong(tokens: 3, limit: 2)) { try PromptEncoder.countingWords(limit: 2).prompt(for: vocabulary, following: "") }
        #expect(try PromptEncoder.countingWords(limit: 3).prompt(for: vocabulary, following: "").tokens.count == 3)
    }

    /// No terms and no text is no prompt, which every engine can be told.
    @Test func theEmptyVocabularyIsNoPrompt() throws {
        #expect(try PromptEncoder.countingWords(limit: 0).prompt(for: .empty, following: "") == Prompt(tokens: [], followed: 0))
    }

    /// An encoder that spells each word as its own token, so a test reads the prompt as words.
    static func spelling(limit: Int = 1000) -> (PromptEncoder, [String: Int]) {
        let words = "Kubernetes LowTalker one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen And so"
            .split(separator: " ").map(String.init)
        let ids = Dictionary(uniqueKeysWithValues: words.enumerated().map { ($1, $0) })
        return (PromptEncoder(limit: limit) { text in text.split(separator: " ").map { ids[String($0)]! } }, ids)
    }

    /// The vocabulary is told first, whole, and then the last words of the text followed, as many
    /// as `followedTokens` holds: the clause before the cursor, never all of a long field.
    @Test func theTextFollowedIsItsLastWordsAfterTheVocabulary() throws {
        let (encoder, ids) = Self.spelling()
        let field = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen"
        let prompt = try encoder.prompt(for: Vocabulary([try Vocabulary.Term("Kubernetes")]), following: field)
        let kept = Array(field.split(separator: " ").suffix(PromptEncoder.followedTokens)).map(String.init)
        #expect(prompt.tokens == [ids["Kubernetes"]!] + kept.map { ids[$0]! })
        #expect(prompt.followed == kept.joined(separator: " ").count)
    }

    /// The text gets only the room the vocabulary leaves, so a vocabulary near the limit is told
    /// whole and the field's text gives way: at the limit, none of it is told.
    @Test func theVocabularyTakesTheRoomFirst() throws {
        let (encoder, ids) = Self.spelling(limit: 4)
        let vocabulary = Vocabulary([try Vocabulary.Term("Kubernetes"), try Vocabulary.Term("LowTalker")])
        let prompt = try encoder.prompt(for: vocabulary, following: "one two three four")
        #expect(prompt.tokens == ["Kubernetes", "LowTalker", "three", "four"].map { ids[$0]! })
        #expect(prompt.followed == "three four".count)
        let (full, _) = Self.spelling(limit: 2)
        #expect(try full.prompt(for: vocabulary, following: "one two three four") == Prompt(tokens: ["Kubernetes", "LowTalker"].map { ids[$0]! }, followed: 0))
    }

    /// The field's own spacing is spoken as one space between words, and the count of what was
    /// followed is the field's own characters from the first word told to its end.
    @Test func theTextFollowedIsSpokenWordByWord() throws {
        let (encoder, ids) = Self.spelling(limit: 3)
        let prompt = try encoder.prompt(for: .empty, following: "one\n\nAnd  so\t ")
        #expect(prompt.tokens == ["one", "And", "so"].map { ids[$0]! })
        #expect(prompt.followed == "one\n\nAnd  so\t ".count)
        #expect(try encoder.prompt(for: .empty, following: " \n\t") == Prompt(tokens: [], followed: 0))
    }

    /// A word too long for the room is not split: the prompt opens on a whole word or on none.
    @Test func theTextFollowedIsCutAtAWord() throws {
        let encoder = PromptEncoder(limit: 3) { text in text.split(separator: " ").flatMap { word in Array(repeating: 0, count: word.count) } }
        #expect(try encoder.prompt(for: .empty, following: "abcd ab") == Prompt(tokens: [0, 0], followed: 2))
        #expect(try encoder.prompt(for: .empty, following: "abcd") == Prompt(tokens: [], followed: 0))
    }

    /// A store with no model in it fails the load as the model's, never as the config's.
    @Test func aStoreWithNoModelIsUnavailablePrompts() async throws {
        let empty = URL(filePath: NSTemporaryDirectory()).appending(path: "low-talker-\(UUID().uuidString)")
        let installed = InstalledModel(model: .default, folders: [.weights: empty.appending(path: "model"), .tokenizer: empty.appending(path: "tokenizer")], hub: empty)
        let error = await #expect(throws: PromptsUnavailable.self) { try await VocabularyCheck.load(installed) }
        #expect(error?.description.hasPrefix("the model's tokenizer did not load, so no mode's vocabulary can be checked: ") == true)
    }

    /// Parakeet's check is its spotter's tokenizer, read from the spotter's head with no Core ML
    /// load: a term it can spell is taken and one it cannot is refused naming what it lacks.
    @Test func aParakeetModelIsCheckedByItsSpottersTokenizer() async throws {
        let scratch = try ScratchStore(files: [:])
        let folders = try scratch.installParakeet([
            .weights: .init(files: [ParakeetModel.vocabulary: "{}"]),
            .spotterEncoder: .init(files: ["\(ParakeetModel.spotterEncoder)/model.mil": "encoder"]),
            .spotterHead: .init(files: [ParakeetModel.spotterTokenizer: String(decoding: try Data(contentsOf: Captured.url("tokenizer.json")), as: UTF8.self)]),
        ])
        let check = try await VocabularyCheck.load(try ModelStore(directory: scratch.root).installedModel(.parakeet(.tdtV3)))
        try check.check(Vocabulary([try Vocabulary.Term("Brynleigh Fryslie")]))
        #expect(throws: VocabularyError.unspellable(term: "K8s", piece: "8")) { try check.check(Vocabulary([try Vocabulary.Term("K8s")])) }
        try FileManager.default.removeItem(at: folders[.spotterHead]!.appending(path: ParakeetModel.spotterTokenizer))
        await #expect(throws: PromptsUnavailable.self) { try await VocabularyCheck.load(InstalledModel(model: .parakeet(.tdtV3), folders: folders, hub: scratch.root)) }
    }

    /// [LAW:nothing-unseen] The read's event: how long it took, and each model it failed for.
    @Test func theReadIsToldHowLongItTookAndWhichModelsFailed() {
        let read = Prompting([.default: .success(VocabularyCheck(.countingWords())), .parakeet(.tdtV3): .failure(PromptsUnavailable(why: "no vocabulary"))])
        #expect("\(Prompting.Load(after: .milliseconds(412), prompting: read))" == "prompt tokenizers: read in 412 ms; parakeet-tdt-0.6b-v3: the model's tokenizer did not load, so no mode's vocabulary can be checked: no vocabulary")
        #expect("\(Prompting.Load(after: .milliseconds(9), prompting: Prompting([.default: .success(VocabularyCheck(.countingWords()))])))" == "prompt tokenizers: read in 9 ms")
    }

    /// A model the build does not carry is refused by name, with the ones it does; a model whose
    /// check did not load refuses only the configs that name it.
    @Test func aModelIsCheckedOnlyByItsOwnEncoder() throws {
        let read = Prompting([.default: .success(VocabularyCheck(.countingWords())), .parakeet(.tdtV3): .failure(PromptsUnavailable(why: "no vocabulary"))])
        #expect(throws: ConfigError.modelNotCarried("base.en", carried: [.default, .parakeet(.tdtV3)])) { try read.check(for: "base.en") }
        #expect(throws: ConfigError.prompts(.parakeet(.tdtV3), PromptsUnavailable(why: "no vocabulary"))) { try read.check(for: .parakeet(.tdtV3)) }
        try read.check(for: .default).check(.empty)
    }
}
