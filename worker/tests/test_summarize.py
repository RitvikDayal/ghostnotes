import json
from pathlib import Path

import pytest

from ghostnotes_worker import summarize
from ghostnotes_worker.state import Status

GOOD = {
    "summary": ["Maya needs a public billing API", "Two of five internals need library changes"],
    "decisions": ["Keep the old export for large files"],
    "action_items": [{"task": "Send the API list", "owner": "Alex", "due": "today"}],
    "open_questions": ["Who owns the image cache?"],
    "speakers": {},
}
UTTS = [
    ["Alex", 0.0, "I will send the API list today"],
    ["Speaker A", 65.0, "we keep the old export for large files"],
]


class FakeLLM:
    """Replays canned replies; a token is a whitespace-separated word."""

    def __init__(self, *replies):
        self.replies = list(replies)
        self.prompts: list[str] = []

    def __call__(self, prompt: str) -> str:
        self.prompts.append(prompt)
        reply = self.replies.pop(0)
        if isinstance(reply, Exception):
            raise reply
        return reply

    def count(self, text: str) -> int:
        return len(text.split())


def _meeting(tmp_path: Path, utts=UTTS, note: str | None = None, **status) -> Status:
    (tmp_path / "work").mkdir()
    (tmp_path / "work/utterances.json").write_text(json.dumps(utts))
    st = Status("roadmap-sync", "2026-11-24T11:00:00", note_path=str(tmp_path / "note.md"), **status)
    if note is not None:
        (tmp_path / "note.md").write_text(note)
    return st


def test_parse_plain_json():
    assert summarize.parse(json.dumps(GOOD)) == GOOD


def test_parse_finds_object_in_fences_and_prose():
    reply = "Here it is {as asked}:\n```json\n" + json.dumps(GOOD) + "\n```\nHope that helps {smile}"
    assert summarize.parse(reply) == GOOD


def test_parse_fills_missing_lists_and_normalises_items():
    reply = json.dumps(
        {
            "summary": [f"point\n{i}" for i in range(10)],
            "action_items": ["Book a room", {"task": "Ship it", "owner": "Unknown", "due": ""}, {"owner": "x"}],
        }
    )
    out = summarize.parse(reply)
    assert out["summary"] == [f"point {i}" for i in range(8)]  # one line each, at most 8
    assert out["decisions"] == [] and out["open_questions"] == []
    assert out["action_items"] == [
        {"task": "Book a room", "owner": None, "due": None},
        {"task": "Ship it", "owner": None, "due": None},
    ]


@pytest.mark.parametrize("reply", ["no json here", '{"summary": "not a list"}', '{"summary": ["cut off'])
def test_parse_rejects_replies_without_a_summary_object(reply):
    with pytest.raises(ValueError):
        summarize.parse(reply)


def test_run_writes_summary_json_and_prompt_has_meeting_inputs(tmp_path: Path):
    st = _meeting(tmp_path, note="# roadmap-sync\n\n## My notes\n\n- Maya wants it this week\n\n## Transcript\n\nold\n")
    llm = FakeLLM(json.dumps(GOOD))
    assert summarize.run(tmp_path, st, "Alex", "m", llm=llm) == GOOD
    assert json.loads((tmp_path / "summary.json").read_text()) == GOOD
    (prompt,) = llm.prompts
    assert "roadmap-sync" in prompt and "English" in prompt
    assert "[00:01:05] Speaker A: we keep the old export for large files" in prompt
    assert "Maya wants it this week" in prompt and "old" not in prompt.split("<transcript>")[0]
    assert "Alex" in prompt


def test_run_retries_once_with_stricter_instruction(tmp_path: Path):
    st = _meeting(tmp_path)
    llm = FakeLLM("Sure! The meeting was about billing.", json.dumps(GOOD))
    assert summarize.run(tmp_path, st, "Alex", "m", llm=llm) == GOOD
    assert len(llm.prompts) == 2
    assert llm.prompts[1].startswith(llm.prompts[0]) and "only the JSON object" in llm.prompts[1][len(llm.prompts[0]) :]


@pytest.mark.parametrize("second", ["still not json", RuntimeError("metal OOM")])
def test_run_returns_none_after_failed_retry(tmp_path: Path, second):
    st = _meeting(tmp_path)
    assert summarize.run(tmp_path, st, "Alex", "m", llm=FakeLLM("nope", second)) is None
    assert not (tmp_path / "summary.json").exists()


def test_run_drops_owner_and_due_not_in_transcript_or_notes(tmp_path: Path):
    st = _meeting(tmp_path)
    reply = dict(GOOD, action_items=[{"task": "a", "owner": "Priya", "due": "2026-12-01"}, GOOD["action_items"][0]])
    out = summarize.run(tmp_path, st, "Alex", "m", llm=FakeLLM(json.dumps(reply)))
    assert out["action_items"] == [{"task": "a", "owner": None, "due": None}, GOOD["action_items"][0]]


def test_long_transcript_is_summarised_in_chunks_then_combined(tmp_path: Path, mocker):
    mocker.patch.object(summarize, "_budget", lambda llm, header: 40)
    utts = [["Speaker A", i * 60.0, f"part{i} " + "word " * 15] for i in range(6)]  # ~20 tokens a line
    st = _meeting(tmp_path, utts=utts)
    part = lambda n: json.dumps(dict(GOOD, summary=[f"chunk {n}"]))  # noqa: E731
    llm = FakeLLM(part(1), part(2), part(3), json.dumps(GOOD))
    assert summarize.run(tmp_path, st, "Alex", "m", llm=llm)["summary"] == GOOD["summary"]
    assert len(llm.prompts) == 4
    for n, prompt in enumerate(llm.prompts[:3]):
        parts_seen = [i for i in range(6) if f"part{i} " in prompt]
        assert parts_seen == [2 * n, 2 * n + 1]
    assert all(f"chunk {n}" in llm.prompts[3] for n in (1, 2, 3)) and "part0 " not in llm.prompts[3]


