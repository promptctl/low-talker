import AVFoundation
import Foundation
import PocketSynthesis
import SpeechSynthesis

@MainActor final class VoiceRecorder: NSObject, AVAudioRecorderDelegate {
    private var device: AVAudioRecorder?
    private var waiting: CheckedContinuation<Void, Error>?
    #if os(iOS)
    private var interruption: NSObjectProtocol?
    #endif

    func capture() async throws -> VoiceRecording {
        try Task.checkCancellation()
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: file) }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let category = session.category, mode = session.mode, options = session.categoryOptions
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        defer {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(category, mode: mode, options: options)
        }
        try session.setActive(true)
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] notification in
            guard notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { self?.finish(.failure(VoiceLibraryError.capture)) }
        }
        defer { if let interruption { NotificationCenter.default.removeObserver(interruption) }; interruption = nil }
        #endif

        let recorder = try AVAudioRecorder(url: file, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: SpeechFrame.sampleRate,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        device = recorder
        recorder.delegate = self
        let watchdog = Task { @MainActor in
            try await Task.sleep(for: .seconds(VoiceRecording.maximumDuration + 2))
            // A disconnected audio device can stop delivering delegate calls.
            finish(.failure(VoiceLibraryError.capture))
        }
        defer { watchdog.cancel(); recorder.delegate = nil; device = nil }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting = continuation
                if Task.isCancelled { finish(.failure(CancellationError())) }
                else if !recorder.record(forDuration: VoiceRecording.maximumDuration) { finish(.failure(VoiceLibraryError.capture)) }
            }
        } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
        try Task.checkCancellation()
        let audio = try AVAudioFile(forReading: file)
        let frames = AVAudioFrameCount(min(audio.length, Int64(VoiceRecording.maximumSampleCount)))
        guard frames > 0, audio.processingFormat.channelCount == 1,
              audio.processingFormat.sampleRate == Double(SpeechFrame.sampleRate),
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: frames) else { throw RecordingError.invalidAudio }
        try audio.read(into: buffer, frameCount: frames)
        guard let samples = buffer.floatChannelData?.pointee else { throw RecordingError.invalidAudio }
        return try VoiceRecording(samples: Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))))
    }

    func stop() { finish(.success(())) }

    private func finish(_ result: Result<Void, Error>) {
        guard let waiter = waiting else { return }
        waiting = nil
        device?.stop()
        waiter.resume(with: result)
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let id = ObjectIdentifier(recorder)
        Task { @MainActor in
            guard let current = device, ObjectIdentifier(current) == id else { return }
            finish(flag ? .success(()) : .failure(VoiceLibraryError.capture))
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let id = ObjectIdentifier(recorder)
        Task { @MainActor in
            guard let current = device, ObjectIdentifier(current) == id else { return }
            finish(.failure(error ?? VoiceLibraryError.capture))
        }
    }
}
