import Foundation

/// The manifest key of a model and the ordered parts that prove it whole.
public protocol StoredModel: RawRepresentable<String>, Hashable, Sendable {
    associatedtype Part: StorePart
    var parts: [Part] { get }
    func accepts(_ manifest: Manifest, for part: Part) -> Bool
}

extension StoredModel {
    /// Dictation models discover their required files from the upstream listing.
    public func accepts(_ manifest: Manifest, for part: Part) -> Bool { true }
}

/// Weights use the store's original manifest location. Each companion has its own
/// directory named by its raw value. [LAW:one-source-of-truth]
public protocol StorePart: RawRepresentable<String>, Hashable, Sendable {
    static var weights: Self { get }
}

/// Verifies the manifests in a store written by ModelInstall. Each part's manifest
/// lists every file expected at its recorded size. A partial download therefore
/// cannot pass as a complete model. [LAW:one-source-of-truth]
public struct ModelStore<Model: StoredModel>: Sendable {
    /// The hub root. Manifest folder paths are relative to this directory.
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `~/Library/Application Support/low-talker/hub`. Application Support, not
    /// Documents where WhisperKit would put it: a 632 MB cache has no business in a
    /// folder iCloud Drive may be syncing.
    public static func applicationSupport() throws -> ModelStore {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return ModelStore(directory: support.appending(components: "low-talker", "hub"))
    }

    /// The folder in an app bundle's resources where the bundle carries a store holding
    /// its model, so a first launch has something to load with the network off.
    ///
    /// [LAW:one-source-of-truth] project.yml copies the store in under its
    /// `MODEL_STORE_RESOURCE` setting, which xcodegen cannot read from Swift;
    /// `CarriedModelStoreTests` holds that copy to this one.
    public static var carriedResourceName: String { "model-store" }

    /// The store `bundle` carries, if it carries one. Every bundle `make app` builds does;
    /// only a bundle built with
    /// `BUNDLED_MODEL_STORE=` (CI's, with no model to carry) does not.
    ///
    /// The app loads this store in place, read-only, and writes no model data outside
    /// its bundle: the carried store is already whole and sealed by the code signature, so
    /// nothing has to be copied out of it first. Inside the bundle rather than beside it on
    /// the disk image, because dragging the app to Applications takes the bundle and leaves
    /// whatever sat beside it behind.
    public static func carried(by bundle: Bundle) -> ModelStore? {
        bundle.url(forResource: carriedResourceName, withExtension: nil).map(ModelStore.init(directory:))
    }

    /// Where the model stands on disk. Only `.installed` yields the proof a load
    /// needs; the other two are why an install is called. Throws when the store itself
    /// cannot be examined, such as a file or folder this process may not read.
    ///
    /// [LAW:parse-dont-validate] The checkpoint. Everything past it takes an
    /// `InstalledModel` and never asks about files again.
    public func presence(of model: Model) throws -> Presence {
        // [LAW:one-source-of-truth] One rule for every engine: the model is whole when each
        // of its parts' manifests is, and each part's manifest says where that part is.
        let recordings = try manifests(for: model).map { part, url in
            (part, try recording(part, of: model, at: url))
        }
        let wholes = recordings.compactMap { part, recording in
            if case .whole(let manifest) = recording { (part, manifest) } else { nil }
        }
        if wholes.count == recordings.count {
            return .installed(InstalledModel(model: model, folders: Dictionary(uniqueKeysWithValues: wholes.map { ($0.0, directory.appending(path: $0.1.folder)) }), hub: directory))
        }
        if recordings.allSatisfy({ if case .unrecorded = $0.1 { true } else { false } }) {
            return .missing
        }
        return .damaged(recordings.compactMap { part, recording in
            switch recording {
            case .whole: nil
            case .unrecorded: .unrecorded(part)
            case .damaged(let damage): damage
            }
        })
    }

    /// The model, verified present, or the reason the store does not hold it. A store
    /// already whole is loaded where it sits, with no lock and no write, which is how the
    /// app loads its carried, code-signed store. A store that is not whole cannot be made
    /// whole here — nothing to download, nowhere to write — so it fails with the part-level
    /// reason rather than a permission error from a lock it could not take.
    /// [LAW:parse-dont-validate] [LAW:no-silent-failure]
    public func installedModel(_ model: Model) throws -> InstalledModel<Model> {
        switch try presence(of: model) {
        case .installed(let installed): return installed
        case .missing: throw ModelStoreError.storeLacksModel(store: directory, model: model, reason: "the model is not installed")
        case .damaged(let damages): throw ModelStoreError.storeLacksModel(store: directory, model: model, reason: damages.map { "\($0)" }.joined(separator: "; "))
        }
    }

