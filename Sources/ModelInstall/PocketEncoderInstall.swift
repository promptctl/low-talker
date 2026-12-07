import CryptoKit
import Darwin
import Foundation
import ModelStorage
import PocketVoice

extension ModelStore where Model == PocketPack {
    /// The published V2 encoder includes the previous English speaker projection.
    /// Derive the October encoder on a private copy, before its manifest can certify it.
    func preparePocketEncoder(from source: Self, manifest: Manifest) throws -> Manifest {
        let pack = PocketPack.english
        guard manifest == (try pack.upstreamManifest(for: .encoder)) else { throw EncoderBuildError.unexpectedManifest }
        let repository = source.directory.appending(path: manifest.folder)
        let faults = try manifest.faults(in: repository)
        guard faults.isEmpty else { throw ModelInstallError.incomplete(folder: repository, faults: faults) }
        let output = directory.appending(path: manifest.folder)
        let target = output.appending(path: PocketPack.encoder)
        let fm = FileManager.default
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        let stage = output.appending(path: ".encoder-" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        let sourceDigests = [
            "analytics/coremldata.bin": "eb3fd1e037531560c647fe8fd3731855c1612aebfe93040c92722353fb5277a5",
            "coremldata.bin": "dead2f8a09e4a952fc3c97153068e736b92cd9301bf6bbdb7c19bda211b2725e",
            "metadata.json": "1e328952e371b4cab0eba0ad2eca46ab601584ba71ec3e45c114a0a1f5430ff7",
            "model.mil": "d69f444c0196e0f6089efebd50893bcfc895db2d2c6297dafdff44a156f8a7e7",
        ]
        for file in manifest.files {
            let relative = String(file.path.dropFirst(PocketPack.upstreamEncoder.count + 1))
            let dest = stage.appending(path: relative)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: repository.appending(path: file.path), to: dest)
            if let sha = sourceDigests[relative] { try check(Data(contentsOf: dest, options: .mappedIfSafe), sha: sha, file: dest) }
        }
        // This offset is the F16 payload of speaker_proj_weight_to_fp16 in
        // the pinned model.mil. The two input and full output digests bind
        // the layout, conversion and all untouched bytes to the conversion.
        let weights = stage.appending(path: "weights/weight.bin")
        var blob = try Data(contentsOf: weights)
        let projectionPath = output.appending(path: PocketPack.checkpoint + "/constants_bin/speaker_proj_weight.bin")
        let projection = try Data(contentsOf: projectionPath)
        try check(blob, sha: "2f4de846831ebf7a85f92623cc7fb18b2a3abebeb71d4c759181a5d2421fb029", file: weights)
        try check(projection, sha: "1c19babcf1e659cce6aa8d850a83c56b53f5472ada32addf9d3b3cb678be49ad", file: projectionPath)
        let half = projection.withUnsafeBytes { bytes in bytes.bindMemory(to: Float.self).map { Float16($0).bitPattern.littleEndian } }
        half.withUnsafeBytes { blob.replaceSubrange(19_774_592..<19_840_128, with: $0) }
        try check(blob, sha: "6fb0dcadb0b2248357c55fe2d8dfd63ccf35cc222751e93556d4deff736ddd69", file: weights)
        try blob.write(to: weights, options: .atomic)
        let manifest = try pack.installedManifest(for: .encoder)
        let flags = fm.fileExists(atPath: target.path) ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, target.path, flags) == 0 else {
            throw ModelInstallError.renameFailed(from: stage, to: target, errno: errno)
        }
        return manifest
    }
}

private func check(_ data: Data, sha: String, file: URL) throws {
    let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    guard actual == sha else { throw EncoderBuildError.unexpectedDigest(file) }
}

private enum EncoderBuildError: Error, CustomStringConvertible {
    case unexpectedManifest, unexpectedDigest(URL)
    var description: String {
        switch self {
        case .unexpectedManifest: "the voice encoder manifest does not match the pinned conversion"
        case .unexpectedDigest(let file): "unexpected SHA-256 while preparing the October voice encoder: " + file.path
        }
    }
}
