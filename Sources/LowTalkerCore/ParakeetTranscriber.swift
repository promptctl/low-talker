import Foundation
import Identity
import os

/// Parakeet TDT v3 on the Neural Engine, decoded by our own greedy TDT decoder over
/// FluidInference's Core ML conversion, hearing a mode's vocabulary through our own CTC word
/// spotter beside it.
///
/// [LAW:no-shared-mutable-globals] Core ML models are not re-entered mid-decode: every pass
/// goes through the `EngineTurns` the engine was loaded with, as WhisperKit's does.
///
/// [LAW:one-type-per-behavior] Dictation and the server hear through the same engine; `served`
/// is this value with its caller changed.
public struct ParakeetTranscriber: Transcriber {
    public let model: Model
    private let reader: ParakeetReader
    private let turns: EngineTurns
    private var caller: EngineTurns.Caller

    /// Loads an installed model and its spotter onto the compute units and reads their
    /// vocabularies. Returns only once the models are resident, so the first `transcribe` pays no
    /// load cost.
    public init(_ installed: InstalledModel, turns: EngineTurns) async throws {
        let network = try await CoreMLParakeet(folder: installed.folder)
        let vocabulary = try ParakeetVocabulary(json: Data(contentsOf: installed.folder.appending(path: ParakeetModel.vocabulary)))
        let spotter = try await CoreMLSpotter(encoder: installed.folder(of: .spotterEncoder), head: installed.folder(of: .spotterHead))
        let tokenizer = try SpotterTokenizer(json: Data(contentsOf: installed.folder(of: .spotterHead).appending(path: ParakeetModel.spotterTokenizer)))
        try self.init(model: installed.model, network: network, vocabulary: vocabulary, spotter: spotter, tokenizer: tokenizer, turns: turns)
    }

    /// The engine over any networks: a test hands it scripted ones.
    init(model: Model, network: any ParakeetNetwork, vocabulary: ParakeetVocabulary, spotter: any SpotterNetwork, tokenizer: SpotterTokenizer, turns: EngineTurns) throws {
        self.model = model
        reader = try ParakeetReader(network: network, vocabulary: vocabulary, spotter: spotter, tokenizer: tokenizer)
        self.turns = turns
        caller = .dictation
    }

    /// The same engine, hearing for callers the server answers.
    public var served: ParakeetTranscriber {
        var served = self
        served.caller = .served
        return served
    }

    /// Parakeet takes no prompt: the vocabulary's terms are spelled in the spotter's pieces, by
    /// the rule a config is checked with, and every pass searches its audio for them. So it is
    /// told none of the text the utterance follows, and hears the utterance in passes, each
    /// resuming the decode where the last committed it (`ParakeetHearing`).
    public func prompted(expecting vocabulary: Vocabulary, following: String) async throws(TranscriptionFailure) -> any Prompted {
        // Spelling reads nothing on the compute units, so it takes no turn.
        let terms: [SpelledTerm]
        do throws(VocabularyError) { terms = try reader.tokenizer.terms(vocabulary) } catch { throw .vocabulary(error) }
        let reader = reader
        return PromptedHearing(followed: 0, start: ParakeetHearing(from: reader.start), turns: turns, caller: caller) { speech, hearing throws(TranscriptionFailure) in
            try reader.read(speech, from: hearing, spotting: terms)
        }
    }
}

/// One Parakeet pass: the speech from where confirmation reached, encoded window by window; the
/// decode resumed at the frontier and committed through its last token before the pass's
/// boundary, then read on to the end; and the terms the spotter finds in the same audio.
struct ParakeetReader: Sendable {
    let network: any ParakeetNetwork
    let vocabulary: ParakeetVocabulary
    let spotter: any SpotterNetwork
    let tokenizer: SpotterTokenizer
    /// Where every utterance's decode starts, read from the predictor once, at load.
    let start: TDTDecoding.Frontier
    /// Frames of audio that has arrived a pass leaves after the decode it commits: the encoder
    /// attends across its whole window, so a frame's features settle only once the speech after
    /// it has been heard.
    let rightContext: Int

    init(network: any ParakeetNetwork, vocabulary: ParakeetVocabulary, spotter: any SpotterNetwork, tokenizer: SpotterTokenizer, rightContext: Int = Self.rightContext) throws {
        self.network = network
        self.vocabulary = vocabulary
        self.spotter = spotter
        self.tokenizer = tokenizer
        self.rightContext = rightContext
        start = try .start(network)
    }

    /// The right context the engine reads with: 2.0 s, the least of 1.04, 1.6 and 2.0 s at which
    /// no bench clip streamed a tenth of a second at a time lost or gained a word against its batch
    /// read (`make parakeet-measure`). At 1.6 s librispeech/251 read "anyone" as "any one", and at
    /// 1.04 s librispeech/777 lost "blood".
    static let rightContext = 25

    static let log = Logger(subsystem: AppIdentity.bundleIdentifier, category: "parakeet")

    /// The frame a pass over `speech` commits its decode before: `rightContext` frames before
    /// the audio that has arrived, since the silence standing in for the rest is no speech any
    /// later pass hears the same; once the utterance has ended, all of it.
    func boundary(_ speech: Utterance.Speech) -> Int {
        ParakeetWindow.frames(before: speech.ended ? speech.samples.count : speech.arrived - rightContext * ParakeetWindow.frameSamples)
    }

