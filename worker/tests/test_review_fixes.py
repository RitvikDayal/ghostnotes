import json
from pathlib import Path

from ghostnotes_worker import cli, summarize
from ghostnotes_worker import format as fmt
from ghostnotes_worker.state import Status


def _ws(tmp_path: Path, summary: dict, utts=None, degraded=None) -> tuple[Path, Status]:
    ws = tmp_path / "ws"
    (ws / "work").mkdir(parents=True, exist_ok=True)
    utts = utts or [["Speaker A", 1.0, "hello"], ["Speaker B", 5.0, "hey there"]]
    (ws / "work" / "utterances.json").write_text(json.dumps(utts))
    (ws / "summary.json").write_text(json.dumps(summary))
    note = tmp_path / "vault" / "Meetings" / "Sync.md"
    return ws, Status(meeting="Sync", created="2026-11-25T10:00:00", note_path=str(note), degraded=degraded or [])


def _summary(**kw):
    base = {"summary": ["s"], "decisions": [], "open_questions": [], "action_items": [], "speakers": {}}
    base.update(kw)
    return base


def test_headings_inside_my_notes_are_kept(tmp_path):
    note = tmp_path / "n.md"
    note.write_text("# T\n\n## My notes\n\nfirst\n\n## Follow-ups I owe\n- call Maya\n\n## Transcript\n\n**A**: hi\n")
    got = fmt.my_notes(note)
    assert "## Follow-ups I owe" in got and "- call Maya" in got
    assert "## Transcript" not in got


def test_model_guess_is_not_mistaken_for_a_correction(tmp_path):
    ws, st = _ws(tmp_path, _summary(speakers={"Speaker A": "Priya"}))
    fmt.run(ws, st, "Alex", [])
    (ws / "summary.json").write_text(json.dumps(_summary(speakers={})))  # the new summary drops the guess
    text = fmt.run(ws, st, "Alex", []).read_text()
    assert "**Speaker A** (00:00:01)" in text

    # A name the user typed survives later summaries.
    note = Path(st.note_path)
    edited = note.read_text().replace("speaker_a:\n", "speaker_a: Sam Lee\n")
    assert edited != note.read_text()
    note.write_text(edited)
    fmt.run(ws, st, "Alex", [])
    (ws / "summary.json").write_text(json.dumps(_summary(speakers={"Speaker A": "Priya"})))
    assert "**Sam Lee** (00:00:01)" in fmt.run(ws, st, "Alex", []).read_text()


def test_tick_survives_an_owner_rename(tmp_path):
    actions = [{"task": "Send the deck", "owner": "Speaker A", "due": None}]
    ws, st = _ws(tmp_path, _summary(action_items=actions, speakers={"Speaker A": "Priya"}))
    note = Path(st.note_path)
    note.parent.mkdir(parents=True)
    note.write_text("## Action items\n\n- [x] Send the deck (Speaker A)\n")
    assert "- [x] Send the deck (Priya)" in fmt.run(ws, st, "Alex", []).read_text()


def test_owners_must_be_heard_as_whole_words():
    lines = "[00:00:01] Speaker A: Alex will send it, and bananas are fine"
    result = {
        "action_items": [
            {"task": "a", "owner": "Priya", "due": None},  # invited but never mentioned
            {"task": "b", "owner": "Ana", "due": None},  # only inside "bananas"
            {"task": "c", "owner": "Alex", "due": None},  # the recorder
            {"task": "d", "owner": "Speaker A", "due": "by Fri"},  # a label; "Fri" never said
        ]
    }
    out = summarize.drop_invented(result, lines, allowed={"Alex", "Speaker A"})
    assert [a["owner"] for a in out["action_items"]] == [None, None, "Alex", "Speaker A"]
    assert out["action_items"][3]["due"] is None


def test_speaker_names_need_whole_words_and_never_make_a_remote_speaker_you():
    text = "thanks maya, and bananas"
    labels = ["Speaker A", "Speaker B"]
    r = summarize.check_speakers(
        {"speakers": {"Speaker A": "Maya Patel", "Speaker B": "Ana"}},
        labels,
        "Alex",
        ["Maya Patel"],
        text,
    )
    assert r["speakers"] == {"Speaker A": "Maya Patel"}
    two_channel = summarize.check_speakers({"speakers": {"Speaker B": "Alex"}}, labels, "Alex", [], "hi alex")
    assert two_channel["speakers"] == {}
    single = summarize.check_speakers(
        {"speakers": {"Speaker B": "Alex"}}, labels, "Alex", [], "hi", single_channel=True
    )
    assert single["speakers"] == {"Speaker B": "Alex"}


def test_recorder_full_name_only_on_single_channel(tmp_path):
    names = {"Speaker A": "Alex Kim"}
    ws, st = _ws(tmp_path, _summary(speakers=names))
    assert "**Alex Kim** (00:00:01)" in fmt.run(ws, st, "Alex", []).read_text()
    ws2, st2 = _ws(tmp_path / "b", _summary(speakers=names), degraded=["single_channel"])
    assert "**Alex** (00:00:01)" in fmt.run(ws2, st2, "Alex", []).read_text()


def test_partial_model_download_is_not_offline(tmp_path, monkeypatch):
    monkeypatch.delenv("HF_HUB_OFFLINE", raising=False)
    snap = tmp_path / "models--org--m" / "snapshots" / "abc"
    snap.mkdir(parents=True)
    (snap / "config.json").write_text("{}")
    assert not cli.hf_offline_if_cached(["org/m"], tmp_path)
    (snap / "model.safetensors").write_text("weights")
    assert cli.hf_offline_if_cached(["org/m"], tmp_path)


def test_short_meeting_shows_at_least_one_minute(tmp_path):
    ws, st = _ws(tmp_path, _summary())
    st.duration_s = 28.0
    assert "\nduration: 1\n" in fmt.run(ws, st, "Alex", []).read_text()
