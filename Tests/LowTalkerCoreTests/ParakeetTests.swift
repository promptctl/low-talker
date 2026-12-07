import CoreML
import Foundation
@testable import LowTalkerCore
import LowTalkerCoreFakes
import Synchronization
import TestProbes
import Testing

/// A Parakeet network whose joint reads from a script: a token at each sample it names, a blank
/// everywhere else. Each frame's feature is the sample it starts at, counted from the pass's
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

    /// One decode of `count` frames over `network` from the utterance's start.
    static func decode(_ network: ScriptedNetwork, frames count: Int) throws -> (tokens: [TDTDecoding.EmittedToken], frontier: TDTDecoding.Frontier, facts: ParakeetPassFacts) {
        var facts = ParakeetPassFacts()
        let (tokens, frontier) = try TDTDecoding(network: network).decode(Self.frames(count), from: .start(network), facts: &facts)
        return (tokens, frontier, facts)
    }

    /// A token is emitted at its frame and fed to the predictor; a blank is not; decoding starts
    /// from the blank as the start symbol.
    @Test func aTokenIsEmittedAtItsFrameAndFedOn() throws {
        let network = ScriptedNetwork(spoken: [2_560: (300, 1)])
        let decoded = try Self.decode(network, frames: 4)
        #expect(decoded.tokens == [.init(id: 300, sample: 2_560, probability: 0.5)])
        #expect(network.log.fed.withLock { $0 } == [ParakeetWindow.blank, 300])
        #expect(decoded.facts == ParakeetPassFacts(blanks: 3, tokens: 1, forcedAdvances: 0))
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

    /// The tokens of a decode stopped at any frame and resumed from the frontier it left are the
    /// tokens of one decode, and so is where they stop, as a stream's passes decode an utterance:
    /// a token whose duration runs past where the first decode stopped carries its frontier past
    /// it, and two tokens on one frame stay on it.
    @Test func resumingAtAnyFrameDecodesAsOneDecode() throws {
        let network = ScriptedNetwork(spoken: [1_280: (300, 4), 7_680: (301, 0), 7_681: (305, 2), 11_520: (302, 1)])
        let whole = try Self.decode(network, frames: 12)
        #expect(whole.tokens.map(\.id) == [300, 301, 305, 302])
        for stop in 0...12 {
            var facts = ParakeetPassFacts()
            let decoding = TDTDecoding(network: network)
            let first = try decoding.decode(Self.frames(12).before(stop), from: .start(network), facts: &facts)
            let rest = try decoding.decode(Self.frames(12), from: first.frontier, facts: &facts)
            #expect(first.tokens + rest.tokens == whole.tokens, "stopped at frame \(stop)")
            #expect(rest.frontier == whole.frontier, "stopped at frame \(stop)")
        }
    }

    /// A duration that runs past where a decode stops carries its frontier past it: resumed, the
    /// joint is asked nothing about the frames it covers.
    @Test func aDurationCarriesTheFrontierPastWhereADecodeStops() throws {
        let network = ScriptedNetwork(spoken: [1_280: (300, 4)])
        var facts = ParakeetPassFacts()
        let decoding = TDTDecoding(network: network)
        let first = try decoding.decode(Self.frames(6).before(2), from: .start(network), facts: &facts)
        #expect(first.frontier.frame == 5)
        let asked = network.log.handed.withLock { $0.count }
        _ = try decoding.decode(Self.frames(6), from: first.frontier, facts: &facts)
        // Frame 1 emits and covers frames 2 through 4; only frame 5 is left to ask about.
        #expect(network.log.handed.withLock { $0.count } == asked + 1)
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
        #expect("\(ParakeetPassFacts(samples: 16_000, windows: 1, frames: 12, blanks: 9, tokens: 3, forcedAdvances: 0, spotterFrames: 12, candidates: 4, outscored: 1, spotted: 2))" == "parakeet pass: 16000 samples in 1 windows, 12 frames, 3 tokens, 9 blanks, 0 forced advances; spotter: 12 frames, 4 candidates, 1 outscored, 2 spotted")
    }
}

@Suite struct ParakeetWordsTests {
    static func token(_ id: Int, at frame: Int, _ probability: Float = 0.5) -> TDTDecoding.EmittedToken {
        .init(id: id, sample: frame * ParakeetWindow.frameSamples, probability: probability)
    }

    /// A word starts at each space-led piece and runs to the end of its last token's frame; a piece
    /// without a space joins the word before it, as sure as both pieces' probabilities together.
    @Test func piecesGroupIntoTimedWords() throws {
        let words = try vocabulary.words([Self.token(300, at: 1), Self.token(302, at: 4, 0.5), Self.token(304, at: 5, 0.25)], from: 0)
        #expect(Transcript(words: words.map(\.transcript)).text == " one threeteen")
        #expect(words.map(\.transcript.time) == [0.08...0.16, 0.32...0.48])
        #expect(words.map(\.confidence.value) == [0.5, 0.125])
    }