    /// `hearing` with a pass over `speech` taken in, searching it for `terms`.
    func read(_ speech: Utterance.Speech, from hearing: ParakeetHearing, spotting terms: [SpelledTerm]) throws(TranscriptionFailure) -> ParakeetHearing {
        let windows = ParakeetWindow.windows(of: speech.samples, from: hearing.settled / ParakeetWindow.frameSamples)
        let boundary = self.boundary(speech)
        var facts = ParakeetPassFacts(samples: speech.samples.count, arrived: speech.arrived, windows: windows.count, resumed: hearing.frontier.frame, boundary: boundary)
        // Logged however the pass ends, so a pass the spotter or the reading fails still says
        // what the decode did.
        defer { Self.log.info("\(facts.description, privacy: .public)") }
        do {
            let frames = EncodedFrames(first: windows[0].frames.lowerBound, frames: try EncoderWindow.rows(of: windows, by: ParakeetModel.encoder) { try network.encode(speech.samples[$0.input]).frames })
            facts.frames = frames.frames.count
            let decoding = TDTDecoding(network: network)
            let (committed, frontier) = try decoding.decode(frames.before(boundary), from: hearing.frontier, facts: &facts)
            let tentative = try decoding.decode(frames, from: frontier, facts: &facts).tokens
            (facts.frontier, facts.committed, facts.tentative) = (frontier.frame, committed.count, tentative.count)
            let spotted = try spot(speech.samples, in: windows, hearing: terms, facts: &facts)
            let next = try hearing.heard(committed: committed, tentative: tentative, frontier: frontier, spotted: spotted, vocabulary: vocabulary)
            (facts.confirmed, facts.settled) = (next.confirmed.count - hearing.confirmed.count, next.settled)
            return next
        } catch let failure as TranscriptionFailure {
            throw failure
        } catch let reading as ParakeetReadingError {
            throw .unreadable(.parakeet(reading))
        } catch {
            throw .engine(error)
        }
    }

    /// The `terms` the spotter finds in `samples` over `windows`, each as its words and frames.
    /// No term is nothing to find, so its pass reads no audio for it.
    func spot(_ samples: [Float], in windows: [EncoderWindow], hearing terms: [SpelledTerm], facts: inout ParakeetPassFacts) throws -> [SpottedTerm] {
        guard !terms.isEmpty else { return [] }
        let frames = try EncoderWindow.rows(of: windows, by: ParakeetModel.spotterEncoder) { try spotter.logProbabilities(samples[$0.input]) }
        let spotting = CTCWordSpotter(terms: terms, blank: SpotterClasses.blank, wordStarts: tokenizer.wordStarts).spot(frames)
        (facts.spotterFrames, facts.candidates, facts.outscored, facts.spotted) = (frames.count, spotting.candidates, spotting.outscored, spotting.hits.count)
        return try spotting.hits.map { hit throws(ParakeetReadingError) in try hit.spotted(from: windows[0].frames.lowerBound * ParakeetWindow.frameSamples) }
    }
}

extension ParakeetWindow {
    /// Where to cut `samples` from `start` into windows the encoder takes whole. A window
    /// longer than the encoder's is cut before the quietest frame of its last two seconds, so
    /// the cut falls in a pause rather than through a word, and on a frame boundary, so every
    /// window's frames continue the pass's. Where there is no pause, the quietest
    /// frame is still where it falls: a word there is heard in two halves, which is the cost of
    /// a model whose input is a fixed 15 s.
    ///
    /// [LAW:dataflow-not-control-flow] One loop for every length: audio within one window is
    /// one span, and the same loop cuts any more.
    static func spans(of samples: [Float], from start: Int) -> [Range<Int>] {
        let search = AudioClip.sampleCount(for: 2) / frameSamples
        var spans: [Range<Int>] = []
        var lower = start
        while samples.count - lower > Self.samples {
            let lastWhole = Self.samples / frameSamples - 1
            // Latest first, so of frames equally quiet the window keeps the most audio.
            let quietest = (lastWhole - search...lastWhole).reversed().min { energy(samples, frame: $0, from: lower) < energy(samples, frame: $1, from: lower) }!
            let upper = lower + quietest * frameSamples
            spans.append(lower..<upper)
            lower = upper
        }
        spans.append(lower..<samples.count)
        return spans
    }

    /// The encoder windows that read `samples` from frame `frame` on: one per span, each handed
    /// the most audio the encoder takes that ends where its span does, starting on the frame grid
    /// so its frames are the utterance's.
    static func windows(of samples: [Float], from frame: Int) -> [EncoderWindow] {
        spans(of: samples, from: frame * frameSamples).map { span in
            let start = frames(before: max(0, span.upperBound - Self.samples)) * frameSamples
            return EncoderWindow(input: start..<span.upperBound, frames: span.lowerBound / frameSamples..<frames(before: span.upperBound))
        }
    }

    private static func energy(_ samples: [Float], frame: Int, from lower: Int) -> Float {
        let first = lower + frame * frameSamples
        return samples[first..<first + frameSamples].reduce(0) { $0 + $1 * $1 }
    }
}
