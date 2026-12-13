import Foundation
import Darwin
import Identity
import os
import PocketSynthesis
import PocketVoice
import SpeechProvider
import SpeechSynthesis
#if os(macOS)
import Security
#endif

struct RecordedVoice: Codable, Sendable {
    let id: UUID
    let revision: UUID
    let name: String
    let pcm: Data

    init(id: UUID, name: String, recording: VoiceRecording) throws {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.name.isEmpty else { throw VoiceLibraryError.missingName }
        guard recording.samples.contains(where: { $0 != 0 }) else { throw VoiceLibraryError.silent }
        revision = UUID()
        pcm = recording.samples.withUnsafeBytes { Data($0) }
    }

    func recording() throws -> VoiceRecording {
        guard pcm.count.isMultiple(of: MemoryLayout<Float>.stride),
              pcm.count / MemoryLayout<Float>.stride <= VoiceRecording.maximumSampleCount else { throw RecordingError.invalidAudio }
        var samples = [Float](repeating: 0, count: pcm.count / MemoryLayout<Float>.stride)
        _ = samples.withUnsafeMutableBytes { pcm.copyBytes(to: $0) }
        return try VoiceRecording(samples: samples)
    }
}

enum VoiceLibraryError: LocalizedError {
    case missingName, changed, unavailable, permission, capture, silent
    var errorDescription: String? {
        switch self {
        case .silent: "The microphone recording was silent. Try another take."
        case .missingName: "Give the voice a name."
        case .changed: "This voice changed while the new take was being prepared. Open it again to record another take."
        case .unavailable: "The shared recording folder is unavailable."
        case .permission: "Allow microphone access in Settings to record a voice."
        case .capture: "The microphone recording was interrupted or could not start."
        }
    }
}

private struct CachedRecording: Codable {
    let bytes: Data
    let level: VoiceLevel
}

struct RecordedVoices: Sendable {
    let root: URL
    var imports: ImportedVoices { ImportedVoices(root: root.appending(path: "Imported")) }
    private var encoded: URL { root.appending(path: "Encoded") }

