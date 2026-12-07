import Foundation
@testable import LowTalkerCore
import Synchronization
import Testing

private let repository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// A bench clip, by `folder/name`, with what was said in it.
struct BenchClip: Sendable, CustomTestStringConvertible {
    let name: String

    var testDescription: String { name }

    var samples: [Float] {
        get throws { try AudioClip(contentsOf: repository.appending(path: "bench/\(name).wav")).samples }
    }

    var reference: String {
        get throws { try String(contentsOf: repository.appending(path: "bench/\(name).txt"), encoding: .utf8) }
    }

    /// The folder of the test bundle's fixtures the captures are kept in: read from the bundle,
    /// written to the source tree.
    static let captures = "Fixtures/parakeet"

    /// The file in `captures` this clip's capture is kept in.
    var capture: String { "\(name.replacing("/", with: "-")).json" }

    /// The capture `make parakeet-capture` wrote for this clip, as the test bundle carries it.
    var recorded: RecordedParakeet {
        get throws {
            let file = try #require(Bundle.module.url(forResource: capture, withExtension: nil, subdirectory: Self.captures), "no capture of \(name); run make parakeet-capture")
            return try JSONDecoder().decode(RecordedParakeet.self, from: Data(contentsOf: file))
        }
    }

    /// The clips whose streamed reads doubled words at pass seams or lost their tail on the
    /// reader this one replaced (low-engines-7ht.ox3).
    static let captured = ["say/meeting-request", "librispeech/2277-149896-0000", "librispeech/777-126732-0070"].map(BenchClip.init)

    /// Every clip on the bench.
    static var all: [BenchClip] {
        get throws {
            try ["librispeech", "say"].flatMap { folder in
                try FileManager.default.contentsOfDirectory(atPath: repository.appending(path: "bench/\(folder)").path)
                    .filter { $0.hasSuffix(".wav") }.sorted().map { BenchClip(name: "\(folder)/\($0.dropLast(".wav".count))") }
            }
        }
    }
}

@Suite struct RecordedParakeetTests {
    static let spoken: [Int: (token: Int, duration: Int)] = [2 * 1_280: (300, 1), 9 * 1_280: (301, 0), 9 * 1_280 + 1: (305, 1), 30 * 1_280: (302, 2)]
    static let clip = (0..<48_000).map { Float($0 % 97) / 97 }

    static func reader(_ network: any ParakeetNetwork) throws -> ParakeetReader {
        try ParakeetReader(network: network, vocabulary: vocabulary, spotter: NoSpotter(), tokenizer: spotterTokenizer, rightContext: 10)
    }

    /// What a network answered over a clip's passes, written out and read back, answers the same
    /// passes the same: the streamed hearings and the batch read are the network's own.
    @Test func aRecordingReplaysWhatTheNetworkAnswered() throws {
        let recording = RecordingParakeet(ScriptedNetwork(spoken: Self.spoken))
        let recorder = try Self.reader(recording)
        let batch = try ParakeetSchedule.batch(Self.clip, by: recorder)
        let streamed = try ParakeetSchedule.streamed(Self.clip, by: recorder).map(\.transcript)
        let recorded = try recording.recorded(model: "scripted", revision: "none", fixture: "tone", rightContext: 10, vocabulary: vocabulary)
        let replayed = try JSONDecoder().decode(RecordedParakeet.self, from: JSONEncoder().encode(recorded))
        #expect(replayed == recorded)
        #expect(replayed.pieces == ["300": " one", "301": " two", "302": " three", "305": "."])
        let replayer = try ParakeetReader(network: ReplayedParakeet(replayed), vocabulary: replayed.vocabulary, spotter: NoSpotter(), tokenizer: spotterTokenizer, rightContext: 10)
        #expect(try ParakeetSchedule.batch(Self.clip, by: replayer) == batch)
        #expect(try ParakeetSchedule.streamed(Self.clip, by: replayer).map(\.transcript) == streamed)
        #expect(batch.text == " one two. three")
    }

    /// A replay asked for what the capture never asked refuses it by name: here, a window over
    /// samples other than the ones recorded.
    @Test func aReplayRefusesWhatWasNeverRecorded() throws {
        let recording = RecordingParakeet(ScriptedNetwork(spoken: Self.spoken))
        _ = try ParakeetSchedule.batch(Self.clip, by: Self.reader(recording))
        let recorded = try recording.recorded(model: "scripted", revision: "none", fixture: "tone", rightContext: 10, vocabulary: vocabulary)
        let replayer = try ParakeetReader(network: ReplayedParakeet(recorded), vocabulary: recorded.vocabulary, spotter: NoSpotter(), tokenizer: spotterTokenizer, rightContext: 10)
        #expect {
            _ = try ParakeetSchedule.batch(Self.clip.map { $0 / 2 }, by: replayer)
        } throws: { error in
            "\(error)".contains("tone: no window over samples 0..<48000 as handed was recorded")
        }
    }
}