    /// The models whose weights this store has recorded, by name, in order: what a bench can
    /// ask it for. Whether each is whole is `installedModel`'s to say as it loads. Throws for
    /// a folder that has never been a store, which has no record to list.
    public func recordedModels() throws -> [Model] {
        try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "installed").path)
            .filter { $0.hasSuffix(".json") }
            .compactMap { Model(rawValue: String($0.dropLast(".json".count))) }
            .sorted { $0.rawValue < $1.rawValue }
    }

    /// What one part's manifest says about its files.
    package enum Recording {
        case whole(Manifest)
        case unrecorded
        case damaged(Damage)
    }

    package func recording(_ part: Model.Part, of model: Model) throws -> Recording {
        try recording(part, of: model, at: manifestURL(for: model, part))
    }

    private func recording(_ part: Model.Part, of model: Model, at manifestURL: URL) throws -> Recording {
        let manifest: Manifest
        do {
            manifest = try Manifest(contentsOf: manifestURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .unrecorded
        } catch let error where error is DecodingError || error is ManifestError {
            return .damaged(.manifestUnreadable(manifest: manifestURL, part: part, reason: "\(error)"))
        }
        guard model.accepts(manifest, for: part) else {
            return .damaged(.unexpectedManifest(manifestURL, part))
        }
        let folder = directory.appending(path: manifest.folder)
        let faults = try manifest.faults(in: folder)
        return faults.isEmpty ? .whole(manifest) : .damaged(.files(folder: folder, faults: faults))
    }

    /// `installed/<model>.json` for the weights, where every store before the
    /// tokenizer had a manifest already wrote it, and `installed/<part>/<model>.json`
    /// beside it for every other part. Kept per model rather than per part's repo: a model
    /// knows its own manifests' names without reading its weights.
    private func manifests(for model: Model) throws -> [(Model.Part, URL)] {
        let name = model.rawValue
        let parts = model.parts
        guard name.isPathStep, parts.contains(.weights),
              Set(parts).count == parts.count, Set(parts.map(\.rawValue)).count == parts.count,
              parts.allSatisfy({ $0.rawValue.isPathStep }) else {
            throw ModelStoreError.invalidDescription(model: model, parts: parts)
        }
        let installed = directory.appending(path: "installed")
        return parts.map { part in
            let folder = part == .weights ? installed : installed.appending(component: part.rawValue)
            return (part, folder.appending(component: "\(name).json"))
        }
    }

    package func manifestURL(for model: Model, _ part: Model.Part) throws -> URL {
        guard let manifest = try manifests(for: model).first(where: { $0.0 == part }) else {
            throw ModelStoreError.invalidDescription(model: model, parts: [part])
        }
        return manifest.1
    }

    public enum Presence: Sendable {
        case installed(InstalledModel<Model>)
        /// Never installed here.
        case missing
        /// Some of it was installed once, but the model is no longer proven whole.
        /// Never empty.
        case damaged([Damage])
    }

    public enum Damage: Sendable, CustomStringConvertible {
        /// The manifest is on disk but does not parse, so nothing is known about the
        /// files.
        case manifestUnreadable(manifest: URL, part: Model.Part, reason: String)
        /// Files the manifest lists that are not there as recorded. Never empty.
        case files(folder: URL, faults: [Manifest.Fault])
        case unexpectedManifest(URL, Model.Part)
        /// This part has no manifest while the other has one: a store written before
        /// the tokenizer had a manifest of its own reads this way.
        case unrecorded(Model.Part)

        public var description: String {
            switch self {
            case .manifestUnreadable(let manifest, _, let reason): "manifest \(manifest.path) unreadable: \(reason)"
            case .unexpectedManifest(let url, let part): "\(url.path) does not describe the required \(part.rawValue) files"
            case .files(_, let faults): faults.map(\.description).joined(separator: "; ")
            case .unrecorded(let part): "the \(part) is not installed"
            }
        }
    }
}

public enum ModelStoreError<Model: StoredModel>: Error, Equatable, CustomStringConvertible {
    /// A store that does not hold the model whole, with no source to make it whole from:
    /// the app's read-only carried store, verified in place. [LAW:no-silent-failure]
    case storeLacksModel(store: URL, model: Model, reason: String)
    case invalidDescription(model: Model, parts: [Model.Part])

    public var description: String {
        switch self {
        case .invalidDescription(let model, let parts):
            "invalid store description for \(model.rawValue) with parts \(parts.map(\.rawValue))"
        case .storeLacksModel(let store, let model, let reason):
            "\(store.path) does not hold \(model) whole: \(reason)"
        }
    }
}

/// Proof that a model's files are all present in a store. Only `ModelStore` makes
/// one, so holding it means the check ran: here on a read, and in `ModelInstall` once
/// an install has written both parts and their manifests.
public struct InstalledModel<Model: StoredModel>: Sendable {
    public let model: Model
    /// Where each of the model's parts is, as its manifest records it.
    private let folders: [Model.Part: URL]
    /// The store root, where the tokenizer for this model lives or will be fetched.
    public let hub: URL

    /// [LAW:parse-dont-validate] One folder for every part of `model` and no other, so a part
    /// the model has is always somewhere.
    package init(model: Model, folders: [Model.Part: URL], hub: URL) {
        precondition(Set(folders.keys) == Set(model.parts), "\(model) is \(model.parts), not \(folders.keys.sorted { $0.rawValue < $1.rawValue })")
        self.model = model
        self.folders = folders
        self.hub = hub
    }

    /// The folder holding the `.mlmodelc` bundles and what ships beside them.
    public var folder: URL { folders[.weights]! }

    /// Where `part` is. A part the model does not have is a bug in the asking, and traps.
    public func folder(of part: Model.Part) -> URL {
        guard let folder = folders[part] else { preconditionFailure("\(model) has no \(part)") }
        return folder
    }
}
