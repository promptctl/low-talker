/// Parakeet TDT's three networks, as the greedy decoder drives them: the encoder over a window
/// of audio, the predictor over the last token, and the joint over one frame and one prediction.
///
/// [LAW:effects-at-boundaries] The port the decoder is written against. `CoreMLParakeet` is
/// the one adapter, over FluidInference's Core ML conversion; a test hands the decoder a
/// scripted network instead, so every decision the decoder makes is tested with no model.
public protocol ParakeetNetwork: Sendable {
    /// The predictor's state before any token: zeros, of the predictor's own size.
    var startState: PredictorState { get }
    /// `samples`, at most `ParakeetWindow.samples` of them at 16 kHz, as encoder frames of
    /// 80 ms each.
    func encode(_ samples: ArraySlice<Float>) throws -> EncodedWindow
    /// The predictor's output after `token`, from `state`, and the state it leaves.
    func predict(_ token: Int, from state: PredictorState) throws -> (Prediction, PredictorState)
    /// The joint's most likely token, its probability, and the index of its most likely
    /// duration, at `frame` after `prediction`.
    func joint(_ frame: EncodedFrame, _ prediction: Prediction) throws -> JointStep
}

/// What TDT v3's networks are, as their published configuration states it (nvidia/
/// parakeet-tdt-0.6b-v3 config.json) and FluidInference's Core ML models take them.
public enum ParakeetWindow {
    /// The most audio one encoder pass takes: the Preprocessor's fixed input, 15 s at 16 kHz.
    public static let samples = 240_000
    /// Samples per encoder frame: a mel hop of 160 samples, subsampled 8 times, so 80 ms.
    public static let frameSamples = 1_280
    /// Frame counts the joint's duration indices stand for (`durations`).
    public static let durations = [0, 1, 2, 3, 4]
    /// The token the joint emits for "nothing here", one past the vocabulary's last piece, and
    /// the predictor's start symbol (`blank_token_id`).
    public static let blank = 8_192
    /// The most tokens greedy decoding emits at one frame before it moves on
    /// (`max_symbols_per_step`).
    public static let maxSymbolsPerFrame = 10

    /// [LAW:one-source-of-truth] The frames of an utterance that start before its sample
    /// `sample`: none before its first. A window's frames, a decode's boundary and an
    /// utterance's last frame are all counted by this.
    static func frames(before sample: Int) -> Int {
        max(0, sample + frameSamples - 1) / frameSamples
    }
}

/// One encoder pass over an utterance: the samples the encoder is handed, and the frames of
/// its output that are read, both on the utterance's frame grid.
///
/// The encoder attends across all it is handed, so `input` runs back as far as the encoder
/// takes from the end of the frames read: audio before them is context that sharpens them,
/// and costs nothing, since the encoder pads any input out to `ParakeetWindow.samples`.
struct EncoderWindow: Equatable, Sendable {
    let input: Range<Int>
    let frames: Range<Int>

    /// The rows of `output`, the encoder's for `input`, one per frame, that `frames` names.
    ///
    /// [LAW:no-silent-failure] An encoder that returned too few rows is refused by name rather
    /// than read short: a frame no row stands for would be a stretch of speech no decode reads.
    func kept<Row>(_ output: [Row], by model: String) throws(ParakeetLoadError) -> ArraySlice<Row> {
        let first = frames.lowerBound - input.lowerBound / ParakeetWindow.frameSamples
        guard output.count >= first + frames.count else {
            throw .interface(model: model, "it returned \(output.count) frames for \(input.count) samples, where \(first + frames.count) start in them")
        }
        return output[first..<first + frames.count]
    }

    /// What `encode` makes of each of `windows`, kept where the window reads it: one row per
    /// frame, from the first window's first frame on. A hold that wants the engine cancels the
    /// encoding between windows.
    static func rows<Row>(of windows: [EncoderWindow], by model: String, _ encode: (EncoderWindow) throws -> [Row]) throws -> [Row] {
        var rows: [Row] = []
        for window in windows {
            if Task.isCancelled { throw TranscriptionFailure.cancelled }
            rows += try window.kept(encode(window), by: model)
        }
        return rows
    }
}

/// An utterance's encoder frames from frame `first` on, read by the frame's place on the
/// utterance's grid.
struct EncodedFrames {
    let first: Int
    let frames: [EncodedFrame]

    /// The frame after the last.
    var end: Int { first + frames.count }

    subscript(frame: Int) -> EncodedFrame { frames[frame - first] }

    /// These frames up to `boundary`, none from it on.
    func before(_ boundary: Int) -> EncodedFrames {
        EncodedFrames(first: first, frames: Array(frames.prefix(max(0, boundary - first))))
    }
}

/// The CTC model Parakeet's word spotter reads: nvidia/parakeet-tdt_ctc-110m's encoder and CTC
/// head, on the TDT encoder's grid of 80 ms frames in windows of `ParakeetWindow.samples`.
///
/// [LAW:effects-at-boundaries] The port the spotter is fed through. `CoreMLSpotter` is the one
/// adapter; a test hands the reader scripted frames instead.
public protocol SpotterNetwork: Sendable {
    /// `samples`, at most `ParakeetWindow.samples` of them at 16 kHz, as one row of
    /// log-probabilities per frame of speech the encoder counts, each row `SpotterClasses.count`
    /// long, the blank last.
    func logProbabilities(_ samples: ArraySlice<Float>) throws -> [[Float]]
}

/// The spotter's classes: the 1,024 pieces of its tokenizer's vocabulary, and the blank after
/// them (`ctc_head_metadata.json`: `blank_id` 1024, `ctc_classes` 1025).
public enum SpotterClasses {
    public static let blank = 1_024
    public static let count = 1_025
}

/// One window's encoder output: a frame per 80 ms of the audio the window held.
public struct EncodedWindow: Sendable {
    public let frames: [EncodedFrame]

    public init(frames: [EncodedFrame]) {
        self.frames = frames
    }
}

/// One encoder frame's features.
public struct EncodedFrame: Sendable, Equatable {
    public let features: [Float]

    public init(features: [Float]) {
        self.features = features
    }
}

/// The predictor's output, which the joint reads beside each frame.
public struct Prediction: Sendable, Equatable {
    public let features: [Float]

    public init(features: [Float]) {
        self.features = features
    }
}

/// The predictor's recurrent state, carried from one token to the next.
public struct PredictorState: Sendable, Equatable {
    public let hidden: [Float]
    public let cell: [Float]

    public init(hidden: [Float], cell: [Float]) {
        self.hidden = hidden
        self.cell = cell
    }
}

/// The joint's decision at one frame.
public struct JointStep: Sendable, Equatable {
    public let token: Int
    public let probability: Float
    public let duration: Int

    public init(token: Int, probability: Float, duration: Int) {
        self.token = token
        self.probability = probability
        self.duration = duration
    }
}