def test_release_whisper_drops_cached_model():
    from mlx_whisper.transcribe import ModelHolder

    ModelHolder.model, ModelHolder.model_path = object(), "whisper"
    summarize.release_whisper()
    assert ModelHolder.model is None and ModelHolder.model_path is None


@pytest.mark.slow
def test_real_model_summarises_short_mixed_language_meeting(tmp_path: Path):
    from ghostnotes_worker.config import DEFAULT_SUMMARY_MODEL

    utts = [
        ["Alex", 0.0, "Maya, the library upgrade is blocked because the dashboard uses its internals."],
        [
            "Speaker A",
            9.0,
            "Haan, main samajh gaya. Hum public API bana denge, lekin pehle mujhe requirements chahiye.",
        ],
        ["Alex", 18.0, "Okay, I will send you the list of five internals by Friday."],
        [
            "Speaker A",
            25.0,
            "Theek hai. We agreed to keep the old export for large files, the new one only for small files.",
        ],
    ]
    st = _meeting(tmp_path, utts=utts)
    out = summarize.run(tmp_path, st, "Alex", DEFAULT_SUMMARY_MODEL)
    assert out is not None and 1 <= len(out["summary"]) <= 8
    assert json.loads((tmp_path / "summary.json").read_text()) == out
    text = json.dumps(out).lower()
    assert "haan" not in text and "samajh" not in text  # written in English
    assert any("friday" in (a["due"] or "").lower() for a in out["action_items"])


def test_attendees_and_calendar_title_reach_the_prompt_and_may_own_tasks(tmp_path: Path):
    utts = [*UTTS, ["Alex", 90.0, "Maya, can you draft the API?"]]
    st = _meeting(tmp_path, utts=utts, attendees=["Maya Patel"], calendar_title="roadmap sync")
    reply = dict(GOOD, action_items=[{"task": "Draft the API", "owner": "Maya Patel", "due": None}])
    llm = FakeLLM(json.dumps(reply))
    out = summarize.run(tmp_path, st, "Alex", "m", llm=llm)
    assert "Maya Patel" in llm.prompts[0] and "roadmap sync" in llm.prompts[0]
    assert out["action_items"][0]["owner"] == "Maya Patel"  # invited and addressed by first name

    other = tmp_path / "unheard"
    other.mkdir()
    unheard = _meeting(other, attendees=["Maya Patel"])
    out = summarize.run(other, unheard, "Alex", "m", llm=FakeLLM(json.dumps(reply)))
    assert out["action_items"][0]["owner"] is None  # invited but never heard: not trusted as an owner


def test_due_with_leading_by_counts_as_said(tmp_path: Path):
    st = _meeting(tmp_path)
    reply = dict(GOOD, action_items=[{"task": "Send the API list", "owner": "Alex", "due": "by today"}])
    out = summarize.run(tmp_path, st, "Alex", "m", llm=FakeLLM(json.dumps(reply)))
    assert out["action_items"][0]["due"] == "by today"


def test_prompt_says_when_no_line_is_labelled_with_my_name(tmp_path: Path):
    st = _meeting(tmp_path, utts=[["Speaker A", 0.0, "hi"], ["Speaker B", 3.0, "hello"]])
    llm = FakeLLM(json.dumps(GOOD))
    summarize.run(tmp_path, st, "Alex", "m", llm=llm)
    assert "lines labelled Alex" not in llm.prompts[0] and "labels do not say which" in llm.prompts[0]


def test_empty_transcript_gets_empty_summary_without_the_model(tmp_path: Path):
    st = _meeting(tmp_path, utts=[])
    llm = FakeLLM()
    out = summarize.run(tmp_path, st, "Alex", "m", llm=llm)
    assert out == {"summary": [], "decisions": [], "action_items": [], "open_questions": [], "speakers": {}}
    assert llm.prompts == []  # nothing said, so nothing for the model to invent from the title


def test_run_captions_the_key_moments_with_the_same_model(tmp_path: Path):
    st = _meeting(
        tmp_path, utts=[["Speaker A", 6.0, "as you can see on the dashboard, the old export is enough"]], duration_s=120
    )
    (tmp_path / "moments").mkdir()
    (tmp_path / "moments/m-001.jpg").write_bytes(b"jpeg")
    (tmp_path / "moments/moments.json").write_text(
        json.dumps(
            [
                {
                    "t": 5,
                    "file": "m-001.jpg",
                    "text": "Export options\nOld export large files fast\nNew export small files slower",
                }
            ]
        )
    )
    said = "as you can see on the dashboard, the old export is enough".split()
    (tmp_path / "transcript.json").write_text(
        json.dumps({"system": [[w, 6.0 + i * 0.3, 6.3 + i * 0.3] for i, w in enumerate(said)], "mic": []})
    )
    llm = FakeLLM(json.dumps(GOOD), '{"1": "Export options and when each is used"}')
    assert summarize.run(tmp_path, st, "Alex", "m", llm=llm) is not None
    assert json.loads((tmp_path / "moment_captions.json").read_text()) == {
        "m-001.jpg": "Export options and when each is used"
    }
    assert "Old export large files fast" in llm.prompts[1]
