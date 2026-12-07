import CoreML
import Foundation
@testable import LowTalkerCore
import LowTalkerCoreFakes
import Synchronization
import TestProbes
import Testing

/// A Parakeet network whose joint reads from a script: a token at each sample it names, a blank
/// everywhere else. Each frame's feature is the sample it starts at, counted from the utterance's
/// first, so a script names where words sound whatever window they fall in. Its encoder returns
/// a frame per 80 ms and one more starting at the window's last sample, as the published
/// encoder's length does: 16,000 samples are 13 frames.
struct ScriptedNetwork: ParakeetNetwork {
    /// The token sounding at a sample, and the duration index the joint gives it.
    var spoken: [Int: (token: Int, duration: Int)] = [:]
    /// What the joint answers at a frame the script leaves silent.
    var silence = JointStep(token: ParakeetWindow.blank, probability: 1, duration: 1)
    var probability: Float = 0.5
    /// Every token the predictor was fed, and the prediction each joint call was handed.
    let log = Log()

    final class Log: Sendable {
        let fed = Mutex<[Int]>([])
        let handed = Mutex<[Float]>([])
    }

    var startState: PredictorState { PredictorState(hidden: [], cell: []) }

    func encode(_ samples: ArraySlice<Float>) throws -> EncodedWindow {
        EncodedWindow(frames: stride(from: samples.startIndex, through: samples.endIndex, by: ParakeetWindow.frameSamples).map { EncodedFrame(features: [Float($0)]) })
    }

    func predict(_ token: Int, from state: PredictorState) throws -> (Prediction, PredictorState) {
        log.fed.withLock { $0.append(token) }
        return (Prediction(features: [Float(token)]), PredictorState(hidden: state.hidden + [Float(token)], cell: state.cell))
    }

    func joint(_ frame: EncodedFrame, _ prediction: Prediction) throws -> JointStep {
        log.handed.withLock { $0.append(prediction.features[0]) }
        let start = Int(frame.features[0])
        // A frame says its tokens in the order of their samples, and a token already said is not
        // said again by the frame after it.
        guard let said = spoken.sorted(by: { $0.key < $1.key }).first(where: { (start..<start + ParakeetWindow.frameSamples).contains($0.key) && prediction.features[0] != Float($0.value.token) })?.value else {
            return silence
        }
        return JointStep(token: said.token, probability: probability, duration: said.duration)
    }
}

/// A spotter whose frames read from a script: the class sounding at each sample it names, the
/// blank everywhere else, each the one class of its row likely and the rest far less so.
struct ScriptedSpotter: SpotterNetwork {
    var said: [Int: Int] = [:]
    /// The windows the spotter was handed, by their sample counts.
    let log = Log()

    final class Log: Sendable {
        let windows = Mutex<[Int]>([])
    }

    func logProbabilities(_ samples: ArraySlice<Float>) throws -> [[Float]] {
        log.windows.withLock { $0.append(samples.count) }
        return stride(from: samples.startIndex, through: samples.endIndex, by: ParakeetWindow.frameSamples).map { start in
            let sounding = said.first { (start..<start + ParakeetWindow.frameSamples).contains($0.key) }?.value ?? SpotterClasses.blank
            return (0..<SpotterClasses.count).map { $0 == sounding ? Foundation.log(0.98) : -12 }
        }
    }
}

/// The stub spotter tokenizer: `Zed` is the one piece `▁Zed`, id 5.
let spotterTokenizer = try! SpotterTokenizer(json: Data(ScratchStore.spotterTokenizer.utf8))

/// A vocabulary of control pieces, words that start with a space, and pieces that continue one.
let vocabulary = try! ParakeetVocabulary(pieces: (0..<ParakeetWindow.blank).map { id in
    switch id {
    case 0: "<unk>"
    case 1: "<|endoftext|>"
    case 300: " one"
    case 301: " two"
    case 302: " three"
    case 303: " four"
    case 304: "teen"
    case 305: "."
    default: " w\(id)"
    }
})

@Suite struct TDTDecodingTests {
    /// `count` frames from frame `first` on, each frame's feature the sample it starts at.
    static func frames(_ count: Int, from first: Int = 0) -> EncodedFrames {
        EncodedFrames(first: first, frames: (first..<first + count).map { EncodedFrame(features: [Float($0 * ParakeetWindow.frameSamples)]) })
    }

    /// One decode of `count` frames over `network` from the utterance's start, all of it committed.
    static func decode(_ network: ScriptedNetwork, frames count: Int) throws -> (tokens: [TDTDecoding.EmittedToken], frontier: TDTDecoding.Frontier, facts: ParakeetPassFacts) {
        var facts = ParakeetPassFacts()
        let decoded = try TDTDecoding(network: network).decode(Self.frames(count), from: .start(network), committingBefore: count, facts: &facts)
        return (decoded.committed, decoded.frontier, facts)
    }

    /// A token is emitted at its frame and fed to the predictor; a blank is not; decoding starts
    /// from the blank as the start symbol.
    @Test func aTokenIsEmittedAtItsFrameAndFedOn() throws {
        let network = ScriptedNetwork(spoken: [2_560: (300, 1)])
        let decoded = try Self.decode(network, frames: 4)
        #expect(decoded.tokens == [.init(id: 300, sample: 2_560, probability: 0.5)])
        #expect(network.log.fed.withLock { $0 } == [ParakeetWindow.blank, 300])
        #expect(decoded.facts == ParakeetPassFacts(blanks: 3))
    }

    /// A duration skips the frames it covers: the joint is asked nothing about them.
    @Test func aDurationSkipsTheFramesItCovers() throws {
        let network = ScriptedNetwork(spoken: [0: (300, 3)])
        _ = try Self.decode(network, frames: 5)
        // Frame 0 emits and covers frames 1 and 2 (duration 3 frames); frames 3 and 4 are blanks.
        #expect(network.log.handed.withLock { $0.count } == 3)
    }

