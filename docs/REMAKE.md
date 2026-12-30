# Rebuilding Keet from scratch

This is everything needed to rebuild Keet and understand why it works the way it does:
the hardware and tools, the exact model files, how one dictation flows through the code,
and each design decision with the measurement behind it.

## What Keet does

Seven behaviors define it. Everything else serves these.

1. **Hold a key to talk.** Left Option by default. Holding it alone starts recording.
   Option with another key, a click, or another modifier in the first 0.6 seconds is
   left alone as a normal shortcut. After that it's a dictation, and nothing but letting
   go (or Escape) ends it.
2. **Show that it's listening.** A pill at the bottom of the screen you're typing on,
   with a live waveform (and, if you turn it on, the words as you say them).
3. **Put the text where the cursor is.** If nothing can take text, show it on a card with
   a Copy button instead of losing it.
4. **Never drop the last word.** Letting go of the key a moment before the last word ends
   must not cut it off.
5. **Feel instant.** Capture starts within tens of milliseconds of the key press, and
   the text lands shortly after the key comes up.
6. **Never lose a long dictation.** Four minutes of talking must survive a bumped key, a
   click, or even Escape.
7. **Hebrew on its own key.** Holding a function key you pick (F12, say) dictates in
   Hebrew with a Hebrew model. Everything above applies to it too.

## What you need

| | Used to build and measure Keet | Minimum |
|---|---|---|
| Mac | MacBook Pro, M5 Max, 128 GB | Any Apple Silicon Mac (M1 or later) |
| macOS | 27.0 | 15.0 Sequoia (the deployment target) |
| Xcode | 27.0, Swift 6.4 | 26, Swift 6.2 (what CI builds with) |
| Disk | | About 615 MB for the model, plus about 1 GB for the build folder; 1.6 GB more for Hebrew |
| Memory | Keet uses 58 MB at rest (75 MB peak, measured with `footprint`); 1.84 GB with Hebrew on (2.0 GB peak) | |
| Network | Only to download the models once | |
| AI cleanup (optional) | Apple Intelligence on, macOS 27 | macOS 26 with Apple Intelligence; skipped without it |
| Apple developer certificate | Developer ID Application | Optional; without one the app is signed ad hoc |

Intel Macs are not supported. The model runs on the Neural Engine, and nothing here has
been tested on Intel.

## The model, exactly

### Where it comes from

Keet runs **Parakeet Unified 0.6B (English)** from NVIDIA, converted to Core ML by
FluidInference.

