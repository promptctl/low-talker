import Foundation
@testable import PocketSpeech
import PocketSynthesis
import SpeechSynthesis
import Testing

@Test @MainActor func twoProcessesSeeCompleteTakesAndPreserveTheOldOneOnAFailedRetake() async throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let root = temp.appending(path: "voice group")
    let app = RecordedVoices(root: root)
    let provider = RecordedVoices(root: root)
    #expect(try provider.sources().isEmpty)
    let id = UUID(), take = try VoiceRecording(samples: [0.2, -0.3, 0.1])
    let first = try RecordedVoice(id: id, name: "My voice", recording: take)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "PocketSynthesisTests/Fixtures/stub.safetensors")
    let conditioning = VoiceConditioning(snapshot: try Data(contentsOf: fixture), level: VoiceLevel(decibels: 2))
    try app.publish(first, replacing: nil, conditioning: conditioning)
    let source = try #require(provider.sources().first)
    #expect(source.id == id && source.name == first.name)
    #expect(try source.recording().samples == take.samples)
    let systemVoice = provider.provider(for: source) { _ in Issue.record("Unexpected cache miss"); return conditioning }
    guard case .recording(let recordingID) = systemVoice.origin else { Issue.record("Expected a recording"); return }
    #expect(recordingID == id && !systemVoice.initiallyVisible)
    let cached = try await systemVoice.load()
    #expect(cached.snapshot == conditioning.snapshot && cached.level.decibels == 2)
    let savedCache = root.appending(path: "Encoded").appending(path: id.uuidString).appending(path: first.revision.uuidString)
    let cacheURL = try #require(FileManager.default.contentsOfDirectory(at: savedCache, includingPropertiesForKeys: nil).first)
    let broken = try PropertyListSerialization.data(fromPropertyList: ["bytes": Data([1, 2, 3]), "level": ["decibels": 2]], format: .binary, options: 0)
    try broken.write(to: cacheURL)
    let regenerated = try await provider.conditioning(source) { recording in
        #expect(recording.samples == take.samples)
        return conditioning
    }
    #expect(regenerated.snapshot == conditioning.snapshot)
    _ = try await provider.conditioning(source) { _ in Issue.record("Rebuilt cache was not retained"); return conditioning }
    try Data([0]).write(to: savedCache.appending(path: "previous-checkpoint.cache"))
    let brokenSource = root.appending(path: "damaged.voice")
    try Data([0]).write(to: brokenSource)
    #expect(try provider.sources().map(\.id) == [id])
    let sourceMode = try FileManager.default.attributesOfItem(atPath: app.sourcePath(id).path)[.posixPermissions] as? Int
    #expect(sourceMode == 0o600)
    let newer = try RecordedVoice(id: id, name: "New take", recording: VoiceRecording(samples: [0.1]))
    try app.publish(newer, replacing: first, conditioning: conditioning)
    #expect(!FileManager.default.fileExists(atPath: savedCache.path))
    #expect(throws: VoiceLibraryError.changed) { try app.publish(first, replacing: first, conditioning: conditioning) }
    #expect(try provider.sources().map(\.revision) == [newer.revision])
    #expect(throws: VoiceLibraryError.changed) { try app.remove(first) }
    try app.remove(newer)
    #expect(try provider.sources().isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Encoded").path).isEmpty)
}
@Test(arguments: [false, true])
@MainActor func failedCacheCleanupKeepsTheOriginalTakeForRetry(retake: Bool) throws {
    let fm = FileManager.default
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let library = RecordedVoices(root: root)
    let id = UUID()
    let first = try RecordedVoice(id: id, name: "First", recording: VoiceRecording(samples: [0.2]))
    let next = try RecordedVoice(id: id, name: "New take", recording: VoiceRecording(samples: [0.3]))
    let conditioning = VoiceConditioning(snapshot: Data([1]))
    try library.publish(first, replacing: nil, conditioning: conditioning)
    let folder = root.appending(path: "Encoded/\(id.uuidString)")
    let old = folder.appending(path: first.revision.uuidString)
    func change() throws {
        if retake { try library.publish(next, replacing: first, conditioning: conditioning) }
        else { try library.remove(first) }
    }
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: old.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: old.path) }
    #expect(throws: (any Error).self) { try change() }
    try #require(library.sources().map(\.revision) == [first.revision])
    #expect(try fm.contentsOfDirectory(atPath: folder.path) == [first.revision.uuidString])
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: old.path)
    try change()
    if retake {
        #expect(try library.sources().map(\.revision) == [next.revision])
        #expect(!fm.fileExists(atPath: old.path))
        try library.remove(next)
    }
    #expect(try library.sources().isEmpty)
    #expect(!fm.fileExists(atPath: folder.path))
}

@Test(arguments: [false, true])
@MainActor func aSourceWriteFailureLeavesTheSurvivingTakeCacheable(retake: Bool) async throws {
    let fm = FileManager.default
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let library = RecordedVoices(root: root)
    let take = try RecordedVoice(id: UUID(), name: "First", recording: VoiceRecording(samples: [0.2]))
    let next = try RecordedVoice(id: take.id, name: "Next", recording: VoiceRecording(samples: [0.3]))
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "PocketSynthesisTests/Fixtures/stub.safetensors")
    let conditioning = VoiceConditioning(snapshot: try Data(contentsOf: fixture))
    try library.publish(take, replacing: nil, conditioning: conditioning)
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
    #expect(throws: (any Error).self) {
        if retake { try library.publish(next, replacing: take, conditioning: conditioning) }
        else { try library.remove(take) }
    }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    try #require(library.sources().map(\.revision) == [take.revision])
    _ = try await library.conditioning(take) { _ in conditioning }
    _ = try await library.conditioning(take) { _ in Issue.record("Could not retain restored encoding"); return conditioning }
    try library.remove(take)
}