/// parakeet-tdt-0.6b-v3's own answers over the clips whose streamed reads doubled words at pass
/// seams or lost their tail (low-engines-7ht.ox3), replayed: streamed a tenth of a second at a
/// time, each clip is read as the words its batch read hears, and every pass's confirmed words
/// open the transcript.
@Suite struct ParakeetReplayTests {
    /// What the model reads in each clip in one pass over the whole of it.
    static let batch = [
        "say/meeting-request": " Please move the meeting to Thursday afternoon and send the updated agenda to everyone.",
        "librispeech/2277-149896-0000": " He was in a fevered state of mind, owing to the blight his wife's action threatened to cast upon his entire future.",
        "librispeech/777-126732-0070": " He was out of his mind with something he overheard about eating people's flesh and drinking blood. What's the good of talking like that?",
    ]

    @Test(arguments: BenchClip.captured)
    func aStreamedReadHearsTheWordsTheBatchReadHears(_ clip: BenchClip) throws {
        let recorded = try clip.recorded
        let reader = try ParakeetReader(network: ReplayedParakeet(recorded), vocabulary: recorded.vocabulary, spotter: NoSpotter(), tokenizer: spotterTokenizer, rightContext: recorded.rightContext)
        let samples = try clip.samples
        let batch = try ParakeetSchedule.batch(samples, by: reader)
        #expect(batch.text == Self.batch[clip.name])
        let heard = try ParakeetSchedule.streamed(samples, by: reader)
        let streamed = try #require(heard.last).transcript
        #expect(streamed.words.map(\.text) == batch.words.map(\.text))
        // A transcript opens with its own confirmed words, so confirmed words that only grow open
        // the last one.
        for (earlier, later) in zip(heard, heard.dropFirst()) {
            #expect(later.confirmed.starts(with: earlier.confirmed))
        }
    }
}

/// The installed Parakeet model, loaded as the engine loads it, for the captures and the
/// measurement that need its real answers.
struct InstalledParakeet {
    let network: any ParakeetNetwork
    let vocabulary: ParakeetVocabulary
    let spotter: any SpotterNetwork
    let tokenizer: SpotterTokenizer
    let revision: String

    static let model = Model.parakeet(.tdtV3)

    static func load() async throws -> InstalledParakeet {
        let installed = try ModelStore.applicationSupport().installedModel(model)
        // The commit the hub client recorded beside the vocabulary it fetched.
        let sidecar = installed.folder.appending(path: ".cache/huggingface/download/\(ParakeetModel.vocabulary).metadata")
        return InstalledParakeet(
            network: try await CoreMLParakeet(folder: installed.folder),
            vocabulary: try ParakeetVocabulary(json: Data(contentsOf: installed.folder.appending(path: ParakeetModel.vocabulary))),
            spotter: try await CoreMLSpotter(encoder: installed.folder(of: .spotterEncoder), head: installed.folder(of: .spotterHead)),
            tokenizer: try SpotterTokenizer(json: Data(contentsOf: installed.folder(of: .spotterHead).appending(path: ParakeetModel.spotterTokenizer))),
            revision: String(try String(contentsOf: sidecar, encoding: .utf8).prefix { !$0.isNewline })
        )
    }

    func reader(network: (any ParakeetNetwork)? = nil, rightContext: Int = ParakeetReader.rightContext) throws -> ParakeetReader {
        try ParakeetReader(network: network ?? self.network, vocabulary: vocabulary, spotter: spotter, tokenizer: tokenizer, rightContext: rightContext)
    }
}

/// The installed model's answers over the captured clips' passes, written to
/// Tests/LowTalkerCoreTests/Fixtures/parakeet for the replay `make test` runs. `make
/// parakeet-capture` runs it on a Mac with the model installed; `make test` builds it and skips it.
@Suite struct ParakeetCaptureTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PARAKEET_CAPTURE"] != nil, "make parakeet-capture runs it"))
    func capture() async throws {
        let installed = try await InstalledParakeet.load()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let captures = repository.appending(path: "Tests/LowTalkerCoreTests/\(BenchClip.captures)")
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        for clip in BenchClip.captured {
            let recording = RecordingParakeet(installed.network)
            let reader = try installed.reader(network: recording)
            let samples = try clip.samples
            _ = try ParakeetSchedule.batch(samples, by: reader)
            _ = try ParakeetSchedule.streamed(samples, by: reader)
            let recorded = try recording.recorded(model: InstalledParakeet.model.rawValue, revision: installed.revision, fixture: clip.name, rightContext: reader.rightContext, vocabulary: installed.vocabulary)
            try encoder.encode(recorded).write(to: captures.appending(path: clip.capture))
        }
    }
}

