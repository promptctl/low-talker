import Foundation
import LowTalkerCore
@testable import ModelInstall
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
        #expect(PocketPack.english.accepts(manifest, for: part))
        let incomplete = try Manifest(folder: manifest.folder, files: manifest.files.filter { !$0.path.hasSuffix("/weights/weight.bin") })
        #expect(!PocketPack.english.accepts(incomplete, for: part))
        return manifest.files.map(\.path)
    }
    let weights = try selected(.weights)
    #expect(Set(weights.filter { $0.hasSuffix(".safetensors") }) == Set(Voice.catalog.map(\.embedding)))
    #expect(Voice.catalog.count == 22)
    let excluded = ["cosette", "jean", "rafael", "daan", "juergen"].map { "constants_bin/\($0).safetensors" }
    for path in excluded {
        #expect(listing.files.contains { $0.path == "\(PocketPack.checkpoint)/\(path)" })
        #expect(!weights.contains(path))
    }
    let programs = Set(weights.compactMap { $0.split(separator: "/").first }.filter { $0.hasSuffix(".mlmodelc") })
    #expect(programs == ["cond_prefill.mlmodelc", "flowlm_step.mlmodelc", "flow_decoder_fused.mlmodelc", "mimi_decoder.mlmodelc"])
    #expect(!weights.contains { $0.contains(".mlpackage/") })
    let encoder = try selected(.encoder)
    #expect(encoder.contains("\(PocketPack.encoder)/weights/weight.bin"))
    #expect(encoder.allSatisfy { $0.hasPrefix(PocketPack.encoder + "/") })
}

@Test func voiceRevisionRoundTripsOnlyAtThePinnedCommit() throws {
    let text = "\(PocketPack.english.rawValue)@\(PocketPack.revision)"
    let revisions = try #require(ModelRevisions(text))
    #expect(revisions.description == text)
    #expect(revisions.includesVoice)
    #expect(ModelRevisions(text + "+" + text) == nil)
    #expect(ModelRevisions("\(PocketPack.english.rawValue)@main") == nil)
}
