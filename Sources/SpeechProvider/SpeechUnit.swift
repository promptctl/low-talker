import AVFoundation
import AudioToolbox
import Foundation
import os
import SpeechRender
import SpeechSynthesis

/// Count quiet samples already rendered so a section starts after a perceptible
/// pause without doubling the model's own pause. [LAW:one-source-of-truth]
struct SectionPause {
    // No previous audio means no lead-in, even if the selection starts at a heading.
    private var quiet: Int?

    mutating func observe(_ samples: some RandomAccessCollection<Float>) {
        // Measure before voice calibration so a gain change cannot turn
        // decoder noise into a second pause.
        if let last = samples.lastIndex(where: { abs($0) > 0.003 }) {
            quiet = samples.distance(from: last, to: samples.endIndex) - 1
        } else {
            quiet = (quiet ?? 0) + samples.count
        }
    }

    func missingSamples(rate: Double) -> Int {
        guard let quiet else { return 0 }
        return max(0, Int(Double(SpeechFrame.sampleRate) * 0.25 / rate) - quiet)
    }
}

private final class RenderBuffer: @unchecked Sendable {
    let pointer: OpaquePointer
    private let writer = DispatchQueue(label: "ai.promptctl.low-talker.speech.producer")
    init() throws {
        guard let buffer = SpeechRenderCreate(65_536, UInt32(SpeechFrame.sampleCount), 8) else { throw CocoaError(.fileReadUnknown) }
        pointer = buffer
    }
    deinit { SpeechRenderDestroy(pointer) }

    func finish(_ generation: UInt64) async throws {
        SpeechRenderFinish(pointer, generation)
        let drained = await withCheckedContinuation { continuation in
            writer.async { [self] in continuation.resume(returning: SpeechRenderAwaitDrained(pointer, generation)) }
        }
        if !drained { throw CancellationError() }
    }

    func append(_ samples: [Float], generation: UInt64) async throws {
        let accepted = await withCheckedContinuation { continuation in
            writer.async { [self] in
                let accepted = samples.withUnsafeBufferPointer { pcm in
                    SpeechRenderWrite(pointer, generation, pcm.baseAddress, UInt32(pcm.count))
                }
                continuation.resume(returning: accepted)
            }
        }
        if !accepted { throw CancellationError() }
    }
}

/// AVFAudio associates metadata with this exact request object. Only the
/// request's producer invokes the block; rendering never constructs markers.
private struct RequestMarkers: @unchecked Sendable {
    let request: AVSpeechSynthesisProviderRequest
    let send: AVSpeechSynthesisProviderOutputBlock?
    func announce(_ range: NSRange, at sample: Int) {
        guard let send else { return }
        let marker = AVSpeechSynthesisMarker(sentenceRange: range, atByteSampleOffset: sample * MemoryLayout<Float>.size)
        send([marker], request)
    }
}

public final class SpeechUnit: AVSpeechSynthesisProviderAudioUnit, @unchecked Sendable {
    private let output: AUAudioUnitBus
    private var buses: AUAudioUnitBusArray!
    private let availableVoices: @Sendable () throws -> [ProviderVoice]
    private let synthesizer: PreparedSynthesizer
    private let audio: RenderBuffer
    #if os(macOS)
    private let textLog: SpeechTextLog
    #endif
    private let active = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let log = Logger(subsystem: "ai.promptctl.low-talker", category: "system-speech")

