import Foundation
import GrammaticalNumber
import LowTalkerCore
import struct ModelStorage.Manifest
import WhisperKit

/// Making a store whole: the write side of `ModelStore`, in the module only the build's
/// `model-tool` links.
///
/// [LAW:one-way-deps] The app loads the store its bundle carries, read-only, through
/// LowTalkerCore alone. Every way of writing a store - fetching from huggingface.co or a
/// published base, copying from another store, packing one for a base to serve - is here,
/// so "the app cannot download" is a fact of the dependency graph rather than of which
/// calls the app happens to make. `AppLinksNoInstallerTests` reads that graph.
extension ModelStore {
    /// The installed model, taking whatever the store lacks from `source` first. A
    /// part already whole here is not taken again, so a damaged install costs only
    /// the damaged parts, and an installed one costs nothing. One installer at a
    /// time: a second, from any process, waits for the first.
    ///
    /// [LAW:dataflow-not-control-flow] The sequence never changes; whether a part is
    /// fetched is decided by its `Recording`, the domain's own discriminator, judged
    /// under the lock so it describes what this installer owns.
    public func install(
        _ model: Model,
        from source: ModelSource,
        phase: @escaping @Sendable (InstallPhase) -> Void
    ) async throws -> InstalledModel {
        try await InstallLock.holding(directory, waiting: { phase(.waitingForAnotherInstall) }) {
            if case .installed(let installed) = try presence(of: model) { return installed }
            return try await OpenSource.with(source, model, beside: self, phase: phase) { source in
                // [LAW:one-source-of-truth] The host `upstream(of:)` named the revision on,
                // rather than HF_ENDPOINT, which the client would read otherwise.
                let hub = HubApiWrapper(downloadBase: directory, endpoint: Hub.endpoint.absoluteString)
                switch model {
                case .whisperKit: return try await installWhisperKit(model, from: source, through: hub, phase: phase)
                case .parakeet(let parakeet): return try await installParakeet(model, parakeet, from: source, through: hub, phase: phase)
                }
            }
        }
    }

    /// A Whisper model: its weights, a folder of the whisperkit-coreml repo, and the tokenizer
    /// their config names, from an openai repo.
    private func installWhisperKit(_ model: Model, from source: OpenSource, through hub: HubApiWrapper, phase: @escaping @Sendable (InstallPhase) -> Void) async throws -> InstalledModel {
        let weights = try await whole(.weights, of: model) {
            switch source {
            case .huggingFace(let revision):
                return try await fromHub(model.repo, at: revision.commit(of: .weights), through: hub, phase: phase) { listing in
                    (try ModelRevision.variantFolder(of: model, among: listing.files.map(\.path)), ["*"])
                }
            case .store(let store):
                return try await copy(.weights, of: model, from: store, phase: phase)
            }
        }
        let folder = directory.appending(path: weights.folder)
        _ = try await whole(.tokenizer, of: model) {
            switch source {
            case .huggingFace(let revision):
                // WhisperKit fetches the tokenizer on first load, from the hub,
                // when it is not already here; taking it now is what lets that
                // load, and every one after, run with the network off.
                //
                // [LAW:one-source-of-truth] exception: the files are the ones that
                // load takes (`Hub.loadConfig` in ArgmaxCore, internal), fetched
                // here at the revision, which the load cannot be given.
                let variant = try ModelVariant(modelConfig: Data(contentsOf: folder.appending(path: "config.json")))
                return try await fromHub(variant.tokenizerRepo, at: revision.commit(of: .tokenizer), through: hub, phase: phase) { _ in
                    (nil, ["config.json", "tokenizer_config.json", "chat_template.jinja", "chat_template.json", "tokenizer.json"])
                }
            case .store(let store):
                return try await copy(.tokenizer, of: model, from: store, phase: phase)
            }
        }
        return try installedModel(model)
    }

    /// A Parakeet model: for each part, the files of its repo the engine loads, at the repo's
    /// top, the TDT model's vocabulary and the spotter's tokenizer among them.
    private func installParakeet(_ model: Model, _ parakeet: ParakeetModel, from source: OpenSource, through hub: HubApiWrapper, phase: @escaping @Sendable (InstallPhase) -> Void) async throws -> InstalledModel {
        for part in model.parts {
            _ = try await whole(part, of: model) {
                switch source {
                case .huggingFace(let revision):
                    let source = parakeet.source(of: part)!
                    return try await fromHub(source.repo, at: revision.commit(of: part), through: hub, phase: phase) { _ in (nil, ParakeetModel.hubGlobs(source.files)) }
                case .store(let store):
                    return try await copy(part, of: model, from: store, phase: phase)
                }
            }
        }
        return try installedModel(model)
    }

    /// Writes `<directory>/<model>.zip`, the archive a published source serves: a
    /// store holding `model` alone, taken from this store, which must hold it whole.
    ///
    /// [LAW:composability] Packing is an install into an empty store and a zip of the
    /// result, so an archive holds exactly what an install certifies, manifests and
    /// all, and nothing a hub client left beside it.
    public func pack(_ model: Model, into directory: URL, phase: @escaping @Sendable (InstallPhase) -> Void) async throws -> URL {
        try await BuildModel.dictation(model).pack(from: self, into: directory, phase: phase)
    }