    /// A blank whose duration is 0 would never move, so it moves one frame.
    @Test func aBlankAlwaysMovesOn() throws {
        let decoded = try Self.decode(ScriptedNetwork(silence: JointStep(token: ParakeetWindow.blank, probability: 1, duration: 0)), frames: 3)
        #expect(decoded.facts.blanks == 3)
    }

    /// A frame that keeps emitting at duration 0 is left after `maxSymbolsPerFrame` tokens, and the
    /// count starts again at the next frame.
    @Test func aFrameIsLeftAfterTheMostTokensItMayEmit() throws {
        let decoded = try Self.decode(ScriptedNetwork(silence: JointStep(token: 300, probability: 0.9, duration: 0)), frames: 2)
        #expect(decoded.tokens.count == 2 * ParakeetWindow.maxSymbolsPerFrame)
        #expect(decoded.facts.forcedAdvances == 2)
    }

    /// A decode committing before any frame reads the tokens of one decode, and resumed from the
    /// frontier it committed to, it reads on to the tokens of one decode, and so is where they
    /// stop, as a stream's passes decode an utterance: a token whose duration runs past the
    /// boundary carries its frontier past it, and two tokens on one frame stay on it.
    @Test func resumingAtAnyFrameDecodesAsOneDecode() throws {
        let network = ScriptedNetwork(spoken: [1_280: (300, 4), 7_680: (301, 0), 7_681: (305, 2), 11_520: (302, 1)])
        let whole = try Self.decode(network, frames: 12)
        #expect(whole.tokens.map(\.id) == [300, 301, 305, 302])
        for stop in 0...12 {
            var facts = ParakeetPassFacts()
            let decoding = TDTDecoding(network: network)
            let first = try decoding.decode(Self.frames(12), from: .start(network), committingBefore: stop, facts: &facts)
            #expect(first.committed + first.tentative == whole.tokens, "committed before frame \(stop)")
            let rest = try decoding.decode(Self.frames(12), from: first.frontier, committingBefore: 12, facts: &facts)
            #expect(first.committed + rest.committed == whole.tokens, "committed before frame \(stop)")
            #expect(rest.frontier == whole.frontier, "committed before frame \(stop)")
        }
    }

    /// A decode leaves the frontier its last committed token left, not the boundary, so the blanks
    /// after that token are read again by the decode that resumes; one that committed nothing
    /// leaves the frontier it started from.
    @Test func theFrontierIsWhereTheLastTokenLeftTheDecode() throws {
        let decoded = try Self.decode(ScriptedNetwork(spoken: [2_560: (300, 1)]), frames: 8)
        #expect(decoded.frontier.frame == 3)
        let network = ScriptedNetwork()
        #expect(try Self.decode(network, frames: 8).frontier == .start(network))
    }

    /// A decode asks the joint about each frame once: the blanks between its last committed token
    /// and the boundary, which the next decode reads again, are read once in this one.
    @Test func aDecodeReadsEachFrameOnce() throws {
        let network = ScriptedNetwork(spoken: [2_560: (300, 1)])
        var facts = ParakeetPassFacts()
        let decoded = try TDTDecoding(network: network).decode(Self.frames(8), from: .start(network), committingBefore: 6, facts: &facts)
        #expect(decoded.committed.map(\.id) == [300])
        #expect(decoded.frontier.frame == 3)
        #expect(network.log.handed.withLock { $0.count } == 8)
        #expect(facts.blanks == 7)
    }

    /// A duration that runs past the boundary carries the frontier past it: resumed, the joint is
    /// asked nothing about the frames it covers.
    @Test func aDurationCarriesTheFrontierPastTheBoundary() throws {
        let network = ScriptedNetwork(spoken: [1_280: (300, 4)])
        var facts = ParakeetPassFacts()
        let decoding = TDTDecoding(network: network)
        let first = try decoding.decode(Self.frames(6), from: .start(network), committingBefore: 2, facts: &facts)
        #expect(first.frontier.frame == 5)
        let asked = network.log.handed.withLock { $0.count }
        _ = try decoding.decode(Self.frames(6), from: first.frontier, committingBefore: 6, facts: &facts)
        // Frame 1 emits and covers frames 2 through 4; only frame 5 is left to ask about.
        #expect(network.log.handed.withLock { $0.count } == asked + 1)
    }

    /// A frame emits at most `maxSymbolsPerFrame` tokens however many passes decode it: a pass
    /// that hears more on a frame than the pass before it emits only what the frame has left.
    @Test func aFrameEmitsItsMostTokensAcrossPasses() throws {
        let quiet = ScriptedNetwork(spoken: [0: (300, 0)])
        var facts = ParakeetPassFacts()
        let first = try TDTDecoding(network: quiet).decode(Self.frames(2), from: .start(quiet), committingBefore: 1, facts: &facts)
        #expect(first.committed.map(\.id) == [300])
        #expect(first.frontier.frame == 0)
        let louder = ScriptedNetwork(silence: JointStep(token: 301, probability: 0.9, duration: 0))
        let next = try TDTDecoding(network: louder).decode(Self.frames(1), from: first.frontier, committingBefore: 1, facts: &facts)
        #expect(next.committed.count == ParakeetWindow.maxSymbolsPerFrame - 1)
        #expect(next.frontier.frame == 1)
    }