/// The streamed read of every bench clip against its batch read on the installed model, at each
/// right context measured, through the reader over the shared passes and through the engine
/// as dictation hears it, a microphone buffer every 0.1 s: one TSV row each, written to
/// $PARAKEET_MEASURE_OUT. `make parakeet-measure` runs it on a Mac with the model installed;
/// `make test` builds it and skips it.
@Suite struct ParakeetMeasureTests {
    static let rightContexts = [13, 20, 25]
    /// The terms `say/names` is read for: the names in it no ordinary speech has.
    static let names = ["Brynleigh", "Fryslie", "Jaxxon"]

    static let columns = ["fixture", "read", "right_context", "equal", "inserted", "deleted", "substituted", "batch_wer", "streamed_wer", "batch", "streamed"]

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PARAKEET_MEASURE_OUT"] != nil, "make parakeet-measure runs it"))
    func measure() async throws {
        let out = try #require(ProcessInfo.processInfo.environment["PARAKEET_MEASURE_OUT"])
        let installed = try await InstalledParakeet.load()
        let engine = try await ParakeetTranscriber(ModelStore.applicationSupport().installedModel(InstalledParakeet.model), turns: EngineTurns())
        var rows = [Self.columns]
        for clip in try BenchClip.all {
            let (samples, reference) = (try clip.samples, try clip.reference)
            let told = clip.name == "say/names" ? Self.names : []
            let terms = try installed.tokenizer.terms(Vocabulary(told.map { try Vocabulary.Term($0) }))
            let batch = try ParakeetSchedule.batch(samples, by: installed.reader(), spotting: terms)
            for rightContext in Self.rightContexts {
                let streamed = try #require(try ParakeetSchedule.streamed(samples, by: installed.reader(rightContext: rightContext), spotting: terms).last).transcript
                rows.append(Self.row(clip.name, "passes", rightContext, reference: reference, batch: batch.text, streamed: streamed.text))
            }
            let vocabulary = Vocabulary(try told.map { try Vocabulary.Term($0) })
            let heldBatch = try await engine.transcribe(AudioClip(samples: samples), expecting: vocabulary).transcript
            let heldStreamed = try await Self.held(samples, on: engine, expecting: vocabulary)
            rows.append(Self.row(clip.name, "engine", ParakeetReader.rightContext, reference: reference, batch: heldBatch.text, streamed: heldStreamed.text))
        }
        try rows.map { $0.joined(separator: "\t") }.joined(separator: "\n").appending("\n").write(toFile: out, atomically: true, encoding: .utf8)
    }

    static func row(_ fixture: String, _ read: String, _ rightContext: Int, reference: String, batch: String, streamed: String) -> [String] {
        let against = WordErrorRate(reference: SpokenWords(batch), hypothesis: SpokenWords(streamed))
        let wer = { (heard: String) in String(format: "%.3f", WordErrorRate(reference: SpokenWords(reference), hypothesis: SpokenWords(heard)).rate) }
        return [fixture, read, String(rightContext), String(batch == streamed), String(against.insertions), String(against.deletions), String(against.substitutions), wer(batch), wer(streamed), batch, streamed]
    }

    /// `samples` heard as dictation hears a press: a microphone buffer of 0.1 s every 0.1 s, the
    /// passes running as the engine is free, every partial's confirmed words opening the final
    /// transcript.
    static func held(_ samples: [Float], on engine: ParakeetTranscriber, expecting vocabulary: Vocabulary) async throws -> Transcript {
        let (clips, feed) = AsyncStream<AudioClip>.makeStream()
        let feeding = Task {
            for buffer in AudioClip(samples: samples).chunks(of: 0.1) {
                feed.yield(buffer)
                try await Task.sleep(for: .milliseconds(100))
            }
            feed.finish()
        }
        let confirmed = Mutex<[Transcript]>([])
        let heard = try await engine.transcribe(clips, expecting: vocabulary) { partial in confirmed.withLock { $0.append(partial.confirmed) } }
        try await feeding.value
        for words in confirmed.withLock({ $0 }) {
            #expect(heard.transcript.words.map(\.text).starts(with: words.words.map(\.text)), "the confirmed \(words.text) do not open \(heard.transcript.text)")
        }
        return heard.transcript
    }
}