    static func live() throws -> Self {
        let fm = FileManager.default
        let url: URL
        #if os(macOS)
        let developmentPath = "/Library/Application Support/" + AppIdentity.bundleIdentifier + ".voices/"
        guard let task = SecTaskCreateFromSelf(nil) else { throw VoiceLibraryError.unavailable }
        let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) as? [String]
        if groups?.contains(AppIdentity.voiceGroupIdentifier) != true {
            let allowed = ["read-only", "read-write"].contains { access in
                let key = "com.apple.security.temporary-exception.files.home-relative-path." + access
                return (SecTaskCopyValueForEntitlement(task, key as CFString, nil) as? [String])?.contains(developmentPath) == true
            }
            guard allowed, let home = getpwuid(getuid())?.pointee.pw_dir else { throw VoiceLibraryError.unavailable }
            url = URL(filePath: String(cString: home)).appending(path: String(developmentPath.dropFirst()))
        } else {
            guard let group = fm.containerURL(forSecurityApplicationGroupIdentifier: AppIdentity.voiceGroupIdentifier) else { throw VoiceLibraryError.unavailable }
            url = group
        }
        #else
        guard let group = fm.containerURL(forSecurityApplicationGroupIdentifier: AppIdentity.voiceGroupIdentifier) else { throw VoiceLibraryError.unavailable }
        url = group
        #endif
        return Self(root: url.appending(path: "Recordings"))
    }

    private func entries() throws -> [URL] {
        do { return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { return [] }
    }

    func sources() throws -> [RecordedVoice] { try sources(in: entries()) }

    // [LAW:no-ambient-temporal-coupling] Only the app writes sources, on this
    // actor. No write can still own a staging file when the app opens Voices.
    // A provider reading concurrently must never perform this cleanup.
    @MainActor func openLibrary() throws -> [RecordedVoice] {
        let files = try entries()
        for file in files {
            let name = file.lastPathComponent
            guard name.first == ".", UUID(uuidString: String(name.dropFirst())) != nil,
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try FileManager.default.removeItem(at: file)
        }
        let takes = sources(in: files)
        for take in takes { try prepareCache(take) }
        return takes
    }

    private func sources(in files: [URL]) -> [RecordedVoice] {
        return files.filter { $0.pathExtension == "voice" }.compactMap { url in
            do {
                let source = try decode(RecordedVoice.self, at: url)
                guard source.id.uuidString == url.deletingPathExtension().lastPathComponent else { throw VoiceLibraryError.changed }
                return source
            } catch {
                Logger(subsystem: "ai.promptctl.low-talker", category: "voices").error("unreadable_voice_record code=\((error as NSError).code)")
                return nil
            }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func sourcePath(_ id: UUID) -> URL { root.appending(path: id.uuidString + ".voice") }

    // [LAW:one-source-of-truth] The revision names the immutable recording.
    // A checkpoint, encoder or calibration change invalidates only its cache.
    private func cacheDirectory(_ voice: RecordedVoice) -> URL {
        encoded.appending(path: voice.id.uuidString).appending(path: voice.revision.uuidString)
    }

    private func cacheFile(_ voice: RecordedVoice) -> URL {
        cacheDirectory(voice).appending(path: PocketPack.revision + "-" + PocketPack.encoder + "-level1.cache")
    }

    func provider(for voice: RecordedVoice, make: @escaping @Sendable (VoiceRecording) async throws -> VoiceConditioning) -> ProviderVoice {
        ProviderVoice(key: "recorded." + voice.id.uuidString, name: voice.name, origin: .recording(voice.id)) {
            try await conditioning(voice, make: make)
        }
    }

    func conditioning(_ voice: RecordedVoice, make: @Sendable (VoiceRecording) async throws -> VoiceConditioning) async throws -> VoiceConditioning {
        let file = cacheFile(voice)
        if let record = try? decode(CachedRecording.self, at: file), record.level.decibels.isFinite,
           (try? PocketVoiceEncoder.validateSnapshot(record.bytes)) != nil {
            return VoiceConditioning(snapshot: record.bytes, level: record.level)
        }
        let result = try await make(voice.recording())
        try Task.checkCancellation()
        guard try decode(RecordedVoice.self, at: sourcePath(voice.id)).revision == voice.revision else { throw VoiceLibraryError.changed }
        cache(result, for: voice)
        return result
    }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        try PropertyListDecoder().decode(type, from: Data(contentsOf: url, options: .mappedIfSafe))
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(value)
        // openLibrary can identify a source stage left by a terminated writer.
        let temp = url.deletingLastPathComponent().appending(path: "." + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? FileManager.default.removeItem(at: temp) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        try handle.close()
        guard rename(temp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // [LAW:single-enforcer] Only the app creates revision directories. A late
    // synthesis cannot resurrect a deleted take. Cache misses are recoverable.
    private func cache(_ result: VoiceConditioning, for voice: RecordedVoice) {
        do { try write(CachedRecording(bytes: result.snapshot, level: result.level), to: cacheFile(voice)) }
        catch { Logger(subsystem: "ai.promptctl.low-talker", category: "voices").error("voice_cache_write_failed code=\((error as NSError).code)") }
    }

    @MainActor private func prepareCache(_ voice: RecordedVoice) throws {
        try FileManager.default.createDirectory(at: cacheDirectory(voice), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    // [LAW:one-source-of-truth] The source is the user's handle for retrying
    // a change. Retire all derived copies before committing that change.
    private func retireCaches(_ id: UUID) throws {
        do { try FileManager.default.removeItem(at: encoded.appending(path: id.uuidString)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }

    @MainActor private func change(_ id: UUID, replacing previous: RecordedVoice?, commit: (URL) throws -> Void) throws {
        let source = sourcePath(id)
        if let previous {
            guard previous.id == id, try decode(RecordedVoice.self, at: source).revision == previous.revision else { throw VoiceLibraryError.changed }
            try retireCaches(id)
        } else if FileManager.default.fileExists(atPath: source.path) { throw VoiceLibraryError.changed }
        do { try commit(source) }
        catch {
            // The atomic source update failed. Restore the surviving take's
            // ability to retain its next encoding, even after a failed delete.
            if let previous {
                do { try prepareCache(previous) }
                catch { Logger(subsystem: "ai.promptctl.low-talker", category: "voices").error("voice_cache_restore_failed code=\((error as NSError).code)") }
            }
            throw error
        }
    }

    @MainActor func publish(_ voice: RecordedVoice, replacing previous: RecordedVoice?, conditioning: VoiceConditioning) throws {
        try change(voice.id, replacing: previous) { source in
            try prepareCache(voice)
            try write(voice, to: source)
        }
        // The source must be visible before a derived copy can be left behind.
        cache(conditioning, for: voice)
    }

    @MainActor func remove(_ voice: RecordedVoice) throws {
        try change(voice.id, replacing: voice) { try FileManager.default.removeItem(at: $0) }
    }
}
