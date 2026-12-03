# Testarossa

Local dictation for the Mac. Hold **fn**, speak, release: the text is pasted where the cursor is, without the um / euh and the repeated words, about half a second later. Everything runs on the Mac; nothing is sent anywhere.

![Hold fn, speak, release: the clean text lands in the text box](preview/demo.gif)

- About 1,600 lines of Swift in three files. No Xcode project, no Python, no server.
- One dependency: [whisper.cpp](https://github.com/ggml-org/whisper.cpp) from Homebrew, linked into the app.
- Two speech models to choose from: NVIDIA's Parakeet (fast) and OpenAI's Whisper (slower, steadier in French).
- French and English, and both in the same sentence.

## Install

Needs an Apple Silicon Mac on macOS 14 or later, the Xcode command line tools (`xcode-select --install`) and [Homebrew](https://brew.sh).

```bash
brew install whisper-cpp
```

```bash
git clone https://github.com/lauramionel/testarossa.git && cd testarossa
```

```bash
./get-model.sh
```

```bash
./setup-signing.sh
```

```bash
./build.sh
```

```bash
open Testarossa.app
```

macOS asks for two permissions the first time: **Microphone**, and **Accessibility** (to see the key and to paste). Quit any other dictation app that answers to fn first, or both will.

`./get-model.sh` downloads Parakeet (416 MB); `./get-model.sh whisper` adds Whisper large-v3-turbo (574 MB). `./setup-signing.sh` makes a self-signed identity in a keychain of its own so that the app keeps its permissions when you rebuild it; skip it and the app still works, but macOS asks again after every build. If a permission ever gets stuck: `tccutil reset Accessibility local.testarossa`, relaunch, allow again.

## What it does

- **Listen**: the microphone opens only while the key is held.
- **Hear**: the speech model runs on the GPU, inside the app. A long dictation is cut at your pauses and transcribed while you are still speaking, so only the last part is left when you release the key.
- **Clean**: rules in [Sources/Clean.swift](Sources/Clean.swift) remove fillers and stuttered repeats and tidy the punctuation. They never rewrite.
- **Paste**: clipboard and ⌘V, then the previous clipboard is put back.

A small indicator sits at the bottom right of the screen while it listens and works: a black disc with five strakes, after the fins on the car's side intakes. Light runs in along them with the voice, the top one first; while it works a hot point runs down them; when the text is pasted it switches off like a CRT, to a line and then a point ([Sources/Overlay.swift](Sources/Overlay.swift)). The same five strakes sit in the menu bar, grey when ready; their menu holds the settings.

![The indicator on a light and a dark ground](preview/indicator.png)

## Built not to lose a take

- Nothing is dropped for being quiet.
- A stray key does not cancel; only a key pressed in the first 0.8 s does, as in fn + arrow.
- A new dictation can start while the previous one is still being worked out.
- A missed key release is caught, and a microphone change in the middle of a take reopens the microphone.
- A take that had speech but produced no text beeps and keeps its audio in `~/Library/Application Support/Testarossa/last-empty-take.wav`.
- "Copy last dictation" in the menu gives the last text again.
- Each showing of the indicator uses a new window and is checked against the window server; if it cannot be put on screen the app says so in the log and restarts itself once idle.

## Two speech models

The menu switches between them at any time; the choice is remembered.

| | Parakeet TDT 0.6b v3 | Whisper large-v3-turbo |
|---|---|---|
| Text pasted after release | 0.3–0.6 s | about 2 s |
| Model time for a 7 s sentence | 0.15–0.2 s | about 1.9 s |
| File | 416 MB | 574 MB |
| French | not told the language; others report it drifting into English on spontaneous French | detects the language itself |

Measured on an M1 Pro. On real dictations with Parakeet the text was pasted 0.36, 0.42, 0.45, 0.45, 0.57 and 0.58 s after the key was released, whatever the length of the take.

## Settings

`~/Library/Application Support/Testarossa/config.json` (menu → Open settings file), read at launch.

| key | default | |
|---|---|---|
| `key` | `fn` | or `rightOption`, `rightCommand`, `rightControl` |
| `engine` | `whisper` | `whisper` or `parakeet` (also in the menu) |
| `language` | `auto` | `fr`, `en`… to skip Whisper's detection |
| `vocabulary` | | names and jargon Whisper should spell right |
| `extraFillers` | `[]` | more words to drop, e.g. `["ben", "du coup"]` |
| `trailingSpace` | `true` | adds a space after the pasted text |
| `restoreClipboard` | `true` | |
| `unloadAfterMinutes` | `0` | `0` keeps the model in memory; `10` frees it after ten idle minutes |
| `indicator` | `true` | the strakes at the bottom right |

Timings, never the text, are logged to `~/Library/Logs/Testarossa.log`.

## Test without speaking

```bash
./build.sh preview
```

builds `build/testarossa-preview` without touching the installed app.

```bash
build/testarossa-preview --simulate clip.wav
```

plays a recording into the whole live path in place of the microphone (the cutting while "speaking", the queue, the indicator) and prints the text and how long after "release" it was ready. It never pastes.

```bash
build/testarossa-preview --file clip.wav --engine parakeet
```

```bash
build/testarossa-preview --clean "um so the the thing"
```

```bash
build/testarossa-preview --demo
```

shows the indicator on screen with a made-up voice.

## What it does not do

- It does not rewrite. "No wait, I meant Tuesday" stays as you said it; there is no language model after the speech model.
- No Intel Macs, no Windows, no Linux.
- With Whisper, one language per part of a take: a sentence next to a change of language can be lost. Parakeet kept those sentences in tests.
- The first dictation after a long idle spell was once measured at 1.9 s. A fix is in (the model is woken at key-down); it has not yet been confirmed over days of use.
- Why a long-running app's indicator window can fail to reach the screen is not understood; the app checks and repairs rather than prevents.

## Demo film

[Film/demo.mp4](Film/demo.mp4) and [Film/demo-tech.mp4](Film/demo-tech.mp4) are drawn by [Film/main.swift](Film/main.swift) on the app's own indicator and cleaner, so the strakes and the cleaned sentences are the real thing.

```bash
./build.sh film
```

```bash
build/testarossa-film frames
```

```bash
ffmpeg -framerate 30 -i frames/f%04d.png -c:v libx264 -crf 16 -pix_fmt yuv420p -movflags +faststart Film/demo.mp4
```

Add `--tech` to the second command for the cut with the timings.

## Credits and licence

The code is under the [MIT licence](LICENSE). It stands on [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (MIT), [Parakeet TDT 0.6b v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) by NVIDIA (CC BY 4.0, in the [ggml-org conversion](https://huggingface.co/ggml-org/parakeet-GGUF)) and [Whisper](https://github.com/openai/whisper) by OpenAI (MIT). The models are downloaded by `get-model.sh`, not stored here.

Written with Claude Fable 5.2. Not affiliated with Ferrari.
