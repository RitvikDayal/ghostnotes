import json
from pathlib import Path

from ghostnotes_worker import format as fmt
from ghostnotes_worker import summarize
from ghostnotes_worker.state import Status


def test_parse_keeps_speaker_names():
    r = summarize.parse('{"summary": ["x"], "speakers": {"Speaker A": "Maya Patel", "Speaker B": null}}')
    assert r["speakers"] == {"Speaker A": "Maya Patel", "Speaker B": None}


def test_only_supported_speaker_names_survive():
    result = {
        "speakers": {
            "Speaker A": "Maya Patel",  # an invitee, addressed by first name
            "Speaker B": "Alex",  # the recorder: only on a single-channel recording
            "Speaker C": "Elon Musk",  # named nowhere: invented
            "Speaker Z": "Sam Lee",  # not a label in this meeting
        }
    }
    labels = ["Speaker A", "Speaker B", "Speaker C"]
    out = summarize.check_speakers(result, labels, "Alex", ["Maya Patel"], "thanks maya", single_channel=True)
    assert out["speakers"] == {"Speaker A": "Maya Patel", "Speaker B": "Alex"}
    clash = {"speakers": {"Speaker A": "Maya Patel", "Speaker B": "Maya Patel"}}
    assert summarize.check_speakers(clash, ["Speaker A", "Speaker B"], "Alex", ["Maya Patel"], "maya")["speakers"] == {}
    spoken = {"speakers": {"Speaker A": "Nora"}}
    assert summarize.check_speakers(spoken, ["Speaker A"], "Alex", [], "thanks nora, see you")["speakers"] == {
        "Speaker A": "Nora"
    }


def _ws(tmp_path: Path, summary: dict) -> tuple[Path, Status]:
    ws = tmp_path / "ws"
    (ws / "work").mkdir(parents=True)
    utts = [["Speaker A", 1.0, "hello"], ["Speaker B", 5.0, "hey there"]]
    (ws / "work" / "utterances.json").write_text(json.dumps(utts))
    (ws / "summary.json").write_text(json.dumps(summary))
    note = tmp_path / "vault" / "Meetings" / "Sync.md"
    return ws, Status(meeting="Sync", created="2026-11-25T10:00:00", note_path=str(note))


def test_note_uses_speaker_names_and_user_corrections_win(tmp_path):
    summary = {
        "summary": ["s"],
        "decisions": [],
        "open_questions": [],
        "action_items": [{"task": "Ship it", "owner": "Speaker A", "due": None}],
        "speakers": {"Speaker A": "Maya Patel"},
    }
    ws, st = _ws(tmp_path, summary)
    vault = tmp_path / "vault"
    (vault / "People").mkdir(parents=True)
    (vault / "People" / "maya-patel.md").write_text("")
    text = fmt.run(ws, st, "Alex", [], vault=vault).read_text()
    assert "**[[People/maya-patel|Maya Patel]]** (00:00:01): hello" in text
    assert "**Speaker B** (00:00:05)" in text
    assert "- [ ] Ship it (Maya Patel)" in text
    # One plain property per speaker: Obsidian's Properties panel cannot edit a nested mapping.
    assert '\nspeaker_a: "Maya Patel"\nspeaker_b:\n' in text

    # The user fixes the names in Obsidian (which writes plain values); the next render follows them.
    edited = text.replace('speaker_a: "Maya Patel"', "speaker_a: Sam Lee").replace("speaker_b:\n", "speaker_b: Alex\n")
    Path(st.note_path).write_text(edited)
    again = fmt.run(ws, st, "Alex", [], vault=vault).read_text()
    assert "**Sam Lee** (00:00:01)" in again
    assert "**Alex** (00:00:05)" in again
    assert '\nspeaker_a: "Sam Lee"\nspeaker_b: "Alex"\n' in again


def test_names_in_old_nested_frontmatter_still_apply(tmp_path):
    summary = {"summary": [], "decisions": [], "open_questions": [], "action_items": [], "speakers": {}}
    ws, st = _ws(tmp_path, summary)
    text = fmt.run(ws, st, "Alex", []).read_text()
    note = Path(st.note_path)
    # A note written before the change, as Obsidian reformats it: nested block, one name typed in.
    old = text.replace("speaker_a:\nspeaker_b:\n", "speakers:\n  Speaker A: Nora\n  Speaker B:\n")
    assert old != text
    note.write_text(old)
    again = fmt.run(ws, st, "Alex", []).read_text()
    assert "**Nora** (00:00:01)" in again
    assert '\nspeaker_a: "Nora"\nspeaker_b:\n' in again and "speakers:" not in again


def test_speaker_list_for_the_app_and_its_save_wins(tmp_path):
    summary = {
        "summary": [],
        "decisions": [],
        "open_questions": [],
        "action_items": [],
        "speakers": {"Speaker B": "Dan"},
    }
    ws, st = _ws(tmp_path, summary)
    note = fmt.run(ws, st, "Alex", [])
    # Typed in Obsidian but "Update Note" never clicked: the dialog must start from it.
    note.write_text(note.read_text().replace("speaker_a:\n", "speaker_a: Nora\n"))
    listed = fmt.speaker_list(ws, st, "Alex")
    assert listed == [
        {"label": "Speaker A", "name": "Nora", "sample": "(00:00:01) hello"},
        {"label": "Speaker B", "name": "Dan", "sample": "(00:00:05) hey there"},
    ]
    # The dialog then saves a different name; it must beat the older Obsidian edit.
    (ws / fmt.SPEAKERS_USER).write_text(json.dumps({"Speaker A": "Nora P", "Speaker B": None}))
    again = fmt.run(ws, st, "Alex", []).read_text()
    assert "**Nora P** (00:00:01)" in again
    assert "**Speaker B** (00:00:05)" in again


def test_recorder_full_name_becomes_my_name(tmp_path):
    summary = {
        "summary": ["s"],
        "decisions": [],
        "open_questions": [],
        "action_items": [],
        "speakers": {"Speaker A": "Maya Patel", "Speaker B": "Alex Rivera"},
    }
    ws, st = _ws(tmp_path, summary)
    st.degraded = ["single_channel"]  # the recorder is one of the labelled voices
    vault = tmp_path / "vault"
    (vault / "People").mkdir(parents=True)
    (vault / "People" / "alex.md").write_text("")
    text = fmt.run(ws, st, "Alex", [], vault=vault).read_text()
    assert "**[[People/alex|Alex]]** (00:00:05)" in text


def test_summary_text_uses_speaker_names(tmp_path):
    summary = {
        "summary": ["Speaker B confirmed the date; Speaker BB is not a label"],
        "decisions": ["Speaker B ships it"],
        "open_questions": [],
        "action_items": [],
        "speakers": {"Speaker B": "Daniel"},
    }
    ws, st = _ws(tmp_path, summary)
    text = fmt.run(ws, st, "Alex", []).read_text()
    assert "- Daniel confirmed the date; Speaker BB is not a label" in text
    assert "- Daniel ships it" in text