    /// A hold that wants the engine cancels a decode between frames.
    @Test func aCancelledDecodeStopsBetweenFrames() async throws {
        let network = ScriptedNetwork()
        let decoding = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try Self.decode(network, frames: 4)
        }
        await #expect {
            try await decoding.value
        } throws: { error in
            if case TranscriptionFailure.cancelled = error { true } else { false }
        }
        #expect(network.log.handed.withLock { $0.count } == 0)
    }

    /// A duration index past the model's durations fails the reading by name.
    @Test func aDurationPastTheDurationsIsRefused() throws {
        #expect(throws: ParakeetReadingError.durationOutOfRange(5)) {
            try Self.decode(ScriptedNetwork(silence: JointStep(token: ParakeetWindow.blank, probability: 1, duration: 5)), frames: 1)
        }
    }

    /// [LAW:nothing-unseen] Every count, zeros included, is on the pass's line.
    @Test func thePassSaysWhatItDid() {
        let facts = ParakeetPassFacts(
            samples: 52_800, arrived: 48_000, windows: 1, frames: 38, resumed: 3, boundary: 13, frontier: 14, committed: 4, tentative: 6, blanks: 30,
            forcedAdvances: 0, confirmed: 3, settled: 12_800, spotterFrames: 38, candidates: 4, outscored: 1, spotted: 2
        )
        #expect("\(facts)" == "parakeet pass: 52800 samples, 48000 arrived, in 1 windows of 38 frames; resumed at frame 3, committed 4 tokens before frame 13 to frame 14, 6 tentative, 30 blanks, 0 forced advances; confirmed 3 words, settled at sample 12800; spotter: 38 frames, 4 candidates, 1 outscored, 2 spotted")
    }
}

@Suite struct ParakeetWordsTests {
    static func token(_ id: Int, at frame: Int, _ probability: Float = 0.5) -> TDTDecoding.EmittedToken {
        .init(id: id, sample: frame * ParakeetWindow.frameSamples, probability: probability)
    }

    static func words(_ tokens: [TDTDecoding.EmittedToken]) throws -> [HeardWord] {
        try vocabulary.spoken(tokens).map { try vocabulary.word($0) }
    }

    /// A word starts at each space-led piece and runs to the end of its last token's frame; a piece
    /// without a space joins the word before it, as sure as both pieces' probabilities together.
    @Test func piecesGroupIntoTimedWords() throws {
        let words = try Self.words([Self.token(300, at: 1), Self.token(302, at: 4, 0.5), Self.token(304, at: 5, 0.25)])
        #expect(Transcript(words: words.map(\.transcript)).text == " one threeteen")
        #expect(words.map(\.transcript.time) == [0.08...0.16, 0.32...0.48])
        #expect(words.map(\.confidence.value) == [0.5, 0.125])
    }

    /// A first piece that continues a word still carries the leading space every transcript word
    /// does.
    @Test func aFirstPieceWithNoSpaceStartsAWord() throws {
        #expect(try Self.words([Self.token(304, at: 0)]).map(\.text) == [" teen"])
    }

    /// A word's tokens are the same however many tokens follow them, so the words of tokens decoded
    /// so far open the words of the same tokens and more.
    @Test func aWordsTokensDoNotDependOnWhatFollows() throws {
        let tokens = [Self.token(300, at: 1), Self.token(304, at: 2), Self.token(301, at: 3), Self.token(305, at: 4), Self.token(302, at: 6)]
        let whole = try vocabulary.spoken(tokens)
        for count in 0...tokens.count {
            let part = try vocabulary.spoken(Array(tokens.prefix(count)))
            #expect(Array(part.dropLast()) == Array(whole.prefix(max(0, part.count - 1))))
            #expect(part.last.map { whole[part.count - 1].tokens.starts(with: $0.tokens) } ?? true)
        }
    }

    /// A control piece or a probability outside 0...1 fails the reading, naming it, rather than
    /// vanishing from the transcript.
    @Test func whatCannotBeAWordIsRefused() {
        #expect(throws: ParakeetReadingError.controlToken(id: 0, piece: "<unk>")) { try Self.words([Self.token(0, at: 0)]) }
        #expect(throws: ParakeetReadingError.probabilityOutsideUnitInterval(1.5, piece: " one")) { try Self.words([Self.token(300, at: 0, 1.5)]) }
        #expect(throws: ParakeetReadingError.tokenOutsideVocabulary(ParakeetWindow.blank)) { try Self.words([Self.token(ParakeetWindow.blank, at: 0)]) }
    }

    /// The vocabulary file is read whole or refused: every id up to the blank, none missing.
    @Test func theVocabularyIsReadWholeOrRefused() throws {
        let whole = Dictionary(uniqueKeysWithValues: (0..<ParakeetWindow.blank).map { (String($0), " p\($0)") })
        _ = try ParakeetVocabulary(json: JSONEncoder().encode(whole))
        var gap = whole
        gap["7"] = nil
        gap["8192"] = " extra"
        #expect(throws: ParakeetLoadError.vocabulary("it has no piece for id 7 of 8192")) { try ParakeetVocabulary(json: JSONEncoder().encode(gap)) }
        #expect(throws: ParakeetLoadError.self) { try ParakeetVocabulary(json: Data("[]".utf8)) }
    }
}

@Suite struct ParakeetWindowTests {
    /// Audio one window holds is one span, from where the pass starts.
    @Test func whatOneWindowHoldsIsOneSpan() {
        #expect(ParakeetWindow.spans(of: [Float](repeating: 0.1, count: 100_000), from: 4_000) == [4_000..<100_000])
    }

    /// Longer audio is cut at the quietest frame of each window's last two seconds, and every span
    /// fits the encoder.
    @Test func longAudioIsCutInItsPause() {
        var samples = [Float](repeating: 0.5, count: 400_000)
        let pause = 180 * ParakeetWindow.frameSamples
        for index in pause..<pause + ParakeetWindow.frameSamples { samples[index] = 0 }
        let spans = ParakeetWindow.spans(of: samples, from: 0)
        #expect(spans == [0..<pause, pause..<400_000])
        #expect(spans.allSatisfy { $0.lowerBound % ParakeetWindow.frameSamples == 0 })
        #expect(spans.allSatisfy { $0.count <= ParakeetWindow.samples })
    }

