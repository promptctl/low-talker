<img align="right" src="docs/images/low-talker.svg" alt="A man in a ruffled shirt pressing a hand to his forehead, level bars pulsing beside him, and the name LOW TALKER" width="300">

# LowTalker

Hold a key, speak, release, and your words appear at the cursor. LowTalker also offers 15 English voices for reading text aloud. Dictation and text to speech run on your Mac using models inside the app.

LowTalker is in alpha. The latest build is on the [releases page](https://github.com/promptctl/low-talker/releases).

## Using it

LowTalker lives in the menu bar and has no window to keep open. The default chord is Right Option.

- **Hold** the chord while you speak and release it to finish. Words are typed as the model confirms them, so most of the text is already in place when you let go.
- **Tap** the chord (a press under a quarter of a second) to start listening, and tap again to stop.
- **Modes** pair a chord with a vocabulary of your own words and names. LowTalker gives the model that vocabulary before you speak.

The text goes in wherever the cursor is, in any app that accepts typing: TextEdit, Safari, Chrome, iTerm2 and VS Code have all been checked. It is not inserted into password fields or other fields that macOS protects with Secure Event Input.

Where the app lets an input method read the field, the words are fitted to the text around them, so a dictation reads as if you had typed it there. It gets a space where its neighbours need one, and none just inside brackets or quotes, beside a slash, or in Chinese or Japanese text. It starts with a capital where it starts a sentence. Its closing period is dropped where the text after it carries on the sentence. Fitting changes nothing else: a question mark or exclamation mark stays, and fitting lowercases nothing. While you speak, the Whisper model is also handed the last dozen or so words before the cursor, so it tends to carry on that sentence: a dictation that continues one usually starts in lowercase, and takes the field's spelling and the names already in it. Selected text is replaced by the dictation, and the menu says how many characters were replaced. An app that takes the words but does not let the field be read gets them exactly as the model heard them.

While a dictation is open, the words the model has heard but not yet typed show underlined at the cursor, after the words already in place. Each new reading replaces them, and when you let go the final transcript goes in over them, with nothing left underlined. Mail's message body, iTerm2 and a web page's single-line box show nothing underlined, and still take every word. If the app ends the underlined words itself, for instance when you click elsewhere, they stay as typed text, the dictation stops and the menu says why, and the words heard after them are held for you to insert or dismiss.

When a dictation, the model, the hotkey, the microphone, the server or a config save fails, the menu says why on a line marked with a warning sign. Click that line to copy its full text.

## Read text aloud

Both macOS installers built from this branch include Pocket TTS. Releases through `v0.1.0-alpha.12` only offer dictation and transcription.

1. Open **Voices…** from the LowTalker menu. **Preview** plays a sample even for a hidden voice. The first preview can take a few seconds while the model loads. Choose **Stop** to cancel preparation or playback.
2. Charles appears in the system voice list by default. Turn on **Show in system voices** for any other voices you want. The switch above the list hides all LowTalker voices and remembers your individual choices. Hiding a voice also blocks new requests from apps that saved it.
3. Open **System Settings → Accessibility → Read & Speak** (**Spoken Content** on macOS 15). Choose a LowTalker voice and turn on **Speak selection**. Select some text and press **Option–Esc** with the default shortcut.

**Record a voice…** captures up to ten seconds of reading. **Import Voice…** accepts Pocket TTS English snapshots compatible with the October 2026 model (`.safetensors`). These voices start hidden. Use the menu beside a voice to record a new take or delete a voice. A new take keeps your visibility setting.

LowTalker stores recordings, encoded copies and imports on this Mac. **Delete voice** removes LowTalker's copy and leaves an original import file alone. Ordinary Homebrew uninstall keeps your data. To also move LowTalker's settings and custom voices to the Trash, use `brew uninstall --cask --zap low-talker`.

### Diagnose a pause on macOS

Open **Voices… → Log speech text…** and choose **Start logging**. Reproduce the pause, then choose **Stop logging speech text**. Capture stops automatically after ten minutes. While active, this puts speech requests from **any app** using a LowTalker voice into the Mac’s system log. Requests can include private text, markup and links. Choose a non-sensitive example and review the text before sharing it. Stopping leaves existing entries in the log.

Run this in Terminal to compare the original speech markup from macOS (`input`) with the phrases sent to the model (`model`). Each request gets its own ID. Model phrases are numbered by `chunk`. Long entries split into numbered pieces starting at zero, with `last=true` on the final piece.

```sh
/usr/bin/log show --last 10m --info --style compact --predicate 'subsystem == "ai.promptctl.low-talker" AND category == "system-speech" AND eventMessage BEGINSWITH "speech_text "'
```

## Install

You need a Mac with Apple silicon and macOS 15 or later.

1. Install it with Homebrew, `brew install --cask promptctl/tap/low-talker`, or download `LowTalker-offline.pkg` from the [latest release](https://github.com/promptctl/low-talker/releases) and open it. The package is Developer ID signed and notarized.
2. Open LowTalker. It walks you through the two things it needs: permission to use the microphone, and switching on its input method.
3. Wait for the first launch to finish preparing the model. The menu bar icon is an hourglass until then. macOS compiles the model for your Neural Engine once, which took 1.5 to 4.5 minutes in our measurements, and launches after that take a few seconds, until an app update or a macOS update makes it compile again.

The release also offers `LowTalker-network.pkg`. It can accept connections for the transcription server below. Speech synthesis stays local in both packages. Install only one because they replace each other.

## Private by construction

- **Local.** The Whisper model ships inside the app bundle. LowTalker downloads nothing.
- **Sandboxed.** The offline build carries no network entitlement, so macOS refuses any connection it tries to make. That is a property of the build, not a promise: no package is made of an app or input method whose signature lets it connect out (`scripts/variant`).
- **No special access.** Words reach the cursor through LowTalker's own macOS input method, the way a Japanese or Chinese input method commits text. It needs no Accessibility or Input Monitoring grant and no administrator approval, so it works on a managed work Mac. It never posts keystrokes and never touches the clipboard.

## Speed

On an M2 Max with the default model, the transcript lands 0.3 to 0.6 seconds after release when you stop speaking before you let go of the key, and 0.6 to 0.9 seconds when speech runs right up to the release. The [engineering notes](docs/engineering.md#the-latency-harness) hold the full table, the models compared, and what the bench measures. The target is under 300 ms for a short utterance. Whisper's encoder puts a floor of about 0.4 seconds under any pass, so reaching it takes a different engine; Parakeet is the second one, and the bake-off between the two is still to run.

<br clear="right">

## Configuration

One TOML file, read at launch and again on every save, so edits apply without a relaunch. It lives at `~/Library/Containers/ai.promptctl.low-talker/Data/.config/low-talker/config.toml`. With no file, LowTalker dictates on Right Option with the default model.

```toml
model = "large-v3-v20240930_turbo_632MB"

[[modes]]
name = "dictation"
chord = { modifiers = ["rightOption"] }

[[modes]]
name = "notes"
chord = { modifiers = ["leftCommand", "leftShift"] }
vocabulary = ["Kubernetes", "Anthropic"]
```

The `model` is one the app carries: Whisper's `large-v3-v20240930_turbo_632MB`, the default, or NVIDIA's `parakeet-tdt-0.6b-v3`. Parakeet hears a mode's vocabulary through a word spotter beside it, which spells terms in English letters and `! ' , . ?` only, so a term with any other character is refused under it. A chord is one or more modifier keys, including Fn (`"function"`). A file LowTalker cannot read is never silently replaced by the defaults: the menu names the problem, and a bad save leaves the app on the last config that worked. The [engineering notes](docs/engineering.md#the-config-file) cover the rest: the microphone's resting state and the options for the server.

## Transcription server

The network build can share the model it already holds. Turn on **Serve Transcription** in the menu and it answers OpenAI's `POST /v1/audio/transcriptions` and its Realtime transcription socket on port 8610, on loopback unless you configure an interface and a token. Any client that speaks the OpenAI speech-to-text API, such as a Pipecat pipeline, can point at it. It is off until you switch it on.

## Building from source

You need Xcode 16 or later, plus `xcodegen` and `jq` from Homebrew.

```sh
make app                # builds LowTalker.app and its input method
make test               # the test suite and the license gates
make install            # builds the installer package and installs it
```

Signing, notarization, the release process and the installer are documented in the [engineering notes](docs/engineering.md). [PROJECT.md](PROJECT.md) explains the design decisions behind the app.
