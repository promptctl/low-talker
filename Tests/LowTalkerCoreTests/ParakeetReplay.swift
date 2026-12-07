import Foundation
@testable import LowTalkerCore
import Synchronization

/// What a Parakeet network answered while one clip was read over `ParakeetSchedule`'s passes,
/// so `ReplayedParakeet` answers `make test` the same with no model: each encoder window it was
/// handed, by the samples it held and their FNV-1a hash; each predictor output, by the token fed
/// and the output it followed; and each joint decision, by the window, frame and prediction it
/// was asked about. Features are not kept: a replay hands out keys in their place, and every
/// decision the decoder takes on features comes from the joint.
struct RecordedParakeet: Codable, Equatable {
    /// The model and the revision of it installed when this was captured.
    let model: String
    let revision: String
    /// The bench clip read, as `folder/name`.
    let fixture: String
    /// The right context the passes committed their decodes with.
    let rightContext: Int
    /// The piece of every token the joint emitted, by id.
    let pieces: [String: String]
    let encodes: [Encode]
    let predictions: [Step]
    let joints: [Joint]

    struct Encode: Codable, Equatable {
        let input: Range<Int>
        let fnv1a: String
        let frames: Int
    }

    /// The predictor's output after `token`, fed after the output at index `after`, or after the
    /// start state where `after` is -1: a trie of every token history the decoder fed.
    struct Step: Codable, Hashable {
        let after: Int
        let token: Int
    }

    struct Joint: Codable, Equatable {
        let encode: Int
        let frame: Int
        let prediction: Int
        let token: Int
        let probability: Float
        let duration: Int

        var key: Key { Key(encode: encode, frame: frame, prediction: prediction) }
        var step: JointStep { JointStep(token: token, probability: probability, duration: duration) }
    }

    struct Key: Hashable {
        let encode: Int
        let frame: Int
        let prediction: Int
    }

    /// The vocabulary as far as this recording heard it: the recorded pieces at their ids, and a
    /// control piece at every other, which no replay emits.
    var vocabulary: ParakeetVocabulary {
        get throws {
            try ParakeetVocabulary(pieces: (0..<ParakeetWindow.blank).map { pieces[String($0)] ?? "<unrecorded>" })
        }
    }

    /// The tokens fed before the prediction at `index`, the start symbol first.
    func history(_ index: Int) -> [Int] {
        index < 0 ? [] : history(predictions[index].after) + [predictions[index].token]
    }

    static func fnv1a(_ samples: ArraySlice<Float>) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for sample in samples {
            hash = (hash ^ UInt64(sample.bitPattern)) &* 0x100_0000_01B3
        }
        return String(hash, radix: 16)
    }
}

/// The passes a capture, a replay and a measurement all read a clip in, and the speech each is
/// handed, with no speech gate: the clip's samples are its speech. During the hold, its first
/// `arrived` samples every `step`, a tenth of a second as a microphone delivers them unless told
/// otherwise, with the silence standing in for the hangover still to come; then the whole clip,
/// ended.
enum ParakeetSchedule {
    static let step = AudioClip.sampleCount(for: 0.1)

    static func passes(_ clip: [Float], every step: Int = Self.step) -> [Utterance.Speech] {
        stride(from: step, to: clip.count, by: step).map { holding(clip, arrived: $0) } + [ended(clip)]
    }

    static func holding(_ clip: [Float], arrived: Int) -> Utterance.Speech {
        Utterance.Speech(arrived: Array(clip.prefix(arrived)), through: arrived + Utterance.hangover, ended: false, timeline: Timeline())
    }

    static func ended(_ clip: [Float]) -> Utterance.Speech {
        Utterance.Speech(arrived: clip, through: clip.count, ended: true, timeline: Timeline())
    }

    /// The hearings `reader` leaves over the passes of `clip`, the start first: the last is the
    /// streamed read.
    static func streamed(_ clip: [Float], every step: Int = Self.step, by reader: ParakeetReader, spotting terms: [SpelledTerm] = []) throws -> [ParakeetHearing] {
        try passes(clip, every: step).reduce(into: [ParakeetHearing(from: reader.start)]) { heard, speech in
            heard.append(try reader.read(speech, from: heard.last!, spotting: terms))
        }
    }

    /// One pass over the whole clip, ended: the batch read.
    static func batch(_ clip: [Float], by reader: ParakeetReader, spotting terms: [SpelledTerm] = []) throws -> Transcript {
        try reader.read(ended(clip), from: ParakeetHearing(from: reader.start), spotting: terms).transcript
    }
}

/// A network that answers as the one it wraps and records every answer, for `RecordedParakeet`.
/// It tags what it hands out with the keys a replay hands out in their place, and takes the tags
/// off before passing anything back to the network it wraps.
final class RecordingParakeet: ParakeetNetwork {
    private let network: any ParakeetNetwork
    private let recording = Mutex(Recording())

    private struct Recording {
        var encodes: [RecordedParakeet.Encode] = []
        var predictions: [RecordedParakeet.Step] = []
        var stepped: [RecordedParakeet.Step: Int] = [:]
        var joints: [RecordedParakeet.Key: RecordedParakeet.Joint] = [:]
    }

    init(_ network: any ParakeetNetwork) {
        self.network = network
    }

    var startState: PredictorState {
        let state = network.startState
        return PredictorState(hidden: state.hidden + [-1], cell: state.cell)
    }

