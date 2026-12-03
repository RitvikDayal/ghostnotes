import argparse
import fcntl
import json
import logging
import os
import sys
import time
from logging.handlers import RotatingFileHandler
from pathlib import Path

from ghostnotes_worker import __version__, asr, audio, diarize, merge, moments, state, summarize
from ghostnotes_worker import format as fmt

LOG_DIR = Path.home() / "Library/Logs/GhostNotes"
CHANNEL_STATS_FILE = "channel_stats.json"
log = logging.getLogger("ghostnotes_worker")


def _silent_channels(meeting_dir: Path) -> set[str]:
    stats_path = meeting_dir / "work" / CHANNEL_STATS_FILE
    if not stats_path.exists():
        return set()
    stats = json.loads(stats_path.read_text())
    skip = set()
    for ch in ("system", "mic"):
        rms = stats.get(f"{ch}_rms")
        if rms is not None and rms < asr.SILENT_RMS:
            log.info("[%s] channel %s near-silent (rms=%s), skipping ASR", meeting_dir, ch, rms)
            skip.add(ch)
    return skip


def hf_cache_dir() -> Path:
    if os.environ.get("HF_HUB_CACHE"):
        return Path(os.environ["HF_HUB_CACHE"])
    return Path(os.environ.get("HF_HOME") or Path.home() / ".cache" / "huggingface") / "hub"


def hf_offline_if_cached(repos: list[str], cache: Path) -> bool:
    """Once every model is in the local cache, load without contacting Hugging Face at all."""
    weights = ("*.safetensors", "*.npz", "*.bin", "*.gguf")
    for repo in repos:
        snaps = cache / f"models--{repo.replace('/', '--')}" / "snapshots"
        # A download cut short leaves config files without weights; that must not force offline mode.
        if not snaps.is_dir() or not any(any(s.glob(w)) for s in snaps.iterdir() if s.is_dir() for w in weights):
            return False
    os.environ["HF_HUB_OFFLINE"] = "1"
    hub = sys.modules.get("huggingface_hub.constants")
    if hub is not None:  # read at import time, so set it there too if already imported
        hub.HF_HUB_OFFLINE = True
    return True


def _load_config():
    from ghostnotes_worker import config

    return config.load()


def _setup_logging() -> None:
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    handlers: list[logging.Handler] = [
        RotatingFileHandler(LOG_DIR / "worker.log", maxBytes=5 * 1024 * 1024, backupCount=3)
    ]
    if sys.stderr.isatty():  # the app sends stderr to its own file, where these lines would be duplicates
        handlers.append(logging.StreamHandler())
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s", handlers=handlers)


def process(meeting_dir: Path) -> int:
    """Exit codes per the app-worker contract: 0 done, 1 error, 3 another worker holds the meeting's lock."""
    return _locked(meeting_dir, _process)


def speakers(meeting_dir: Path) -> int:
    """Prints each speaker's name and longest line as JSON for the app's naming dialog. Same exit codes."""

    def run(meeting_dir: Path) -> int:
        try:
            listed = fmt.speaker_list(meeting_dir, state.load(meeting_dir), _load_config().my_name)
        except Exception:
            log.exception("[%s] could not list speakers", meeting_dir)
            return 1
        print(json.dumps(listed, ensure_ascii=False))
        return 0

    return _locked(meeting_dir, run)


def _locked(meeting_dir: Path, body) -> int:
    try:
        lock = open(meeting_dir / ".lock", "a")
    except OSError as exc:
        log.error("[%s] cannot open lock file: %s", meeting_dir, exc)
        return 1
    with lock:  # closing the file releases the flock
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            log.warning("[%s] another worker holds the lock, exiting", meeting_dir)
            return 3
        return body(meeting_dir)


