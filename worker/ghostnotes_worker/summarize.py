import gc
import json
import logging
import re
import sys
from pathlib import Path

from ghostnotes_worker import format as fmt
from ghostnotes_worker import moments
from ghostnotes_worker.state import Status

log = logging.getLogger(__name__)

# Measured with the 4-bit Qwen3 4B: 5.1 GB peak at 16k prompt tokens, 6.3 GB at 24k, 7.5 GB at 32k.
CHUNK_TOKENS = 24000
MAX_OUTPUT_TOKENS = 2000
MAX_BULLETS = 8
_PLACEHOLDERS = {"", "null", "none", "unknown", "n/a", "na", "tbd", "unassigned"}

_SHAPE = (
    '{"summary": ["3 to 8 short bullets"], "decisions": ["..."], '
    '"action_items": [{"task": "...", "owner": "name or null", "due": "deadline or null"}], '
    '"open_questions": ["..."], "speakers": {"Speaker A": "name or null"}}'
)
_RULES = f"""Reply with only a JSON object of this shape, no other text:
{_SHAPE}
Rules:
- Write in English, even where people speak Hindi or mix Hindi and English.
- An owner is the person who said they would do it: their name if it appears above, else their speaker label.
  Use null when it is unclear who will do it.
- A due date must be copied as it was said (for example "by Friday"); otherwise null. Never guess one.
- speakers: for each speaker label (Speaker A, Speaker B, ...), that person's name only when the transcript
  makes it clear: they introduce themselves, or are addressed by name and answer. Spell names as written under
  Invited or as the recorder's name. Use null when unsure; a wrong name is worse than none.
- Use an empty list when there is nothing for a key."""
_STRICT = "\n\nYour last reply could not be parsed. Reply with only the JSON object: no prose, no code fences."


class _MLX:
    def __init__(self, repo: str):
        from mlx_lm import load

        self.model, self.tokenizer = load(repo)

    def count(self, text: str) -> int:
        return len(self.tokenizer.encode(text))

    def __call__(self, prompt: str) -> str:
        from mlx_lm import generate
        from mlx_lm.sample_utils import make_sampler

        chat = self.tokenizer.apply_chat_template([{"role": "user", "content": prompt}], add_generation_prompt=True)
        return generate(
            self.model, self.tokenizer, chat, max_tokens=MAX_OUTPUT_TOKENS, sampler=make_sampler(temp=0.2, top_p=0.8)
        )


def release_whisper() -> None:
    """Drop mlx_whisper's cached model, if this process loaded one, before the LLM takes the memory."""
    holder = sys.modules.get("mlx_whisper.transcribe")
    if holder is None:
        return
    holder.ModelHolder.model = holder.ModelHolder.model_path = None
    gc.collect()
    import mlx.core as mx

    mx.clear_cache()


def _strings(value) -> list[str]:
    items = value if isinstance(value, list) else []
    return [" ".join(s.split()) for s in items if isinstance(s, str) and s.strip()]


def _optional(value) -> str | None:
    text = " ".join(value.split()) if isinstance(value, str) else ""
    return None if text.lower() in _PLACEHOLDERS else text


def parse(reply: str) -> dict:
    """The first JSON object in reply that carries a summary list, normalised; ValueError if there is none."""
    decoder = json.JSONDecoder()
    for m in re.finditer(r"\{", reply):  # the outermost object starts first, so inner ones are never reached
        try:
            obj, _ = decoder.raw_decode(reply, m.start())
        except ValueError:
            continue
        if isinstance(obj, dict) and isinstance(obj.get("summary"), list):
            break
    else:
        raise ValueError("no JSON object with a summary list in the reply")
    actions = []
    for a in obj.get("action_items") if isinstance(obj.get("action_items"), list) else []:
        a = {"task": a} if isinstance(a, str) else a
        if isinstance(a, dict) and _optional(a.get("task")):
            actions.append(
                {"task": _optional(a["task"]), "owner": _optional(a.get("owner")), "due": _optional(a.get("due"))}
            )
    speakers = obj.get("speakers") if isinstance(obj.get("speakers"), dict) else {}
    return {
        "summary": _strings(obj["summary"])[:MAX_BULLETS],
        "decisions": _strings(obj.get("decisions")),
        "action_items": actions,
        "open_questions": _strings(obj.get("open_questions")),
        "speakers": {str(k): _optional(v) for k, v in speakers.items()},
    }


def _said(name: str, text: str) -> bool:
    return re.search(rf"(?<!\w){re.escape(name.lower())}(?!\w)", text.lower()) is not None


def check_speakers(
    result: dict, labels: list[str], my_name: str, attendees: list[str], text: str, single_channel: bool = False
) -> dict:
    """Keep a speaker name only when it is heard: said in the meeting as a whole word (an invitee by
    first name counts). The recorder's name only fits a label on a single-channel recording, where
    the recorder is one of the labelled voices. No two labels may share a name."""
    invited = {a.lower() for a in attendees}

    def supported(name: str) -> bool:
        if name.split()[0].lower() == my_name.lower():
            return single_channel
        return _said(name, text) or (name.lower() in invited and _said(name.split()[0], text))

    named = {
        label: name
        for label, name in (result.get("speakers") or {}).items()
        if name and name.split() and label in labels and supported(name)
    }
    taken = [n.lower() for n in named.values()]
    result["speakers"] = {label: n for label, n in named.items() if taken.count(n.lower()) == 1}
    return result


def _ask(llm, prompt: str) -> dict:
    try:
        return parse(llm(prompt))
    except ValueError as exc:
        log.info("summary reply unparseable (%s), retrying once", exc)
        return parse(llm(prompt + _STRICT))


