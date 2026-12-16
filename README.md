# Keet

Push-to-talk dictation for the Mac that runs entirely on your machine. Hold **Left
Option**, talk, let go, and the text appears wherever your cursor is. Nothing you say
leaves the Mac.

Keet transcribes with NVIDIA's **Parakeet Unified 0.6B** (English) on the Apple Neural
Engine, through [FluidAudio](https://github.com/FluidInference/FluidAudio). Transcribing a
few seconds of speech takes 30 to 70 ms on an M5 Max. Keet prepares the microphone before you press the key. Compatible built-in and USB inputs use Core Audio directly. Other inputs use AVAudioEngine. Both stop capturing between holds.

- **Hold to talk.** A pill at the bottom of the screen shows a live waveform (and,
  optionally, the words as you say them).
- **Talk for as long as you like.** A bumped key or a click can't end a long dictation,
  and even Escape keeps what you said (in History, unpasted).
- **Protection for the last word.** Keet keeps listening for a moment after you let go,
  but only while you're still finishing a word. See [how](docs/REMAKE.md#the-tail-why-the-last-word-never-gets-cut).
- **No text field? No lost words.** If nothing can take text, Keet copies your dictation and shows it in the bottom left.
- **Everything you've said, in one place.** The Keet window keeps your history with search,
  copy, paste-into-the-last-app, and export.
- **A dictionary for your words.** Names, companies and jargon get spelled your way
  (ZipLyne, not "zip line").
- **AI cleanup, on the Mac.** Apple's on-device model drops "um", filler "like" and
  repeated words. Strict rules keep only those edits, so it can't change what you meant.
  Keet removes simple hesitations and doubled articles locally. Only edits that need context wait for the model. It needs Apple Intelligence (macOS 26 or later).
  See [how](docs/REMAKE.md#ai-cleanup).
- **Your choice of microphone**, with an input volume slider and a live level test.
- **Hebrew on its own key.** Pick a function key (F12, say) in Settings and hold it to
  dictate in Hebrew. Keet runs ivrit.ai's Hebrew Whisper Turbo on the Mac's GPU through
  whisper.cpp; on [ivrit.ai's leaderboard](https://huggingface.co/spaces/ivrit-ai/hebrew-transcription-leaderboard)
  it is level with the best cloud service. A few seconds of Hebrew take about 0.2 to
  0.35 s. The model (1.6 GB) downloads the first time you pick a key.
  See [how](docs/REMAKE.md#hebrew).
- **Speakers go quiet while you talk.** Whatever the Mac is playing (a video, music, an
  app in a simulator) is muted after the start chime and back the moment you stop, so it
  can't leak into the mic. Headphones and Bluetooth are left alone.

## Requirements

- A Mac with Apple Silicon (M1 or later) on macOS 15 Sequoia or later
- Xcode 26 or later to build it
- About 615 MB of disk for the speech model, and 1.6 GB more if you turn on Hebrew
- For AI cleanup: macOS 26 or later with Apple Intelligence turned on (optional)

Built and measured on a MacBook Pro with M5 Max running macOS 27 and Xcode 27.

## Install

```bash
git clone https://github.com/ZipLyne-Agency/keet.git
cd keet
scripts/fetch-model.sh           # optional: Keet also downloads the model on first launch
                                 # add --dictionary to fetch the Dictionary's model too,
                                 # --hebrew for the Hebrew model
scripts/build-app.sh --install   # builds, signs, copies to /Applications
open /Applications/Keet.app
```

On first launch macOS asks for two permissions. **Microphone** lets Keet hear you
while you hold the key. **Accessibility** lets it see the key and paste the text.
The Keet window shows whether both are granted.

If you have an Apple Developer ID or Apple Development certificate, `build-app.sh`
signs with it, and macOS remembers the permissions across rebuilds. Without one it
signs ad hoc, and macOS asks again after every rebuild.

## Using it

| Action | What happens |
|---|---|
| Hold Left Option and talk | The pill appears, follows your voice, and counts how long you've talked |
| Hold your Hebrew key and talk | The same, in Hebrew (set the key under Settings > Hebrew key; on a Mac keyboard hold Fn with it) |
| Let go | The text is pasted where your cursor is |
| Escape while holding | Cancels; after 2 seconds of talking, the text is kept in History instead of pasted |
| Option + another key, or a click, in the first 0.6 s | Treated as a normal shortcut, never a dictation |
| Let go with no text field focused | Keet copies the text and shows a card in the bottom left |

Open the window from the menu bar icon (or launch Keet again) to see your history and
change the dictation key, microphone, and settings. If you switch apps after release or Keet can’t confirm a text field, the
transcript stays on your clipboard. Use Command-V to paste it or Copy Again on the card.
Ordinary pastes restore your previous clipboard.

## Privacy

Audio is never written to disk and never leaves the Mac. AI cleanup runs on Apple's
on-device model, so text doesn't leave the Mac either. Transcripts are kept in
`~/Library/Application Support/Keet/history.json` so you can find them later; turn off
**Keep history on this Mac** in Settings to keep them only until Keet quits. Logs record
timings and levels, never what you said.

## Documentation

- **[docs/REMAKE.md](docs/REMAKE.md)**: the full rebuild guide. What you need, the exact
  model and files, how a dictation flows, every design decision with the measurements
  behind it, and troubleshooting.
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md): dependency and model licenses.

## License

Keet is MIT licensed. The speech model is not part of this repository and has its own
licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
