import AVFoundation
import Foundation
import SpeechProvider
import SpeechSynthesis
import SwiftUI
import Synchronization
import UniformTypeIdentifiers
#if os(iOS)
import Identity
import QuickLook
#endif

/// App-only playback. A voice can be auditioned while it is hidden from the OS.
@MainActor final class Audition: NSObject, ObservableObject, AVAudioPlayerDelegate {
    // [LAW:types-are-the-program] Stop owns either the preparation task or
    // the audio player. A completed task has no place in a playing preview.
    private enum Playback {
        case preparing(String, Task<Void, Never>)
        case playing(String, AVAudioPlayer, (Error) -> Void)
    }
    @Published private var playback: Playback?

    var preview: (identifier: String, preparing: Bool)? {
        switch playback {
        case .preparing(let id, _): (id, true)
        case .playing(let id, _, _): (id, false)
        case nil: nil
        }
    }

    func stop() {
        switch playback {
        case .preparing(_, let task): task.cancel()
        case .playing(_, let player, _):
            player.delegate = nil
            player.stop()
        case nil: return
        }
        playback = nil
    }

    func play(_ voice: ProviderVoice, load: @escaping @Sendable () async throws -> any Synthesizer, onError: @escaping (Error) -> Void) {
        stop()
        let task = Task {
            do {
                try Task.checkCancellation()
                let synth = try await load()
                try Task.checkCancellation()
                let data = Mutex<[Int16]>([])
                let conditioning = try await voice.load()
                try Task.checkCancellation()
                try await synth.synthesize(VoiceLevel.sentence, voice: conditioning, seed: VoiceLevel.seed) { frame in
                    try Task.checkCancellation()
                    data.withLock { samples in samples.append(contentsOf: conditioning.level.apply(frame.samples).map { Int16((min(1, max(-1, $0)) * 32767).rounded()) }) }
                }
                try Task.checkCancellation()
                let pcm = data.withLock { $0.withUnsafeBytes { Data($0) } }
                var wav = Data("RIFF".utf8)
                func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
                append(UInt32(pcm.count + 36)); wav.append(Data("WAVEfmt ".utf8))
                append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
                append(UInt32(SpeechFrame.sampleRate)); append(UInt32(SpeechFrame.sampleRate * 2))
                append(UInt16(2)); append(UInt16(16)); wav.append(Data("data".utf8)); append(UInt32(pcm.count)); wav.append(pcm)
                let player = try AVAudioPlayer(data: wav)
                player.delegate = self
                guard player.play() else { throw CocoaError(.fileReadUnknown) }
                playback = .playing(voice.identifier, player, onError)
            } catch {
                guard !Task.isCancelled else { return }
                stop()
                onError(error)
            }
        }
        playback = .preparing(voice.identifier, task)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finished(ObjectIdentifier(player), error: flag ? nil : CocoaError(.fileReadUnknown))
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        finished(ObjectIdentifier(player), error: error ?? CocoaError(.fileReadCorruptFile))
    }

    // [LAW:no-ambient-temporal-coupling] A callback from a previous preview
    // must never stop the one the user has since started.
    private nonisolated func finished(_ id: ObjectIdentifier, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, case .playing(_, let player, let report) = playback, ObjectIdentifier(player) == id else { return }
            stop()
            if let error { report(error) }
        }
    }
}

public struct VoicesView: View {
    private let load: () throws -> PocketSpeech
    private let preference: SystemVoiceSelection
    @State private var library: PocketSpeech?
    @State private var voices: [ProviderVoice] = []
    @State private var enabled: Set<String> = []
    @State private var showSystemVoices = true
    @State private var error: String?
    @State private var recording: RecordingChoice?
    @State private var choosingFiles = false
    @State private var importing: String?
    #if os(iOS)
    @State private var credits: URL?
    #elseif os(macOS)
    @State private var loggingUntil: Date?
    @State private var confirmLogging = false
    #endif
    @StateObject private var audition = Audition()
    @Environment(\.openURL) private var openURL

    private var settings: SpeechSettings {
        let modern: Bool
        if #available(macOS 26, iOS 26, *) { modern = true } else { modern = false }
        #if os(macOS)
        return SpeechSettings(modernName: modern, mobile: false)
        #else
        return SpeechSettings(modernName: modern, mobile: true)
        #endif
    }

    public init(selection: SystemVoiceSelection = .init(), load: @escaping () throws -> PocketSpeech) {
        self.load = load
        self.preference = selection
    }

