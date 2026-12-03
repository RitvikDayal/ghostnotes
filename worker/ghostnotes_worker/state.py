import json
import os
import time
from dataclasses import dataclass, field, asdict, fields
from pathlib import Path

STAGES = ["split", "asr", "diarize", "merge", "summarize", "format"]
_FILE = "status.json"


@dataclass
class Status:
    meeting: str
    created: str
    stage: str = "split"
    completed: list[str] = field(default_factory=list)
    error: str | None = None
    degraded: list[str] = field(default_factory=list)
    timings: dict[str, float] = field(default_factory=dict)
    recorded_at: str | None = None
    duration_s: float | None = None
    note_path: str | None = None
    attendees: list[str] = field(default_factory=list)  # display names from the calendar event
    calendar_title: str | None = None


def init(meeting_dir: Path, meeting_name: str) -> Status:
    st = Status(meeting=meeting_name, created=time.strftime("%Y-%m-%dT%H:%M:%S"))
    save(meeting_dir, st)
    return st


def load(meeting_dir: Path) -> Status:
    raw = json.loads((meeting_dir / _FILE).read_text())
    known = {f.name for f in fields(Status)}
    return Status(**{k: v for k, v in raw.items() if k in known})


def save(meeting_dir: Path, st: Status) -> None:
    target = meeting_dir / _FILE
    tmp = target.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(asdict(st), indent=2))
    os.replace(tmp, target)


def next_stage(st: Status) -> str | None:
    for s in STAGES:
        if s not in st.completed:
            return s
    return None


def mark_done(st: Status, stage: str, seconds: float) -> None:
    # Later stages read this one's output, so they rerun (an old status.json can hold format without summarize).
    st.completed = [s for s in st.completed if STAGES.index(s) < STAGES.index(stage)] + [stage]
    st.timings[stage] = round(seconds, 2)
    nxt = next_stage(st)
    st.stage = nxt if nxt else "done"


def mark_error(st: Status, msg: str) -> None:
    st.stage, st.error = "error", msg
