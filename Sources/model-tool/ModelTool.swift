import ArgumentParser
import Foundation
import LowTalkerCore
import ModelInstall
import PocketVoice

/// The model store, for the build: which model is the default and which models a bundle
/// carries, which commits `main` names for them, whether a store holds them whole, and fetching
/// or packing them. `make app`,
/// scripts/sbom, scripts/sign-release and the release and model-cache workflows run it.
///
/// [LAW:one-way-deps] Built from this tree and run only by the build. It is in no product
/// and project.yml never copies it into a bundle, so nothing a person installs can reach
/// ModelInstall through it.
@main
struct ModelTool: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "model-tool",
        abstract: "Name, check, fetch and pack the models a bundle carries.",
        subcommands: [Status.self, Download.self, Pack.self, Carried.self, Revision.self, VoicePack.self]
    )

    struct VoicePack: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the shipped voice recordings and their attributions as JSON.")

        func run() throws {
            let rows = Voice.catalog.map { ["name": $0.name, "source": $0.source.rawValue, "url": $0.recording.absoluteString, "license": $0.source.license] }
            let pack: [String: Any] = ["name": PocketPack.english.rawValue, "revision": PocketPack.revision,
                "repository": PocketPack.repository, "store": PocketPack.sourceDirectory,
                "checkpoint": PocketPack.checkpoint, "encoder": PocketPack.upstreamEncoder, "voices": rows]
            let data = try JSONSerialization.data(withJSONObject: pack, options: [.sortedKeys, .withoutEscapingSlashes])
            print(String(decoding: data, as: UTF8.self))
        }
    }

    /// The models a bundle carries and their parts, one model a line, for scripts: `scripts/sbom` lists each
    /// as a component, read here rather than copied so the SBOM names what the app can load.
    /// [LAW:one-source-of-truth]
    struct Carried: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the models a bundle carries, one a line: its name, then the parts a store installs for it."
        )

        func run() {
            for model in BuildModel.carried { print(([model.rawValue] + model.parts).joined(separator: " ")) }
        }
    }

    /// The Hugging Face commits `main` names for the models now, for scripts: a release
    /// keys its cached store by them and fetches at them with `download --from`, so a
    /// moved upstream is a new entry rather than the old one kept until eviction.
    /// [LAW:one-source-of-truth]
    struct Revision: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the Hugging Face commits main names for the models now, as <model>@<revision> joined by +, which `download --from` takes."
        )

        @Option(help: "One model. Defaults to every model a bundle carries.")
        var model: BuildModel?

        func run() async throws {
            print(try await BuildModel.revisions(of: model.map { [$0] } ?? BuildModel.carried))
        }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Report whether each model is installed. Exits 1 when one is not, so scripts can test."
        )

        @OptionGroup var options: ModelOptions

        func run() throws {
            let store = try options.store()
            print("store: \(store.directory.path)")
            // Every model is reported before the exit, so one run names everything missing.
            var whole = true
            for model in options.models {
                let status = try model.status(in: store)
                print(status.message)
                whole = whole && status.whole
            }
            if !whole { throw ExitCode(1) }
        }
    }

    struct Download: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install each model into the store, or finish an install that stopped."
        )

        @OptionGroup var options: ModelOptions

        @Option(name: .customLong("from"), help: "Where to take a model the store lacks: huggingface.co at the revisions `revision` printed, an http(s) base URL serving <model>.zip, as `pack` writes them, or a directory holding another model store. Defaults to huggingface.co at the revisions `main` names.")
        var source: ModelSource = .huggingFace(nil)

        func run() async throws {
            let reporter = PhaseReporter()
            let store = try options.store()
            for model in options.models {
                let installed = try await model.install(in: store, from: source, phase: reporter.report)
                print("installed: \(installed.path)")
            }
        }
    }

    /// The archive a published base serves, made from a model this store holds, so a
    /// Mac that cannot reach huggingface.co can install it with `download --from`.
    struct Pack: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Write <model>.zip for each model, a store holding that installed model alone, for a published base to serve."
        )

        @OptionGroup var options: ModelOptions

        @Option(name: .customLong("to"), help: "The directory to write <model>.zip into.", transform: URL.init(fileURLWithPath:))
        var directory: URL

        func run() async throws {
            let reporter = PhaseReporter()
            let store = try options.store()
            for model in options.models {
                let archive = try await model.pack(from: store, into: directory, phase: reporter.report)
                print("packed: \(archive.path)")
            }
        }
    }
}
