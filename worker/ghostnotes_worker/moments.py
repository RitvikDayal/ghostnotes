"""Key moments: which pictures the app kept from the meeting window go into the note, their captions,
and their copies in the vault. The app writes <workspace>/moments/moments.json: [{t, file, text}]."""

import json
import logging
import re
import shutil
from pathlib import Path

from ghostnotes_worker import format as fmt  # module, not names: format imports this module too
from ghostnotes_worker.merge import _drop_echo

log = logging.getLogger(__name__)

FOLDER = "moments"
INDEX = "moments.json"
CAPTIONS = "moment_captions.json"  # written by the summarize stage: {file: caption}
MAX_IN_NOTE = 12
# A picture replaced sooner was a transition. Times are when the app noticed the picture, up to two
# 2-second samples after it appeared, so 5 s here is roughly 7-9 s on screen.
MIN_SHOWN_S = 5.0
MIN_WORDS = 25  # said while it was shown, when nobody pointed at the screen
_POINTING = re.compile(
    r"\b(see|screen|slides?|shar(e|es|ed|ing)|showing|shows|look(ing)?|diagram|chart|graph|dashboard|demo|page|scroll|click)\b",
    re.IGNORECASE,
)


def load(meeting_dir: Path) -> list[dict]:
    """The app's pictures whose files exist, oldest first; [] when there are none or the index is unreadable."""
    folder = meeting_dir / FOLDER
    try:
        raw = json.loads((folder / INDEX).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    found = [
        m
        for m in raw
        if isinstance(m, dict)
        and isinstance(m.get("t"), (int, float))
        and isinstance(m.get("file"), str)
        and (folder / m["file"]).is_file()
    ]
    return sorted(found, key=lambda m: m["t"])


def spoken(meeting_dir: Path) -> list[tuple[float, str]]:
    """Every transcribed word with its start time, both sides, in time order; [] before transcription. Mic
    words that only repeat the other side through the speakers are dropped, as in the transcript."""
    try:
        transcript = json.loads((meeting_dir / "transcript.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    system = transcript.get("system", [])
    mic = _drop_echo(transcript.get("mic", []), system)
    return sorted((float(w[1]), str(w[0])) for w in [*system, *mic])


def select(moments: list[dict], words: list[tuple[float, str]], duration: float | None) -> list[dict]:
    """The pictures people talked about: shown for MIN_SHOWN_S or longer, with someone pointing at the screen
    or a good deal said meanwhile. The best MAX_IN_NOTE, back in time order, each with what was said.
    Word times, not utterance starts: one person presenting for minutes is a single utterance."""
    picked = []
    for i, m in enumerate(moments):
        t = m["t"]
        if duration and t >= duration:  # in the silent tail cut off after an automatic stop
            continue
        end = moments[i + 1]["t"] if i + 1 < len(moments) else (duration or t + 60)
        if end - t < MIN_SHOWN_S:
            continue
        said = " ".join(text for start, text in words if t - 5 <= start < min(end, t + 180))
        count = len(said.split())
        pointing = len(_POINTING.findall(said))
        if not pointing and count < MIN_WORDS:
            continue
        score = 3 * min(pointing, 5) + min(count, 300) / 50 + min(end - t, 300) / 60
        picked.append({**m, "said": said, "score": score})
    best = sorted(picked, key=lambda m: -m["score"])[:MAX_IN_NOTE]
    return sorted(best, key=lambda m: m["t"])


def _fallback(m: dict) -> str:
    first = next((line.strip() for line in m.get("text", "").splitlines() if line.strip()), "")
    return first[:100]


def captions(llm, picked: list[dict]) -> dict[str, str]:
    """One short caption per picture from the local model; the first line of its text when the reply is unusable."""
    items = [
        {"id": str(i), "time": fmt.ts(m["t"]), "on_screen": m.get("text", "")[:600], "said": m["said"][:800]}
        for i, m in enumerate(picked, 1)
    ]
    prompt = (
        "Each item is a picture of what was on screen during a meeting: the text read off it and what was said "
        "while it was shown. For each, write one caption of at most 15 words saying what it shows and why it "
        "came up, in English, using only that text and speech.\n"
        f"<items>\n{json.dumps(items, ensure_ascii=False, indent=1)}\n</items>\n"
        'Reply with only a JSON object mapping each id to its caption, like {"1": "..."}.'
    )
    reply = {}
    try:
        text = llm(prompt)
        start = text.index("{")
        obj, _ = json.JSONDecoder().raw_decode(text, start)
        reply = obj if isinstance(obj, dict) else {}
    except ValueError as exc:
        log.info("caption reply unparseable (%s); using the text on screen", exc)
    out = {}
    for i, m in enumerate(picked, 1):
        c = reply.get(str(i))
        out[m["file"]] = c.strip()[:160] if isinstance(c, str) and c.strip() else _fallback(m)
    return out


def for_note(meeting_dir: Path, picked: list[dict], base: Path, folder: str) -> list[dict]:
    """Copies the pictures to <base>/<folder>/<meeting id>/ and returns what the note shows for each. The
    meeting id is unique where a note name is not (a deleted note's name is reused). Copies already there
    are kept; nothing in the vault is deleted."""
    if not picked:
        return []
    try:
        caps = json.loads((meeting_dir / CAPTIONS).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        caps = {}
    dest = base / folder / meeting_dir.name
    dest.mkdir(parents=True, exist_ok=True)
    shown = []
    for m in picked:
        src = meeting_dir / FOLDER / m["file"]
        target = dest / m["file"]
        if not target.exists() or target.stat().st_size != src.stat().st_size:
            shutil.copy2(src, target)
        caption = caps.get(m["file"]) if isinstance(caps.get(m["file"]), str) else None
        shown.append(
            {
                "ts": fmt.ts(m["t"]),
                "caption": (caption or _fallback(m)).replace("\n", " "),
                "embed": f"![[{target.relative_to(base).as_posix()}|640]]",
            }
        )
    return shown