    /// With no pause to find, the cut still falls within the window's last two seconds.
    @Test func audioWithNoPauseIsStillCutToFit() {
        let spans = ParakeetWindow.spans(of: [Float](repeating: 0.5, count: 700_000), from: 0)
        #expect(spans.count == 3)
        #expect(spans.allSatisfy { $0.count <= ParakeetWindow.samples })
        #expect(spans.dropLast().allSatisfy { $0.count >= ParakeetWindow.samples - AudioClip.sampleCount(for: 2) - ParakeetWindow.frameSamples })
        #expect(spans.last?.upperBound == 700_000)
    }

    /// Audio the encoder takes whole is one window, handed all of it, from the utterance's first
    /// sample, whichever frame it is read from: the audio before that frame is context.
    @Test func audioOneWindowHoldsIsHandedWhole() {
        #expect(ParakeetWindow.windows(of: [Float](repeating: 0.1, count: 100_000), from: 3) == [EncoderWindow(input: 0..<100_000, frames: 3..<79)])
    }

    /// Longer audio is read in windows whose frames run on from one to the next with none
    /// missed or read twice, each handed at most what the encoder takes, ending where its frames
    /// do and starting on the frame grid, so its frames are the utterance's.
    @Test func longAudioIsReadInWindowsThatTileItsFrames() {
        var samples = [Float](repeating: 0.5, count: 400_000)
        let pause = 180 * ParakeetWindow.frameSamples
        for index in pause..<pause + ParakeetWindow.frameSamples { samples[index] = 0 }
        let windows = ParakeetWindow.windows(of: samples, from: 4)
        #expect(windows.map(\.frames) == [4..<180, 180..<ParakeetWindow.frames(before: 400_000)])
        #expect(windows.map(\.input.upperBound) == [pause, 400_000])
        #expect(windows.allSatisfy { $0.input.count <= ParakeetWindow.samples && $0.input.lowerBound % ParakeetWindow.frameSamples == 0 })
        #expect(windows.allSatisfy { $0.input.lowerBound / ParakeetWindow.frameSamples <= $0.frames.lowerBound })
    }

    /// The encoder's rows for a window are read from the frame its input starts at; an encoder
    /// that returned too few is refused by name.
    @Test func aWindowKeepsTheRowsOfItsFramesOrIsRefused() throws {
        let window = EncoderWindow(input: 2_560..<12_800, frames: 5..<10)
        #expect(try window.kept(Array(0..<9), by: "Encoder") == [3, 4, 5, 6, 7])
        #expect(throws: ParakeetLoadError.interface(model: "Encoder", "it returned 7 frames for 10240 samples, where 8 start in them")) {
            try window.kept(Array(0..<7), by: "Encoder")
        }
    }
}

/// A frontier at `frame`, with nothing predicted: what `ParakeetHearing` carries, not reads.
private func frontier(_ frame: Int) -> TDTDecoding.Frontier {
    TDTDecoding.Frontier(frame: frame, prediction: Prediction(features: []), state: PredictorState(hidden: [], cell: []), emitted: 0)
}

/// A token at `frame`.
private func token(_ id: Int, at frame: Int) -> TDTDecoding.EmittedToken {
    .init(id: id, sample: frame * ParakeetWindow.frameSamples, probability: 0.5)
}

/// A term the spotter heard as one word over the frames from `first` to `last`.
private func term(_ text: String, _ first: Int, _ last: Int) -> SpottedTerm {
    SpottedTerm(words: [HeardWord(text: text, first: first * ParakeetWindow.frameSamples, last: first * ParakeetWindow.frameSamples, confidence: 0.9)], last: last * ParakeetWindow.frameSamples)
}

@Suite struct ParakeetHearingTests {
    static let start = ParakeetHearing(from: frontier(0))

    /// A committed word is open while a later piece can still join it, so it stays unconfirmed
    /// with the punctuation read after it, and is confirmed with that punctuation once a committed
    /// word opens after it. Nothing confirmed is ever repunctuated.
    @Test func aWordIsConfirmedOnceACommittedWordOpensAfterIt() throws {
        let first = try Self.start.heard(committed: [token(300, at: 1), token(301, at: 4)], tentative: [token(305, at: 5)], frontier: frontier(5), spotted: [], vocabulary: vocabulary)
        #expect(first.confirmed.map(\.text) == [" one"])
        #expect(first.unconfirmed.map(\.text) == [" two."])
        #expect(first.settled == 4 * ParakeetWindow.frameSamples)
        let second = try first.heard(committed: [token(305, at: 5), token(302, at: 7)], tentative: [], frontier: frontier(8), spotted: [], vocabulary: vocabulary)
        #expect(second.confirmed.map(\.text) == [" one", " two."])
        #expect(second.unconfirmed.map(\.text) == [" three"])
        #expect([first, second].allSatisfy { $0.partial(unread: nil).repunctuated == 0 })
    }

    /// A committed token of duration 0 leaves the frontier on its own frame, and is still held
    /// as committed: the next pass's decode resumes after it, so its word is never heard twice.
    @Test func aTokenOnTheFrontiersFrameIsCommitted() throws {
        let heard = try Self.start.heard(committed: [token(300, at: 1), token(301, at: 4)], tentative: [token(305, at: 6)], frontier: frontier(4), spotted: [], vocabulary: vocabulary)
        #expect(heard.pending == [token(301, at: 4)])
        let next = try heard.heard(committed: [token(305, at: 6), token(302, at: 8)], tentative: [], frontier: frontier(9), spotted: [], vocabulary: vocabulary)
        #expect(next.transcript.text == " one two. three")
    }

    /// A pass that commits nothing confirms nothing, and its tentative words are the reading.
    @Test func nothingCommittedConfirmsNothing() throws {
        let heard = try Self.start.heard(committed: [], tentative: [token(300, at: 2)], frontier: frontier(0), spotted: [], vocabulary: vocabulary)
        #expect(heard.confirmed.isEmpty)
        #expect(heard.settled == 0)
        #expect(heard.partial(unread: nil).text == " one")
    }