    public var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Voices").font(.title)
                Spacer()
                Button("Import Voice…") { audition.stop(); choosingFiles = true }
                    .disabled(library == nil || importing != nil)
                Button("Record a voice…") { audition.stop(); recording = RecordingChoice(previous: nil) }
                    .disabled(library == nil)
            }
            .padding([.horizontal, .top])
            Toggle("Show LowTalker voices in the system voice list", isOn: Binding(
                get: { showSystemVoices }, set: { flag in
                    do { try preference.setEnabled(flag); showSystemVoices = flag; error = nil }
                    catch { self.error = error.localizedDescription }
                }))
                .toggleStyle(.switch)
                .padding(.horizontal)
            if let importing { ProgressView("Adding " + importing + "…").padding(.horizontal) }
            if let error { Text(error).foregroundStyle(.red).padding(.horizontal) }
            List(voices, id: \.identifier) { voice in
                HStack {
                    Text(voice.name)
                    Spacer()
                    if let preview = audition.preview, preview.identifier == voice.identifier {
                        if preview.preparing {
                            ProgressView().controlSize(.small).accessibilityLabel("Preparing " + voice.name)
                        }
                        Button("Stop") { audition.stop() }
                            .accessibilityLabel("Stop preview of " + voice.name)
                    } else {
                        Button("Preview") {
                            if let library { preview(voice, library: library) }
                        }
                        .accessibilityLabel("Preview " + voice.name)
                    }
                    Toggle("Show in system voices", isOn: Binding(
                        get: { enabled.contains(voice.identifier) },
                        set: { flag in
                            do {
                                try preference.set(voice.identifier, visible: flag, default: ProviderVoice.defaultIdentifier(in: voices))
                                enabled = try preference.selected(default: ProviderVoice.defaultIdentifier(in: voices))
                                error = nil
                            } catch { self.error = error.localizedDescription }
                        }))
                    .toggleStyle(.switch)
                    #if os(iOS)
                    .labelsHidden()
                    #endif
                    .accessibilityLabel("Show " + voice.name + " in system voices")
                    .disabled(!showSystemVoices)
                    switch voice.origin {
                    case .preset: EmptyView()
                    case .recording, .imported:
                        Menu {
                            if case .recording(let id) = voice.origin {
                                Button("Record a new take…") { edit(id) }
                            }
                            Button("Delete voice", role: .destructive) { remove(voice) }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("Manage " + voice.name)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(settings.instructions).font(.callout)
                #if os(macOS)
                HStack {
                    Button("Open " + settings.pane + " settings") {
                        openURL(SpeechSettings.macURL) { opened in
                            if !opened { error = "Couldn’t open System Settings." }
                        }
                    }
                    Spacer()
                    TimelineView(.explicit([Date.now, loggingUntil].compactMap { $0 })) { context in
                        if let loggingUntil, context.date < loggingUntil {
                            Button("Stop logging speech text") { setLogging(false) }
                        } else {
                            Button("Log speech text…") { confirmLogging = true }
                        }
                    }
                }
                .onAppear {
                    do { loggingUntil = try preference.speechTextLog.deadline() }
                    catch { self.error = error.localizedDescription }
                }
                .alert("Log speech text for \(SpeechTextLog.minutes) minutes?", isPresented: $confirmLogging) {
                    Button("Start logging") { setLogging(true) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Speech requests from any app, including private text, markup and links, will be readable in this Mac’s system log. Stopping leaves existing entries in the log.")
                }
                #elseif os(iOS)
                Button("Voice credits and licenses") {
                    credits = Bundle.main.url(forResource: Notices.resource, withExtension: nil)
                }
                .quickLookPreview($credits)
                #endif
            }
            .padding([.horizontal, .bottom])
        }
        .sheet(item: $recording) { choice in
            if let library {
                RecordVoiceView(library: library, choice: choice) { made in
                    // [LAW:no-silent-failure] A failed refresh must stay visible.
                    // Start playback only when its row can offer Stop.
                    guard reload() else { return }
                    guard let saved = voices.first(where: { $0.identifier == made.identifier }) else {
                        error = "The recording was saved but could not be loaded. Reopen Voices to try again."
                        return
                    }
                    preview(saved, library: library)
                }
            }
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            do {
                let files = try result.get()
                Task { await add(files) }
            } catch let failure as CocoaError where failure.code == .userCancelled {} catch { self.error = error.localizedDescription }
        }
        .onAppear { reload() }
        .onDisappear { audition.stop() }
    }

    #if os(macOS)
    private func setLogging(_ enabled: Bool) {
        do { loggingUntil = try preference.speechTextLog.setEnabled(enabled) }
        catch { self.error = error.localizedDescription }
    }
    #endif

    private func preview(_ voice: ProviderVoice, library: PocketSpeech) {
        error = nil
        audition.play(voice, load: { try await library.synthesizer() }) { error = $0.localizedDescription }
    }

    private func edit(_ id: UUID) {
        do {
            guard let library, let previous = try library.recordings.sources().first(where: { $0.id == id }) else { throw VoiceLibraryError.changed }
            audition.stop()
            recording = RecordingChoice(previous: previous)
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func add(_ files: [URL]) async {
        guard let library else { return }
        var failures: [String] = []
        for file in files {
            importing = file.lastPathComponent
            do {
                let store = try library.recordings.imports
                _ = try await store.add(file) { voice in
                    try await voice.calibrated(using: library.synthesizer())
                }
            } catch { failures.append(file.lastPathComponent + " — " + error.localizedDescription) }
        }
        importing = nil
        reload()
        if !failures.isEmpty { error = failures.joined(separator: "\n") }
    }

    private func remove(_ voice: ProviderVoice) {
        do {
            guard let library else { throw VoiceLibraryError.unavailable }
            let store = try library.recordings
            audition.stop()
            switch voice.origin {
            case .preset: return
            case .recording(let id):
                guard let record = try store.sources().first(where: { $0.id == id }) else { throw VoiceLibraryError.changed }
                try store.remove(record)
            case .imported(let id): try store.imports.remove(id)
            }
            defer { AVSpeechSynthesisProviderVoice.updateSpeechVoices(); reload() }
            try preference.set(voice.identifier, visible: false, default: ProviderVoice.defaultIdentifier(in: voices))
        } catch { self.error = error.localizedDescription }
    }

    @discardableResult private func reload() -> Bool {
        do {
            showSystemVoices = try preference.isEnabled()
            let library = try load()
            let voices: [ProviderVoice]
            let problem: String?
            do {
                voices = try library.voices(read: { try $0.openLibrary() })
                problem = nil
            } catch {
                voices = try library.voices()
                problem = "Couldn’t refresh custom voices. " + error.localizedDescription
            }
            enabled = try preference.selected(default: ProviderVoice.defaultIdentifier(in: voices))
            self.library = library
            self.voices = voices
            error = problem
            return problem == nil
        } catch {
            self.error = "Couldn’t load voices. " + error.localizedDescription
            return false
        }
    }
}