def _process(meeting_dir: Path) -> int:
    try:
        st = state.load(meeting_dir)
    except (OSError, ValueError, TypeError) as exc:
        log.error("[%s] no readable status.json — cannot process: %s", meeting_dir, exc)
        return 1
    if st.stage == "error":  # retry: clear error, resume from next incomplete stage
        st.error, st.stage = None, state.next_stage(st) or "done"
    ctx: dict = {}
    try:
        cfg = _load_config()
        repos = [cfg.asr_model] + ([cfg.summary_model] if cfg.summary else [])
        if hf_offline_if_cached(repos, hf_cache_dir()):
            log.info("[%s] models cached: running offline", meeting_dir.name)
        while (stage := state.next_stage(st)) is not None:
            log.info("[%s] stage=%s starting", st.meeting, stage)
            t0 = time.monotonic()
            if stage == "split":
                res = audio.split(meeting_dir)
                if res.echo_bleed and "echo_bleed" not in st.degraded:
                    st.degraded.append("echo_bleed")
                stats_path = meeting_dir / "work" / CHANNEL_STATS_FILE
                stats_path.parent.mkdir(exist_ok=True)
                stats_path.write_text(json.dumps({"system_rms": res.system_rms, "mic_rms": res.mic_rms}))
            elif stage == "asr":
                asr.run(meeting_dir, cfg.asr_model, skip_channels=_silent_channels(meeting_dir), language=cfg.language)
                summarize.release_whisper()  # frees the model before diarization needs the memory
            elif stage == "diarize":
                silent = _silent_channels(meeting_dir)
                if "system" in silent and "mic" not in silent:
                    ctx["turns"] = diarize.run(meeting_dir, channel="mic")
                    if "single_channel" not in st.degraded:
                        st.degraded.append("single_channel")
                elif "system" in silent:
                    ctx["turns"] = []
                else:
                    ctx["turns"] = diarize.run(meeting_dir)
                if ctx["turns"] is None and "diarization" not in st.degraded:
                    st.degraded.append("diarization")
            elif stage == "merge":
                turns_ok = ctx.get("turns") is not None or (meeting_dir / "speakers.json").exists()
                merge.run(
                    meeting_dir,
                    cfg.my_name,
                    turns_available=turns_ok and "diarization" not in st.degraded,
                    mic_diarized="single_channel" in st.degraded,  # persisted, so a retry after diarize keeps it
                )
            elif stage == "summarize":
                (meeting_dir / fmt.SUMMARY_FILE).unlink(missing_ok=True)
                (meeting_dir / moments.CAPTIONS).unlink(missing_ok=True)
                if cfg.summary and summarize.run(meeting_dir, st, cfg.my_name, cfg.summary_model) is None:
                    if "summary" not in st.degraded:
                        st.degraded.append("summary")
            elif stage == "format":
                fmt.run(
                    meeting_dir,
                    st,
                    cfg.my_name,
                    cfg.known_speakers,
                    vault=cfg.vault_path,
                    people_folder=cfg.people_folder,
                    attachments_folder=cfg.attachments_folder,
                )
            state.mark_done(st, stage, time.monotonic() - t0)
            state.save(meeting_dir, st)
        for ch in ("system", "mic"):  # recording.wav stays, so a reprocess can split again
            (meeting_dir / "work" / f"{ch}.wav").unlink(missing_ok=True)
        log.info("[%s] done timings=%s degraded=%s", st.meeting, st.timings, st.degraded)
        return 0
    except Exception as exc:
        log.exception("[%s] pipeline failed", st.meeting)
        state.mark_error(st, str(exc))
        state.save(meeting_dir, st)
        return 1


def main() -> None:
    _setup_logging()
    parser = argparse.ArgumentParser(prog="ghostnotes-worker")
    parser.add_argument("--version", action="version", version=__version__)
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("process")
    p.add_argument("meeting_dir", type=Path)
    sp = sub.add_parser("speakers")
    sp.add_argument("meeting_dir", type=Path)
    sub.add_parser("preflight")
    args = parser.parse_args()
    if args.cmd == "process":
        sys.exit(process(args.meeting_dir))
    if args.cmd == "speakers":
        sys.exit(speakers(args.meeting_dir))
    from ghostnotes_worker.preflight import run as preflight_run

    sys.exit(preflight_run())
