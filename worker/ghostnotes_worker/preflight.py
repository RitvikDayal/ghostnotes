import os
import shutil


def run() -> int:
    try:
        from ghostnotes_worker import config

        cfg = config.load()
        if not shutil.which("ffmpeg"):
            print("FAIL: ffmpeg not on PATH — brew install ffmpeg")
            return 1
        import mlx_whisper  # noqa: F401
        import senko  # noqa: F401

        if not cfg.meetings_dir.is_dir():
            print(f"FAIL: meetings dir missing: {cfg.meetings_dir}")
            return 1
        if not os.access(cfg.meetings_dir, os.W_OK):
            print(f"FAIL: meetings dir not writable: {cfg.meetings_dir}")
            return 1
        print("OK")
        return 0
    except Exception as exc:
        print(f"FAIL: {exc}")
        return 1