    /// The first piece of a window that continues a word still carries the leading space every
    /// transcript word does.
    @Test func aFirstPieceWithNoSpaceStartsAWord() throws {
        #expect(try vocabulary.words([Self.token(304, at: 0)], from: 0).map(\.text) == [" teen"])
    }

    /// A control piece or a probability outside 0...1 fails the reading, naming it, rather than
    /// vanishing from the transcript.
    @Test func whatCannotBeAWordIsRefused() {
        #expect(throws: ParakeetReadingError.controlToken(id: 0, piece: "<unk>")) { try vocabulary.words([Self.token(0, at: 0)], from: 0) }
        #expect(throws: ParakeetReadingError.probabilityOutsideUnitInterval(1.5, piece: " one")) { try vocabulary.words([Self.token(300, at: 0, 1.5)], from: 0) }
        #expect(throws: ParakeetReadingError.tokenOutsideVocabulary(ParakeetWindow.blank)) { try vocabulary.words([Self.token(ParakeetWindow.blank, at: 0)], from: 0) }
    }

    /// A word sounding mostly before the cut is not read, so a control piece in it fails nothing.
    @Test func aWordBeforeTheCutIsNotRead() throws {
        let words = try vocabulary.words([Self.token(0, at: 0), Self.token(300, at: 1), Self.token(304, at: 2), Self.token(301, at: 3)], from: 2 * ParakeetWindow.frameSamples)
        #expect(words.map(\.text) == [" oneteen", " two"])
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

@Suite struct ParakeetReaderTests {
    static let cut = 20 * ParakeetWindow.frameSamples
    static let samples = [Float](repeating: 0.1, count: cut + 8 * ParakeetWindow.frameSamples)
    /// The prefix a pass starts from: " two", confirmed over the frame at the cut.
    static let prefix = [Transcript.Word(text: " two", time: AudioClip.duration(for: cut)...AudioClip.duration(for: cut + ParakeetWindow.frameSamples), confidence: 0.5)]

    static func reader(_ spoken: [Int: (token: Int, duration: Int)], spotter: ScriptedSpotter = ScriptedSpotter()) throws -> ParakeetReader {
        try ParakeetReader(network: ScriptedNetwork(spoken: spoken), vocabulary: vocabulary, spotter: spotter, tokenizer: spotterTokenizer)
    }

    static func read(_ spoken: [Int: (token: Int, duration: Int)], prefix: [Transcript.Word] = Self.prefix, spotter: ScriptedSpotter = ScriptedSpotter(), told terms: [String] = []) throws -> [Transcript.Word] {
        let spelled = try spotterTokenizer.terms(Vocabulary(terms.map { try Vocabulary.Term($0) }))
        return try reader(spoken, spotter: spotter).read(Hearing.Pass(samples: samples, arrived: 0, prefix: prefix), hearing: spelled)
    }

    static func frame(_ offset: Int) -> Int { cut + offset * ParakeetWindow.frameSamples }

    /// A term the spotter finds takes the place of the word the pass heard over it, and keeps that
    /// word's punctuation, which the spotter cannot hear; with no term told, the spotter reads no
    /// audio at all.
    @Test func aSpottedTermTakesThePlaceOfTheWordHeardThere() throws {
        let spoken = [Self.cut: (301, 1), Self.frame(3): (302, 0), Self.frame(3) + 1: (305, 1), Self.frame(6): (303, 1)]
        let spotter = ScriptedSpotter(said: [Self.frame(3): 5, Self.frame(4): 5])
        #expect(try Self.read(spoken, spotter: spotter, told: ["Zed"]).map(\.text) == [" two", " Zed.", " four"])
        #expect(spotter.log.windows.withLock { $0 } == [Self.samples.count])
        let bare = ScriptedSpotter(said: [Self.frame(3): 5, Self.frame(4): 5])
        #expect(try Self.read(spoken, spotter: bare).map(\.text) == [" two", " three.", " four"])
        #expect(bare.log.windows.withLock { $0 }.isEmpty)
    }

    /// [LAW:nothing-unseen] A pass's line counts what the spotter did: the frames it searched,
    /// the ends its search found, and the terms the greedy reading outscored. No term searches
    /// nothing, and the line says so with zeros.
    @Test func aPassCountsWhatTheSpotterDid() throws {
        let reader = try Self.reader([:], spotter: ScriptedSpotter(said: [Self.frame(3): 5, Self.frame(4): 5]))
        var facts = ParakeetPassFacts()
        let spotted = try reader.spot(Self.samples, from: 0, hearing: try spotterTokenizer.terms(Vocabulary([try Vocabulary.Term("Zed")])), facts: &facts)
        #expect(spotted.map { $0.words.map(\.text) } == [[" Zed"]])
        #expect(facts.spotterFrames == 28)
        #expect(facts.candidates == 2)
        #expect(facts.outscored == 0)
        var bare = ParakeetPassFacts()
        #expect(try reader.spot(Self.samples, from: 0, hearing: [], facts: &bare).isEmpty)
        #expect(bare == ParakeetPassFacts())
    }

    /// A term the spotter finds in the lead-in, before the cut, is no word of this pass's.
    @Test func aTermSpottedBeforeTheCutIsNotReturned() throws {
        let spotter = ScriptedSpotter(said: [Self.frame(-3): 5])
        #expect(try Self.read([Self.cut: (301, 1)], spotter: spotter, told: ["Zed"]).map(\.text) == [" two"])
    }

    /// A spotted word is timed as the TDT decoder times a word, from its first piece's frame to the
    /// end of its last piece's, never by the frames the piece is held: confirmed as the prefix's
    /// last word, it leaves the word after it to be heard as new.
    @Test func aConfirmedSpottedWordLeavesTheNextWordNew() throws {
        let prefix = [Transcript.Word(text: " Zed", time: AudioClip.duration(for: Self.cut)...AudioClip.duration(for: Self.frame(1)), confidence: 0.9)]
        let spotter = ScriptedSpotter(said: [Self.cut: 5, Self.frame(1): 5, Self.frame(2): 5])
        let words = try Self.read([Self.cut: (303, 1), Self.frame(3): (302, 1)], prefix: prefix, spotter: spotter, told: ["Zed"])
        #expect(words.map(\.text) == [" Zed", " three"])
    }

    /// A pass reads from half a second before its cut, so the first confirmed word is heard with the
    /// sound before it, and returns the words from the cut on: the prefix first, as Hearing reads it.
    @Test func aPassReadsFromItsLeadInAndReturnsFromItsCut() throws {
        let words = try Self.read([Self.cut - 5 * ParakeetWindow.frameSamples: (300, 1), Self.cut: (301, 1), Self.cut + 3 * ParakeetWindow.frameSamples: (302, 1)])
        #expect(words.map(\.text) == [" two", " three"])
        #expect(words.first?.time.lowerBound == AudioClip.duration(for: Self.cut))
    }

    /// Parakeet hears its prefix again rather than being told it, so a prefix heard another way
    /// is still the prefix as told, and not a new word after it.
    @Test func aPrefixHeardAnotherWayIsTheOneTold() throws {
        let words = try Self.read([Self.cut: (303, 1), Self.cut + 3 * ParakeetWindow.frameSamples: (302, 1)])
        #expect(words.map(\.text) == [" two", " three"])
    }

    /// The last prefix word takes the punctuation this pass hears on it, though the punctuation
    /// sounds after the prefix's end.
    @Test func thePrefixTakesThePunctuationThisPassHears() throws {
        let words = try Self.read([Self.cut: (301, 1), Self.cut + ParakeetWindow.frameSamples: (305, 1), Self.cut + 3 * ParakeetWindow.frameSamples: (302, 1)])
        #expect(words.map(\.text) == [" two.", " three"])
    }

    /// A new word the joint emits on the prefix's last frame, after the prefix's last word, is a
    /// new word and not a hearing of the prefix.
    @Test func aWordOnThePrefixsLastFrameAfterItIsNew() throws {
        let words = try Self.read([Self.cut: (301, 0), Self.cut + 1: (302, 1)])
        #expect(words.map(\.text) == [" two", " three"])
    }

    /// A pass that starts at the utterance's first sample has no lead-in to read before it, and
    /// decodes no frame past its audio.
    @Test func aPassFromTheStartReadsFromTheStart() throws {
        let reader = try Self.reader([0: (300, 1)])
        let (tokens, facts) = try reader.decode([Float](repeating: 0.1, count: 12_800), from: 0)
        #expect(tokens.map(\.id) == [300])
        #expect(facts == ParakeetPassFacts(samples: 12_800, windows: 1, frames: 10, blanks: 9, tokens: 1, forcedAdvances: 0))
    }

    /// A reading the network cannot make into words fails the pass as unreadable.
    @Test func aPassFailsAsItsReading() {
        #expect {
            _ = try Self.read([Self.cut + 3 * ParakeetWindow.frameSamples: (0, 1)], prefix: [])
        } throws: { error in
            if case TranscriptionFailure.unreadable(.parakeet(.controlToken(id: 0, _))) = error { true } else { false }
        }
    }
}

@Suite struct ParakeetTranscriberTests {
    /// A tone a second and a half long, its words spoken across it.
    static let speech = AudioClip.tone(24_000)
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
        let heard = try await engine.transcribe(Self.speech, expecting: .empty)
        #expect(heard.transcript.text == " one two three four")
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
