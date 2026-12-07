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
/// scripted one. A decode starts from a frontier, where the decode before it stood after the last
/// token it committed, and hands back the frontier its own last committed token leaves. So the same
/// frames decode to the same tokens in one decode or in many, each resuming where the last
/// committed, as a stream's passes do: the blanks after a decode's last committed token are read
/// again by the next, and a duration that runs past the boundary carries the frontier past it too.
struct TDTDecoding {
    let network: any ParakeetNetwork

    /// A token the joint emitted, at the sample its frame starts at, on the utterance's frame grid.
    struct EmittedToken: Equatable, Sendable {
        let id: Int
        let sample: Int
        let probability: Float
    }

    /// Where a decode stands, and where the next resumes once a token is committed there: the frame
    /// the last token moved it to, the predictor's output after that token with the state it left,
    /// and how many tokens the frame has emitted. A decode that commits none leaves the frontier it
    /// started from.
    ///
    /// A blank says only that nothing is heard yet, which the audio after it can change, and the
    /// blanks nearest where a pass stops are read with the least of that audio. So a blank is kept
    /// only once a token after it is, and a word whose frames one pass read as silence is heard by
    /// the next. Parakeet's predictor in its start state reads no word until a phrase opens: a
    /// first word decoded away took every word up to the next phrase with it (librispeech/777 at
    /// 1.04 s of right context, low-engines-7ht.ox3).
    ///
    /// [LAW:types-are-the-program] The count is the frame's, not the decode's: the next pass encodes
    /// the frame again with more audio after it and can hear more there, and a frame emits at most
    /// `maxSymbolsPerFrame` tokens however many passes decode it.
    struct Frontier: Equatable, Sendable {
        let frame: Int
        let prediction: Prediction
        let state: PredictorState
        let emitted: Int

        /// The utterance's first frame, with the blank as the start symbol and the predictor's
        /// state at rest.
        static func start(_ network: any ParakeetNetwork) throws -> Frontier {
            let (prediction, state) = try network.predict(ParakeetWindow.blank, from: network.startState)
            return Frontier(frame: 0, prediction: prediction, state: state, emitted: 0)
        }

        /// This frontier `frames` frames on: a frame it moves to has emitted nothing yet.
        func moved(by frames: Int) -> Frontier {
            frames == 0 ? self : Frontier(frame: frame + frames, prediction: prediction, state: state, emitted: 0)
        }
    }

    /// The tokens of `frames` from `frontier` on, read in one walk: those emitted before frame
    /// `boundary` committed, the frontier the last of them leaves, and the tokens after them
    /// tentative. What the decode did is added to `facts`.
    func decode(
        _ frames: EncodedFrames, from frontier: Frontier, committingBefore boundary: Int, facts: inout ParakeetPassFacts
    ) throws -> (committed: [EmittedToken], tentative: [EmittedToken], frontier: Frontier) {
        precondition(frames.first <= frontier.frame, "frames from \(frames.first) on cannot resume a decode at frame \(frontier.frame)")
        var at = frontier
        var tokens: [EmittedToken] = []
        var committed = (count: 0, frontier: frontier)
        while at.frame < frames.end {
            // A hold that wants the engine cancels the decode between frames, and the turns run it
            // again; a call already on the compute units finishes.
            if Task.isCancelled { throw TranscriptionFailure.cancelled }
            let step = try network.joint(frames[at.frame], at.prediction)
            guard ParakeetWindow.durations.indices.contains(step.duration) else {
                throw ParakeetReadingError.durationOutOfRange(step.duration)
            }
            let duration = ParakeetWindow.durations[step.duration]
            if step.token == ParakeetWindow.blank {
                facts.blanks += 1
                at = at.moved(by: max(duration, 1))
            } else {
                tokens.append(EmittedToken(id: step.token, sample: at.frame * ParakeetWindow.frameSamples, probability: step.probability))
                let (prediction, state) = try network.predict(step.token, from: at.state)
                let emitted = at.emitted + 1
                let full = duration == 0 && emitted == ParakeetWindow.maxSymbolsPerFrame
                facts.forcedAdvances += full ? 1 : 0
                let next = Frontier(frame: at.frame, prediction: prediction, state: state, emitted: emitted).moved(by: full ? 1 : duration)
                if at.frame < boundary { committed = (tokens.count, next) }
                at = next
            }
        }
        return (Array(tokens.prefix(committed.count)), Array(tokens.dropFirst(committed.count)), committed.frontier)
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
    /// the last committed token left it at, where the next pass resumes.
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