    public init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = [],
                voices: @escaping @Sendable () throws -> [ProviderVoice], selection: SystemVoiceSelection = .init(),
                load: @escaping @Sendable () async throws -> any Synthesizer) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(SpeechFrame.sampleRate), channels: 1) else { throw ProviderError.invalidFormat }
        output = try AUAudioUnitBus(format: format)
        // [LAW:single-enforcer] A host can retain an identifier after the user
        // hides it. Listing and synthesis both consult the current selection.
        availableVoices = { try selection.advertised(voices()) }
        audio = try RenderBuffer()
        #if os(macOS)
        textLog = selection.speechTextLog
        #endif
        synthesizer = PreparedSynthesizer(load: load)
        try super.init(componentDescription: componentDescription, options: options)
        buses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [output])
        isRenderingOffline = true
    }

    public override var outputBusses: AUAudioUnitBusArray { buses }
    public override var channelCapabilities: [NSNumber] { [0, 1] }
    public override func allocateRenderResources() throws {
        guard output.format.sampleRate == Double(SpeechFrame.sampleRate), output.format.channelCount == 1,
              output.format.commonFormat == .pcmFormatFloat32, maximumFramesToRender <= 65_536 else { throw ProviderError.invalidFormat }
        try super.allocateRenderResources()
    }

    public override var speechVoices: [AVSpeechSynthesisProviderVoice] {
        get {
            do { return try availableVoices().map(\.systemVoice) }
            catch { log.error("voice_catalog_unavailable error=\(String(describing: error), privacy: .public)"); return [] }
        }
        set {}
    }

    public override var internalRenderBlock: AUInternalRenderBlock {
        let offline = isRenderingOffline, buffer = audio
        return { flags, _, count, bus, output, _, _ in
            guard bus == 0 else { return kAudioUnitErr_InvalidElement }
            return SpeechRenderPull(buffer.pointer, offline, flags, count, output)
        }
    }

    public override func synthesizeSpeechRequest(_ request: AVSpeechSynthesisProviderRequest) {
        #if os(macOS)
        let receivedAt = Date.now
        let textLog = self.textLog
        #endif
        let markers = RequestMarkers(request: request, send: speechSynthesisOutputMetadataBlock)
        let source = request.ssmlRepresentation
        let identifier = request.voice.identifier
        active.withLock { previous in
            previous?.cancel()
            let generation = SpeechRenderBegin(audio.pointer)
            previous = Task.detached { [synthesizer, availableVoices, audio, log] in
                let clock = ContinuousClock(), start = clock.now
                let metrics = OSAllocatedUnfairLock(initialState: (first: Duration?.none, count: 0, pending: NSRange?.none, pause: SectionPause()))
                let requestID = UUID()
                var outcome = "finished", length = 0, rate = 1.0
                var headingPadding = 0, joinedSilence = 0
                defer {
                    ProviderMemory.sample("request_finished")
                    let result = metrics.withLock { $0 }
                    log.info("speech_request voice=\(identifier, privacy: .public) text_length=\(length) first_rate=\(rate) first_frame=\(String(describing: result.first), privacy: .public) audio_frames=\(result.count) heading_padding_samples=\(headingPadding) trimmed_join_samples=\(joinedSilence) outcome=\(outcome, privacy: .public) request=\(requestID, privacy: .public)")
                }
                do {
                    try Task.checkCancellation()
                    #if os(macOS)
                    let capture = textLog.capture(input: source, receivedAt: receivedAt,
                        write: SpeechTextLog.writer(request: requestID, logger: log))
                    #endif
                    let utterance = try Utterance(ssml: source)
                    length = utterance.sentences.reduce(0) { total, sentence in
                        sentence.parts.reduce(total) { $0 + $1.text.utf16.count }
                    }
                    rate = utterance.sentences.first?.parts.first?.prosody.rate ?? 1
                    guard let voice = try availableVoices().first(where: { $0.identifier == identifier }) else { throw ProviderError.unknownVoice }
                    let model = try await synthesizer.get()
                    try Task.checkCancellation()
                    let conditioning = try await voice.load()
                    try Task.checkCancellation()
                    let emit: @Sendable ([Float]) async throws -> Void = { samples in
                        for startIndex in stride(from: 0, to: samples.count, by: SpeechFrame.sampleCount) {
                            try Task.checkCancellation()
                            if let (range, index) = metrics.withLock({ state -> (NSRange, Int)? in
                                guard let pending = state.pending else { return nil }
                                state.pending = nil
                                return (pending, state.count)
                            }) { markers.announce(range, at: index) }
                            let end = min(startIndex + SpeechFrame.sampleCount, samples.count)
                            let output = conditioning.level.apply(Array(samples[startIndex..<end]))
                            try await audio.append(output, generation: generation)
                            metrics.withLock { value in
                                if value.first == nil { value.first = start.duration(to: clock.now) }
                                value.count += end - startIndex
                                value.pause.observe(samples[startIndex..<end])
                            }
                        }
                    }
                    // [LAW:one-source-of-truth] A boundary belongs to both
                    // neighbors. Two adjacent headings share one pause.
                    var previousWasHeading = false
                    for sentence in utterance.sentences {
                        if previousWasHeading || sentence.isHeading {
                            let padding = metrics.withLock { $0.pause.missingSamples(rate: sentence.parts[0].prosody.rate) }
                            try await emit(Array(repeating: 0, count: padding))
                            headingPadding += padding
                        }
                        previousWasHeading = sentence.isHeading
                        metrics.withLock { $0.pending = sentence.range }
                        let joined = OSAllocatedUnfairLock(initialState: SentenceAudio())
                        for part in sentence.parts {
                            let state = OSAllocatedUnfairLock(initialState:
                                (stretch: SpeechRate(part.prosody.rate), previous: NSRange?.none))
                            try await model.synthesize(part.text, voice: conditioning, seed: UInt64.random(in: .min ... .max)) { frame in
                                try Task.checkCancellation()
                                let (samples, beginsChunk) = state.withLock { value in
                                    let starts = value.previous != frame.range
                                    value.previous = frame.range
                                    return (value.stretch.append(frame.samples), starts)
                                }
                                #if os(macOS)
                                if beginsChunk, let capture {
                                    capture((part.text as NSString).substring(with: frame.range))
                                }
                                #endif
                                try await emit(joined.withLock { $0.append(samples, beginsChunk: beginsChunk) })
                            }
                            let last = state.withLock { $0.stretch.finish() }
                            try await emit(joined.withLock { $0.append(last) })
                        }
                        try await emit(joined.withLock { $0.tail })
                        joinedSilence += joined.withLock { $0.trimmed }
                    }
                    try await audio.finish(generation)
                } catch {
                    outcome = error is CancellationError ? "cancelled" : String(describing: type(of: error)) + "." + String(describing: (error as? ProviderError)?.errorDescription ?? "synthesis_failed")
                    SpeechRenderAbort(audio.pointer, generation)
                }
            }
        }
    }

    public override func cancelSpeechRequest() {
        active.withLock { task in task?.cancel(); task = nil; SpeechRenderStop(audio.pointer) }
    }

    deinit { cancelSpeechRequest() }
}
