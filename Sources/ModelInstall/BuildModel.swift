import Foundation
import LowTalkerCore
import PocketVoice
import ModelStorage
import WhisperKit

/// Models distributed by the build. Only dictation models are valid engine choices
/// in the app's configuration. [LAW:one-way-deps]
public enum BuildModel: Hashable, RawRepresentable, Sendable {
    case dictation(Model)
    case voice(PocketPack)

    public init?(rawValue: String) {
        if let pack = PocketPack(rawValue: rawValue) { self = .voice(pack) }
        else if let model = Model(rawValue: rawValue) { self = .dictation(model) }
        else { return nil }
    }

    public var rawValue: String {
        switch self {
        case .dictation(let model): model.rawValue
        case .voice(let pack): pack.rawValue
        }
    }

    public static var carried: [Self] { Model.carried.map(Self.dictation) + [.voice(.english)] }

    public var parts: [String] {
        switch self {
        case .dictation(let model): model.parts.map(\.rawValue)
        case .voice(let pack): pack.parts.map(\.rawValue)
        }
    }

    public static func revisions(of models: [Self]) async throws -> ModelRevisions {
        let dictation = models.compactMap { if case .dictation(let model) = $0 { model } else { nil } }
        let revisions = try await ModelRevisions.upstream(of: dictation)
        return ModelRevisions(Array(revisions.revisions.values), includesVoice: models.contains(.voice(.english)))!
    }

    /// Both typed stores report through the same status vocabulary.
    public func status(in store: LowTalkerCore.ModelStore) throws -> (whole: Bool, message: String) {
        func status<M: ModelStorage.StoredModel>(_ model: M, in store: ModelStorage.ModelStore<M>) throws -> (Bool, String) {
            switch try store.presence(of: model) {
            case .installed(let proof): (true, "installed: \(proof.folder.path)")
            case .missing: (false, "missing: \(model.rawValue)")
            case .damaged(let reasons): (false, "damaged: \(model.rawValue): \(reasons.map(\.description).joined(separator: "; "))")
            }
        }
        switch self {
        case .dictation(let model): return try status(model, in: store)
        case .voice(let pack): return try status(pack, in: store.voiceStore)
        }
    }

    public func install(in store: LowTalkerCore.ModelStore, from source: ModelSource, phase: @escaping @Sendable (ModelInstallPhase) -> Void) async throws -> URL {
        switch self {
        case .dictation(let model): return try await store.install(model, from: source, phase: phase).folder
        case .voice(let pack):
            let voiceStore = store.voiceStore
            return try await InstallLock.holding(voiceStore.directory, waiting: { phase(.waitingForAnotherInstall) }) {
                if case .installed(let proof) = try voiceStore.presence(of: pack) { return proof.folder }
                if case .whole = try voiceStore.recording(.weights, of: pack),
                   case .damaged(.unexpectedManifest) = try voiceStore.recording(.encoder, of: pack) {
                    let legacy = try Manifest(contentsOf: voiceStore.manifestURL(for: pack, .encoder))
                    if legacy == (try pack.upstreamManifest(for: .encoder)),
                       try legacy.faults(in: voiceStore.directory.appending(path: legacy.folder)).isEmpty {
                        _ = try await voiceStore.whole(.encoder, of: pack) {
                            try voiceStore.preparePocketEncoder(from: voiceStore, manifest: legacy)
                        }
                        return try voiceStore.installedModel(pack).folder
                    }
                }
                return try await source.openArchive(named: rawValue, beside: voiceStore.directory, phase: phase) { source in
                    for part in pack.parts {
                        _ = try await voiceStore.whole(part, of: pack) {
                            switch source {
                            case .huggingFace(let revisions):
                                if let revisions, !revisions.includesVoice { throw PocketInstallError.missingRevision }
                                let hub = HubApiWrapper(downloadBase: voiceStore.directory, endpoint: Hub.endpoint.absoluteString)
                                let manifest = try await voiceStore.fromHub(PocketPack.repository, at: ModelRevision.Commit(PocketPack.revision)!, through: hub, phase: phase) { listing in
                                    try pack.selection(part, in: listing)
                                }
                                if part == .encoder { return try voiceStore.preparePocketEncoder(from: voiceStore, manifest: manifest) }
                                return manifest
                            case .store(let sourceStore):
                                let source = sourceStore.voiceStore
                                // An earlier catalog can supply a subset of its recordings offline.
                                // Copy only the files certified by the current pinned manifest.
                                if part == .weights, case .damaged(.unexpectedManifest) = try source.recording(part, of: pack) {
                                    let old = try Manifest(contentsOf: source.manifestURL(for: pack, part))
                                    let needed = try pack.installedManifest(for: part)
                                    if old.folder == needed.folder, needed.files.allSatisfy(old.files.contains) {
                                        return try await voiceStore.copy(needed, from: source, phase: phase)
                                    }
                                }
                                if part == .encoder, case .damaged(.unexpectedManifest) = try source.recording(part, of: pack) {
                                    let legacy = try Manifest(contentsOf: source.manifestURL(for: pack, part))
                                    return try voiceStore.preparePocketEncoder(from: source, manifest: legacy)
                                }
                                return try await voiceStore.copy(part, of: pack, from: source, phase: phase)
                            }
                        }
                    }
                    return try voiceStore.installedModel(pack).folder
                }
            }
        }
    }

    public func pack(from source: LowTalkerCore.ModelStore, into directory: URL, phase: @escaping @Sendable (ModelInstallPhase) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scratch = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: directory, create: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let stage = LowTalkerCore.ModelStore(directory: scratch.appending(path: "store"))
        _ = try await install(in: stage, from: .store(source), phase: phase)
        let archive = directory.appending(component: "\(rawValue).zip")
        try await Archive.pack(stage.directory, to: archive)
        return archive
    }
}

extension LowTalkerCore.ModelStore {
    var voiceStore: ModelStorage.ModelStore<PocketPack> {
        .init(directory: directory.appending(path: PocketPack.sourceDirectory))
    }
}

extension PocketPack {
    func selection(_ part: Part, in listing: Hub.Revision) throws -> (folder: String?, globs: [String]) {
        guard listing.commit.description == Self.revision else { throw PocketInstallError.missingRevision }
        let folder = part == .weights ? Self.checkpoint : nil
        let prefix = folder.map { $0 + "/" } ?? ""
        let globs = entries(of: part).map { $0.hasSuffix(".mlmodelc") ? $0 + "/*" : $0 }
        let paths = listing.files.map(\.path)
        for glob in globs where !paths.contains(where: { fnmatch(prefix + glob, $0, 0) == 0 }) {
            throw PocketInstallError.missingFile(prefix + glob)
        }
        return (folder, globs)
    }
}

enum PocketInstallError: Error, CustomStringConvertible {
    case missingRevision
    case missingFile(String)

    var description: String {
        switch self {
        case .missingRevision: "the supplied revision does not include \(PocketPack.english.rawValue) at \(PocketPack.revision)"
        case .missingFile(let path): "the pinned Pocket TTS pack lacks \(path)"
        }
    }
}