@Test @MainActor func reopeningRecoversAnInterruptedWriteWithoutRacingProviderReads() async throws {
    let fm = FileManager.default
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let library = RecordedVoices(root: root)
    let take = try RecordedVoice(id: UUID(), name: "First", recording: VoiceRecording(samples: [0.2]))
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "PocketSynthesisTests/Fixtures/stub.safetensors")
    let conditioning = VoiceConditioning(snapshot: try Data(contentsOf: fixture))
    try library.publish(take, replacing: nil, conditioning: conditioning)
    let stage = root.appending(path: "." + UUID().uuidString)
    let unrelated = root.appending(path: ".unrelated")
    try fm.copyItem(at: library.sourcePath(take.id), to: stage)
    try Data([1]).write(to: unrelated)
    try fm.removeItem(at: root.appending(path: "Encoded"))
    let provider = RecordedVoices(root: root)
    #expect(try provider.sources().map(\.revision) == [take.revision])
    #expect(fm.fileExists(atPath: stage.path))
    let reopened = RecordedVoices(root: root)
    #expect(try reopened.openLibrary().map(\.revision) == [take.revision])
    #expect(!fm.fileExists(atPath: stage.path))
    #expect(fm.fileExists(atPath: unrelated.path))
    _ = try await provider.conditioning(take) { _ in conditioning }
    _ = try await provider.conditioning(take) { _ in Issue.record("Lost the regenerated cache after reopening"); return conditioning }
    try reopened.remove(take)
    #expect(try provider.sources().isEmpty)
}

@Test @MainActor func deletionResumesIfOnlyTheSourceRemains() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = RecordedVoices(root: root)
    let take = try RecordedVoice(id: UUID(), name: "First", recording: VoiceRecording(samples: [0.2]))
    try library.publish(take, replacing: nil, conditioning: .init(snapshot: Data([1])))
    try FileManager.default.removeItem(at: root.appending(path: "Encoded"))
    try library.remove(take)
    #expect(try library.sources().isEmpty)
}

@Test func recordingGivesTheReaderAPassageAndAnAudibleLengthOfTime() {
    #expect(RecordingStep.countdown == [3, 2, 1])
    #expect(RecordingStep.passage.split(separator: " ").count >= 15)
    #expect(VoiceRecording.maximumDuration == 10)
    #expect(throws: VoiceLibraryError.silent) {
        try RecordedVoice(id: UUID(), name: "Take", recording: VoiceRecording(samples: [0, 0]))
    }
}

@Test(arguments: [RecordingStep.countdown(2), .recording, .preparing])
@MainActor func cancellingAnyStageSkipsPublishingTheTake(_ cancelled: RecordingStep) async {
    var visited: [RecordingStep] = [], saved = false
    let flow = Task {
        try await GuidedRecording.run(authorize: { true }, tick: {}, capture: { try VoiceRecording(samples: [0.5]) },
            prepare: { _ in .init(snapshot: Data()) }, update: { state in
                visited.append(state)
                if state == cancelled { withUnsafeCurrentTask { $0?.cancel() } }
            }, save: { _, _ in saved = true })
    }
    do { try await flow.value; Issue.record("A canceled recording finished") }
    catch { #expect(error is CancellationError) }
    #expect(visited.last == cancelled)
    #expect(!saved)
}

@Test @MainActor func microphoneFailureStopsTheFlowAndAnotherTakeCanSucceed() async throws {
    var saved = false
    await #expect(throws: VoiceLibraryError.capture) {
        try await GuidedRecording.run(authorize: { true }, tick: {}, capture: { throw VoiceLibraryError.capture },
            prepare: { _ in Issue.record("Interrupted audio reached the encoder"); return .init(snapshot: Data()) },
            update: { _ in }, save: { _, _ in saved = true })
    }
    #expect(!saved)
    var steps: [RecordingStep] = []
    try await GuidedRecording.run(authorize: { true }, tick: {}, capture: { try VoiceRecording(samples: [0.5]) },
        prepare: { _ in .init(snapshot: Data()) }, update: { steps.append($0) }, save: { _, _ in saved = true })
    #expect(saved && steps == [.requestingMicrophone, .countdown(3), .countdown(2), .countdown(1), .recording, .preparing])
}

@Test func importedVoiceCanBeAddedOnceHeardAndRemovedWithoutItsOriginalFile() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = ImportedVoices(root: root.appending(path: "Imported"))
    let reopened = ImportedVoices(root: library.root)
    let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "PocketSynthesisTests/Fixtures/stub.safetensors")
    let bytes = try Data(contentsOf: fixture)
    let input = root.appending(path: "new_voice.safetensors")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data([0, 1, 2]).write(to: input)
    await #expect(throws: (any Error).self) {
        _ = try await library.add(input) { _ in Issue.record("Invalid input reached calibration"); return .init(snapshot: Data()) }
    }
    #expect(try reopened.voices().isEmpty)
    try bytes.write(to: input)
    let first = try await library.add(input) { voice in
        #expect(voice.snapshot == bytes)
        return VoiceConditioning(snapshot: voice.snapshot, level: VoiceLevel(decibels: 3))
    }
    let again = try await library.add(input) { voice in Issue.record("Duplicate import recalibrated"); return voice }
    #expect(first.identifier == again.identifier && !first.initiallyVisible && first.name == "New Voice")
    try FileManager.default.removeItem(at: input)
    let saved = try #require(reopened.voices().first)
    let replay = try await saved.load()
    #expect(replay.snapshot == bytes && replay.level.decibels == 3)
    guard case .imported(let id) = saved.origin else { Issue.record("Expected an imported voice"); return }
    try library.remove(id)
    #expect(try reopened.voices().isEmpty)
}
