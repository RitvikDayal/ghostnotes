import json
import os
import re
from datetime import datetime
from importlib.resources import files
from pathlib import Path

import yaml
from jinja2 import Template

from ghostnotes_worker import moments
from ghostnotes_worker.state import Status

MY_NOTES = "## My notes"
SUMMARY_FILE = "summary.json"  # written by the summarize stage


def _label(speaker: str, my_name: str, known: list[str], vault: Path | None, people_folder: str) -> str:
    """Bold speaker name, linked to their person note only when that note exists (no dead links)."""
    if speaker == my_name or speaker in known:
        return f"**{_attendee(speaker, vault, people_folder)}**"
    return f"**{speaker}**"


def _task_text(line: str) -> str:
    """The task without its trailing "(owner, due)", so a renamed owner does not untick it."""
    return re.sub(r"\s*\([^()]*\)\s*$", "", line).strip()


def _ticked(note: Path) -> set[str]:
    """Tasks already ticked in the existing note, so a reprocess or re-render does not untick them."""
    if not note.exists():
        return set()
    text = note.read_text(encoding="utf-8")
    return {_task_text(m.group(1)) for m in re.finditer(r"^- \[[xX]\] (.+)$", text, re.M)}


def speaker_key(label: str) -> str:
    """`Speaker A` -> `speaker_a`: one plain property per speaker, which Obsidian's Properties panel can edit."""
    return label.lower().replace(" ", "_")


def _note_speakers(note: Path, labels: list[str]) -> dict | None:
    """Speaker names in the existing note's frontmatter (label → name or None), if any: the
    `speaker_a:` properties, or the nested `speakers:` mapping that notes had before them."""
    if not note.exists():
        return None
    m = re.match(r"---\n(.*?)\n---\n", note.read_text(encoding="utf-8"), re.S)
    try:
        meta = yaml.safe_load(m.group(1)) if m else None
    except yaml.YAMLError:
        return None
    if not isinstance(meta, dict):
        return None
    nested = meta.get("speakers")
    found = {str(k): v for k, v in nested.items()} if isinstance(nested, dict) else {}
    found.update({label: meta[speaker_key(label)] for label in labels if speaker_key(label) in meta})
    return {k: (str(v).strip() or None) if v else None for k, v in found.items()} if found else None


def _read_json(path: Path) -> dict:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def _user_corrections(meeting_dir: Path, note: Path, labels: list[str]) -> dict:
    """Names the user gave: typed into the frontmatter (entries that differ from what was last written
    there) or saved from the app's dialog. Kept in the workspace, so they win over every later summary.
    A cleared name is stored as None."""
    user = _read_json(meeting_dir / SPEAKERS_USER)
    rendered = _read_json(meeting_dir / SPEAKERS_RENDERED)
    in_note = _note_speakers(note, labels)
    if in_note is not None and rendered:
        for label, name in in_note.items():
            if name != rendered.get(label):
                user[label] = name
                rendered[label] = name  # taken in once, so a later save from the app's dialog wins over it
        (meeting_dir / SPEAKERS_USER).write_text(json.dumps(user, ensure_ascii=False), encoding="utf-8")
        (meeting_dir / SPEAKERS_RENDERED).write_text(json.dumps(rendered, ensure_ascii=False), encoding="utf-8")
    return user


def _labels(utts: list, my_name: str) -> list[str]:
    return sorted({s for s, _, _ in utts if s != my_name})


def speaker_names(meeting_dir: Path, st: Status, note: Path, my_name: str, labels: list[str]) -> dict:
    """Name per speaker label: the summary's match, overridden by the names the user gave."""
    summary = _read_json(meeting_dir / SUMMARY_FILE)
    names = {**summary.get("speakers", {}), **_user_corrections(meeting_dir, note, labels)}
    single_channel = "single_channel" in st.degraded
    # On a single-channel recording the recorder is one of the labels; their full name ("Alex Rivera")
    # is written as my_name so it links to their note. Remote speakers are never turned into the recorder.
    return {
        label: my_name if single_channel and n.split()[0].lower() == my_name.lower() else n
        for label, n in names.items()
        if n and n.split() and label in labels
    }


def speaker_list(meeting_dir: Path, st: Status, my_name: str) -> list[dict]:
    """Each speaker's current name and longest line, for the app's naming dialog."""
    utts = json.loads((meeting_dir / "work" / "utterances.json").read_text(encoding="utf-8"))
    labels = _labels(utts, my_name)
    names = speaker_names(meeting_dir, st, note_path(meeting_dir, st), my_name, labels)
    out = []
    for label in labels:
        _, start, text = max((u for u in utts if u[0] == label), key=lambda u: len(u[2]))
        sample = text if len(text) <= 120 else text[:119] + "…"
        out.append({"label": label, "name": names.get(label), "sample": f"({ts(start)}) {sample}"})
    return out