    /// A term heard across the open word's start holds confirmation back to its first frame, so
    /// it is not confirmed in part: the words it was heard as stay the passes' to read.
    @Test func aTermAcrossTheOpenWordHoldsConfirmationBackToItsStart() throws {
        let committed = [token(300, at: 1), token(400, at: 4), token(401, at: 6)]
        let bare = try Self.start.heard(committed: committed, tentative: [], frontier: frontier(7), spotted: [], vocabulary: vocabulary)
        #expect(bare.confirmed.map(\.text) == [" one", " w400"])
        let held = try Self.start.heard(committed: committed, tentative: [], frontier: frontier(7), spotted: [term(" Zed", 4, 6)], vocabulary: vocabulary)
        #expect(held.confirmed.map(\.text) == [" one"])
        #expect(held.unconfirmed.map(\.text) == [" Zed"])
        #expect(held.settled == 4 * ParakeetWindow.frameSamples)
        #expect(held.pending == [token(400, at: 4), token(401, at: 6)])
    }

    /// A term heard wholly before the open word is confirmed in its spelling.
    @Test func aTermBeforeTheOpenWordIsConfirmedInItsSpelling() throws {
        let heard = try Self.start.heard(committed: [token(300, at: 1), token(400, at: 3), token(301, at: 8)], tentative: [], frontier: frontier(9), spotted: [term(" Zed", 3, 4)], vocabulary: vocabulary)
        #expect(heard.confirmed.map(\.text) == [" one", " Zed"])
        #expect(heard.unconfirmed.map(\.text) == [" two"])
    }
}

@Suite struct ParakeetReaderTests {
    /// Four seconds of words: two pieces on one frame, a word continued by a piece, punctuation,
    /// a duration that carries the decode four frames on, two words on one frame, and a last word
    /// within the right context of the end.
    static let spoken: [Int: (token: Int, duration: Int)] = [
        2 * 1_280: (300, 1), 6 * 1_280: (303, 0), 6 * 1_280 + 1: (304, 2), 12 * 1_280: (301, 1), 13 * 1_280: (305, 1),
        20 * 1_280: (302, 4), 30 * 1_280: (300, 1), 33 * 1_280: (301, 0), 33 * 1_280 + 1: (302, 1), 47 * 1_280: (303, 1),
    ]
    static let clip = [Float](repeating: 0.1, count: 64_000)

    static func reader(_ spoken: [Int: (token: Int, duration: Int)] = Self.spoken, network: (any ParakeetNetwork)? = nil, spotter: ScriptedSpotter = ScriptedSpotter()) throws -> ParakeetReader {
        try ParakeetReader(network: network ?? ScriptedNetwork(spoken: spoken), vocabulary: vocabulary, spotter: spotter, tokenizer: spotterTokenizer)
    }

    /// However the hold cuts the speech into passes, the transcript is the one a single pass over
    /// the whole of it reads, word for word and time for time; and confirmed words only grow, so
    /// every partial's open the transcript and no word is heard twice.
    @Test(arguments: [1_600, 5_920, 64_000])
    func passesReadTheTranscriptOnePassReads(every step: Int) throws {
        let reader = try Self.reader()
        let batch = try ParakeetSchedule.batch(Self.clip, by: reader)
        #expect(batch.text == " one fourteen two. three one two three four")
        let heard = try ParakeetSchedule.streamed(Self.clip, every: step, by: reader)
        #expect(heard.last?.transcript == batch)
        for (earlier, later) in zip(heard, heard.dropFirst()) {
            #expect(later.confirmed.starts(with: earlier.confirmed))
        }
        #expect(batch.words.starts(with: try #require(heard.last).confirmed))
    }

    /// A term the spotter hears is heard once however the hold cuts the speech into passes: a pass
    /// finds it again only while it is unconfirmed, and once it is confirmed no pass reads its
    /// frames for a term again. The right context is short, so the term is confirmed while passes
    /// over the speech after it are still to come.
    @Test(arguments: [1_600, 5_920])
    func aSpottedTermIsHeardOnceHoweverThePassesFall(every step: Int) throws {
        let zed = try spotterTokenizer.terms(Vocabulary([try Vocabulary.Term("Zed")]))
        let spotter = ScriptedSpotter(said: [20 * 1_280: 5, 21 * 1_280: 5])
        let reader = try ParakeetReader(network: ScriptedNetwork(spoken: Self.spoken), vocabulary: vocabulary, spotter: spotter, tokenizer: spotterTokenizer, rightContext: 2)
        let batch = try ParakeetSchedule.batch(Self.clip, by: reader, spotting: zed)
        #expect(batch.text == " one fourteen two. Zed one two three four")
        let heard = try ParakeetSchedule.streamed(Self.clip, every: step, by: reader, spotting: zed)
        #expect(heard.last?.transcript == batch)
        for (earlier, later) in zip(heard, heard.dropFirst()) {
            #expect(later.confirmed.starts(with: earlier.confirmed))
        }
    }

    /// During the hold a pass commits its decode only before the right context of the audio that
    /// has arrived, not of the silence standing in for the rest: a word within it is not
    /// committed, so the word before it stays open.
    @Test func aWordWithinTheRightContextOfTheArrivedAudioIsNotCommitted() throws {
        let reader = try Self.reader([2 * 1_280: (300, 1), 10 * 1_280: (301, 1), 14 * 1_280: (302, 1)])
        let arrived = 12 * 1_280 + ParakeetReader.rightContext * ParakeetWindow.frameSamples
        let heard = try reader.read(ParakeetSchedule.holding(Self.clip, arrived: arrived), from: ParakeetHearing(from: reader.start), spotting: [])
        #expect(heard.frontier.frame == 11)
        #expect(heard.confirmed.map(\.text) == [" one"])
        #expect(heard.unconfirmed.map(\.text) == [" two", " three"])
    }

