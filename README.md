# GhostNotes

**Record your meetings on your Mac and get an Obsidian note with the summary, decisions, action items
and transcript. Nothing leaves your Mac.**

[![CI](https://github.com/RitvikDayal/ghostnotes/actions/workflows/ci.yml/badge.svg)](https://github.com/RitvikDayal/ghostnotes/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/RitvikDayal/ghostnotes)](https://github.com/RitvikDayal/ghostnotes/releases)
![macOS 14.4+](https://img.shields.io/badge/macOS-14.4%2B-blue)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-required-blue)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

Press ⌃⌥R, have the meeting, press ⌃⌥R again. GhostNotes records both sides of the call, works out
who said what, and writes the note into your Obsidian vault a few minutes later.

## Features

- **Both sides of any call.** Records your microphone and the Mac's audio, so it works with Zoom,
  Google Meet, Teams, Slack huddles, FaceTime, Webex and calls in any browser. No bot joins the call.
- **Runs on your Mac.** Transcription (Whisper), speaker separation and the summary all run locally
  on Apple Silicon. No account, no API key, no upload.
- **Structured notes.** Summary, decisions, action items as Obsidian tasks with owners, open
  questions and a timestamped transcript.
- **Knows the meeting.** Names the note after your calendar event and links attendees to their
  notes in your vault.
- **Offers to record.** When a call app starts using the microphone, GhostNotes asks whether to record.
- **Keeps the slides.** Saves a picture when a new slide or shared document appears, and puts the
  ones people talked about into the note.
- **Keeps what you type.** Anything you type under `## My notes` during the meeting is kept word
  for word and used for the summary.
- **Name the speakers.** Rename "Speaker A" from the menu bar, or in the note's properties in Obsidian.
- **Out of the way.** A small capsule around the notch shows the time and sound levels. GhostNotes
  asks macOS to leave its windows out of screen shares and recordings. That held in testing on
  macOS 15, but Apple doesn't guarantee it for every sharing app.
- **Hard to lose a recording.** Recordings cut off by a crash, a quit or a full disk come back at the
  next launch. It asks before stopping after long silence, and stops by itself if nobody answers.

## What a note looks like

```markdown
---
title: "Weekly sync"
date: 2026-12-01
recorded: "10:30"
duration: 32
attendees:
  - "[[People/maya-patel|Maya Patel]]"
speaker_a: "Maya Patel"
type: meeting
tags: [meeting]
---

# Weekly sync

## Summary
- Maya and Alex agreed the release date and who writes the release notes.

## Decisions
- Ship 1.4 on Friday, after the memory fix lands.

## Action items
- [ ] Send the release notes (Maya Patel, by Thursday)

## Transcript
**Maya Patel** (00:00:04): Let's start with the release date...
```

## Requirements

A Mac with Apple Silicon on macOS 14.4 or later, [Obsidian](https://obsidian.md) (or any folder of
Markdown files), [uv](https://docs.astral.sh/uv/), ffmpeg and the Xcode Command Line Tools. The
models take about 4 GB of disk and download on first use.

## Install

### From source (recommended)

```sh
xcode-select --install          # if you don't have the Command Line Tools
brew install uv ffmpeg
git clone https://github.com/RitvikDayal/ghostnotes.git
cd ghostnotes
make setup                      # Python environment for the worker
```

Then:

1. Create the settings file, then set `vault_path`, `meetings_folder`, `my_name` and `worker_dir`
   (the `worker/` folder of this clone) in it. Create the meetings folder in your vault too, if it
   isn't there yet.

   ```sh
   mkdir -p ~/Library/Application\ Support/GhostNotes
   cp config.example.yaml ~/Library/Application\ Support/GhostNotes/config.yaml
   ```

2. Create the local signing identity once ([docs/signing.md](docs/signing.md)). It keeps macOS
   permissions across updates.
3. Run `make install`. GhostNotes is installed to `~/Applications` and starts.
4. Allow Microphone, System Audio Recording, Calendar and Screen Recording when macOS asks. Screen
   Recording is only for slide pictures; macOS needs GhostNotes reopened after you allow it.

### Prebuilt app

Each [release](https://github.com/RitvikDayal/ghostnotes/releases) has a zip with the app, built by
CI. You still need the worker, so do the clone, `make setup` and config steps above, then unzip
`GhostNotes.app` into `~/Applications`.

The app is not notarized by Apple, so macOS blocks the first launch. Either open System Settings →
Privacy & Security and click **Open Anyway**, or run:

```sh
xattr -dr com.apple.quarantine ~/Applications/GhostNotes.app
```

Each new download has a new signature, so macOS asks for the microphone and other permissions again
after every update. Building from source avoids that.

## Using it

- **Start and stop:** ⌃⌥R, the menu bar icon, or **Record** when GhostNotes offers it. **Not Now**
  keeps it quiet until that app releases the microphone.
- **The capsule:** while recording, hover over it to stop, open the note, or type a quick note
  (added under `## My notes` with the meeting time).
- **Naming:** when you stop, the capsule asks for a name, filled in from the calendar. **Later**
  keeps the recording under Unsaved Recordings; no answer saves it after 5 minutes.
- **Forgot to stop?** After 2 minutes of silence on both sides it asks whether you're still in a
  meeting, and stops and saves after 10 more minutes without an answer. Closing the lid also stops
  and saves.
- **Speaker names:** Recent Meetings → a meeting → **Name Speakers…** shows each speaker's longest line
  with a box for their name. Or type names into the note's `speaker_a`, `speaker_b`… properties in
  Obsidian, then choose **Update Note**. Names you give are kept when the meeting is processed again.
- **Reprocess:** Recent Meetings → a meeting → **Reprocess** runs the whole pipeline again.

## Privacy

GhostNotes sends no telemetry or analytics. The app makes no network requests. The worker makes one
kind: on first use it downloads the speech-to-text and summary models from Hugging Face, then runs
offline. Recordings, transcripts and notes stay on your Mac. Slide pictures are taken only of the
meeting's own window, never of other tabs, chats or mail.

## Recording consent

Laws on recording conversations differ by country and state, and many require everyone on the call
to agree. GhostNotes doesn't announce itself and tries to stay out of screen shares, so telling people you
are recording is up to you.

## Settings

All in `~/Library/Application Support/GhostNotes/config.yaml`; see [config.example.yaml](config.example.yaml).

| Key | Default | Meaning |
|---|---|---|
| `vault_path`, `meetings_folder` | required | Where notes are written |
| `worker_dir` | required | The `worker/` folder of your clone |
| `my_name` | Me | Label for your own voice |
| `asr_model` | Whisper large-v3 turbo | Speech-to-text model |
| `language` | detected | Force a language, e.g. `en` or `hi` |
| `summary`, `summary_model` | on, Qwen3 4B | Local summary model; any mlx-lm chat model works |
| `people_folder` | `People` | Vault folder of person notes that attendees link to |
| `attachments_folder` | `_attachments/meetings` | Vault folder for slide pictures, one subfolder per meeting |
| `silence_prompt_seconds` | 120 | Silence before asking "still in a meeting?" |
| `silence_autostop_seconds` | 600 | Unanswered silence before stopping |
| `silence_threshold_db` | -42 | Level that counts as sound |
| `detect_meetings` | true | Offer to record when a call app uses the microphone |
| `create_note_at_start` | true | Create the note as soon as recording starts |
| `keep_audio_days` | 0 (forever) | Move older meetings' audio to the Trash |
| `screenshots` | true | Pictures of slides and shared documents |

## Where files live

- `~/Library/Application Support/GhostNotes/sessions/`: recordings in progress or not yet saved.
- `~/Library/Application Support/GhostNotes/meetings/`: one folder per meeting with its audio,
  transcript and summary. Audio is compressed once the note is written.
- Your vault gets the note and its slide pictures.
- Logs: `~/Library/Logs/GhostNotes/` (menu → Open Logs).

## Troubleshooting

**The other people are missing from the transcript.** macOS isn't giving GhostNotes the call audio.
**Solution:** System Settings → Privacy & Security → Screen & System Audio Recording, turn on
GhostNotes under System Audio Recording Only, then reopen it.

**No slide pictures.** **Solution:** System Settings → Privacy & Security → Screen & System Audio
Recording, turn on GhostNotes, then reopen it.

**macOS asks for permissions again after an update.** Expected with the prebuilt zip.
**Solution:** build from source with the signing identity from [docs/signing.md](docs/signing.md).

**The note never appeared.** The menu shows the error. **Solution:** check
`~/Library/Logs/GhostNotes/worker.log`, then Recent Meetings → the meeting → **Reprocess**.

**The first meeting takes a long time.** The models download on first use (about 4 GB). Later
meetings start right away.

## Uninstall

`make uninstall` quits GhostNotes and moves the app and its relaunch agent to the Trash. Recordings,
settings, logs and notes stay where they are. The script prints how to reset the permissions, and
[docs/signing.md](docs/signing.md) shows how to remove the signing identity.

## Contributing

Bug reports and pull requests are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md). How the app and
the worker fit together is in [docs/architecture.md](docs/architecture.md). Please report security
problems privately ([SECURITY.md](SECURITY.md)).

## Acknowledgments

GhostNotes is built on [mlx-whisper](https://github.com/ml-explore/mlx-examples) and
[mlx-lm](https://github.com/ml-explore/mlx-lm) by Apple's MLX team, [senko](https://pypi.org/project/senko/)
for speaker separation, OpenAI's [Whisper](https://github.com/openai/whisper) model and Alibaba's
[Qwen3](https://huggingface.co/Qwen) model.

## License

[MIT](LICENSE)
