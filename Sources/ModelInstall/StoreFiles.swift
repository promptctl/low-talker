import Foundation
import ModelStorage
import WhisperKit

extension ModelStore {
    /// The part's manifest, taking the part from `fetch` and recording what arrived
    /// when it is not already whole here.
    func whole(_ part: Model.Part, of model: Model, fetch: () async throws -> Manifest) async throws -> Manifest {
        if case .whole(let manifest) = try recording(part, of: model) { return manifest }
        let manifest = try await fetch()
        try manifest.write(to: manifestURL(for: model, part))
        return manifest
    }

    /// The part `repo` holds at `revision`: the files `globs` match, as the hub client
    /// matches them, in the folder of the repo `locate` names from its listing, or the
    /// repo's top when it names none.
    ///
    /// [LAW:one-source-of-truth] The globs that choose what the client downloads also
    /// choose what the manifest lists, so the two cannot name different files.
    func fromHub(
        _ repo: String,
        at revision: ModelRevision.Commit,
        through hub: HubApiWrapper,
        phase: @escaping @Sendable (ModelInstallPhase) -> Void,
        locate: (Hub.Revision) throws -> (folder: String?, globs: [String])
    ) async throws -> Manifest {
        let listing = try await Hub.Revision.asking(Hub.get, for: revision.description, of: repo)
        let (folder, globs) = try locate(listing)
        let local = hub.localRepoLocation(HubApiWrapper.Repo(id: repo))
        let manifest = try listing.manifest(of: folder, in: local, store: directory, matching: globs)
        return try await filled(manifest, phase: phase) {
            phase(.downloading(fractionCompleted: 0))
            _ = try await hub.snapshot(from: HubApiWrapper.Repo(id: repo), revision: revision.description, matching: globs.map { [folder, $0].compactMap(\.self).joined(separator: "/") }) {
                phase(.downloading(fractionCompleted: $0.fractionCompleted))
            }
            // [LAW:no-silent-failure] The hub client answers cancellation by returning
            // the folder as far as it got, without throwing; that is a cancellation,
            // not a download that came up short.
            try Task.checkCancellation()
        }
    }

    /// `manifest`, once `fill` has put its files here at the sizes it lists.
    ///
    /// [LAW:single-enforcer] The one judge of whole for every source. The hub client
    /// trusts its own sidecar once a file exists and never hashes the file, so a
    /// truncated file would come back as "already downloaded", and a copy cannot be
    /// renamed over a folder. Every file the manifest rejects is removed before `fill`
    /// runs, so nothing is trusted and nothing is in the way, and anything still
    /// rejected after it fails the install.
    func filled(_ manifest: Manifest, phase: (ModelInstallPhase) -> Void, by fill: () async throws -> Void) async throws -> Manifest {
        let folder = directory.appending(path: manifest.folder)
        let evictions = try manifest.faults(in: folder).filter { $0.kind != .missing }.map(\.path)
        if !evictions.isEmpty { phase(.evicting(evictions)) }
        for path in evictions {
            try FileManager.default.removeItem(at: folder.appending(path: path))
        }
        try await fill()
        let faults = try manifest.faults(in: folder)
        guard faults.isEmpty else { throw ModelInstallError.incomplete(folder: folder, faults: faults) }
        return manifest
    }

    /// Copies the files `source`'s manifest lists for the part to the same paths
    /// here, and hands back that manifest once the copies verify against it.
    ///
    /// Each file lands under a temporary name and is renamed into place, so a copy
    /// stopped part way leaves no listed file half written. Only the listed files are
    /// copied: a sidecar beside them in the source is not the model.
    func copy(_ part: Model.Part, of model: Model, from source: Self, phase: (ModelInstallPhase) -> Void) async throws -> Manifest {
        let manifest: Manifest
        switch try source.recording(part, of: model) {
        case .whole(let whole): manifest = whole
        case .unrecorded: throw ModelInstallError.sourceLacks(source: source.directory, model: model.rawValue, part: part.rawValue, reason: "not installed there")
        case .damaged(let damage): throw ModelInstallError.sourceLacks(source: source.directory, model: model.rawValue, part: part.rawValue, reason: damage.description)
        }
        return try await copy(manifest, from: source, phase: phase)
    }

    func copy(_ manifest: Manifest, from source: Self, phase: (ModelInstallPhase) -> Void) async throws -> Manifest {
        let from = source.directory.appending(path: manifest.folder)
        let to = directory.appending(path: manifest.folder)
        return try await filled(manifest, phase: phase) {
            phase(.copying)
            for file in manifest.files {
                let destination = to.appending(path: file.path)
                let incoming = destination.deletingLastPathComponent().appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: incoming.deletingLastPathComponent(), withIntermediateDirectories: true)
                do {
                    try FileManager.default.copyItem(at: from.appending(path: file.path), to: incoming)
                    guard rename(incoming.path, destination.path) == 0 else {
                        throw ModelInstallError.renameFailed(from: incoming, to: destination, errno: errno)
                    }
                } catch {
                    // A hidden name is never recorded or evicted, so a partial copy left
                    // here would outlive every retry. [LAW:no-silent-failure] exception:
                    // the copy's own error is the one the caller needs; a failed removal
                    // of what may never have been created adds nothing to it.
                    try? FileManager.default.removeItem(at: incoming)
                    throw error
                }
            }
        }
    }
}