    /// Once the utterance has ended a pass commits all of it, so the last word, however close to
    /// the end, is decoded from the frontier the passes before it carried, and kept.
    @Test func theLastPassCommitsTheWholeUtterance() throws {
        let heard = try ParakeetSchedule.streamed(Self.clip, every: 1_600, by: Self.reader())
        #expect(heard[heard.count - 2].frontier.frame <= 47)
        let last = try #require(heard.last)
        #expect(last.pending == [.init(id: 303, sample: 47 * 1_280, probability: 0.5)])
        #expect(last.unconfirmed.map(\.text) == [" four"])
    }

    /// A word the encoder hears only once audio well past it has arrived, more than the right
    /// context a pass commits with, is still heard: a pass commits no blank after its last token,
    /// so frames one pass read as silence are read again by the next, with more audio after them.
    @Test func aWordHeardLaterThanTheRightContextIsKept() throws {
        let late = LateNetwork(ScriptedNetwork(spoken: [2 * 1_280: (300, 1), 10 * 1_280: (301, 1)]), lag: 8)
        let reader = try ParakeetReader(network: late, vocabulary: vocabulary, spotter: ScriptedSpotter(), tokenizer: spotterTokenizer, rightContext: 2)
        let heard = try ParakeetSchedule.streamed(Self.clip, every: 1_600, by: reader)
        #expect(heard.last?.transcript.text == " one two")
        for (earlier, later) in zip(heard, heard.dropFirst()) {
            #expect(later.confirmed.starts(with: earlier.confirmed))
        }
    }

    /// A pass the network fails reads nothing into the hearing it started from: the next pass,
    /// from that same hearing, ends where a run that never failed ends.
    @Test func aFailedPassLeavesTheHearingItStartedFrom() throws {
        let reader = try Self.reader()
        let before = try ParakeetSchedule.streamed(Self.clip, every: 16_000, by: reader)[2]
        let speech = ParakeetSchedule.holding(Self.clip, arrived: 40_000)
        let failing = try Self.reader(network: FailingNetwork(ScriptedNetwork(spoken: Self.spoken), failingJoint: 5))
        #expect(throws: TranscriptionFailure.self) { try failing.read(speech, from: before, spotting: []) }
        #expect(try failing.read(speech, from: before, spotting: []).transcript == reader.read(speech, from: before, spotting: []).transcript)
    }

    /// A term the spotter finds takes the place of the word the pass heard over it, and keeps that
    /// word's punctuation, which the spotter cannot hear; with no term told, the spotter reads no
    /// audio at all, and with one it reads what the encoder does.
    @Test func aSpottedTermTakesThePlaceOfTheWordHeardThere() throws {
        let spoken = [1 * 1_280: (301, 1), 4 * 1_280: (302, 0), 4 * 1_280 + 1: (305, 1), 7 * 1_280: (303, 1)]
        let samples = [Float](repeating: 0.1, count: 12_800)
        let zed = try spotterTokenizer.terms(Vocabulary([try Vocabulary.Term("Zed")]))
        let spotter = ScriptedSpotter(said: [4 * 1_280: 5, 5 * 1_280: 5])
        let told = try Self.reader(spoken, spotter: spotter)
        #expect(try told.read(ParakeetSchedule.ended(samples), from: ParakeetHearing(from: told.start), spotting: zed).transcript.text == " two Zed. four")
        #expect(spotter.log.windows.withLock { $0 } == [samples.count])
        let bare = ScriptedSpotter(said: [4 * 1_280: 5, 5 * 1_280: 5])
        let untold = try Self.reader(spoken, spotter: bare)
        #expect(try untold.read(ParakeetSchedule.ended(samples), from: ParakeetHearing(from: untold.start), spotting: []).transcript.text == " two three. four")
        #expect(bare.log.windows.withLock { $0 }.isEmpty)
    }

    /// [LAW:nothing-unseen] A pass's line counts what the spotter did: the frames it searched,
    /// the ends its search found, the terms the greedy reading outscored, and the terms heard.
    @Test func aPassCountsWhatTheSpotterDid() throws {
        let reader = try Self.reader([:], spotter: ScriptedSpotter(said: [3 * 1_280: 5, 4 * 1_280: 5]))
        let samples = [Float](repeating: 0.1, count: 28 * 1_280)
        var facts = ParakeetPassFacts()
        let windows = ParakeetWindow.windows(of: samples, from: 0)
        let spotted = try reader.spot(samples, in: windows, hearing: try spotterTokenizer.terms(Vocabulary([try Vocabulary.Term("Zed")])), facts: &facts)
        #expect(spotted.map { $0.words.map(\.text) } == [[" Zed"]])
        #expect(facts == ParakeetPassFacts(spotterFrames: 28, candidates: 2, outscored: 0, spotted: 1))
    }

    /// A reading the network cannot make into words fails the pass as unreadable.
    @Test func aPassFailsAsItsReading() throws {
        let reader = try Self.reader([3 * 1_280: (0, 1)])
        #expect {
            _ = try reader.read(ParakeetSchedule.ended(Self.clip), from: ParakeetHearing(from: reader.start), spotting: [])
        } throws: { error in
            if case TranscriptionFailure.unreadable(.parakeet(.controlToken(id: 0, _))) = error { true } else { false }
        }
    }
}

/// A network that hears a frame's word only once the window it was encoded in runs `lag` frames
/// past it, as an encoder attending across its whole window settles a frame only once the audio
/// after it has been heard; until then the frame is silence.
struct LateNetwork: ParakeetNetwork {
    let network: ScriptedNetwork
    let lag: Int

    init(_ network: ScriptedNetwork, lag: Int) {
        self.network = network
        self.lag = lag
    }

    var startState: PredictorState { network.startState }

