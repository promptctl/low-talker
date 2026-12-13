# low-talker

Local push-to-talk dictation for macOS.

## The atom

Hold a key, speak, release, and the words appear where the cursor is. That is the entire product for milestone 1, and it stays the thing every later feature is judged against. If a feature makes that loop slower or less trustworthy, the feature is wrong, not the loop.

Everything runs on the machine. Audio never leaves it. The app lives in the menu bar and has no window you need to look at.

## Modes

The chord you hold picks the mode. Each mode seeds the model with its own vocabulary, your own words and names, so the recognizer is told what to expect before you speak. The biasing is measured: told three names, the default model spells all three where it got all three wrong unaided, at about a tenth of a second more per pass, with the other fixtures unchanged (docs/engineering.md, "The latency harness").

## System voices

Low Talker supplies offline Pocket TTS voices to system speech clients. Open **Voices…** from its menu to preview the installed voices and choose which appear in the OS voice list. Charles is the only voice shown on first launch. Turn off **Show LowTalker voices in the system voice list** to hide them all. Turning it on restores your individual choices. Open Read & Speak from this window to choose the system voice and enable Speak selection (Option-Esc by default). macOS 15 calls this pane Spoken Content.

**Import Voice…** adds compatible Pocket TTS English voice files (`.safetensors`) from your device. You can select several at once. The app matches their listening volume and keeps them available across updates. Enable each one in Voices when you want it to appear in the system list.

**Record a voice…** shows a short passage, counts down three seconds, and records up to ten seconds of reading. You can finish early, hear a preview, replace the take or delete the voice. A new recording starts hidden from the system list. Recording again keeps its switch setting. Audio and the encoded voice stay on the device. If cleanup fails during replacement or deletion, the original recording remains available for another attempt.

The provider checks both switches on each new request, including requests from a client with a saved voice identifier. In-app previews can still play hidden voices. A failed model load ends the affected requests. The next request retries in the same Audio Unit.

The iOS host embeds the same provider and offers the same voice switches. The simulator and unsigned device build targets are `ios-simulator` and `ios-device`. A device distribution goes through TestFlight and then the App Store with both bundle IDs provisioned for the voice App Group.

## The pipeline

Every invocation flows through one type: a **Transcript** is what the engine produced, with word timings and confidence attached. It is never a bare string.

What becomes of a transcript is one thing: its text is inserted at the cursor of the app in front.

Configuration is one TOML file, `.config/low-talker/config.toml` in the app's sandbox container: chords to modes, and each mode's vocabulary.

## Decisions already made

**Native Swift, not a web shell.** Latency and the text input system both need direct access to the OS, and Electron or Tauri would put a bridge in the hottest path.

**The engine sits behind a `Transcriber` protocol, and WhisperKit goes in first.** It runs Whisper on the Neural Engine, streams, and is Swift. NVIDIA Parakeet goes in second, decoded by our own TDT decoder over FluidInference's Core ML conversion, and it is expected to win for English push-to-talk on both latency and accuracy. The protocol boundary exists so that switching is a config change.

**The words reach the cursor through the app's own input method, and nothing else.** The input method is this app's own macOS input source, kept selected; it commits the words at the cursor through the text input system, the way a Japanese or Chinese input method commits a candidate — the client that terminals, browsers, Electron apps and native text views all implement — so nothing is posted as a key, the pasteboard is never touched, and no administrator is asked. That is what a managed work Mac can run, where macOS asks for an administrator to grant Accessibility or Input Monitoring. A virtual keyboard driven through a driver extension and a root helper was the first delivery and then an alternative, and was removed on 2026-09-27 along with the event-tap and registered-hot-key hearings, leaving the input method the only path. Two other grant-free routes were weighed and ranked below the input method, and neither is planned: a pasteboard promise the user resolves with their own ⌘V, which clipboard managers defeat by reading the promise early, and a macOS Service acting as the stop, which reaches only the apps that carry text Services.

**Latency is designed for, not tuned for.** The microphone stays open into a ring buffer so key-down costs nothing. The model stays resident. Decoding streams during the hold so key-up only finalizes the last chunk. Target: under 300 ms from key-up to inserted text for a short utterance. Measured against that target with WhisperKit large-v3-turbo on an M2 Max (docs/engineering.md, "The latency harness"): batch decodes land 0.6 to 0.9 s after key-up; streaming lands 0.3 to 0.6 s when the speaker stops before releasing the key and 0.6 to 0.9 s when speech runs to key-up, with the same words either way, except when a pass falls into temperature-fallback retries, which took one recording's streamed median to 3.7 s. It cannot go lower on this engine, because Whisper's encoder costs 0.39 s per pass over a window padded to 30 s whatever the tail's length, so the target needs an engine whose encoder is off the key-up path. That is the case the Parakeet engine has to make.

**The hotkey is heard by the app itself, with no grant.** macOS hands any app every change of the modifier keys through an event monitor without asking for Input Monitoring, so the chord is modifier keys alone — Right Option by default. It is heard whichever input source is selected and under Secure Event Input. The words are typed only while LowTalker's input source is selected; otherwise they are held, and the menu says why. A press shorter than about 250 ms is a tap and toggles listening, and anything longer is push-to-talk. A press during which another key is typed was that key's modifier, not dictation, and ends as the chord comes up. A bare Return typed while dictation is open, or while the last words of a press are still on their way to the cursor, ends a tapped press and arrives at the app only after those words have landed, so dictating into a chat box and pressing Return sends the message with the dictation in it. The input method holds the Return and lets it through once the app says the words landed; it posts no key, since the only way a Return reaches an app with no grant is the input method declining it. A Return typed under the chord is Option+Return, another key, and passes as typed. This holds only while the menu's Hold Return for Dictated Words is checked, which is off by default; off, the input method asks for no keys and a Return passes as typed. Escape typed while the word box is shown does not reach the app: it cancels the press open, held or tapped, the words it already put at the cursor are taken back through the input method, which reads the field first and changes nothing unless they are still where they were left, and the held words no cursor has taken are let go and the box closes. The circle on the box's corner does the same. An app that will not give the words back keeps them, and the menu says how many stay. An Escape typed with the box shut reaches the app as typed.

**It needs the microphone and its own input method switched on, and nothing an administrator approves.** Switching the input method on is a macOS dialog naming the app, which the person allows. The app is Developer ID signed, notarized, and distributed outside the App Store.

**Feedback is minimal.** The menu bar icon shows state. A small HUD shows listening state and partial text while you speak. Nothing else appears unless something went wrong.

## Shape of the repo

- `LowTalkerCore` is a SwiftPM library with no AppKit UI: audio capture, the `Transcriber` protocol and its engines, and config parsing. It is unit-tested against wav fixtures.
- `LowTalker.app` is the menu bar agent (`LSUIElement`), generated with XcodeGen so the project file stays diffable.

## Build order

1. **Dictation end to end.** Hotkey, audio, WhisperKit, the input method.
2. **Parakeet.** Second engine behind the protocol.

## Open questions

Which Whisper model to default to is answered. The latency harness (the bench) measured large-v3-turbo, the distilled models, small.en, and base.en over the same twelve fixtures on an M2 Max, and the default is large-v3-turbo in the whisperkit `_turbo` variant: it heard the same words as the plain variant on every fixture while decoding 25 to 30 percent sooner, and the distilled models mishear proper nouns, only their turbo variant being faster. The numbers are in docs/engineering.md under "The latency harness". Whether tap-to-toggle needs voice activity detection to auto-stop, or whether a second tap is enough, is still open, and gets answered by using milestone 1, not by deciding now.
