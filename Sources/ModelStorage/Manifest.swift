import Foundation

/// The files one part of a model is, with their sizes: what "whole" means for that
/// part, written once and checked on every launch. An install from huggingface.co
/// takes the sizes the hub lists for the revision, never the ones on disk, so a file
/// the download did not write whole cannot be certified.
///
/// Never empty, and every path is relative and stays under whatever root it is
/// appended to: every way of making one passes through `init(folder:files:)`, which
/// refuses any other shape, so a `Manifest` in hand cannot reach outside a store or
/// certify nothing.
public struct Manifest: Codable, Equatable, Sendable {
    /// The model folder, relative to the store root.
    public let folder: String
    public let files: [File]

    public struct File: Codable, Equatable, Sendable {
        public let path: String
        public let size: Int64

        public init(path: String, size: Int64) {
            self.path = path
            self.size = size
        }
    }

    /// [LAW:parse-dont-validate] The checkpoint every manifest passes through, decoded,
    /// recorded, or listed by a hub.
    public init(folder: String, files: [File]) throws {
        for path in [folder] + files.map(\.path) where !path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy(\.isPathStep) {
            throw ManifestError.pathEscapes(path)
        }
        guard !files.isEmpty else { throw ManifestError.noFiles(folder: folder) }
        self.folder = folder
        self.files = files.sorted { $0.path < $1.path }
    }

    /// `folder`'s path relative to `root`, which must hold it.
    public static func folder(_ folder: URL, relativeTo root: URL) throws -> String {
        let rootPath = root.standardizedFileURL.path
        let folderPath = folder.standardizedFileURL.path
        guard folderPath.hasPrefix(rootPath + "/") else {
            throw ManifestError.folderOutsideRoot(folder: folder, root: root)
        }
        return String(folderPath.dropFirst(rootPath.count + 1))
    }

    /// Records every regular file under `folder`, in path order so two recordings of
    /// the same folder are equal. Hidden files are not the model: the hub client keeps
    /// its sidecars in a `.cache` folder inside a tokenizer repo, and a copy lands under
    /// a hidden name before it is renamed into place.
    ///
    /// [LAW:no-silent-failure] The walk stops at its first error, and that error is
    /// the result: a manifest of the files seen before a folder refused to list
    /// would certify the model without them.
    public init(recording folder: URL, relativeTo root: URL) throws {
        let relative = try Manifest.folder(folder, relativeTo: root)
        let folderPath = folder.standardizedFileURL.path

        var failure: ManifestError?
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: .skipsHiddenFiles) { url, error in
            failure = .unreadableFolder(url, reason: "\(error)")
            return false
        }
        guard let enumerator else {
            throw ManifestError.unreadableFolder(folder, reason: "no enumerator")
        }
        var files: [File] = []
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize else { continue }
            let path = url.standardizedFileURL.path
            files.append(File(path: String(path.dropFirst(folderPath.count + 1)), size: Int64(size)))
        }
        if let failure { throw failure }
        try self.init(folder: relative, files: files)
    }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(folder: keys.decode(String.self, forKey: .folder), files: keys.decode([File].self, forKey: .files))
    }

    private enum CodingKeys: CodingKey {
        case folder, files
    }

    public init(contentsOf url: URL) throws {
        self = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
    }

    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// The listed files that are not in `folder` as files of their recorded size;
    /// empty means whole. Extra files are not damage: the hub may add sidecars, and
    /// they carry no model weight. Only a file that does not exist is a fault; any
    /// other trouble reading it is thrown, since it is not something a download repairs.
    public func faults(in folder: URL) throws -> [Fault] {
        try files.compactMap { file in
            let values: URLResourceValues
            do {
                values = try folder.appending(path: file.path).resourceValues(forKeys: [.fileSizeKey])
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return Fault(path: file.path, kind: .missing)
            }
            guard let size = values.fileSize.map(Int64.init) else {
                return Fault(path: file.path, kind: .notAFile)
            }
            return size == file.size ? nil : Fault(path: file.path, kind: .wrongSize(expected: file.size, actual: size))
        }
    }

    /// One listed file that is not what the manifest recorded.
    public struct Fault: Equatable, Sendable, CustomStringConvertible {
        public let path: String
        public let kind: Kind

        public enum Kind: Equatable, Sendable {
            case missing
            case wrongSize(expected: Int64, actual: Int64)
            /// Something with no size, such as a folder, stands where the file was.
            case notAFile
        }

        public init(path: String, kind: Kind) {
            self.path = path
            self.kind = kind
        }

        public var description: String {
            switch kind {
            case .missing: "\(path) is missing"
            case .wrongSize(let expected, let actual): "\(path) is \(actual) bytes, expected \(expected)"
            case .notAFile: "\(path) is not a file"
            }
        }
    }
}

public enum ManifestError: Error, Equatable, CustomStringConvertible {
    case folderOutsideRoot(folder: URL, root: URL)
    /// The walk over the model folder did not finish; `URL` is where it stopped.
    case unreadableFolder(URL, reason: String)
    /// A recorded path that is absolute, or has an empty, `.`, or `..` step.
    case pathEscapes(String)
    case noFiles(folder: String)

    public var description: String {
        switch self {
        case .folderOutsideRoot(let folder, let root):
            "model folder \(folder.path) is not inside the store \(root.path)"
        case .unreadableFolder(let url, let reason):
            "cannot list \(url.path): \(reason)"
        case .pathEscapes(let path):
            "manifest path \(path) would leave the store"
        case .noFiles(let folder):
            "manifest for \(folder) lists no files"
        }
    }
}

extension StringProtocol {
    /// One step down a relative path: it names an entry, rather than standing still
    /// (`.`), climbing out (`..`), being nothing at all, or spanning several steps.
    package var isPathStep: Bool {
        !isEmpty && self != "." && self != ".." && !contains("/")
    }
}