def _named(text: str, names: dict) -> str:
    """Speaker labels in model-written text replaced by the names they were matched to."""
    for label, name in names.items():
        text = re.sub(rf"\b{re.escape(label)}\b", name, text)
    return text


def _action_lines(summary: dict | None, ticked: set[str], names: dict) -> list[dict]:
    ticked = {_named(t, names) for t in ticked}
    lines = []
    for a in (summary or {}).get("action_items", []):
        meta = [names.get(m, m) for m in (a.get("owner"), a.get("due")) if m]
        task = _named(a["task"], names)
        lines.append({"text": task + (f" ({', '.join(meta)})" if meta else ""), "done": task.strip() in ticked})
    return lines


def ts(seconds: float) -> str:
    s = int(seconds)
    return f"{s // 3600:02d}:{s % 3600 // 60:02d}:{s % 60:02d}"


TRANSCRIPT = "## Transcript"
SPEAKERS_RENDERED = "speakers_rendered.json"  # the names last written into the note's frontmatter
SPEAKERS_USER = "speakers_user.json"  # names the user typed there; they outlive later summaries


def my_notes(note: Path) -> str | None:
    """The `## My notes` section of an existing note, verbatim, up to the generated `## Transcript`
    heading (or the end of the file). Headings the user writes inside it are part of it."""
    if not note.exists():
        return None
    lines = note.read_text(encoding="utf-8").splitlines(keepends=True)
    for i, line in enumerate(lines):
        if line.strip() == MY_NOTES:
            end = next((j for j in range(i + 1, len(lines)) if lines[j].strip() == TRANSCRIPT), len(lines))
            return "".join(lines[i:end]).rstrip("\n")
    return None


def _attendee(name: str, vault: Path | None, people_folder: str) -> str:
    """Wikilink to the person's note when <vault>/<people_folder>/<firstname-lastname>.md exists, else the name."""
    slug = name.lower().replace(" ", "-")
    if vault is not None and (vault / people_folder / f"{slug}.md").is_file():
        return f"[[{people_folder}/{slug}|{name}]]"
    return name


def note_path(meeting_dir: Path, st: Status) -> Path:
    return Path(st.note_path) if st.note_path else meeting_dir / f"{st.meeting}.md"


def run(
    meeting_dir: Path,
    st: Status,
    my_name: str,
    known_speakers: list[str],
    vault: Path | None = None,
    people_folder: str = "People",
    attachments_folder: str = "_attachments/meetings",
) -> Path:
    utts = json.loads((meeting_dir / "work" / "utterances.json").read_text(encoding="utf-8"))
    note = note_path(meeting_dir, st)
    template = Template(files("ghostnotes_worker").joinpath("templates/meeting.md.j2").read_text())
    start = datetime.fromisoformat(st.recorded_at or st.created)
    summary_file = meeting_dir / SUMMARY_FILE
    summary = json.loads(summary_file.read_text(encoding="utf-8")) if summary_file.exists() else None
    labels = _labels(utts, my_name)
    names = speaker_names(meeting_dir, st, note, my_name, labels)
    known = [*known_speakers, *names.values()]
    if summary:
        for key in ("summary", "decisions", "open_questions"):
            summary[key] = [_named(t, names) for t in summary.get(key, [])]
    picked = moments.select(moments.load(meeting_dir), moments.spoken(meeting_dir), st.duration_s)
    key_moments = moments.for_note(meeting_dir, picked, vault or note.parent, attachments_folder)
    rendered = template.render(
        title=json.dumps(st.meeting, ensure_ascii=False),  # a JSON string is a valid YAML double-quoted scalar
        meeting_name=st.meeting,
        attendees=[json.dumps(_attendee(a, vault, people_folder), ensure_ascii=False) for a in st.attendees],
        date=start.date().isoformat(),
        recorded=start.strftime("%H:%M") if st.recorded_at else None,
        duration=max(1, round(st.duration_s / 60)) if st.duration_s else None,
        degraded=st.degraded,
        summary=summary,
        actions=_action_lines(summary, _ticked(note), names),
        speakers=[
            (speaker_key(label), json.dumps(names[label], ensure_ascii=False) if label in names else None)
            for label in labels
        ],
        key_moments=key_moments,
        my_notes=my_notes(note),
        utterances=[
            {"label": _label(names.get(s, s), my_name, known, vault, people_folder), "ts": ts(start), "text": text}
            for s, start, text in utts
        ],
    )
    note.parent.mkdir(parents=True, exist_ok=True)
    tmp = note.with_name(note.name + ".tmp")
    tmp.write_text(rendered, encoding="utf-8")
    os.replace(tmp, note)
    written = {label: names.get(label) for label in labels}
    (meeting_dir / SPEAKERS_RENDERED).write_text(json.dumps(written, ensure_ascii=False), encoding="utf-8")
    return note