    /// Each frame carries where its window ends after the sample it starts at.
    func encode(_ samples: ArraySlice<Float>) throws -> EncodedWindow {
        EncodedWindow(frames: try network.encode(samples).frames.map { EncodedFrame(features: $0.features + [Float(samples.endIndex)]) })
    }

    func predict(_ token: Int, from state: PredictorState) throws -> (Prediction, PredictorState) { try network.predict(token, from: state) }

    func joint(_ frame: EncodedFrame, _ prediction: Prediction) throws -> JointStep {
        let (start, end) = (frame.features[0], frame.features[1])
        return end - start < Float(lag * ParakeetWindow.frameSamples) ? network.silence : try network.joint(EncodedFrame(features: [start]), prediction)
    }
}

/// A network that hears nothing in a frame of digital silence, as an encoder hears a word's soft
/// tail in the quiet after it and nothing in the silence standing in for that quiet before it
/// arrives; elsewhere it answers as the network it wraps. It says each time it is asked to encode.
struct AudibleNetwork: ParakeetNetwork {
    let network: ScriptedNetwork
    let encoding: AsyncStream<Void>.Continuation

    var startState: PredictorState { network.startState }

    /// Each frame carries the peak of its samples.
    func encode(_ samples: ArraySlice<Float>) throws -> EncodedWindow {
        encoding.yield()
        return EncodedWindow(frames: try network.encode(samples).frames.map { frame in
            let start = Int(frame.features[0])
            return EncodedFrame(features: frame.features + [AudioClip.peak(of: samples[start..<min(start + ParakeetWindow.frameSamples, samples.endIndex)])])
        })
    }

    func predict(_ token: Int, from state: PredictorState) throws -> (Prediction, PredictorState) { try network.predict(token, from: state) }

    func joint(_ frame: EncodedFrame, _ prediction: Prediction) throws -> JointStep {
        frame.features[1] == 0 ? network.silence : try network.joint(EncodedFrame(features: [frame.features[0]]), prediction)
    }
}

/// A network that fails its `failingJoint`th joint call, counting from 1, and answers every
/// other call as the network it wraps does.
final class FailingNetwork: ParakeetNetwork {
    private let network: ScriptedNetwork
    private let failingJoint: Int
    private let joints = Mutex(0)

    struct Failed: Error {}

    init(_ network: ScriptedNetwork, failingJoint: Int) {
        self.network = network
        self.failingJoint = failingJoint
    }

    var startState: PredictorState { network.startState }

    func encode(_ samples: ArraySlice<Float>) throws -> EncodedWindow { try network.encode(samples) }

    func predict(_ token: Int, from state: PredictorState) throws -> (Prediction, PredictorState) { try network.predict(token, from: state) }

    func joint(_ frame: EncodedFrame, _ prediction: Prediction) throws -> JointStep {
        let call = joints.withLock { $0 += 1; return $0 }
        if call == failingJoint { throw Failed() }
        return try network.joint(frame, prediction)
    }
}

@Suite struct ParakeetTranscriberTests {
    /// A tone four seconds long, its words spoken in its first second, so passes during the hold
    /// commit them and confirm all but the last.
    static let speech = AudioClip.tone(64_000)
    static let network = ScriptedNetwork(spoken: [1_280: (300, 1), 5_120: (301, 1), 8_960: (302, 1), 12_800: (303, 1)])

    static let contract = EngineContract(engine: { turns in
        let engine = try ParakeetTranscriber(model: .parakeet(.tdtV3), network: network, vocabulary: vocabulary, spotter: ScriptedSpotter(), tokenizer: spotterTokenizer, turns: turns)
        return (engine, engine.served)
    }, speech: speech, refused: Vocabulary([try! Vocabulary.Term("Zoë")]))

    @Test(.timeLimit(.minutes(1)), arguments: EngineContract.Statement.allCases)
    func theEngineKeepsTheStatement(_ statement: EngineContract.Statement) async throws {
        #expect(try await Self.contract.disagreements(with: statement) == [])
    }

    /// The whole road through the engine: the clip's words, in order, each once.
    @Test func aClipIsHeardAsItsWords() async throws {
        let engine = try ParakeetTranscriber(model: .parakeet(.tdtV3), network: Self.network, vocabulary: vocabulary, spotter: ScriptedSpotter(), tokenizer: spotterTokenizer, turns: EngineTurns())
        #expect(try await engine.transcribe(Self.speech, expecting: .empty).transcript.text == " one two three four")
    }

    /// A word whose frame sounds only in the quiet after the speech is read from that quiet once
    /// it arrives, though the pass in flight when it came read silence in its place.
    @Test func aWordSoundingInTheQuietAfterTheSpeechIsRead() async throws {
        let (encodes, encoding) = AsyncStream<Void>.makeStream()
        let network = AudibleNetwork(network: ScriptedNetwork(spoken: [1_280: (300, 1), 16 * 1_280: (301, 1)]), encoding: encoding)
        let engine = try ParakeetTranscriber(model: .parakeet(.tdtV3), network: network, vocabulary: vocabulary, spotter: ScriptedSpotter(), tokenizer: spotterTokenizer, turns: EngineTurns())
        let (clips, feed) = AsyncStream<AudioClip>.makeStream()
        let feeding = Task {
            var encoded = encodes.makeAsyncIterator()
            feed.yield(PassesTests.speech(1.2))
            _ = await encoded.next()
            feed.yield(PassesTests.quiet(0.2))
            feed.finish()
        }
        let heard = try await engine.prompted(expecting: .empty, following: "").transcribe(clips, partial: { _ in })
        encoding.finish()
        await feeding.value
        #expect(heard.transcript.text == " one two")
    }

