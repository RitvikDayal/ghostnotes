import json
import os
from pathlib import Path

from ghostnotes_worker import cli, config
from ghostnotes_worker import format as fmt
from ghostnotes_worker.state import Status


def _workspace(tmp_path: Path, utts, summary=None) -> tuple[Path, Status]:
    ws = tmp_path / "ws"
    (ws / "work").mkdir(parents=True)
    (ws / "work" / "utterances.json").write_text(json.dumps(utts))
    if summary is not None:
        (ws / "summary.json").write_text(json.dumps(summary))
    note = tmp_path / "vault" / "Meetings" / "Sync.md"
    st = Status(meeting="Sync", created="2026-11-25T10:00:00", recorded_at="2026-11-25T09:30:00", note_path=str(note))
    return ws, st


def test_ticked_action_items_stay_ticked_after_reprocess(tmp_path):
    summary = {
        "summary": [],
        "decisions": [],
        "open_questions": [],
        "action_items": [
            {"task": "Test version 1.39", "owner": "Alex Rivera", "due": "by today"},
            {"task": "Add a toggle", "owner": None, "due": None},
        ],
    }
    ws, st = _workspace(tmp_path, [["Alex", 1.0, "hello"]], summary)
    note = Path(st.note_path)
    note.parent.mkdir(parents=True)
    note.write_text("## Action items\n\n- [x] Test version 1.39 (Alex Rivera, by today)\n- [ ] Add a toggle\n")
    text = fmt.run(ws, st, "Alex", []).read_text()
    assert "- [x] Test version 1.39 (Alex Rivera, by today)" in text
    assert "- [ ] Add a toggle" in text


def test_speaker_links_use_people_folder_and_only_existing_notes(tmp_path):
    ws, st = _workspace(tmp_path, [["Maya Patel", 1.0, "hi"], ["Alex", 2.0, "hey"]])
    vault = tmp_path / "vault"
    (vault / "people").mkdir(parents=True)
    (vault / "people" / "maya-patel.md").write_text("")
    text = fmt.run(ws, st, "Alex", ["Maya Patel"], vault=vault, people_folder="people").read_text()
    assert "**[[people/maya-patel|Maya Patel]]** (00:00:01)" in text
    assert "**Alex** (00:00:02)" in text  # no people/alex.md, so no dead link


def test_models_load_offline_once_cached(tmp_path, monkeypatch):
    monkeypatch.delenv("HF_HUB_OFFLINE", raising=False)
    snap = tmp_path / "models--org--a" / "snapshots" / "abc"
    snap.mkdir(parents=True)
    (snap / "config.json").write_text("{}")
    (snap / "weights.safetensors").write_text("w")
    assert not cli.hf_offline_if_cached(["org/a", "org/missing"], tmp_path)
    assert "HF_HUB_OFFLINE" not in os.environ
    assert cli.hf_offline_if_cached(["org/a"], tmp_path)
    assert os.environ["HF_HUB_OFFLINE"] == "1"


def test_config_path_override(tmp_path, monkeypatch):
    p = tmp_path / "c.yaml"
    p.write_text('vault_path: "/v"\nmeetings_folder: "m"\nasr_model: "x"\n')
    monkeypatch.setenv("GHOSTNOTES_CONFIG", str(p))
    assert config.load().vault_path == Path("/v")
