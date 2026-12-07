import AVFoundation
import AudioToolbox
import Foundation
import os
import SpeechRender
import SpeechSynthesis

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
    private let installed: @Sendable () throws -> [ProviderVoice]
    private let selection: SystemVoiceSelection
    private let synthesizer: PreparedSynthesizer
    private let audio: RenderBuffer
    private let active = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let log = Logger(subsystem: "ai.promptctl.low-talker", category: "system-speech")

    public init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = [],
                voices: @escaping @Sendable () throws -> [ProviderVoice], selection: SystemVoiceSelection = .init(),
                load: @escaping @Sendable () async throws -> any Synthesizer) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(SpeechFrame.sampleRate), channels: 1) else { throw ProviderError.invalidFormat }
        output = try AUAudioUnitBus(format: format)
        installed = voices
        self.selection = selection
        audio = try RenderBuffer()
        let prepared = PreparedSynthesizer()
        synthesizer = prepared
        Task.detached {
            ProviderMemory.sample("before_model")
            do {
                let model = try await load()
                ProviderMemory.sample("model_ready")
                await prepared.complete(.success(model))
            }
            catch { await prepared.complete(.failure(error)) }
        }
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
            do { return try selection.advertised(installed()).map(\.systemVoice) }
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
        let markers = RequestMarkers(request: request, send: speechSynthesisOutputMetadataBlock)
        let source = request.ssmlRepresentation
        let identifier = request.voice.identifier
        active.withLock { previous in
            previous?.cancel()
            let generation = SpeechRenderBegin(audio.pointer)
            previous = Task.detached { [synthesizer, installed, audio, log] in
                let clock = ContinuousClock(), start = clock.now
                let metrics = OSAllocatedUnfairLock(initialState: (first: Duration?.none, count: 0, pending: NSRange?.none))
                var outcome = "finished", length = 0, rate = 1.0
                defer {
                    ProviderMemory.sample("request_finished")
                    let result = metrics.withLock { $0 }
                    log.info("speech_request voice=\(identifier, privacy: .public) text_length=\(length) rate=\(rate) first_frame=\(String(describing: result.first), privacy: .public) audio_frames=\(result.count) outcome=\(outcome, privacy: .public)")
                }
                do {
                    try Task.checkCancellation()
                    let utterance = try Utterance(ssml: source)
                    length = utterance.parts.reduce(0) { $0 + $1.text.utf16.count }
                    rate = utterance.parts.first?.prosody.rate ?? 1
                    guard let voice = try installed().first(where: { $0.identifier == identifier }) else { throw ProviderError.unknownVoice }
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
                            try await audio.append(conditioning.level.apply(Array(samples[startIndex..<end])), generation: generation)
                            metrics.withLock { value in
                                if value.first == nil { value.first = start.duration(to: clock.now) }
                                value.count += end - startIndex
                            }
                        }
                    }
                    for part in utterance.parts {
                        if let range = part.sentence { metrics.withLock { $0.pending = range } }
                        let stretch = OSAllocatedUnfairLock(initialState: SpeechRate(part.prosody.rate))
                        try await model.synthesize(part.text, voice: conditioning, seed: UInt64.random(in: .min ... .max)) { frame in
                            try Task.checkCancellation()
                            try await emit(stretch.withLock { $0.append(frame.samples) })
                        }
                        try await emit(stretch.withLock { $0.finish() })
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
