/// Greedy decoding of a token-and-duration transducer, written from Xu et al. 2023,
/// "Efficient Sequence Transduction by Jointly Predicting Tokens and Durations"
/// (arXiv 2304.06795).
///
/// A TDT joint predicts, at each encoder frame, a token and how many frames that token
/// covers. Greedy decoding takes the likelier of each: a token other than the blank is
/// emitted at the frame and fed to the predictor, and the frame moves on by the duration. A
/// duration of 0 lets several tokens land on one frame; a blank's 0 would never move, so a
/// blank always advances at least one frame, and a frame that has emitted
/// `maxSymbolsPerFrame` tokens is left.
///
/// [LAW:effects-at-boundaries] The network is a port, so every rule here is tested against a
/// scripted one. A decode starts from a frontier, the frame the decode before it stopped at and
/// what the predictor said there, and hands back the frontier it stops at. So an utterance's
/// frames decode to the same tokens in one decode or in many, each resuming where the last
/// stopped, as a stream's passes do: a decode's end is where it stops reading, not where speech
/// stops, and a duration that runs past it carries the frontier past it too.
struct TDTDecoding {
    let network: any ParakeetNetwork

    /// A token the joint emitted, at the sample its frame starts at, on the utterance's frame grid.
    struct EmittedToken: Equatable, Sendable {
        let id: Int
        let sample: Int
        let probability: Float
    }

    /// Where one decode stopped and the next resumes: the first frame it did not decode, and the
    /// predictor's output after the last token it emitted, with the state that token left.
    struct Frontier: Equatable, Sendable {
        let frame: Int
        let prediction: Prediction
        let state: PredictorState

        /// The utterance's first frame, with the blank as the start symbol and the predictor's
        /// state at rest.
        static func start(_ network: any ParakeetNetwork) throws -> Frontier {
            let (prediction, state) = try network.predict(ParakeetWindow.blank, from: network.startState)
            return Frontier(frame: 0, prediction: prediction, state: state)
        }
    }

    /// The tokens of `frames` from `frontier` on, and the frontier they leave, adding what the
    /// decode did to `facts`.
    func decode(_ frames: EncodedFrames, from frontier: Frontier, facts: inout ParakeetPassFacts) throws -> (tokens: [EmittedToken], frontier: Frontier) {
        precondition(frames.first <= frontier.frame, "frames from \(frames.first) on cannot resume a decode at frame \(frontier.frame)")
        var (frame, prediction, state) = (frontier.frame, frontier.prediction, frontier.state)
        var tokens: [EmittedToken] = []
        var emittedHere = 0
        while frame < frames.end {
            // A hold that wants the engine cancels the decode between frames, and the turns run it
            // again; a call already on the compute units finishes.
            if Task.isCancelled { throw TranscriptionFailure.cancelled }
            let step = try network.joint(frames[frame], prediction)
            guard ParakeetWindow.durations.indices.contains(step.duration) else {
                throw ParakeetReadingError.durationOutOfRange(step.duration)
            }
            var advance = ParakeetWindow.durations[step.duration]
            if step.token == ParakeetWindow.blank {
                facts.blanks += 1
                advance = max(advance, 1)
            } else {
                tokens.append(EmittedToken(id: step.token, sample: frame * ParakeetWindow.frameSamples, probability: step.probability))
                (prediction, state) = try network.predict(step.token, from: state)
                emittedHere += 1
                if advance == 0, emittedHere == ParakeetWindow.maxSymbolsPerFrame {
                    facts.forcedAdvances += 1
                    advance = 1
                }
            }
            frame += advance
            if advance > 0 { emittedHere = 0 }
        }
        return (tokens, Frontier(frame: frame, prediction: prediction, state: state))
    }
}

/// What one Parakeet pass did, as its log line says it.
///
/// [LAW:nothing-unseen] A pass that heard nothing and one that never ran differ here: every
/// pass that ran logs its counts, zeros included.
struct ParakeetPassFacts: Equatable, Sendable, CustomStringConvertible {
    /// The speech handed to the pass, and how much of it had arrived rather than standing in
    /// as silence for hangover still to come.
    var samples = 0
    var arrived = 0
    var windows = 0
    /// Encoder frames read, from where confirmation had reached.
    var frames = 0
    /// The frame the decode resumed at, the frame it committed the decode before, and the frame
    /// the committed decode stopped at, where the next pass resumes.
    var resumed = 0
    var boundary = 0
    var frontier = 0
    /// Tokens the joint emitted before the boundary, and after it.
    var committed = 0
    var tentative = 0
    var blanks = 0
    /// Frames left because they had emitted `maxSymbolsPerFrame` tokens.
    var forcedAdvances = 0
    /// Words the pass confirmed, and the sample confirmation reached.
    var confirmed = 0
    var settled = 0
    /// Frames the spotter searched: none when the vocabulary has no term.
    var spotterFrames = 0
    /// The terms the spotter's search ended on, every end frame counted.
    var candidates = 0
    /// Terms found that the greedy reading of the same frames outscored.
    var outscored = 0
    /// Terms heard, each put in place of the words it was heard as.
    var spotted = 0

    var description: String {
        "parakeet pass: \(samples) samples, \(arrived) arrived, in \(windows) windows of \(frames) frames; resumed at frame \(resumed), committed \(committed) tokens before frame \(boundary) to frame \(frontier), \(tentative) tentative, \(blanks) blanks, \(forcedAdvances) forced advances; confirmed \(confirmed) words, settled at sample \(settled); spotter: \(spotterFrames) frames, \(candidates) candidates, \(outscored) outscored, \(spotted) spotted"
    }
}
