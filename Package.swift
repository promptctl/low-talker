// swift-tools-version: 6.2
import PackageDescription

// IMK rule 3 (CLAUDE.md), which also says why Insertion and Identity keep the default.
let inputMethodIsolation: [SwiftSetting] = [.defaultIsolation(MainActor.self)]

let package = Package(
    name: "low-talker",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "PocketSpeech", targets: ["PocketSpeech"]),
        .library(name: "SpeechProvider", targets: ["SpeechProvider"]),
        .library(name: "PocketSynthesis", targets: ["PocketSynthesis"]),
        .library(name: "SpeechSynthesis", targets: ["SpeechSynthesis"]),
        .library(name: "PocketVoice", targets: ["PocketVoice"]),
        .library(name: "ModelStorage", targets: ["ModelStorage"]),
        .library(name: "LowTalkerCore", targets: ["LowTalkerCore"]),
        .library(name: "Grants", targets: ["Grants"]),
        .library(name: "Identity", targets: ["Identity"]),
        .library(name: "GrammaticalNumber", targets: ["GrammaticalNumber"]),
        .library(name: "Onboarding", targets: ["Onboarding"]),
        .library(name: "MenuBarPresence", targets: ["MenuBarPresence"]),
        .library(name: "StatusMenu", targets: ["StatusMenu"]),
        .library(name: "LowTalkerApp", targets: ["LowTalkerApp"]),
        .library(name: "Signals", targets: ["Signals"]),
        .library(name: "Dictation", targets: ["Dictation"]),
        .library(name: "InputMethod", targets: ["InputMethod"]),
        .library(name: "Insertion", targets: ["Insertion"]),
        .library(name: "InputSource", targets: ["InputSource"]),
        .library(name: "Serve", targets: ["Serve"]),
        .library(name: "Bench", targets: ["Bench"]),
        .executable(name: "lowtalker-inputmethod", targets: ["lowtalker-inputmethod"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        // WhisperKit ships inside the Argmax OSS SDK since 1.0; the WhisperKit product
        // is the only one linked.
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", from: "1.1.0"),
        .package(url: "https://github.com/LebJe/TOMLKit.git", from: "0.6.0"),
    ],
    targets: [
        .target(name: "ModelStorage"),
        .target(name: "PocketSpeech", dependencies: ["Identity", "SpeechProvider", "PocketSynthesis", "SpeechSynthesis", "ModelStorage", "PocketVoice"]),
        .testTarget(name: "PocketSpeechTests", dependencies: ["PocketSpeech", "PocketSynthesis", "SpeechProvider", "SpeechSynthesis", "TestProbes"]),
        .target(name: "SpeechRender"),
        .systemLibrary(name: "CExpat"),
        .target(name: "SpeechProvider", dependencies: ["CExpat", "SpeechRender", "SpeechSynthesis", "Identity"]),
        .testTarget(name: "SpeechProviderTests", dependencies: ["SpeechProvider", "SpeechSynthesisFakes", "SpeechRender", "TestProbes"]),
        .target(name: "SpeechSynthesis"),
        .target(name: "SpeechSynthesisFakes", dependencies: ["SpeechSynthesis"]),
        .target(name: "PocketSynthesis", dependencies: ["PocketVoice", "ModelStorage", "SpeechSynthesis"]),
        .testTarget(name: "PocketSynthesisTests", dependencies: ["PocketSynthesis", "SpeechSynthesis", "SpeechSynthesisFakes"], resources: [.copy("Fixtures")]),
        .target(name: "PocketVoice", dependencies: ["ModelStorage"]),
        .testTarget(name: "ModelStorageTests", dependencies: ["ModelStorage"]),
        // [LAW:one-way-deps] Core knows nothing of the app; the app links it.
        // The names macOS keys LowTalker by. It depends on nothing, so the input method process and the app's
        // upper layers can both read it without either depending on the other.
        // [LAW:one-way-deps]
        .target(name: "Identity"),
        .testTarget(name: "IdentityTests", dependencies: ["Identity", "Insertion"]),
        // A count told with its noun in the number the count takes. It depends on nothing, so
        // every library that tells a person a count, the input method's included, tells it
        // through this one rule. [LAW:one-way-deps]
        .target(name: "GrammaticalNumber"),
        // The clock the machine has been up on, which key events and microphone buffers are
        // stamped on, and which a decision reads time from through `HostClock`. It depends on
        // nothing, so the core and the input source's watch read one clock. [LAW:one-way-deps]
        .target(name: "Uptime"),
        .testTarget(name: "GrammaticalNumberTests", dependencies: ["GrammaticalNumber"]),
        // The Text Input Sources framework as this program uses it: where the
        // input source stands on this Mac, the steps that put it there, and the input method's
        // process kept running through LaunchServices. It links only
        // Identity, the Text Input Sources lock beneath it, and Insertion for the build the
        // input method says, so the app reaches it without the input method process linking
        // anything of the app's. [LAW:one-way-deps]
        .target(name: "InputSource", dependencies: ["Identity", "TextInputSources", "Insertion", "Uptime"]),
        // The one fake of the input method's installation and the contract it is held to, beside
        // the port. In no product. [LAW:one-source-of-truth]
        .target(name: "InputSourceFakes", dependencies: ["InputSource"]),
        .testTarget(name: "InputSourceTests", dependencies: ["InputSource", "InputSourceFakes", "Identity", "Insertion", "TestProbes", "Uptime"]),
        // What macOS has let this process do - listen - read without ever prompting, and asked
        // for only when called. Beneath the core and the setup list alike, so both read one
        // reading. [LAW:one-way-deps]
        .target(name: "Grants"),
        // The one fake of microphone authorization and the contract it is held to, beside the
        // port. It links only Grants, so a suite that stands in the authority links no engine.
        // In no product. [LAW:one-source-of-truth]
        .target(name: "GrantsFakes", dependencies: ["Grants"]),
        .testTarget(name: "GrantsTests", dependencies: ["Grants", "GrantsFakes"]),
        .target(
            name: "LowTalkerCore",
            dependencies: [
                "ModelStorage",
                "Identity",
                "Grants",
                "GrammaticalNumber",
                "Uptime",
                // The app's end of the hotkey port, which the input method tells each cursor
                // arrival to.
                "Insertion",
                "CoreAudioCalls",
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                .product(name: "TOMLKit", package: "TOMLKit"),
            ]
        ),
        // OpenAI's speech-to-text API over any Transcriber, for callers other than
        // dictation (epic low-serve-axq). Above the core, so the core never links Network
        // and the offline build's app need not link this at all. [LAW:one-way-deps]
        .target(name: "Serve", dependencies: ["LowTalkerCore", "Identity"]),
        .testTarget(name: "ServeTests", dependencies: ["Serve", "LowTalkerCore", "LowTalkerCoreFakes", "Identity", "TestProbes"], resources: [.copy("Fixtures")]),
        // Answering a signal rather than obeying it, for every process here that has an
        // ending of its own to unwind through. It links nothing, so any process here can
        // watch through it. [LAW:one-source-of-truth]
        .target(name: "Signals"),
        // What more than one suite builds: the gate and the flag a suite plants in
        // concurrent work to see where it has got to, and the scratch store the core's read
        // side and the installer's write side are both exercised on. A plain target because
        // test targets cannot import one another's sources, and in no product because
        // nothing ships it. Its fixtures are the stub Parakeet models the core's adapter tests
        // and the bench's tests both load. [LAW:one-source-of-truth]
        .target(name: "TestProbes", dependencies: ["Identity", "LowTalkerCore", "Uptime"], resources: [.copy("Fixtures")]),
        // The one fake of the engine port and the contract it is held to, beside the port, so
        // every caller's tests hear on the engine the contract checks. In no product.
        // [LAW:one-source-of-truth]
        .target(name: "LowTalkerCoreFakes", dependencies: ["LowTalkerCore", "TestProbes", "Uptime"]),
        // Everything that must hold before low-talker can hear and type, as a list a reader
        // can act on: what was read off this Mac, and the step for whatever is missing. It
        // links the identity and the grants, and not the core or the input source, whose
        // readings the app hands in - so the menu and the guided setup show the same words off
        // one list.
        // [LAW:one-source-of-truth] [LAW:one-way-deps]
        .target(name: "Onboarding", dependencies: ["Identity", "Grants"]),
        // The steps are what a person acts on, so they are asserted as values rather
        // than scraped off a terminal.
        .testTarget(name: "OnboardingTests", dependencies: ["Onboarding", "Identity", "Grants", "GrantsFakes"]),
        // Whether the app's icon is in the menu bar as its own: which process macOS holds
        // responsible for it, which decides whose row in the menu bar's allow list it is filed
        // under, and whether the icon came on screen. Out of the app target so `make test` runs it.
        // [LAW:decomposition]
        .target(name: "MenuBarPresence", dependencies: ["Identity"]),
        .testTarget(name: "MenuBarPresenceTests", dependencies: ["MenuBarPresence"]),
        // The rows of the status item's menu that do more than AppKit's own items: an error a
        // click copies. Out of the app target so `make test` runs it. [LAW:decomposition]
        .target(name: "StatusMenu"),
        .testTarget(name: "StatusMenuTests", dependencies: ["StatusMenu"]),
        // What a reading of the requirements does to the loop: a come-up, a rebuild, a reading
        // owed to one under way, and nothing new once a quit is asked for. Every effect is the
        // app's, taken as a closure. Out of the app target so `make test` runs it. [LAW:decomposition]
        .target(name: "LoopLifecycle"),
        .testTarget(name: "LoopLifecycleTests", dependencies: ["LoopLifecycle", "TestProbes"]),
        // The app assembled from its ports: the one composition root, which the app target hands
        // the real adapters and a test the one fake of each, so every decision the app makes runs
        // under `swift test`. The app delegate keeps only what AppKit hands it. [LAW:decomposition]
        .target(name: "LowTalkerApp", dependencies: ["Bench", "Dictation", "GrammaticalNumber", "Grants", "Identity", "InputSource", "Insertion", "LoopLifecycle", "LowTalkerCore", "Onboarding", "Serve", "Uptime"]),
        .testTarget(name: "LowTalkerAppTests", dependencies: ["LowTalkerApp", "Dictation", "DictationFakes", "Grants", "GrantsFakes", "Identity", "InputSource", "InputSourceFakes", "Insertion", "InsertionFakes", "LoopLifecycle", "LowTalkerCore", "LowTalkerCoreFakes", "Onboarding", "Serve", "TestProbes", "Uptime"]),
        .testTarget(name: "SignalsTests", dependencies: ["Signals", "LowTalkerCore", "TestProbes"]),
        // The loop from a press to inserted text, with every collaborator taken as a value.
        // Its own target rather than app code so the loop runs under `swift test`; the
        // app links it and hands over the real microphone, engine and inserter - the input
        // method in the app, a fake in a test. [LAW:decomposition] [LAW:composability]
        .target(name: "Dictation", dependencies: ["LowTalkerCore", "Insertion", "GrammaticalNumber", "Uptime"]),
        // The one fake of each store the loop keeps words and speech in, and the contracts they and
        // the files are held to, beside the ports. In no product. [LAW:one-source-of-truth]
        .target(name: "DictationFakes", dependencies: ["Dictation", "LowTalkerCore"]),
        .testTarget(name: "DictationTests", dependencies: ["Dictation", "DictationFakes", "LowTalkerCore", "LowTalkerCoreFakes", "Grants", "GrantsFakes", "Insertion", "InsertionFakes", "TestProbes", "Uptime"]),
        // What the input method process answers with, kept out of the process itself so the
        // suite compiles and exercises it: an Xcode-only target would be invisible to
        // `make test` the way App/LowTalker's sources are.
        .target(name: "InputMethod", dependencies: ["Insertion", "Identity", "GrammaticalNumber"], swiftSettings: inputMethodIsolation),
        // The one fake of the input method's text client port, answering as the measured
        // clients do, and the port's contract it is held to. Beside the port and depending only
        // on it; in no product, and never copied into a bundle. [LAW:one-source-of-truth]
        .target(name: "InputMethodFakes", dependencies: ["InputMethod"], swiftSettings: inputMethodIsolation),
        .testTarget(name: "InputMethodTests", dependencies: ["InputMethod", "InputMethodFakes", "Insertion", "InsertionFakes", "Identity", "TestProbes"]),
        // The two calls that cross between the app and the input method - words one way, the
        // modifier keys the other - and both ends of each port. It links Identity for the
        // ports' names and the Darwin calls beneath them, and nothing else - in particular no
        // InputMethodKit, because the app is one of its two callers and the app has no
        // business linking the text input system.
        // [LAW:one-way-deps]
        .target(name: "Insertion", dependencies: ["Identity", "DarwinCalls", "GrammaticalNumber"]),
        // The one fake of each port on the wire between the app and the input method, beside the
        // ports, so every test that stands in an end uses the fake the contracts check.
        .target(name: "InsertionFakes", dependencies: ["Insertion", "TestProbes"]),
        // The bootstrap calls the SDK keeps from Swift, the Mach macros Swift cannot import
        // and the kernel's code signing call, each passed through by a line of C and nothing
        // more.
        .target(name: "DarwinCalls"),
        // CoreAudio's listener block calls, passed through by a line of C each so the block
        // a listener is removed with is the block it was added with. Its own target rather
        // than DarwinCalls', which the input method links and which should not bring
        // CoreAudio with it.
        .target(name: "CoreAudioCalls"),
        // The one lock every call into Text Input Sources takes, since the API aborts the
        // process when two threads meet inside it.
        .target(name: "TextInputSources"),
        // A sender that is not the test process, so the insert port's refusal is held by a
        // request that really crossed from another process. In no product: nothing ships it.
        .executableTarget(name: "insertion-probe", dependencies: ["Insertion", "Identity"], path: "Tests/InsertionProbe"),
        .testTarget(name: "InsertionTests", dependencies: ["Insertion", "Identity", "DarwinCalls", "insertion-probe", "InsertionFakes", "TestProbes"]),
        // The process macOS launches out of the input method bundle. It holds the effects -
        // reading the bundle, opening the port, running the loop - and nothing else.
        .executableTarget(name: "lowtalker-inputmethod", dependencies: ["InputMethod", "Insertion", "Identity"], swiftSettings: inputMethodIsolation),
        // The bench: its options, flags, table, the folders a person picked for it, and the
        // one run at a time the app's window and `LowTalker --bench` start. Beneath the app;
        // the engine it loads is the core's, read in place, never installed.
        .target(name: "Bench", dependencies: ["LowTalkerCore", "GrammaticalNumber", "Uptime", .product(name: "ArgumentParser", package: "swift-argument-parser")]),
        .testTarget(name: "BenchTests", dependencies: ["Bench", "LowTalkerCore", "LowTalkerCoreFakes", "TestProbes"]),
        // The write side of the model store: fetching from huggingface.co or a published
        // base, copying from another store, packing one to publish. Beneath `model-tool`
        // alone.
        // The app links the core and loads the store its bundle carries, read-only, so the
        // graph and not the call sites is what says the app cannot download;
        // `AppLinksNoInstallerTests` reads this graph for that. [LAW:one-way-deps]
        .target(name: "ModelInstall", dependencies: ["PocketVoice", "ModelStorage", "LowTalkerCore", "GrammaticalNumber", .product(name: "WhisperKit", package: "argmax-oss-swift")]),
        // What the build runs to name, check, fetch and pack the model a bundle carries. Like
        // insertion-probe it is in no product, and project.yml never copies it into a bundle,
        // so nothing a person installs runs it. [LAW:one-way-deps]
        .executableTarget(name: "model-tool", dependencies: ["PocketVoice","ModelInstall", "LowTalkerCore", .product(name: "ArgumentParser", package: "swift-argument-parser")]),
        .testTarget(name: "ModelToolTests", dependencies: ["model-tool", "ModelInstall", "LowTalkerCore"]),
        .testTarget(
            name: "ModelInstallTests",
            dependencies: [
                "PocketVoice",
                "ModelInstall",
                "LowTalkerCore",
                "TestProbes",
                // The tokenizer-choice test holds the installer's mirror of WhisperKit's
                // internal decision to WhisperKit's own functions.
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
            ],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "LowTalkerCoreTests",
            dependencies: [
                "LowTalkerCore",
                "LowTalkerCoreFakes",
                "Grants",
                "GrantsFakes",
                "Insertion",
                "InsertionFakes",
                "TestProbes",
                "Uptime",
                // The tests build WhisperKit's result types by hand to exercise the
                // mapping without model weights.
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
            ],
            resources: [.copy("Fixtures")]
        ),
        // The speech gate replayed over the bench, for `make gate-replay`; `make test` builds it
        // and skips it. Its own target so nothing in the core's suite or Sources knows of it.
        .testTarget(name: "PocketReplayTests", dependencies: ["PocketSpeech", "PocketSynthesis", "SpeechSynthesis", "SpeechProvider", "TestProbes", "PocketVoice", "ModelStorage", "LowTalkerCore"]),
        .testTarget(name: "GateReplayTests", dependencies: ["LowTalkerCore"]),
    ]
)