    /// Parakeet takes no prompt, so a press heard on it follows none of the field's text, and says so.
    @Test func itFollowsNoneOfTheTextBeforeTheCursor() async throws {
        let engine = try ParakeetTranscriber(model: .parakeet(.tdtV3), network: Self.network, vocabulary: vocabulary, spotter: ScriptedSpotter(), tokenizer: spotterTokenizer, turns: EngineTurns())
        let prompted = try await engine.prompted(expecting: .empty, following: "Thanks for the notes, and")
        #expect(prompted.followed == 0)
        #expect(try await prompted.transcribe(Self.speech.streamed, partial: { _ in }).transcript.text == " one two three four")
    }

    /// A term the spotter's tokenizer cannot spell is refused before any audio is taken in, by the
    /// rule the config refuses it with.
    @Test func aTermTheSpotterCannotSpellIsRefused() async throws {
        let engine = try ParakeetTranscriber(model: .parakeet(.tdtV3), network: Self.network, vocabulary: vocabulary, spotter: ScriptedSpotter(), tokenizer: spotterTokenizer, turns: EngineTurns())
        let result = await Result { () async throws(TranscriptionFailure) in try await engine.transcribe(Self.speech, expecting: Vocabulary([try! Vocabulary.Term("Zoë")])) }
        guard case .failure(.vocabulary(.unspellable(term: "Zoë", piece: "o"))) = result else {
            Issue.record("a term was answered \(result)")
            return
        }
    }
}

/// The adapter over four stub models built by scripts/make-parakeet-stubs with the published
/// names, element types and shapes, and arithmetic that shows each input reaching its output.
@Suite struct CoreMLParakeetTests {
    /// The audio and its length reach the encoder: a second of audio is 13 frames of 80 ms, each
    /// frame's features its own index.
    @Test func aWindowIsEncodedIntoItsFrames() async throws {
        let network = try await CoreMLParakeet(folder: ScratchStore.parakeetStubs(.weights), computeUnits: .cpuOnly)
        let window = try network.encode([Float](repeating: 0.25, count: 16_000)[...])
        #expect(window.frames.count == 13)
        #expect(window.frames[5].features.count == 1024)
        #expect(Set(window.frames[5].features) == [5])
    }

    /// The token and the state reach the predictor, and its output and new state come back.
    @Test func aTokenIsPredictedFromItsState() async throws {
        let network = try await CoreMLParakeet(folder: ScratchStore.parakeetStubs(.weights), computeUnits: .cpuOnly)
        let (prediction, state) = try network.predict(7, from: network.startState)
        #expect(prediction.features == [Float](repeating: 7, count: 640))
        #expect(state.hidden == [Float](repeating: 1, count: ParakeetInterface.stateCount))
        #expect(state.cell == [Float](repeating: 2, count: ParakeetInterface.stateCount))
    }

    /// The frame and the prediction both reach the joint, and its three answers come back: the
    /// duration is the prediction mod 5, so 7 reads 2.
    @Test func theJointReadsItsFrameAndPrediction() async throws {
        let network = try await CoreMLParakeet(folder: ScratchStore.parakeetStubs(.weights), computeUnits: .cpuOnly)
        let (prediction, _) = try network.predict(7, from: network.startState)
        let step = try network.joint(EncodedFrame(features: [Float](repeating: 5, count: 1024)), prediction)
        #expect(step == JointStep(token: 5, probability: 0.5, duration: 2))
    }

    /// A model whose interface is not the published one is refused at load, naming what differs.
    @Test func aModelWithAnotherInterfaceIsRefused() throws {
        let joint = try #require(ParakeetInterface.published[ParakeetModel.joint])
        var found = joint.features
        #expect(throws: Never.self) { try joint.check("JointDecision", found) }
        found["duration"] = nil
        #expect(throws: ParakeetLoadError.interface(model: "JointDecision", "it has no feature duration")) { try joint.check("JointDecision", found) }
        found = joint.features
        found["token_id"] = ParakeetInterface.Feature(type: .float32, shape: [1, 1, 1])
        #expect(throws: ParakeetLoadError.interface(model: "JointDecision", "token_id is Float32 [1, 1, 1] where the decoder reads Int32 [1, 1, 1]")) { try joint.check("JointDecision", found) }
    }
}

/// The spotter's adapter over the two stub models scripts/make-parakeet-stubs builds with the
/// published names, element types and shapes: the encoder carries each frame's first sample, and
/// the head reads it as the class that frame's log-probabilities peak at.
@Suite struct CoreMLSpotterTests {
    /// A second of audio is 13 frames of speech, the encoder's count, each a row of every class's
    /// log-probability that peaks at the class its first sample carries.
    @Test func aWindowIsReadAsItsFramesLogProbabilities() async throws {
        let spotter = try await CoreMLSpotter(encoder: ScratchStore.parakeetStubs(.spotterEncoder), head: ScratchStore.parakeetStubs(.spotterHead), computeUnits: .cpuOnly)
        var samples = [Float](repeating: Float(SpotterClasses.blank), count: 16_000)
        samples[2 * ParakeetWindow.frameSamples] = 7
        let rows = try spotter.logProbabilities(samples[...])
        #expect(rows.count == 13)
        #expect(rows.allSatisfy { $0.count == SpotterClasses.count })
        #expect(rows.map { row in row.indices.max { row[$0] < row[$1] }! } == [1_024, 1_024, 7] + [Int](repeating: 1_024, count: 10))
        let total = rows[2].reduce(0) { $0 + exp($1) }
        #expect(abs(total - 1) < 0.001)
    }

    /// A model whose interface is not the published one is refused at load, naming what differs:
    /// the TDT model's encoder is not the spotter's.
    @Test func anEncoderWithAnotherInterfaceIsRefused() async throws {
        await #expect(throws: ParakeetLoadError.self) {
            _ = try await CoreMLSpotter(encoder: ScratchStore.parakeetStubs(.weights), head: ScratchStore.parakeetStubs(.spotterHead), computeUnits: .cpuOnly)
        }
    }
}