def _budget(llm, header: str) -> int:
    """Transcript tokens per chunk: the header and your notes travel with every chunk, so they come out of it."""
    return max(CHUNK_TOKENS // 2, CHUNK_TOKENS - llm.count(header))


def _chunks(lines: list[str], count, budget: int) -> list[str]:
    """Consecutive lines packed up to budget tokens; a single longer line still gets a chunk of its own."""
    chunks: list[list[str]] = [[]]
    used = 0
    for line in lines:
        n = count(line)
        if chunks[-1] and used + n > budget:
            chunks.append([])
            used = 0
        chunks[-1].append(line)
        used += n
    return ["\n".join(c) for c in chunks]


def drop_invented(result: dict, text: str, allowed: set[str], invited: list[str] = ()) -> dict:
    """Null an owner or due date the meeting does not support. An owner must be the recorder, a speaker
    label, a matched speaker name, said in the meeting as a whole word, or an invitee addressed by first
    name; a due date must be said."""
    allowed_lower = {a.lower() for a in allowed}
    invited_lower = {i.lower() for i in invited}

    def heard(owner: str) -> bool:
        if owner.lower() in allowed_lower or _said(owner, text):
            return True
        return owner.lower() in invited_lower and _said(owner.split()[0], text)

    for a in result.get("action_items", []):
        owner, due = a.get("owner"), a.get("due")
        if owner and not heard(owner):
            log.info("summary: dropping owner %r, not heard in the meeting", owner)
            a["owner"] = None
        # "by Friday" counts when the meeting said "Friday"
        if due and not _said(re.sub(r"^(by|on|before|until) ", "", due.lower()), text):
            log.info("summary: dropping due date %r, not said in the meeting", due)
            a["due"] = None
    return result


def _caption_moments(meeting_dir: Path, st: Status, llm) -> None:
    """Captions for the key-moment pictures the note will show; a failure only costs the captions."""
    try:
        picked = moments.select(moments.load(meeting_dir), moments.spoken(meeting_dir), st.duration_s)
        if picked:
            caps = moments.captions(llm, picked)
            (meeting_dir / moments.CAPTIONS).write_text(
                json.dumps(caps, ensure_ascii=False, indent=1), encoding="utf-8"
            )
    except Exception as exc:
        log.warning("key-moment captions failed: %s", exc)


def run(meeting_dir: Path, st: Status, my_name: str, model: str, llm=None) -> dict | None:
    """The summary, saved to <workspace>/summary.json when anything was said; None if none came out (caller degrades)."""
    try:
        utts = json.loads((meeting_dir / "work" / "utterances.json").read_text(encoding="utf-8"))
        if not utts:  # the model would only have the title to make things up from
            return {"summary": [], "decisions": [], "action_items": [], "open_questions": [], "speakers": {}}
        notes = fmt.my_notes(fmt.note_path(meeting_dir, st))
        lines = [f"[{fmt.ts(start)}] {speaker}: {text}" for speaker, start, text in utts]
        header = f"Meeting: {st.meeting}\n"
        if st.calendar_title:
            header += f"Calendar event: {st.calendar_title}\n"
        if st.attendees:
            header += f"Invited: {', '.join(st.attendees)}\n"
        if any(speaker == my_name for speaker, _, _ in utts):
            header += f"{my_name} recorded it; lines labelled {my_name} are theirs.\n"
        else:  # single-channel recordings label every voice Speaker A, B, ...
            header += f"{my_name} recorded it and is one of the speakers, but the labels do not say which.\n"
        if notes:
            header += f"\n{my_name}'s own notes from the meeting. Trust them over the transcript:\n<notes>\n{notes}\n</notes>\n"
        if llm is None:
            release_whisper()
            llm = _MLX(model)
        chunks = _chunks(lines, llm.count, _budget(llm, header))
        if len(chunks) == 1:
            result = _ask(
                llm, f"Summarise this meeting.\n\n{header}\n<transcript>\n{chunks[0]}\n</transcript>\n\n{_RULES}"
            )
        else:
            parts = [
                _ask(
                    llm,
                    f"Summarise part {i} of {len(chunks)} of this meeting's transcript.\n\n{header}\n"
                    f"<transcript>\n{chunk}\n</transcript>\n\n{_RULES}",
                )
                for i, chunk in enumerate(chunks, 1)
            ]
            log.info("summarised %d transcript chunks, combining", len(chunks))
            result = _ask(
                llm,
                f"Below are summaries of consecutive parts of one meeting. Merge them into one summary of the whole "
                f"meeting, dropping duplicates.\n\n{header}\n<parts>\n{json.dumps(parts, ensure_ascii=False, indent=1)}\n"
                f"</parts>\n\n{_RULES}",
            )
        heard = "\n".join([notes or "", *lines])
        labels = sorted({speaker for speaker, _, _ in utts if speaker != my_name})
        single = "single_channel" in st.degraded
        result = check_speakers(result, labels, my_name, st.attendees, heard, single_channel=single)
        allowed = {my_name, *labels, *result["speakers"].values()}
        result = drop_invented(result, heard, allowed, invited=st.attendees)
        (meeting_dir / fmt.SUMMARY_FILE).write_text(json.dumps(result, ensure_ascii=False, indent=1), encoding="utf-8")
        _caption_moments(meeting_dir, st, llm)
        return result
    except Exception as exc:  # degradation contract: the note is still written without a summary
        log.warning("summary failed, writing the note without it: %s", exc)
        return None
