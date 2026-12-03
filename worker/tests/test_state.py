import json
from pathlib import Path
from ghostnotes_worker import state


def test_init_creates_status_json(tmp_path: Path):
    st = state.init(tmp_path, "standup-2026-07-03")
    assert (tmp_path / "status.json").exists()
    assert st.stage == "split" and st.completed == [] and st.error is None


def test_next_stage_walks_pipeline(tmp_path: Path):
    st = state.init(tmp_path, "m")
    assert state.next_stage(st) == "split"
    state.mark_done(st, "split", 1.2)
    assert state.next_stage(st) == "asr"
    for s in ["asr", "diarize", "merge", "summarize", "format"]:
        state.mark_done(st, s, 0.1)
    assert state.next_stage(st) is None
    assert st.stage == "done"


def test_mark_error_and_reload(tmp_path: Path):
    st = state.init(tmp_path, "m")
    state.mark_error(st, "boom")
    state.save(tmp_path, st)
    st2 = state.load(tmp_path)
    assert st2.stage == "error" and st2.error == "boom"


def test_resume_skips_completed(tmp_path: Path):
    st = state.init(tmp_path, "m")
    state.mark_done(st, "split", 1.0)
    state.save(tmp_path, st)
    st2 = state.load(tmp_path)
    assert state.next_stage(st2) == "asr"


def test_load_ignores_unknown_keys(tmp_path: Path):
    state.init(tmp_path, "m")
    raw = json.loads((tmp_path / "status.json").read_text())
    raw["future_field"] = 42
    (tmp_path / "status.json").write_text(json.dumps(raw))
    assert state.load(tmp_path).meeting == "m"


def test_save_leaves_no_tmp_file(tmp_path: Path):
    st = state.init(tmp_path, "m")
    state.save(tmp_path, st)
    assert not list(tmp_path.glob("*.tmp"))


def test_mark_done_twice_is_idempotent(tmp_path: Path):
    st = state.init(tmp_path, "m")
    state.mark_done(st, "split", 1.0)
    state.mark_done(st, "split", 1.5)
    assert st.completed == ["split"]


def test_load_old_status_without_v4_fields(tmp_path: Path):
    (tmp_path / "status.json").write_text(json.dumps({"meeting": "m", "created": "2026-07-03T10:00:00"}))
    st = state.load(tmp_path)
    assert st.recorded_at is None and st.duration_s is None and st.note_path is None


def test_load_keeps_v4_contract_fields(tmp_path: Path):
    raw = {
        "meeting": "m",
        "created": "2026-11-25T11:00:00",
        "recorded_at": "2026-11-25T10:00:00",
        "duration_s": 4321.5,
        "note_path": "/vault/Meetings/m.md",
    }
    (tmp_path / "status.json").write_text(json.dumps(raw))
    st = state.load(tmp_path)
    assert (st.recorded_at, st.duration_s, st.note_path) == ("2026-11-25T10:00:00", 4321.5, "/vault/Meetings/m.md")


def test_summarize_runs_between_merge_and_format(tmp_path: Path):
    st = state.init(tmp_path, "m")
    for s in ["split", "asr", "diarize", "merge"]:
        state.mark_done(st, s, 0.1)
    assert state.next_stage(st) == "summarize"
    state.mark_done(st, "summarize", 0.1)
    assert state.next_stage(st) == "format"


def test_old_finished_status_reruns_summarize_then_format(tmp_path: Path):
    """A pre-summary status.json has format done but no summarize; the note must be rewritten after it."""
    old = {"meeting": "m", "created": "2026-07-03T10:00:00", "stage": "done"}
    old["completed"] = ["split", "asr", "diarize", "merge", "format"]
    (tmp_path / "status.json").write_text(json.dumps(old))
    st = state.load(tmp_path)
    assert state.next_stage(st) == "summarize"
    state.mark_done(st, "summarize", 0.1)
    assert state.next_stage(st) == "format" and st.stage == "format"
    state.mark_done(st, "format", 0.1)
    assert state.next_stage(st) is None and st.stage == "done"


def test_old_status_failed_at_format_resumes_at_summarize(tmp_path: Path):
    old = {"meeting": "m", "created": "2026-07-03T10:00:00", "stage": "error", "error": "x"}
    old["completed"] = ["split", "asr", "diarize", "merge"]
    (tmp_path / "status.json").write_text(json.dumps(old))
    assert state.next_stage(state.load(tmp_path)) == "summarize"


def test_load_keeps_calendar_fields(tmp_path: Path):
    raw = {"meeting": "m", "created": "x", "attendees": ["Maya Patel"], "calendar_title": "Roadmap sync"}
    (tmp_path / "status.json").write_text(json.dumps(raw))
    st = state.load(tmp_path)
    assert (st.attendees, st.calendar_title) == (["Maya Patel"], "Roadmap sync")
    (tmp_path / "status.json").write_text(json.dumps({"meeting": "m", "created": "x"}))
    st = state.load(tmp_path)
    assert (st.attendees, st.calendar_title) == ([], None)