| | Value |
|---|---|
| Original model | [`nvidia/parakeet-unified-en-0.6b`](https://huggingface.co/nvidia/parakeet-unified-en-0.6b), revision `fe53cd885760c96b6a5f51a0bfd362cb4584a98b`, released 2026-04-07 |
| Architecture | FastConformer encoder (24 layers) with an RNN-T decoder, 600M parameters, trained jointly for offline and streaming use |
| Training data | Mostly the English part of NVIDIA's Granary set, about 250,000 hours of US English |
| Output | English letters, spaces and apostrophes, with punctuation and capitalization built in |
| License | NVIDIA Open Model License; the model card states it is ready for commercial and non-commercial use |
| Core ML conversion | [`FluidInference/parakeet-unified-en-0.6b-coreml`](https://huggingface.co/FluidInference/parakeet-unified-en-0.6b-coreml), revision `d32e972dd4315f1dc3f6be28fb2aab0ab3e80358`, listed as CC-BY-4.0 |
| Runtime | [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.17.4 (Apache-2.0), `UnifiedAsrManager` |

Parakeet was chosen over Whisper because it decodes the whole clip in one pass rather
than generating text word by word, which makes it much faster and means it doesn't
invent text during silence. The unified model was chosen over Parakeet TDT v2 and v3
because it is the most accurate of the English Parakeet models. It is English only;
Hebrew uses a second model on its own key (see [Hebrew](#hebrew)).

### The files Keet uses

The conversion repository has many variants (streaming encoders for several latency
settings, fp16 encoders, a Core ML mel front end). Keet uses the **offline int8
encoder** and nothing streaming. `scripts/fetch-model.sh` downloads exactly these, from
the pinned revision, and checks each SHA-256.

| File | Size (bytes) | SHA-256 |
|---|---:|---|
| `parakeet_unified_encoder_int8.mlmodelc/weights/weight.bin` | 595,051,904 | `f984b81590a4deae041ae20fbab8981c2d2a5b528b2ac81fae81c432633535c6` |
| `parakeet_unified_encoder_int8.mlmodelc/model.mil` | 1,110,902 | `c1c5d71c6cbf4d35bba08458746bde3640da7b1b444e1229a269393a58222c10` |
| `parakeet_unified_encoder_int8.mlmodelc/coremldata.bin` | 492 | `54f533d30343d5e62b324a0691e4c262a6768b07b6e88e7aa14c617a2baba8a3` |
| `parakeet_unified_encoder_int8.mlmodelc/analytics/coremldata.bin` | 243 | `57e116a9d5765e39c0cdf754137ab744ddae34d9c6d68a5fdcad6600ae3a7b6b` |
| `parakeet_unified_decoder.mlmodelc/weights/weight.bin` | 14,429,952 | `96f990461a5986d5e7309ad1a0f36084fbf0f4b28aec35948f8b8d0dcbf8599e` |
| `parakeet_unified_decoder.mlmodelc/model.mil` | 13,102 | `6e60965b89c93943aa2be2d991c2461108145851fde05e1d048223a32d4cb20d` |
| `parakeet_unified_decoder.mlmodelc/coremldata.bin` | 560 | `ce99c4488840fc463d59f8d4d6d2a9e8ceae8138ead51e3c265dde4d2ba4a0e9` |
| `parakeet_unified_decoder.mlmodelc/analytics/coremldata.bin` | 243 | `9ae70f6559989f88b856b326e59315798f9f0d08207a19fcc2dd3287a30088a5` |
| `parakeet_unified_joint_decision_single_step.mlmodelc/weights/weight.bin` | 3,446,978 | `06831afa6d1beb0c0b10350ebf7886bc37638e951d14e738d7e06fbd2a05012f` |
| `parakeet_unified_joint_decision_single_step.mlmodelc/model.mil` | 9,611 | `03c21096090bcd0b71c896c5ae0eb815db31a91c6676f572a7868eee4299abe3` |
| `parakeet_unified_joint_decision_single_step.mlmodelc/coremldata.bin` | 556 | `68a081570a48b52ec9379e153bd56748a5408a50be16767601563f231eaeff03` |
| `parakeet_unified_joint_decision_single_step.mlmodelc/analytics/coremldata.bin` | 243 | `163877ad14af97ec4107cd854fd1c6d336ee5d40ad25a657cc764fb763f452f5` |
| `vocab.json` | 15,088 | `e1a7bff4f5df133c0f4ad47b8e43c96f6bf1865d99126a4c4725ef51d0108bec` |
| `metadata.json` | 1,046 | `2b26a96b76fe1f7a04d3e867f50c75d6ce5dd1650d0dbcd4c35b591b22305f0e` |
| `config.json` | 1,355 | `6cbe6c76445410c5c6debf3d44c8c3b75e9966bf09bba5cd138c2378c62120f6` |

They live in `~/Library/Application Support/FluidAudio/Models/parakeet-unified-en-0.6b/`,
which is where FluidAudio looks. If they're missing, Keet has FluidAudio download them
on first launch.

### How it runs

FluidAudio computes a 128-bin log-mel spectrogram in Swift, runs the int8 encoder on the
Neural Engine (`cpuAndNeuralEngine`; int8 weights must not go to the GPU), then decodes
greedily with the RNN-T decoder and joint network on the CPU. Frames are 80 ms. The
offline encoder takes a fixed 15-second window with full attention; longer dictations are
split into 15-second windows that overlap by 2 seconds and are merged.

| Measurement | Result |
|---|---|
| Word error rate, LibriSpeech test-clean (FluidAudio's benchmark, int8, batch) | 1.68% aggregate |
| Transcribing 1 to 6 seconds of speech (M5 Max) | 32 to 66 ms |
| Transcribing 4 minutes 11 seconds of speech in one pass (700 words) | 1.35 s, 1.4% word error rate |
| First load after installing or updating Keet (Core ML compiles for the Neural Engine) | 8.2 to 8.7 s |
| Every load after that (compiled plan is cached) | 0.11 to 0.14 s |

Keet runs one dummy transcription at launch so the first real dictation doesn't pay any
one-time setup cost.

## How one dictation flows

### Checking recording startup

Run the signed app's headless lifecycle probe with a stable, connected microphone:

```bash
out="$HOME/Cleanup/keet/$(date +%F)-recording-check"
mkdir -p "$out"
KEET_LATENCY_PROBE="$out/latency.json" \
  /Applications/Keet.app/Contents/MacOS/Keet
```

The report contains timings and sample counts only. Six starts should reuse one
engine graph (`engineBuilds` stays at 1), stop capture completely (`idleSamples` is
0 and `engineStopped` is true), and report no errors. The final check deliberately
builds an engine that delivers no audio, then rebuilds it: `silentEngineDetected`
must be true and `recoverySamples` positive. First-audio timing depends on the
microphone and system load; compare the same device before and after a change.

A direct capture uses a Core Audio device callback for compatible Float32 built-in
and USB microphones. The direct flag in the report identifies that path. A failed
start or silent device falls back to AVAudioEngine. A stopped stream preserves the
samples already collected. Both paths stop hardware I/O after each recording.

For a headless integration test with both models already cached, generate the
English samples and one Hebrew clip, then exercise both keys and a private clipboard.

```bash
scripts/make-test-clips.sh "$out/en"
mkdir -p "$out/he"
say -v Carmit -o "$out/he/0.wav" --data-format=LEF32@16000 "שלום לכולם"
KEET_REPLAY_DIR="$out" swift test --filter ReplayTests
```

The hardware input format is compared with its own prepared format. A mono hardware
input can feed a stereo graph output, so comparing those two sides would rebuild a
healthy engine on every shortcut press.

### Capture and delivery

1. **Key down.** A listen-only event tap sees Left Option go down alone and tells the
   controller. (The Hebrew key arrives as a registered hot key instead; see
   [Hebrew](#hebrew).) The controller starts the audio engine on its audio queue and asks the
   frontmost app to build its accessibility tree (Electron and Chrome only do so when
   asked).
2. **Capture.** An `AVAudioSinkNode` receives every hardware cycle (about 10 ms) and copies
   channel 0 into a preallocated buffer, lock-free. Measured on real USB microphones, the
   first audio arrived 23 to 36 ms after the key press on the system default input and 60
   to 69 ms on a specifically chosen one.
3. **Pill.** After 40 ms, the pill shows amber until the first buffer arrives, then red. A pump
   on the audio queue reads new audio every 10 ms, measures loudness in 10 ms frames,
   and feeds the waveform. From 600 ms in, the live preview starts putting words in the
   pill.
4. **Key up.** The timer stops and the dots appear immediately. The recorder keeps going. Every 10 ms the tail rule checks whether the
   speaker has finished (next section). Typing or clicking also ends it at once.
5. **Transcribe.** The recording is resampled to 16 kHz mono and transcribed.
   With AI cleanup on, Apple's on-device model then tidies the text (see
   [AI cleanup](#ai-cleanup)); it warms once a press becomes a hold. Simple hesitations and doubled articles use a checked local edit.
6. **Deliver.** Accessibility says whether a text field has focus. If it does, the text
   is pasted with Command-V through the clipboard, and the clipboard is restored half a
   second later. If not, the Copy card appears. Either way the dictation is added to
   history.

The code for each step: `HotkeyMonitor.swift` (1), `AudioRecorder.swift` (2),
`AppController.swift` and `Overlay.swift` (3, 4), `SpeechTail.swift` (4),
`Transcriber.swift` and `Cleanup.swift` (5), `TextInserter.swift` (6).

## The decisions that matter

### The tail: why the last word never gets cut

Dictation tools drop the last word for two reasons, and Keet handles both.

**Audio stuck in flight.** An `AVAudioEngine` input tap delivers audio in blocks of at
least 100 ms (the documented range is 100 to 400 ms). Stop the engine and whatever sits
in the half-filled block is gone, and the end of the recording is exactly where the last
word lives. Keet uses a direct device callback or an `AVAudioSinkNode`, which is called for every
hardware cycle.

**Letting go too early.** People release the key while still finishing a word. Keet
measured what that costs by cutting spoken test clips at different points and
transcribing them (`keet-bench lastword`):

| Where the clip was cut | Trailing silence added | Last word correct (12 clips) |
|---|---|---|
| Exactly where the last word ends | none | 12 |
| Exactly where the last word ends | 150, 300 or 500 ms | 12 |
| 40 ms before the last word ends | none | 10 |
| 40 ms before the last word ends | 300 ms | 10 |

The table above records an earlier model run. On December 16, 2026, the current
build kept 11 of 12 final words with no pad both at the cut and 40 ms early.
For short English clips ending in activity, adding 300 ms of synthetic quiet
recovered the missing word in both tests. This costs no extra microphone time.
The decoder skips padding when the final 80 ms are already quiet or padding
would require another encoder window. Noise can still obscure a last consonant.

After the key comes up, Keet keeps recording and stops at the first of these:

- the last 100 ms have stayed within 4 dB of the room floor, at least 80 ms have
  passed since release, the room is quieter than −50 dBFS, and the recording
  peaked at least 18 dB above the room
- 150 ms of continuous quiet has been heard (never sooner than 40 ms after release, so
  audio already in flight lands)
- 600 ms has passed since release
- you press a key or click, which means you've moved on

"Quiet" means below a speech threshold computed per dictation from 10 ms loudness frames:

- **Room noise** is the lower of two estimates: the 15th percentile of every frame so far,
  and the median of the first 80 ms of measurable input, ignoring digital silence, which is nearly always
  before you start talking.
- **The threshold** is room noise plus 9 dB, pulled down toward 18 dB below the loudest
  speech so soft endings still count, but never closer than 6 dB to the room noise.

- **Speech** means two or more loud frames in a row. A lone 10 ms spike is room noise
  and doesn't restart the quiet count.

The clamp and the two-frame rule came from real microphones. An earlier version let the
threshold fall below the noise when a recording held little speech, so the room never
read as quiet and the tail ran to its cap (700 ms tails). A quiet USB microphone, with
speech peaking around −36 dB over a −54 dB room, still hit the cap on some dictations
with the threshold only 4 dB above the noise, because noise spikes kept crossing it.

`KEET_NOISE_SEED` selects a repeatable room noise sample (default 42). `keet-bench tail` checks the rule end to end: each clip gets room noise mixed in, the
key is released 40 ms before the last word ends, the tail rule decides where capture
stops, and the result is transcribed.

The following measurements used the original fixed quiet margin.

| Room | Last word kept | Tail after release |
|---|---|---|
| Quiet room, noise at −60 dB | 12 of 12 | about 190 ms (40 ms of word plus 150 ms of quiet) |
| Noisy room, noise at −48 dB | 11 of 12 | about 170 ms |
| Quiet microphone: speech 20 dB lower, noise at −54 dB | 10 of 12 | 40 to 170 ms |

Every miss above is either the robotic "Samantha" clip, which the model garbles in every
test, or "milk" heard as "mill" at the lowest level. In that case the capture ran past
the end of the word; the model simply didn't hear the faint "k" through the noise.

If you had already stopped talking when you let go, the quiet is already there and
capture stops 40 ms after release.

### Long dictations

Three rules keep a long dictation from being lost:

- **Shortcut detection only at the start.** Other keys, clicks and modifiers cancel only
  in the first 0.6 seconds, when they mean you were pressing an Option shortcut. After
  that they're ignored.
- **Escape keeps real speech.** Escape within the first 2 seconds cancels quietly. After
  that, Keet still transcribes what you said, shows it on the Copy card, and saves it in
  History marked "Cancelled", without pasting it.
- **A 30-minute buffer.** Memory is used only as audio arrives, about 11 MB a minute at
  48 kHz. If a recording reaches the limit, Keet transcribes it as if you'd let go.

The offline encoder sees 15 seconds at a time, so longer recordings are split into
15-second windows overlapping by 2 seconds and merged. A 4 minute 11 second recording of
700 spoken words came back with 10 word errors (1.4%) in 1.35 s, ending on the right
words. Including the robotic "Samantha" voice pushed a 4 minute 36 second run to 16.4%,
all of it from that voice.

### Words as you speak

While the key is down, Keet re-transcribes the most recent 14 seconds of audio about
three times a second and shows the result in the pill, which grows from a waveform into
a caption. It hugs short phrases, wraps to two lines, and drops the oldest words off
the front. The text you get when you let go still comes from one full pass over the
whole recording, so the preview doesn't change the final text. It's off by default:
the first user found watching words appear distracting and felt it made results worse.
Turn it on in Settings.

### Choosing a microphone

Keet lists every input device through CoreAudio and binds its engine to the one you pick
by setting `kAudioOutputUnitProperty_CurrentDevice` on the input node. When a specific
device is set this way, `AVAudioEngine` posts `AVAudioEngineConfigurationChange` about
145 ms after starting, while it keeps running and capturing normally (confirmed on three
USB and built-in microphones with the `KEET_MIC_PROBE` diagnostic). Treating that notice
as "the microphone went away" ended every dictation at 145 ms. Keet only reacts when the
engine has actually stopped. It also rebuilds the engine when devices come and go or
the input's audio format changed while idle.

Waking from sleep broke this once. A USB dock re-enumerated its devices while Keet was
building an engine for the chosen microphone: the engine was set to the device's old ID
(which by then had no input), read that device's format (2 channels, 44.1 kHz),
connected the sink with it, and then CoreAudio moved it to the microphone's new ID
(1 channel, 48 kHz). The engine ran, the pill showed, and no audio ever reached the sink:
every dictation from then on had 0 samples. The check before each start compared the
input node's output format with the one the engine was built with, but once the sink is
connected that output format just reports the connection's format, so it always
matched. Three changes:

- The check now compares the hardware side (`inputNode.inputFormat(forBus: 0)`) by
  sample rate and channel count, and rebuilds on a mismatch.
- On `NSWorkspace.didWakeNotification`, Keet rebuilds the engine 3 seconds later, once
  devices have settled.
- A watchdog: if no audio has arrived 0.8 s after the microphone started (2 s for
  Bluetooth), Keet throws the engine away and builds a fresh one on the devices as they
  are now. If that one is silent for 1.5 s too, the pill gives way to a card saying which
  microphone isn't sending sound. A prepared engine delivers its first audio in 23 to 69
  ms; a freshly built one takes about 400 ms, which is why the limits aren't tighter. The
  speech before the rebuild is lost, so this is a last resort.

`keet-bench recover` builds an engine that drops every buffer, waits for the timeout,
rebuilds, and reports when audio came back (about 400 ms, on four runs).

### Muting the speakers while you talk

A desk microphone hears the Mac's own speakers. One morning, transcripts that had been
accurate turned into things like "cooking into the atmosphere" and "it without we" the
moment another session booted four iOS simulators whose app had sound output open on
the speakers. Keet's own pipeline was ruled out: 210 saved test clips transcribed word
for word as before.

So Keet mutes the default output while you dictate (`SpeakerMute`), the way Wispr Flow's
"mute audio while dictating" does. It mutes 200 ms after playback starts, so the 105 ms
start chime is still heard, and unmutes the moment capture stops (release, Escape, or a
failed start), on the same queue as the recording so a short dictation can't leave the
speakers muted. It leaves Bluetooth output and headphones alone, since they can't leak
into the mic, and never unmutes speakers you had muted yourself. If Keet quits or crashes
mid-dictation, it unmutes on quit and again on the next launch. Settings has a switch.
`keet-bench speakers` mutes and restores once to check a Mac's output.

Keet also counts audio the hardware captured but that never reached it (gaps in the sink
node's sample time) and logs "N ms of audio dropped" for a dictation that lost some, so a
Mac too busy to deliver audio shows up in the log instead of as bad transcripts.

### How loud you need to be

Most wrong words come from quiet audio, not the model. `keet-bench noise` plays the test
clips at different levels over −54 dB of room noise and scores the transcripts:

| Speech peak | Word errors as recorded | With the volume raised afterwards |
|---|---|---|
| −12 dB | 0% | 0% |
| −24 dB | 3% | 3% |
| −30 dB | 1% | 2% |
| −36 dB | 11% | 12% |
| −42 dB | 30% | 23% |

Raising the volume in software after recording doesn't help, because it raises the room
noise with it; what matters is how far the voice sits above the room. Raising the
microphone's own input volume doesn't reliably help either: on one USB microphone,
going from 37% to 100% raised the room noise from −54 to about −47 dB while the voice
rose less, and the gap shrank from 18 to about 15 dB.

macOS voice processing (`AVAudioInputNode.setVoiceProcessingEnabled`: noise
suppression, automatic gain, echo cancellation) looked like the fix: in a one-off
3-second recording on that microphone it lowered the room noise from −43 to −60 dB.
But inside the app, where the engine is prepared, started and stopped for every
dictation, the voice-processing unit failed (CoreAudio error −10877) and capture
stalled, so the app stopped listening. The code path is still there
(`AudioRecorder.voiceProcessing`, `KEET_PROBE_UID` in the mic probe), off, and not
offered in Settings until it works across the full start/stop cycle. The first real
user's dictations peaked at a median of −36 dB on a USB microphone set to 37% input
volume, right where errors climb. So Settings has an input volume slider for the
microphone in use (CoreAudio `kAudioDevicePropertyVolumeScalar`, input scope), a test
meter that shows the peak in dB, and a note when recent dictations have been quiet. Each
dictation's peak level is stored in History for that note. Aim for peaks between −20 and
−10 dB.

### The Dictionary

No speech model knows your company's name or your clients'. The Dictionary fixes that
with FluidAudio's CTC word spotting (NVIDIA NeMo's method, arXiv:2406.07096). A second,
small model, Parakeet CTC 110M ([`FluidInference/parakeet-ctc-110m-coreml`](https://huggingface.co/FluidInference/parakeet-ctc-110m-coreml),
revision `accdafd8cf8a2ff1cabe3c11e54416b405d409aa`, about 102 MB, CC-BY-4.0), runs over the
same audio and scores how strongly each dictionary word is present. A transcript word is
replaced by a dictionary word only when the two look alike and the audio supports the
dictionary word better, so ordinary words aren't rewritten.

Each word has the spelling you want and, optionally, what the model tends to hear
instead ("ZipLyne", heard as "zip line"). Words need at least 3 letters. They're kept in
`~/Library/Application Support/Keet/dictionary.json`. The word-spotting model is
downloaded the first time you add a word (`scripts/fetch-model.sh --dictionary` fetches
it ahead of time) into `~/Library/Application Support/FluidAudio/Models/parakeet-ctc-110m-coreml`.
Emptying the dictionary clears the extra pass without reloading the main model.

`DictionaryScores` runs the same two Core ML models as the FluidAudio 0.17.4 scorer.
It fills unused input with zeros, reads model output through its strides and computes
probabilities only for frames that contain audio. Windows overlap by two seconds on
long clips. Unknown tensor layouts fall back to FluidAudio. When updating FluidAudio,
run `DictionaryScoresTests` with `KEET_REPLAY_DIR` set as above. It compares frame
timing and every retained score against the reference with explicit zero padding.

Measured on eight spoken sentences full of one person's product names, with a seven-word
dictionary:

| | Without the Dictionary | With it |
|---|---|---|
| "ZipLyne" | "zip lony" | ZipLyne |
| "HotLyne" | "hotline" | HotLyne |
| "MentionWell" | "Mention Well" | MentionWell |
| "WitzLyne" | "width line" | WitzLyne |
| "Keet" | "Keat" | Keet |

With FluidAudio's default similarity bar (about 0.5), two ordinary words were wrongly
replaced: "headline" became "HotLyne" through the alias "hotline", and a misheard
"HotLyne" became "ZipLyne". Requiring 0.7 similarity per word kept all five fixes and
removed both mistakes; 0.8 started losing real fixes. The same dictionary run over twelve
ordinary sentences changed nothing.

Short words need a stricter bar. At 0.7, a four-letter word one letter away from a
dictionary word counts as a match (0.75), so with "Keet" in a real 101-word dictionary,
every "keep" and "meet" became "Keet": four of 180 real dictations, and eight of eight
test sentences built around those words. Words of five letters or fewer now need 0.85,
which rules out any one-letter difference at that length: a heard word has to match the
dictionary word or one of its "heard as" spellings exactly. That fixed all eight, and the
five product-name fixes above still happen. It adds about 100 ms per dictation (the word spotter
runs over the audio), and loading it takes about 12 s the very first time (Core ML
compiling for the Neural Engine) and about 0.15 s after that.

Keet doesn't let FluidAudio apply its swaps. FluidAudio rebuilds the sentence around
each swap, and run over 108 spoken sentences full of AI and coding terms (three macOS
voices each) with an 89-word dictionary, that rebuild dropped the period and the "'s"
next to a swapped word ("Claude's" became "Claude"), swallowed small neighbors ("the
React native" became "React Native", "open a PR" became "OpenAI PR", "Ask Claude to"
became "CLAUDE.md"), and turned ordinary words into dictionary words ("Google Cloud
Console" became "Google Claude Console", "Rebase" became "Firebase", "Llama" became
"Ollama"). So `Transcriber` transcribes with word timings, asks FluidAudio's
`VocabularyBoostingSession` for its swaps, and `VocabularyGuard` applies each one only if
what was heard is the dictionary word or one of its "heard as" spellings, or else it
doesn't pull in a small word ("the", "to", "a", "and"...) at either edge and isn't a real
English word (checked against `/usr/share/dict/words`, plurals included) unless it is
nearly the dictionary word already. Punctuation and "'s" around the heard words stay.
With the guard, every one of those mistakes went away and every real fix stayed:
Claude from "clawed", Claude Code from "cloud code", Codex from "codec", Vercel from
"Versal", tmux from "Mux", Kimi from "Kimmy", Infisical from "in physical", ElevenLabs
from "11 labs", Postgres from "postgers", and 20 more. The one trade-off kept on purpose:
with "codec" listed as a way "Codex" is misheard, the word "codec" becomes Codex.

Which words to add was measured, not guessed: Parakeet already writes Anthropic, Opus,
Fable, Gemini, Cursor, GitHub, Cloudflare, TypeScript, Docker, Stripe, Sentry and about 40
more AI and coding terms correctly, so they aren't in the dictionary; a word that is
already right can only be made wrong. `VocabularyGuardTests` holds the swaps above.

`keet-bench vocab <clips> <words.txt>` transcribes clips without and then with a
dictionary, one word per line, optionally followed by `|` and comma-separated
"heard as" spellings. `KEET_VOCAB_MINSIM` overrides the similarity bar.

### AI cleanup

Parakeet writes down what you said, including "um", filler "like", and the word you said
twice. AI cleanup removes those with Apple's on-device language model (the Foundation
Models framework, the model behind Apple Intelligence). It needs macOS 26 or later with
Apple Intelligence turned on, downloads nothing (the model ships with macOS), and never
leaves the Mac. Settings shows whether it can run; without it, Keet delivers the
transcript as before.

The model can't be trusted to only tidy. Run over 180 real dictations with careful
instructions, it removed fillers well, but it also:

- turned "I like the beginning music, not the ending" into "I like the beginning music,
  the ending",
- dropped whole clauses ("but you might have one already"),
- added a word nobody said ("beginning and" became "beginning and end"),
- and softened opinions ("I feel like the image is ugly" became "The image is ugly").

So the model only proposes. `Cleanup.check` lines its output up with the transcript
word by word (longest common subsequence) and keeps an edit only if it is one of these:

| Kept | Example |
|---|---|
| Dropping a filler | um, uh, er, "you know", "I mean," |
| Dropping filler "like" | not after I/you/we/don't/looks/feel/things..., not before a number ("like five minutes") |
| Dropping a repeat | "the the", "does it does it" (not "really really" or "no no") |
| Swapping one word for a near-sounding one | "max" to "Mac": one letter apart, two for longer words; never a negation, number, or dictionary word |
| Fixing agreement | is/are, was/were, has/have, do/does, a/an |
| Punctuation and capitals | periods and commas may be added or changed, never dropped |

Any other edit is undone by putting the spoken words back, along with the punctuation
the model changed next to it. Output that loses a question mark or a dictionary word is
thrown away. The same 180 dictations then came out with only safe edits: 31 changed
(filler "like" most of all, then stutters, "uh", "you know", and added periods), 130
unchanged, 20 too short to bother. `Tests/KeetCoreTests/CleanupTests.swift` holds the
real failures above as tests.

Most dictations have nothing to remove, so the model isn't asked. Before calling it,
`Cleanup.hasSomethingToRemove` runs the removal rules from the table above over every
word and run of up to four words; if none would be accepted, the transcript goes out as
is. Over 290 real dictations long enough to clean, 243 (84%) skipped the model this way.
The cost: without a filler to remove, the model's other edits don't happen either.
Of the 31 dictations it had changed before, 8 lost their only change: a period added at
the end, a capital letter lowered mid-sentence, and one agreement fix ("there are no
ending music" to "there is").

Speed is the cost for the rest. The model writes about 60 words a second, runs one request at a time
(four at once took as long as four in a row), and its first call takes about a second.
Keet creates and prewarms a session when the key goes down, so by the time you let go
the instructions are already processed. Measured on those 180 dictations (median 13
words, longest 74): 350 ms median, 680 ms at the 90th percentile, 1.3 s at most, for
every dictation it ran on. Dictations with fillers run longer than average, so for
those alone the median is about 600 ms. Inside
the menu bar app it measured 264 ms median over 30, with no rate limiting. Dictations
under four words skip it, dictations over 100 words skip it (they'd take about two
seconds), and a call that runs past 0.7 s plus 22 ms a word is cancelled and the
transcript delivered as is. Cancelling frees the model at once.

It uses `SystemLanguageModel(guardrails: .permissiveContentTransformations)`, Apple's
setting for rewriting text the user supplied; the default guardrails refuse ordinary
dictation that mentions sensitive topics. History keeps what was heard next to the
cleaned text ("HEARD" under a cleaned card), and the latency panel shows the AI time.
FoundationModels is weak-linked (check with `otool -l`), so the app still launches on
macOS 15.

`keet-bench cleanup <history.json> [dictionary.json]` runs the cleanup over saved
dictations and prints every change, every refusal, and the timings.

### Knowing it's listening

Keet starts preparing the speaker on a separate queue after the first microphone
buffer. Display audio can take more than 300 ms to wake up. The indicator and the
keyboard remain responsive during that wait. Once the key has been down for 160 ms
and the output is ready, Keet plays a soft two-note chime, D6 then G6, about 100 ms
long. A release or shortcut cancels a pending cue, and a press within 1.5 s of the last
chime stays silent, so a bouncing key gets one chime. The chime reaches the microphone, so it was tested:
mixed into spoken clips at −30 dB, louder than the speech it preceded, it added no words
to any transcript. It can be turned off in Settings.

### Starting fast

Keet prepares the microphone and warms the model at launch. A short Option press can
briefly show the indicator, but a press under 160 ms never pastes or chimes. To measure
responsiveness, compare the session's key down, indicator presentation, first audio,
chime start and release to text logs. Presentation records a request to the window
server. It does not measure display scanout or sound reaching the listener.

Run `KEET_SILENT_CUE_TEST=1 swift test --filter ReplayTests` to exercise the current
output device at zero player volume, including cancellation while the device wakes up.
Set `KEET_REPLAY_DIR` as above to measure both languages without ordering any windows.

### Knowing it's a dictation and not a shortcut

The hotkey monitor is a listen-only `CGEventTap`: it can never block or delay typing,
even if Keet hangs. Left and right Option are told apart with the device-dependent
modifier bits in the event flags (`0x20` left, `0x40` right). A press only counts if no
other modifier is held. Any key, click, or extra modifier while holding cancels,
including Escape. Keet ignores the key when the cursor is in a password field. It checks
the focused element (`AXSecureTextField`) rather than macOS secure input alone: secure
input is global, and one app holding it in the background (a password prompt left open,
Terminal's Secure Keyboard Entry, a simulator's password field) used to make the key do
nothing everywhere, silently. Every refusal is logged with the app holding secure input.
The tap re-enables itself if macOS switches it off, and checks for a release it may have
missed while off.

### Where the text goes

Keet asks Accessibility for the frontmost app's focused element and decides:

- **Text roles** (`AXTextField`, `AXTextArea`, `AXComboBox`, `AXSearchField`) get the
  text pasted, in any app.
- **Web content** (Chrome, Safari, and Electron apps such as Orca, Codex, Cursor and
  Slack, recognized by their `AXDOMClassList` attribute) otherwise gets it only inside
  an editable region: a rich text box and everything in it point to the box through
  `AXEditableAncestor`, which nothing else advertises.
- **Native apps** otherwise get it when the element is editable, its value is settable,
  or it advertises a caret (`AXSelectedTextRange`). Native terminals (Terminal, iTerm2,
  Ghostty and others) always get it; their text views use unusual roles.
- **Everything else** (the desktop, lists, buttons, a web page with nothing selected)
  gets a persistent clipboard copy and a card in the bottom left.
- **If Accessibility doesn't answer**, Keet pastes and shows the card too, so the text is
  never only in a paste that went nowhere.
- **Password fields** never get it. Keet goes by the focused element's subrole, as it does
  for the key press. Secure input held by the app in front only matters when the focused
  element can't be read; then the text goes to the card. Chromium 152 (Chrome, and
  Electron apps such as T3) can keep secure input on long after a password field was
  used, and refusing on that alone sent dictations to the card with the message box
  focused.

The web rule exists because Chromium advertises a caret and a settable value on nearly
every element. Read-only walks of Orca's and Chrome's trees found a caret on 157 of 158
groups, 84 of 87 buttons and every table cell, so the native rules treated a focused
button or panel as a text box and pasted into nothing. Orca was also on the terminal
list, so it always pasted. Now, over every element of those apps, only the real text
fields pass: Orca's two terminal inputs (xterm.js's helper textarea, an `AXTextField`)
and its search box, Chrome's two text fields, and in the HotLyne app its one rich text
box (an `AXGroup` inside an editable region) out of 236 groups. `KEET_FOCUS_PROBE=<bundle
IDs>` runs this check over an app's whole tree and prints the counts per role. Each
dictation logs the focused element's role and app (never text).

Only attributes the element *advertises* count. Finder's desktop is an `AXGroup` that
answers a direct query for `AXSelectedTextRange` with an empty range even though it can't
hold text, so querying alone sent dictations into nothing.

Electron and Chromium apps (Slack, VS Code, Notion, Chrome) don't expose their
accessibility tree until asked. Keet sets `AXManualAccessibility` on each app when it
comes to the front, so the tree exists by the time you dictate.

When the caret sits right after a word, Keet adds a leading space.

### Pasting without losing your clipboard

When a transcript card appears, Keet leaves the text on the clipboard. If the app
doesn’t answer Accessibility, Keet also posts Command-V using the same copy.
Cancellation and error messages never copy automatically. The card sits inside
the lower left of each display’s usable area. The recording pill stays centered.

For ordinary pastes, Keet saves every item on the clipboard, puts the text on it (marked with the
`org.nspasteboard.TransientType` and `AutoGeneratedType` markers so clipboard managers
skip it), posts Command-V, and restores the original clipboard half a second later
unless something else was copied in between. The synthetic keystrokes carry a tag so
Keet's own hotkey monitor ignores them.

### The indicator

The pill and card are a borderless, non-activating `NSPanel` at the screen-saver window
level that joins all Spaces and full-screen apps. A fresh panel is created each time it
appears, so it lands in the Space you're in now. It goes on the screen holding the
window you're typing into (found through Accessibility), falling back to the screen
under the pointer. The card is sized to fit its content so no invisible part of the
window blocks clicks.

### Signing and permissions

macOS ties the Microphone and Accessibility grants to the app's code signature. A
Developer ID or Apple Development signature stays the same across rebuilds, so the grants
survive. Ad hoc signing changes with every build, so macOS asks again.

The bundle needs `NSMicrophoneUsageDescription` in `Info.plist` (macOS kills an app that
touches the microphone without it), the `com.apple.security.device.audio-input`
entitlement under the hardened runtime, and `LSUIElement` so it lives in the menu bar
without a Dock icon. It shows a Dock icon only while its window is open.

whisper.cpp ships inside the bundle as `Contents/Frameworks/whisper.framework`, signed
with the same identity as the app, because the hardened runtime only loads libraries
from the app's own Team ID. An ad hoc signature has no Team ID, so ad hoc builds also get
`com.apple.security.cs.disable-library-validation`; signed builds don't.

### Hebrew

Hebrew has its own key because the English model can't do Hebrew and guessing the
language from the audio would add a step that can guess wrong. Holding the Hebrew key
records exactly like the English key (same pill, with an "HE" tag; same tail; same
delivery), then sends the audio to a Hebrew model.

**The model.** ivrit.ai's Hebrew fine-tune of Whisper Large v3 Turbo,
[`ivrit-ai/whisper-large-v3-turbo-ggml`](https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml)
revision `2130c78e4a9cb4914cc4df91a1c3031407789705` (Apache-2.0), one file:

| File | Size (bytes) | SHA-256 |
|---|---:|---|
| `ggml-model.bin` | 1,624,555,275 | `c8090411113357097bfafc2b8e228ec1639fa7f5fe4ecb5d054ac0ccef8641b1` |

It lives in `~/Library/Application Support/Keet/Models/ivrit-ai-whisper-large-v3-turbo/`.
Keet downloads it when you first pick a Hebrew key, checks the size and SHA-256, and only
then moves it into place. It checks the SHA-256 again at every launch before loading it
(about 0.75 s, in the background), and deletes and downloads it again if it doesn't match.

It was chosen from ivrit.ai's [Hebrew transcription leaderboard](https://huggingface.co/spaces/ivrit-ai/hebrew-transcription-leaderboard)
(checked October 2026; last updated June 2026). Word error rates, lower is better:

| Model or service | ivrit.ai eval-d1 | WhatsApp voice notes | SASpeech | FLEURS Hebrew | Kan news |
|---|---:|---:|---:|---:|---:|
| ivrit.ai Whisper Large v3 Turbo (Keet) | 5.3% | 7.1% | 6.6% | 18.1% | 8.2% |
| ivrit.ai Whisper Large v3 | 5.1% | 7.2% | 6.4% | 17.4% | 8.1% |
| Soniox (cloud) | 4.8% | 9.0% | 6.5% | 17.7% | 11.4% |
| Amazon Transcribe (cloud, batch) | 6.6% | 10.4% | 8.5% | 23.0% | 9.0% |
| Deepgram Nova-3 (cloud) | 6.7% | 12.0% | 10.2% | 23.3% | 21.0% |
| OpenAI gpt-4o-transcribe (cloud) | 7.3% | 12.6% | 10.9% | 21.0% | 39.4% |
| OpenAI Whisper Large v3 Turbo (not fine-tuned) | 8.4% | 12.8% | 10.4% | 28.9% | 15.6% |
| NVIDIA Nemotron 3.5 ASR 0.6B (FluidAudio's multilingual model) | 17.1% | 36.5% | 24.2% | 46.0% | 54.2% |

Turbo is within a few tenths of a point of the full Large v3 fine-tune (ahead of it on
WhatsApp voice notes) with a 4-layer decoder instead of 32, so it writes text several
times faster. It beats Amazon, Deepgram and OpenAI on every set and is level with Soniox,
the best cloud service there: ahead on voice notes and news, slightly behind on the rest.
Apple's on-device `DictationTranscriber` supports Hebrew on macOS 27 but isn't on the
leaderboard (`SpeechTranscriber` doesn't support Hebrew at all).

**The runtime.** [whisper.cpp](https://github.com/ggml-org/whisper.cpp) v1.9.4 (MIT),
from its release XCFramework, running on the GPU through Metal with flash attention,
greedy decoding, language forced to Hebrew (the fine-tune's language detection is
degraded), no timestamps. Measured on an M5 Max against ten real Hebrew clips from
Google's FLEURS set (2.6 to 25 seconds):

| | whisper.cpp, ivrit.ai's own weights (Keet) | WhisperKit 1.1, a third-party Core ML conversion |
|---|---|---|
| Encoder, per dictation | about 135 ms (GPU) | about 220 ms (Neural Engine or GPU, the same) |
| Each token of text | about 1.6 ms | about 5.5 to 9 ms |
| A dictation, end to end | 165 to 460 ms, median 304 ms | 380 to 1,260 ms |
| Words | | Got "בחצר הכנסייה" ("in the church yard") wrong as "בחצרת נסיעה", "קברים" (graves) as "גברים" (men), "בלבד" as "מנו" |

The Core ML conversion made the same mistakes at int8 and fp16, so they come from the
conversion, not the quantization; whisper.cpp on ivrit.ai's own published file got those
words right. Beam search (5 beams) changed one clip of ten for the better and added 50 to 80 ms, so
Keet decodes greedily. Whisper writes Hebrew at about one token per two letters, which is
why a long Hebrew dictation costs more than its length suggests.

| Measurement | Result |
|---|---|
| First load after installing Keet (Metal compiles its shaders) | 16 to 22 s |
| Every load after that, plus a warm-up run | 0.6 to 1.5 s, after a 0.75 s checksum |
| Memory with Hebrew on | 1.84 GB (2.0 GB peak); setting the key to Off frees it |

Keet loads the Hebrew model after the English one at launch, so English is never kept
waiting, and runs one warm-up so the first Hebrew dictation is as fast as the rest.

While a Hebrew key is set, Keet also runs the model on a second of near silence every ten
minutes, unless it ran in the last five, and again when the key goes down after two idle
minutes. Without that, macOS swapped the model out on a busy Mac: with 2.0 GB of Keet in
swap, the first Hebrew dictation after about a day took 4 to 11 seconds, and the next one
0.15. The log line `hebrew model kept in memory` gives the time of each run.
Pressing the Hebrew key before it's ready beeps and shows a card saying how far the
download or load has got.

**The key.** A bare function key isn't a modifier: it reaches the app you're in (F12
jumps to a definition in VS Code) and repeats while held. So it isn't read by the
listen-only tap. Keet registers it as a hot key with `RegisterEventHotKey`, which takes
the key for itself and, measured on macOS 27, sends exactly one press and one release
however long it's held. The tap still sees the key and skips it. While it's held, Escape
cancels (and keeps a long dictation, as with the English key), other keys do nothing,
and the English key is ignored; the same holds the other way round. On a Mac keyboard
the F keys are brightness and volume unless you hold Fn or turn on "Use F1, F2, etc. keys
as standard function keys"; on other keyboards they're plain F keys. If the English key is
Fn (Globe), Fn plus an F key starts an English dictation first, so on a Mac keyboard use
the standard-function-keys setting instead. As with the English key, Keet won't start a
dictation while the cursor is in a password field.

**What's left out for Hebrew.** AI cleanup and the Dictionary are built for English
(filler words, English word lists, an English word spotter), so Hebrew dictations skip
both. Live words are skipped too: re-running Whisper several times a second would compete
with the final pass on the GPU. Very short recordings (under 0.3 s) come back empty
rather than risk Whisper inventing words.

### History

Dictations are stored in `~/Library/Application Support/Keet/history.json`: text, time,
the app it went to, recording length, key-release-to-text time, and whether it was
pasted, shown on the card, or cancelled with Escape, and its language. Up to 10,000 are kept. Turning off **Keep history on this Mac**
deletes the file and keeps entries in memory until Keet quits.

## Build it

```bash
git clone https://github.com/ZipLyne-Agency/keet.git
cd keet
scripts/fetch-model.sh            # about 615 MB, resumable, checksum-verified
swift test                        # tail rule tests
scripts/build-app.sh --install    # build, sign, copy to /Applications
open /Applications/Keet.app
```

`build-app.sh` builds with SwiftPM, assembles `Keet.app` (executable, `Info.plist`, an
icon drawn by `scripts/make-icon.swift`, FluidAudio's resource bundle), and signs it. Set
`KEET_SIGN_IDENTITY` to pick a certificate, or `-` for ad hoc.

If you fork Keet, change `CFBundleIdentifier` in `Resources/Info.plist`.

## Verify it

```bash
scripts/make-test-clips.sh ~/keet-clips      # 12 spoken sentences in 10 macOS voices
.build/release/keet-bench transcribe ~/keet-clips/*.wav
.build/release/keet-bench lastword ~/keet-clips
.build/release/keet-bench tail ~/keet-clips -60          # room noise dB, optional speech gain dB
.build/release/keet-bench mic 3              # needs microphone permission for your terminal
.build/release/keet-bench hebrew <dir>       # Hebrew model: latency, text, and a word error
                                             # rate when <dir> has a picks.tsv
```

Expected, on Apple Silicon: transcription in tens of milliseconds, 12 of 12 last words
kept in `lastword` for clips cut at the end of speech, and 12 of 12 kept in `tail`. The
clip in the robotic "Samantha" voice reading "Make sure the tests pass before you merge
it" comes out garbled in every variant; that's the voice, not the pipeline.

Per-dictation timings are in the system log:

```bash
/usr/bin/log show --last 10m --predicate 'subsystem == "agency.ziplyne.keet"'
```

Each dictation logs when the first audio arrived, the tail length, room noise,
threshold and peak levels, transcription time, cleanup time and outcome, and key release
to text. The separate release-to-paste measurement includes saving and writing the
clipboard and posting Command-V. History uses that measurement for pasted entries.
The receiving app decides when to display the result. Transcripts are never logged.

```bash
swift test                                   # tail rule and cleanup rule tests
.build/release/keet-bench cleanup ~/Library/Application\ Support/Keet/history.json
```

### Testing without talking

The app has switches for automated tests. They're environment variables, so they never
affect normal use:

| Variable | Effect |
|---|---|
| `KEET_TEST_AUDIO=<wav>` | Feed this file in real time instead of the microphone |
| `KEET_FAKE_TEXT=<text>` | Skip the model and insert this text |
| `KEET_SKIP_MODEL=1` | Don't load the model |
| `KEET_DEMO_CARD=<text>` | Show the Copy card at launch |
| `KEET_TEST_SCREEN=<n>` | Put the overlay on screen `n` |
| `KEET_SNAPSHOT=<dir>` | Render the window and the pill with sample data to PNGs and quit |
| `KEET_MIC_PROBE=<file>` | Record 3 seconds from every input device and write what the engine did (`KEET_PROBE_UID=<uid>` records one device with voice processing off, then on) |

`keet-bench noise <clips> [noise dB] [peak dB...]` gives word error rates by speech level.

`scripts/drive.swift` posts synthetic key events, for example
`swift scripts/drive.swift hold 61 2000` holds Right Option for two seconds. Test with a
key you aren't using for real dictation, and don't run synthetic keys while someone is
typing: the pasted text lands in whatever app has focus.

## Project layout

| Path | What it holds |
|---|---|
| `Sources/KeetCore/Transcriber.swift` | Loading, warming and running the model |
| `Sources/KeetCore/HebrewTranscriber.swift` | Downloading, loading and running the Hebrew model through whisper.cpp |
| `Sources/KeetCore/AudioRecorder.swift` | Sink-node capture, device selection, test injection |
| `Sources/KeetCore/AudioDevices.swift` | Listing input devices and watching for changes |
| `Sources/KeetCore/DictionaryScores.swift` | Core ML word-spotting scores and overlapping audio windows |
| `Sources/KeetCore/SpeechTail.swift` | Loudness tracking, noise floor, threshold, the tail rule |
| `Sources/KeetCore/Cleanup.swift` | AI cleanup and the rules that decide which edits are kept |
| `Sources/KeetCore/VocabularyGuard.swift` | Which of the Dictionary's word swaps are applied |
| `Sources/Keet/AppController.swift` | One dictation from key press to delivered text |
| `Sources/Keet/HotkeyMonitor.swift` | The event tap and bare-key rules, and the Hebrew hot key |
| `Sources/Keet/TextInserter.swift` | Focus detection, paste, clipboard restore |
| `Sources/Keet/Overlay.swift` | The pill and the Copy card |
| `Sources/Keet/MainWindow.swift` | The history and settings window |
| `Sources/Keet/HistoryStore.swift` | Saved dictations |
| `Sources/Keet/DictionaryStore.swift` | Your dictionary words |
| `Sources/Keet/StartSound.swift` | The start chime |
| `Sources/Keet/StatusMenu.swift` | The menu bar item |
| `Sources/keet-bench/` | Benchmarks and experiments |
| `Tests/KeetCoreTests/` | Tests for the tail rule, the cleanup rules and the dictionary guard |
| `scripts/` | Build, model download, icon, test clips, key driver |

## Troubleshooting

**Nothing happens when I hold the key.** Open the Keet window: the status chip and the
Permissions section show what's missing. Another app using the same key (Wispr Flow,
for example, also defaults to Option) will fire at the same time; quit it or pick a
different key in Settings.

**macOS keeps asking for permissions after I rebuild.** The build is signed ad hoc. Build
with a Developer ID or Apple Development certificate. To reset a stuck grant:
`tccutil reset Accessibility agency.ziplyne.keet` and `tccutil reset Microphone agency.ziplyne.keet`.

**The pill shows but nothing is typed, especially after waking the Mac.** Keet rebuilds
its microphone connection on its own now (see [Choosing a microphone](#choosing-a-microphone)).
If it still hears nothing, the card says so; quit and reopen Keet, and check the
microphone in Settings with TEST.

**The pill doesn't appear on one display.** If even other apps' floating windows are
hidden there, macOS's Spaces are out of sync, which can happen after displays are
disconnected and reconnected. Open Mission Control and remove extra desktops, or turn on
System Settings > Desktop & Dock > "Displays have separate Spaces" and log out and back in.

**The Copy card appears even though a text field had focus.** That app reports its text
field in a way Keet doesn't recognize. Open an issue with the app's name.

**The model download is slow.** Hugging Face's CDN throttles some networks.
`scripts/fetch-model.sh` fetches the big file in eight parallel, resumable pieces; run it
again to continue where it stopped.

**The Hebrew key does nothing, or changes the volume.** On a Mac keyboard, hold Fn with
the F key, or turn on System Settings > Keyboard > "Use F1, F2, etc. keys as standard
function keys". If Settings says another app already uses the key, pick a different one.
The first time, the key waits for the 1.6 GB download; `scripts/fetch-model.sh --hebrew`
fetches it in resumable pieces.

**AirPods sound bad while I dictate.** Bluetooth headsets switch to call quality while
their microphone is in use. Pick the Mac's built-in or a USB microphone in Settings.

## Known limits

- English and Hebrew, one language per key. A Hebrew dictation with English words in it
  gets them in Hebrew letters or Latin ones, as the Hebrew model chooses.
- AI cleanup needs Apple Intelligence and skips dictations over 100 words. It only
  removes fillers and repeats and fixes near-sounding words; it won't restructure a
  sentence or keep just the corrected half of "at five, no, at six".
- The live words are a preview of the last 14 seconds; the final text arrives when you
  let go. On a 4-minute dictation that final pass takes about 1.4 s.
- If you press Enter within a few hundred milliseconds of letting go, the Enter can reach
  the app before the paste does.
- Focus detection is a heuristic. It is tested in TextEdit, Finder and terminals; other
  apps rely on the rules above.

## Staying alive

Two things used to leave the dictation key dead until Keet was opened again.

**Audio device churn.** Booting a simulator, reconnecting a dock or switching outputs
fires a burst of device changes while formats are still settling. AVAudioEngine reports a
graph it can't build by raising an Objective-C exception ("Input HW format and tap format
not matching"), which Swift can't catch, so on 2026-11-08 one ended the app. Every engine
call now goes through `AudioRecorder.guarded`, backed by the `KeetObjC` target's
`KTCatchException`, which turns the exception into a thrown error; the next press simply
builds the graph again. Device changes are also coalesced: only the last change in a
half-second burst rebuilds. `keet-bench churn` rebuilds and starts the graph hundreds of
times for running while another process flips the microphone's sample rate.

**Nothing to bring it back.** Open at Login is a launchd agent
(`Contents/Library/LaunchAgents/agency.ziplyne.keet.agent.plist`, registered through
`SMAppService.agent`) with `KeepAlive` set to restart on an unsuccessful exit, so a crash is
reopened within a second while Quit leaves it quit. A copy opened from Finder hands over to
the agent and exits, so the running Keet is always the supervised one. Quitting skips
C++ static destructors with `_exit(0)` after saving: whisper.cpp's Metal backend aborts in
them, which made every Quit a crash and would have made the agent reopen it.
