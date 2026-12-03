# Contributing to GhostNotes

Thanks for helping. Bug reports, fixes and small improvements are all welcome. For a larger change,
open an issue first so we can agree on the approach before you spend time on it.

## Ground rules

- **Everything stays on the Mac.** GhostNotes never sends audio or text to an online service, and
  changes that would are out of scope.
- **Never share real meetings.** Don't put recordings, transcripts or notes of real meetings in
  issues, pull requests or test fixtures. Use made-up text, or macOS voices (`say`) for audio.
- **Keep GhostNotes out of screen shares.** Any new window sets `sharingType = .none`.

## Setup

You need an Apple Silicon Mac on macOS 14.4 or later, the Xcode Command Line Tools,
[uv](https://docs.astral.sh/uv/) and ffmpeg (`brew install uv ffmpeg`).

```sh
git clone https://github.com/RitvikDayal/ghostnotes.git
cd ghostnotes
make setup        # worker environment
make test         # worker tests
make test-app     # app tests
make lint         # ruff
```

`make install` builds, signs and installs the app to `~/Applications`; the one-time signing
identity is in [docs/signing.md](docs/signing.md).

Two modes help when working on the app:

- `make selftest` records 8 seconds while macOS speaks and prints both sides' sound levels, so you
  can check capture without a real call.
- `open -n ~/Applications/GhostNotes.app --args --island-demo 4` walks the capsule through every
  state, 4 seconds each, with screen capture allowed so you can take screenshots.

## Layout

- `app/`: the menu bar app (Swift, compiled with `swiftc`; no Xcode project).
- `worker/`: the Python pipeline that turns a recording into a note.
- `docs/architecture.md`: how the two talk to each other, and the files they share.

## Pull requests

- Keep each pull request to one change, with tests for new logic.
- Comments explain why, not what; keep them short.
- Run `make test`, `make test-app` and `make lint` before you push. CI runs them too.
- Add a line under `## [Unreleased]` in `CHANGELOG.md` for anything a user would notice.

## Code of conduct

This project follows the [Contributor Covenant](CODE_OF_CONDUCT.md). By taking part you agree to it.
