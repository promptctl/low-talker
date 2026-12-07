import Foundation
import LowTalkerCore
@testable import ModelInstall
import ModelStorage
import PocketVoice
import Testing

@Test func publishedPackSelectsOnlyItsProgramsEncoderAndLicensedVoices() throws {
    let file = try #require(Bundle.module.url(forResource: "pocket-listing", withExtension: "json", subdirectory: "Fixtures"))
    let listing = try JSONDecoder().decode(Hub.Revision.self, from: Data(contentsOf: file))
    let store = URL.temporaryDirectory
    let repo = store.appending(path: "models/\(PocketPack.repository)")
    func selected(_ part: PocketPack.Part) throws -> [String] {
        let (folder, globs) = try PocketPack.english.selection(part, in: listing)
        let manifest = try listing.manifest(of: folder, in: repo, store: store, matching: globs)
        #expect(try PocketPack.english.upstreamManifest(for: part) == manifest)
        #expect(PocketPack.english.accepts(manifest, for: part) == (part == .weights))
        let installed = try PocketPack.english.installedManifest(for: part)
        #expect(PocketPack.english.accepts(installed, for: part))
        let incomplete = try Manifest(folder: manifest.folder, files: manifest.files.filter { !$0.path.hasSuffix("/weights/weight.bin") })
        #expect(!PocketPack.english.accepts(incomplete, for: part))
        return manifest.files.map(\.path)
    }
    let weights = try selected(.weights)
    #expect(Set(weights.filter { $0.hasSuffix(".safetensors") }) == Set(Voice.catalog.map(\.embedding)))
    #expect(Voice.catalog.contains { $0.name == Voice.defaultName })
    #expect(Voice.defaultName == "charles")
    #expect(Voice.catalog.map(\.name) == [
        "alba", "anna", "azelma", "caro_davy", "charles", "eponine", "fantine", "george",
        "javert", "mary", "michael", "paul", "peter_yearsley", "stuart_bell", "vera"
    ])
    let excluded = ["cosette", "jean", "rafael", "daan", "juergen"].map { "constants_bin/\($0).safetensors" }
    for path in excluded {
        #expect(listing.files.contains { $0.path == "\(PocketPack.checkpoint)/\(path)" })
        #expect(!weights.contains(path))
    }
    let programs = Set(weights.compactMap { $0.split(separator: "/").first }.filter { $0.hasSuffix(".mlmodelc") })
    #expect(programs == ["cond_prefill.mlmodelc", "flowlm_step.mlmodelc", "flow_decoder_fused.mlmodelc", "mimi_decoder.mlmodelc"])
    #expect(!weights.contains { $0.contains(".mlpackage/") })
    let encoder = try selected(.encoder)
    #expect(encoder.contains("\(PocketPack.upstreamEncoder)/weights/weight.bin"))
    #expect(encoder.allSatisfy { $0.hasPrefix(PocketPack.upstreamEncoder + "/") })
}

@Test func voiceRevisionRoundTripsOnlyAtThePinnedCommit() throws {
    let text = "\(PocketPack.english.rawValue)@\(PocketPack.revision)"
    let revisions = try #require(ModelRevisions(text))
    #expect(revisions.description == text)
    #expect(revisions.includesVoice)
    #expect(ModelRevisions(text + "+" + text) == nil)
    #expect(ModelRevisions("\(PocketPack.english.rawValue)@main") == nil)
}

@Test func corruptLegacyEncoderIsRefusedBeforePublishing() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let source = ModelStorage.ModelStore<PocketPack>(directory: root.appending(path: "old"))
    let target = ModelStorage.ModelStore<PocketPack>(directory: root.appending(path: "target"))
    let pack = PocketPack.english
    let manifest = try pack.upstreamManifest(for: .encoder)
    for file in manifest.files {
        let url = source.directory.appending(path: manifest.folder).appending(path: file.path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(file.size))
        try handle.close()
    }
    #expect(throws: (any Error).self) { try target.preparePocketEncoder(from: source, manifest: manifest) }
    #expect(!fm.fileExists(atPath: target.directory.appending(path: manifest.folder).appending(path: PocketPack.encoder).path))
    #expect(try manifest.faults(in: source.directory.appending(path: manifest.folder)).isEmpty)
}
