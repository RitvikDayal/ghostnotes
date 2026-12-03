import json
from pathlib import Path
from ghostnotes_worker import format as fmt
from ghostnotes_worker.state import Status


def _utts(tmp_path: Path, utts) -> None:
    (tmp_path / "work").mkdir()
    (tmp_path / "work/utterances.json").write_text(json.dumps(utts))


def test_note_has_frontmatter_and_turns(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi all"], ["Speaker A", 65.0, "hello alex"]])
    vault = tmp_path / "vault"
    (vault / "People").mkdir(parents=True)
    (vault / "People" / "alex.md").write_text("")
    note = fmt.run(tmp_path, Status("standup-2026-07-03", "2026-07-03T10:00:00"), "Alex", ["Omar"], vault=vault)
    text = note.read_text()
    assert text.startswith("---\n")
    assert "type: meeting" in text and "standup-2026-07-03" in text
    assert "[[People/alex|Alex]]" in text
    assert "**Speaker A** (00:01:05):" in text


def test_degraded_flag_in_frontmatter(tmp_path: Path):
    _utts(tmp_path, [["Others", 0.0, "hello"]])
    text = fmt.run(tmp_path, Status("m", "2026-07-03T10:00:00", degraded=["diarization"]), "Alex", []).read_text()
    assert "degraded" in text and "diarization" in text


def test_note_written_to_note_path_creating_parents(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi"]])
    target = tmp_path / "vault" / "Meetings" / "m.md"
    st = Status("m", "2026-07-03T10:00:00", note_path=str(target))
    assert fmt.run(tmp_path, st, "Alex", []) == target
    assert "hi" in target.read_text()
    assert not (tmp_path / "m.md").exists()
    assert not list(target.parent.glob("*.tmp"))


def test_note_falls_back_to_meeting_dir_without_note_path(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi"]])
    assert fmt.run(tmp_path, Status("m", "2026-07-03T10:00:00"), "Alex", []) == tmp_path / "m.md"


def test_existing_my_notes_section_kept_before_transcript(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "fresh words"]])
    target = tmp_path / "m.md"
    my_notes = "## My notes\n\n- ask Maya about the  API\n### sub point\n  indented line\n"
    target.write_text(f"---\ntitle: old\n---\n\n# m\n\n{my_notes}\n## Transcript\n\nold transcript\n")
    text = fmt.run(tmp_path, Status("m", "2026-07-03T10:00:00", note_path=str(target)), "Alex", []).read_text()
    assert my_notes in text
    assert text.index("## My notes") < text.index("## Transcript")
    assert "fresh words" in text and "old transcript" not in text


def _frontmatter(text: str) -> dict:
    import yaml

    return yaml.safe_load(text.split("---\n")[1])


def test_frontmatter_dates_come_from_recording(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi"]])
    st = Status("m", "2026-11-25T09:00:00", recorded_at="2026-11-20T14:05:30", duration_s=4321.5)
    fm = _frontmatter(fmt.run(tmp_path, st, "Alex", []).read_text())
    assert str(fm["date"]) == "2026-11-20"
    assert fm["recorded"] == "14:05" and fm["duration"] == 72


def test_frontmatter_date_falls_back_to_created(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi"]])
    fm = _frontmatter(fmt.run(tmp_path, Status("m", "2026-07-03T10:00:00"), "Alex", []).read_text())
    assert str(fm["date"]) == "2026-07-03"
    assert "recorded" not in fm and "duration" not in fm


def test_title_is_yaml_safe(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi"]])
    name = 'Maya: "roadmap" #2 \\ sync'
    fm = _frontmatter(fmt.run(tmp_path, Status(name, "2026-07-03T10:00:00"), "Alex", []).read_text())
    assert fm["title"] == name


SUMMARY = {
    "summary": ["Maya needs a public billing API", "Two internals need library changes"],
    "decisions": [],
    "action_items": [
        {"task": "Send the API list", "owner": "Alex", "due": "today"},
        {"task": "Check the image cache", "owner": None, "due": "Friday"},
        {"task": "Book a follow-up", "owner": None, "due": None},
    ],
    "open_questions": ["Who owns the image cache?"],
}


def test_summary_sections_above_my_notes_and_transcript(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi"]])
    (tmp_path / "summary.json").write_text(json.dumps(SUMMARY))
    target = tmp_path / "m.md"
    target.write_text("# m\n\n## My notes\n\n- mine\n\n## Transcript\n\nold\n")
    st = Status("m", "2026-07-03T10:00:00", note_path=str(target), degraded=["single_channel"])
    text = fmt.run(tmp_path, st, "Alex", []).read_text()
    assert "## Decisions" not in text  # empty sections are left out
    heads = [
        text.index(h) for h in ("## Summary", "## Action items", "## Open questions", "## My notes", "## Transcript")
    ]
    assert heads == sorted(heads)
    assert "## Summary\n\n- Maya needs a public billing API\n- Two internals need library changes\n" in text
    assert (
        "## Action items\n\n- [ ] Send the API list (Alex, today)\n- [ ] Check the image cache (Friday)\n"
        "- [ ] Book a follow-up\n"
    ) in text
    assert "## Open questions\n\n- Who owns the image cache?\n" in text
    assert "· ⚠ degraded: single_channel" in text


def test_no_summary_json_means_no_summary_sections(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi"]])
    text = fmt.run(tmp_path, Status("m", "2026-07-03T10:00:00"), "Alex", []).read_text()
    assert "## Summary" not in text and "## Action items" not in text and "## Transcript" in text


def test_attendees_in_frontmatter_link_existing_person_notes(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi"]])
    vault = tmp_path / "vault"
    (vault / "people").mkdir(parents=True)
    (vault / "people/maya-patel.md").write_text("# Maya\n")
    st = Status("m", "2026-07-03T10:00:00", attendees=["Maya Patel", 'Dana "D" Wu'])
    text = fmt.run(tmp_path, st, "Alex", [], vault=vault, people_folder="people").read_text()
    assert '  - "[[people/maya-patel|Maya Patel]]"\n' in text
    assert _frontmatter(text)["attendees"] == ["[[people/maya-patel|Maya Patel]]", 'Dana "D" Wu']


def test_no_attendees_key_without_attendees(tmp_path: Path):
    _utts(tmp_path, [["Alex", 0.0, "hi"]])
    fm = _frontmatter(fmt.run(tmp_path, Status("m", "2026-07-03T10:00:00"), "Alex", [], vault=tmp_path).read_text())
    assert "attendees" not in fm