    public typealias InstallPhase = ModelInstallPhase
}

/// What `install` is doing now. `waitingForAnotherInstall` is reported once,
/// when the lock is found held; `downloading` repeats as the fraction grows.
///
/// [LAW:one-source-of-truth] The words every surface shows for a phase live here,
/// so two terminals cannot describe the same moment differently.
public enum ModelInstallPhase: Equatable, Sendable, CustomStringConvertible {
    case waitingForAnotherInstall
    case downloading(fractionCompleted: Double)
    /// A published archive has arrived and is being unzipped.
    case unpacking
    /// Files are being copied in from another store.
    case copying
    /// Files here that are not the size the hub lists are being removed, so the
    /// download takes them again.
    case evicting([String])

    public var description: String {
        switch self {
        case .waitingForAnotherInstall: "waiting for another install"
        case .downloading(let fraction): "downloading \(Int(fraction * 100))%"
        case .unpacking: "unpacking model"
        case .copying: "copying model"
        case .evicting(let paths): "removing \(counted(paths.count, "damaged file", "damaged files")): \(paths.joined(separator: ", "))"
        }
    }
}

/// One installer per store at a time, across processes: two `model-tool download`s into one
/// directory would evict and write the same files under each other.
///
/// [LAW:no-ambient-temporal-coupling] The store owns the order of evict, download,
/// and manifest write. A second installer waits its turn by polling the lock between
/// sleeps, so no cooperative thread is held for the minutes a download can take.
enum InstallLock {
    static func holding<T>(_ directory: URL, waiting: () -> Void, _ body: () async throws -> T) async throws -> T {
        let lock = directory.appending(components: "installed", ".lock")
        try FileManager.default.createDirectory(at: lock.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(lock.path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw ModelInstallError.lockUnavailable(lock: lock, errno: errno)
        }
        defer { close(descriptor) }
        if try !acquire(descriptor, lock: lock) {
            waiting()
            while try !acquire(descriptor, lock: lock) {
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        return try await body()
    }

    /// False while another process holds the lock; any other refusal is an error.
    private static func acquire(_ descriptor: Int32, lock: URL) throws -> Bool {
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            guard errno == EWOULDBLOCK else {
                throw ModelInstallError.lockUnavailable(lock: lock, errno: errno)
            }
            return false
        }
        return true
    }
}

extension ParakeetModel {
    /// The globs that take `files` from a repo's top and nothing else: a `.mlmodelc` is a
    /// folder, and the hub client's globs cross `/`, so one glob takes it whole.
    static func hubGlobs(_ files: [String]) -> [String] {
        files.map { $0.hasSuffix(".mlmodelc") ? "\($0)/*" : $0 }
    }
}

public enum ModelInstallError: Error, Equatable, CustomStringConvertible {
    public static func sourceLacks(source: URL, model: Model, part: ModelPart, reason: String) -> Self {
        .sourceLacks(source: source, model: model.rawValue, part: part.rawValue, reason: reason)
    }

    case lockUnavailable(lock: URL, errno: Int32)
    /// A source store that does not hold the part whole, so there is nothing to take.
    case sourceLacks(source: URL, model: String, part: String, reason: String)
    /// A published base or huggingface.co answered with something other than what was asked.
    case downloadRefused(url: URL, status: Int?)
    /// No single folder in the weights repo is the model's, so no download could take one.
    case noVariantFolder(model: Model, matches: [String])
    case dittoFailed(arguments: [String], status: Int32, message: String)
    case renameFailed(from: URL, to: URL, errno: Int32)
    /// A download or copy finished without putting every file its manifest lists in place,
    /// at its size.
    case incomplete(folder: URL, faults: [Manifest.Fault])
    /// Revisions given for an install that name none for the model being installed.
    case noRevision(model: Model, revisions: ModelRevisions)

    public var description: String {
        switch self {
        case .lockUnavailable(let lock, let errno):
            "cannot lock \(lock.path): \(String(cString: strerror(errno)))"
        case .sourceLacks(let source, let model, let part, let reason):
            "\(source.path) cannot supply the \(part) of \(model): \(reason)"
        case .downloadRefused(let url, let status):
            "\(url.absoluteString) answered \(status.map { "HTTP \($0)" } ?? "with no HTTP status")"
        case .noVariantFolder(let model, let matches):
            "no single folder in \(model.repo) holds \(model): \(matches.isEmpty ? "none match" : matches.joined(separator: ", "))"
        case .dittoFailed(let arguments, let status, let message):
            "ditto \(arguments.joined(separator: " ")) exited \(status): \(message)"
        case .renameFailed(let from, let to, let errno):
            "cannot move \(from.path) to \(to.path): \(String(cString: strerror(errno)))"
        case .incomplete(let folder, let faults):
            "\(folder.path) came up short after the install: \(faults.map(\.description).joined(separator: "; "))"
        case .noRevision(let model, let revisions):
            "the revisions \(revisions) name none for \(model)"
        }
    }
}