    func encode(_ samples: ArraySlice<Float>) throws -> EncodedWindow {
        let window = try network.encode(samples)
        let encode = RecordedParakeet.Encode(input: samples.indices, fnv1a: RecordedParakeet.fnv1a(samples), frames: window.frames.count)
        let index = recording.withLock { recording in
            recording.encodes.firstIndex(of: encode) ?? { recording.encodes.append(encode); return recording.encodes.count - 1 }()
        }
        return EncodedWindow(frames: window.frames.enumerated().map { EncodedFrame(features: $1.features + [Float(index), Float($0)]) })
    }

    func predict(_ token: Int, from state: PredictorState) throws -> (Prediction, PredictorState) {
        let step = RecordedParakeet.Step(after: Int(state.hidden.last!), token: token)
        let (prediction, next) = try network.predict(token, from: PredictorState(hidden: Array(state.hidden.dropLast()), cell: state.cell))
        let index = recording.withLock { recording in
            recording.stepped[step] ?? {
                recording.predictions.append(step)
                recording.stepped[step] = recording.predictions.count - 1
                return recording.predictions.count - 1
            }()
        }
        return (Prediction(features: prediction.features + [Float(index)]), PredictorState(hidden: next.hidden + [Float(index)], cell: next.cell))
    }

    func joint(_ frame: EncodedFrame, _ prediction: Prediction) throws -> JointStep {
        let step = try network.joint(EncodedFrame(features: Array(frame.features.dropLast(2))), Prediction(features: Array(prediction.features.dropLast())))
        let joint = RecordedParakeet.Joint(
            encode: Int(frame.features[frame.features.count - 2]), frame: Int(frame.features.last!), prediction: Int(prediction.features.last!),
            token: step.token, probability: step.probability, duration: step.duration
        )
        recording.withLock { $0.joints[joint.key] = joint }
        return step
    }

    /// What was recorded, with the pieces of the tokens the joint emitted.
    func recorded(model: String, revision: String, fixture: String, rightContext: Int, vocabulary: ParakeetVocabulary) throws -> RecordedParakeet {
        try recording.withLock { recording in
            let joints = recording.joints.values.sorted { ($0.encode, $0.frame, $0.prediction) < ($1.encode, $1.frame, $1.prediction) }
            let emitted = Set(joints.map(\.token)).subtracting([ParakeetWindow.blank])
            let pieces = try emitted.map { id in (String(id), try vocabulary.piece(TDTDecoding.EmittedToken(id: id, sample: 0, probability: 1))) }
            return RecordedParakeet(
                model: model, revision: revision, fixture: fixture, rightContext: rightContext, pieces: Dictionary(uniqueKeysWithValues: pieces),
                encodes: recording.encodes, predictions: recording.predictions, joints: joints
            )
        }
    }
}

/// The network a recording stands for: it answers every call the recording holds as the real
/// network did, and refuses any other by name, so a replay that asks what the capture never
/// asked says where it went another way.
struct ReplayedParakeet: ParakeetNetwork {
    let recorded: RecordedParakeet
    private let encodes: [String: Int]
    private let predictions: [RecordedParakeet.Step: Int]
    private let joints: [RecordedParakeet.Key: JointStep]

    struct Unrecorded: Error, CustomStringConvertible {
        let description: String
    }

    init(_ recorded: RecordedParakeet) {
        self.recorded = recorded
        encodes = Dictionary(uniqueKeysWithValues: recorded.encodes.enumerated().map { ("\($1.input) \($1.fnv1a)", $0) })
        predictions = Dictionary(uniqueKeysWithValues: recorded.predictions.enumerated().map { ($1, $0) })
        joints = Dictionary(uniqueKeysWithValues: recorded.joints.map { ($0.key, $0.step) })
    }

    var startState: PredictorState { PredictorState(hidden: [-1], cell: []) }

    func encode(_ samples: ArraySlice<Float>) throws -> EncodedWindow {
        guard let index = encodes["\(samples.indices) \(RecordedParakeet.fnv1a(samples))"] else {
            throw Unrecorded(description: "\(recorded.fixture): no window over samples \(samples.indices) as handed was recorded")
        }
        return EncodedWindow(frames: (0..<recorded.encodes[index].frames).map { EncodedFrame(features: [Float(index), Float($0)]) })
    }

    func predict(_ token: Int, from state: PredictorState) throws -> (Prediction, PredictorState) {
        let after = Int(state.hidden[0])
        guard let index = predictions[RecordedParakeet.Step(after: after, token: token)] else {
            throw Unrecorded(description: "\(recorded.fixture): no prediction was recorded after tokens \(recorded.history(after) + [token])")
        }
        return (Prediction(features: [Float(index)]), PredictorState(hidden: [Float(index)], cell: []))
    }

    func joint(_ frame: EncodedFrame, _ prediction: Prediction) throws -> JointStep {
        let key = RecordedParakeet.Key(encode: Int(frame.features[0]), frame: Int(frame.features[1]), prediction: Int(prediction.features[0]))
        guard let step = joints[key] else {
            throw Unrecorded(description: "\(recorded.fixture): no joint was recorded at frame \(key.frame) of the window over samples \(recorded.encodes[key.encode].input) after tokens \(recorded.history(key.prediction))")
        }
        return step
    }
}

/// A spotter for a read told no terms, which never reads one.
struct NoSpotter: SpotterNetwork {
    struct Asked: Error {}

    func logProbabilities(_ samples: ArraySlice<Float>) throws -> [[Float]] {
        throw Asked()
    }
}
