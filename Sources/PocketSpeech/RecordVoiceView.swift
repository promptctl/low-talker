import AVFoundation
import PocketSynthesis
import SpeechProvider
import SpeechSynthesis
import SwiftUI

struct RecordingChoice: Identifiable {
    let previous: RecordedVoice?
    let id = UUID()
}

enum RecordingStep: Equatable {
    case ready, requestingMicrophone, countdown(Int), recording, preparing, failed(String)
    static let passage = "The morning train crossed the river just as the sun came up. I opened my book and found the note you left inside."
    static let countdown = [3, 2, 1]
}

/// One workflow drives the sheet and its cancellation tests. The recording is
/// published only after encoding has completed and the task still owns the take.
@MainActor enum GuidedRecording {
    static func run(authorize: () async -> Bool, tick: () async throws -> Void,
                    capture: () async throws -> VoiceRecording,
                    prepare: (VoiceRecording) async throws -> VoiceConditioning,
                    update: (RecordingStep) -> Void, save: (VoiceRecording, VoiceConditioning) throws -> Void) async throws {
        try Task.checkCancellation()
        update(.requestingMicrophone)
        guard await authorize() else { throw VoiceLibraryError.permission }
        for seconds in RecordingStep.countdown {
            try Task.checkCancellation()
            update(.countdown(seconds))
            try await tick()
        }
        try Task.checkCancellation()
        update(.recording)
        let take = try await capture()
        try Task.checkCancellation()
        update(.preparing)
        let voice = try await prepare(take)
        try Task.checkCancellation()
        try save(take, voice)
    }
}

struct RecordVoiceView: View {
    let library: PocketSpeech
    let choice: RecordingChoice
    let saved: (ProviderVoice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var step = RecordingStep.ready
    @State private var capture: Task<Void, Never>?
    @State private var recorder = VoiceRecorder()

    init(library: PocketSpeech, choice: RecordingChoice, saved: @escaping (ProviderVoice) -> Void) {
        self.library = library
        self.choice = choice
        self.saved = saved
        _name = State(initialValue: choice.previous?.name ?? "My voice")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(choice.previous == nil ? "Record a voice" : "Record a new take").font(.title2)
            TextField("Voice name", text: $name).textFieldStyle(.roundedBorder)
            Text(RecordingStep.passage).font(.title3).fixedSize(horizontal: false, vertical: true)
            switch step {
            case .ready: Text("Read the passage aloud after the countdown.")
            case .requestingMicrophone: ProgressView("Checking microphone access…")
            case .countdown(let seconds): Text("Starting in \(seconds)…").monospacedDigit()
            case .recording: Text("Recording · up to \(Int(VoiceRecording.maximumDuration)) seconds")
            case .preparing: ProgressView("Preparing the voice…")
            case .failed(let message): Text(message).foregroundStyle(.red)
            }
            HStack {
                Button("Cancel") { capture?.cancel(); dismiss() }
                Spacer()
                switch step {
                case .ready, .failed:
                    Button("Start countdown") { start() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                case .recording: Button("Finish recording") { recorder.stop() }
                default: EmptyView()
                }
            }
        }
        .padding()
        .onDisappear { capture?.cancel() }
    }

    private func start() {
        step = .requestingMicrophone
        capture = Task { @MainActor in
            do {
                let store = try library.recordings.get()
                try await GuidedRecording.run(authorize: { await AVAudioApplication.requestRecordPermission() },
                    tick: { try await Task.sleep(for: .seconds(1)) }, capture: recorder.capture,
                    prepare: library.encode, update: { step = $0 }) { take, conditioning in
                        let source = try RecordedVoice(id: choice.previous?.id ?? UUID(), name: name, recording: take)
                        try store.publish(source, replacing: choice.previous, conditioning: conditioning)
                        AVSpeechSynthesisProviderVoice.updateSpeechVoices()
                        saved(store.provider(for: source, make: library.encode))
                    }
                dismiss()
            } catch is CancellationError {} catch { step = .failed(error.localizedDescription) }
        }
    }
}
