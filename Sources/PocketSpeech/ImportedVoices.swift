import CryptoKit
import Foundation
import os
import PocketSynthesis
import SpeechProvider
import SpeechSynthesis

/// A ready-made Pocket TTS snapshot belongs to the person’s library. Enumeration
/// reads only the small metadata file, including in the iOS speech extension.
struct ImportedVoices: Sendable {
    let root: URL

    private struct Metadata: Codable {
        let name: String
        let level: VoiceLevel
    }

    func voices() throws -> [ProviderVoice] {
        let folders: [URL]
        do { folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return folders.compactMap { folder in
            do { return try provider(at: folder) }
            catch {
                Logger(subsystem: "ai.promptctl.low-talker", category: "voices").error("unreadable_imported_voice code=\((error as NSError).code)")
                return nil
            }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func provider(at folder: URL) throws -> ProviderVoice {
        let id = folder.lastPathComponent
        let metadata = try PropertyListDecoder().decode(Metadata.self, from: Data(contentsOf: folder.appending(path: "voice.plist")))
        return ProviderVoice(key: "imported." + id, name: metadata.name, origin: .imported(id)) {
            try VoiceConditioning(snapshot: Data(contentsOf: folder.appending(path: "voice.safetensors"), options: .mappedIfSafe),
                                  level: metadata.level)
        }
    }

    func add(_ file: URL, calibrate: @Sendable (VoiceConditioning) async throws -> VoiceConditioning) async throws -> ProviderVoice {
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        // Six F32 K/V tensors of at most 256 positions fit within 13 MiB.
        guard file.pathExtension.lowercased() == "safetensors", attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, (8...16 * 1024 * 1024).contains(size) else { throw ImportError.incompatible }
        let snapshot = try Data(contentsOf: file)
        do { try PocketVoiceEncoder.validateSnapshot(snapshot) }
        catch { throw ImportError.incompatible }
        let digest = SHA256.hash(data: snapshot).map { String(format: "%02x", $0) }.joined()
        let destination = root.appending(path: digest)
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { return try provider(at: destination) }

        let conditioning = try await calibrate(VoiceConditioning(snapshot: snapshot))
        try Task.checkCancellation()
        let name = file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ").capitalized
        let metadata = Metadata(name: name, level: conditioning.level)
        let stage = root.appending(path: "." + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        try snapshot.write(to: stage.appending(path: "voice.safetensors"))
        try PropertyListEncoder().encode(metadata).write(to: stage.appending(path: "voice.plist"))
        // Concurrent imports of identical bytes converge on the same system voice ID.
        do { try fm.moveItem(at: stage, to: destination) }
        catch let error as CocoaError where error.code == .fileWriteFileExists {}
        return try provider(at: destination)
    }

    func remove(_ id: String) throws {
        guard id.count == 64, id.allSatisfy(\.isHexDigit) else { throw ImportError.incompatible }
        try FileManager.default.removeItem(at: root.appending(path: id))
    }

    private enum ImportError: LocalizedError {
        case incompatible
        var errorDescription: String? { "Choose a Pocket TTS English voice snapshot (.safetensors) compatible with the October 2026 model." }
    }
}
