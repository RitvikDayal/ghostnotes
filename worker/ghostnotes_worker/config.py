import os
from dataclasses import dataclass, field
from pathlib import Path

import yaml

DEFAULT_PATH = Path.home() / "Library/Application Support/GhostNotes/config.yaml"
DEFAULT_ASR_MODEL = "mlx-community/whisper-large-v3-turbo"
DEFAULT_SUMMARY_MODEL = "mlx-community/Qwen3-4B-Instruct-2507-4bit"


@dataclass
class Config:
    vault_path: Path
    meetings_folder: str
    my_name: str
    asr_model: str
    known_speakers: list[str] = field(default_factory=list)
    # App-side only: the app reads this to know where to `uv run` the worker from. The worker
    # itself never uses it — kept here only so the shared config.yaml doesn't fail worker parsing.
    worker_dir: str | None = None
    language: str | None = None  # e.g. "en"; unset means detect per channel
    summary: bool = True
    summary_model: str = DEFAULT_SUMMARY_MODEL
    people_folder: str = "People"
    attachments_folder: str = "_attachments/meetings"  # key-moment pictures, one folder per meeting

    @property
    def meetings_dir(self) -> Path:
        return self.vault_path / self.meetings_folder


def load(path: Path | None = None) -> Config:
    # GHOSTNOTES_CONFIG points end-to-end tests at a throwaway vault.
    raw = yaml.safe_load((path or Path(os.environ.get("GHOSTNOTES_CONFIG") or DEFAULT_PATH)).read_text())
    return Config(
        vault_path=Path(raw["vault_path"]),
        meetings_folder=raw["meetings_folder"],
        my_name=raw.get("my_name", "Me"),
        asr_model=raw.get("asr_model", DEFAULT_ASR_MODEL),
        known_speakers=raw.get("known_speakers", []),
        worker_dir=raw.get("worker_dir"),
        language=raw.get("language"),
        summary=raw.get("summary", True),
        summary_model=raw.get("summary_model", DEFAULT_SUMMARY_MODEL),
        people_folder=raw.get("people_folder", "People"),
        attachments_folder=raw.get("attachments_folder", "_attachments/meetings"),
    )
