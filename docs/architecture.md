# Architecture

GhostNotes has two parts. The **app** (Swift, menu bar) records and talks to you. The **worker**
(Python) turns a finished recording into a note. They share files in a per-meeting folder; the app
starts the worker as a separate process, one meeting at a time.

```mermaid
flowchart LR
    subgraph App["App (Swift)"]
        Rec[System audio tap + mic] --> WAV[recording.wav]
        Cal[Calendar lookup] --> Status[status.json]
        Moments[Key-moment capture] --> Pics[moments/]
    end
    subgraph Worker["Worker (Python)"]
        Split[split] --> ASR[asr] --> Diarize[diarize] --> Merge[merge] --> Summarize[summarize] --> Format[format]
    end
    WAV --> Split
    Status --> Split
    Pics --> Summarize
    Format --> Note[Obsidian note]
```

## Pipeline stages

| Stage | What it does |
|---|---|
| `split` | Splits the stereo recording into the system side (other people) and the mic side (you); detects echo of the speakers in the mic. |
| `asr` | Transcribes each side with Whisper (`mlx-whisper`), skipping a side that is silent. |
| `diarize` | Tells the other people apart with `senko`. A mic-only recording is diarized instead, and marked `single_channel`. |
| `merge` | Interleaves both sides into utterances and drops echoed words. |
| `summarize` | Writes summary, decisions, action items, open questions and speaker names with a local `mlx-lm` model. Owners and names the meeting doesn't support are dropped. |
| `format` | Renders the note, keeping your `## My notes` section, ticked tasks and speaker names. |

If a stage can't do its job (no diarization, no summary), the note is still written and the missing
part is listed under `degraded` in the note's properties.

## App-worker contract

- **Workspace:** `~/Library/Application Support/GhostNotes/meetings/<id>/`, where `<id>` is
  `YYYY-MM-DD-HHmm-<slug>`.
- **`recording.wav`:** stereo, 48 kHz, 16-bit. Left is system audio, right is the microphone.
- **`status.json`:** `meeting`, `created`, `stage`, `completed`, `error`, `degraded`, `timings`, plus
  `recorded_at` (local start time, ISO), `duration_s` and `note_path` (absolute path of the note).
  Optional, from the calendar: `attendees` (display names) and `calendar_title`.
- **Attendees** go into the note's `attendees:` property as `"[[<people_folder>/<firstname-lastname>|Name]]"`
  when that person's note exists in the vault (`people_folder` defaults to `People`), otherwise as the
  plain name.
- **Commands:**
  - `ghostnotes-worker process <workspace>` runs the next unfinished stages. Exit 0 means done,
    1 an error (the reason is in `status.json`), 3 that another worker holds `<workspace>/.lock`.
  - `ghostnotes-worker speakers <workspace>` prints each speaker's label, current name and longest
    line as JSON, for the naming dialog. Same exit codes.
- **The note** is written atomically to `note_path`. Text under `## My notes` in an existing note is
  kept up to the generated `## Transcript` heading.
- **Speaker names:** the note has one property per speaker (`speaker_a`, `speaker_b`, …).
  `speakers_rendered.json` holds the names last written there; a property you change differs from it
  and is copied to `speakers_user.json`, as are names saved from the app's dialog. Names in
  `speakers_user.json` win over later summaries.
- **Re-render:** the app marks every stage except `format` as done and queues the meeting, so only the
  note is rewritten.
- **Audio:** after a successful run the app compresses `recording.wav` to `recording.m4a` (AAC) and
  restores the WAV before a reprocess.
- **Key moments (optional):** `moments/moments.json` is a list of `{t, file, text}`: seconds from the
  start of the recording, a JPEG in `moments/`, and the text macOS read from it. The worker puts at
  most 12 in the note, picked by what was said while each was shown, and copies them to
  `<vault>/<attachments_folder>/<workspace id>/` (default `_attachments/meetings`).
