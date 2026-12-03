import json
from pathlib import Path

from ghostnotes_worker import format as fmt
from ghostnotes_worker import moments, summarize
from ghostnotes_worker.state import Status

SLIDE = "Q3 revenue by region\nNorth America up 12 percent\nEurope flat year on year"


def _words(start: float, sentence: str, step: float = 0.4) -> list[list]:
    """transcript.json words: [text, start, end]."""
    return [[w, start + i * step, start + i * step + step] for i, w in enumerate(sentence.split())]


def _meeting(ws: Path, pictures, words=()) -> Path:
    folder = ws / "moments"
    folder.mkdir(parents=True)
    for p in pictures:
        (folder / p["file"]).write_bytes(b"jpeg-" + p["file"].encode())
    (folder / "moments.json").write_text(json.dumps(pictures))
    (ws / "transcript.json").write_text(json.dumps({"system": list(words), "mic": []}))
    (ws / "work").mkdir()
    (ws / "work/utterances.json").write_text(json.dumps([["Speaker A", words[0][1], "hello"]] if words else []))
    return ws


def _pic(t, n, text=SLIDE):
    return {"t": t, "file": f"m-{n:03d}.jpg", "text": text}


def _spoken(words) -> list[tuple[float, str]]:
    return sorted((w[1], w[0]) for w in words)


def test_load_skips_missing_files_and_bad_entries(tmp_path: Path):
    _meeting(tmp_path, [_pic(30, 2), _pic(10, 1)])
    index = tmp_path / "moments/moments.json"
    index.write_text(json.dumps([_pic(30, 2), _pic(10, 1), _pic(50, 9), {"t": "x", "file": "m-001.jpg"}, "junk"]))
    assert [m["file"] for m in moments.load(tmp_path)] == ["m-001.jpg", "m-002.jpg"]
    index.write_text("{not json")
    assert moments.load(tmp_path) == []
    assert moments.load(tmp_path / "nothing-here") == []


def test_spoken_merges_both_sides_in_time_order(tmp_path: Path):
    (tmp_path / "transcript.json").write_text(
        json.dumps({"system": [["two", 2.0, 2.4]], "mic": [["one", 1.0, 1.3], ["three", 3.0, 3.2]]})
    )
    assert moments.spoken(tmp_path) == [(1.0, "one"), (2.0, "two"), (3.0, "three")]
    assert moments.spoken(tmp_path / "missing") == []


def test_spoken_drops_speaker_echo_heard_by_the_mic(tmp_path: Path):
    remote = _words(10.0, "look at the revenue slide")
    echo = [[w, s + 0.12, e + 0.12] for w, s, e in remote]  # the same words, through the laptop speakers
    (tmp_path / "transcript.json").write_text(json.dumps({"system": remote, "mic": echo + _words(20.0, "thanks")}))
    assert [w for _, w in moments.spoken(tmp_path)] == ["look", "at", "the", "revenue", "slide", "thanks"]


def test_select_keeps_what_people_talked_about():
    words = (
        _words(12.0, "As you can see on this slide revenue grew")
        + _words(31.0, "uh")
        + _words(62.0, " ".join(["we talked a lot about the hiring plan for next quarter"] * 3))
    )
    pics = [_pic(10, 1), _pic(14, 2), _pic(30, 3), _pic(60, 4), _pic(300, 5)]
    picked = moments.select(pics, _spoken(words), duration=200)
    files = [m["file"] for m in picked]
    assert "m-001.jpg" not in files  # replaced after 4 s: a transition
    assert "m-002.jpg" in files  # someone pointed at the screen
    assert "m-003.jpg" not in files  # shown, but almost nothing said and nobody pointed
    assert "m-004.jpg" in files  # nobody pointed, but a lot was said while it was up
    assert "m-005.jpg" not in files  # after the end of the kept audio
    assert picked[0]["said"] == "As you can see on this slide revenue grew"
    # Just after the audio was cut, a picture still overlaps the last words said; it is not shown.
    tail = moments.select([_pic(202, 6), _pic(260, 7)], _spoken(_words(198.0, "you can see this")), duration=200)
    assert tail == []


def test_slides_during_one_long_monologue_are_kept():
    # One presenter talks from 0:10 to 3:10 without a pause: a single utterance, but every slide is discussed.
    talk = " ".join(["this chart shows how the numbers moved over the quarter"] * 45)
    words = _words(10.0, talk)
    picked = moments.select([_pic(60, 1), _pic(120, 2), _pic(180, 3)], _spoken(words), duration=240)
    assert [m["file"] for m in picked] == ["m-001.jpg", "m-002.jpg", "m-003.jpg"]


def test_select_caps_the_note_and_keeps_time_order():
    pics = [_pic(i * 20, i) for i in range(30)]
    words = [w for i in range(30) for w in _words(i * 20 + 1.0, "look at this chart " * (i % 4 + 1))]
    picked = moments.select(pics, _spoken(words), duration=600)
    assert len(picked) == moments.MAX_IN_NOTE
    assert [m["t"] for m in picked] == sorted(m["t"] for m in picked)


def test_captions_from_the_model_with_fallback():
    picked = [{**_pic(5, 1), "said": "see this"}, {**_pic(40, 2, "Hiring plan\nTwo roles"), "said": "next"}]
    seen = {}

    def llm(prompt):
        seen["prompt"] = prompt
        return 'Sure: {"1": "Q3 revenue by region, North America up"}'

    caps = moments.captions(llm, picked)
    assert caps == {"m-001.jpg": "Q3 revenue by region, North America up", "m-002.jpg": "Hiring plan"}
    assert "North America up 12 percent" in seen["prompt"] and "see this" in seen["prompt"]
    assert moments.captions(lambda p: "no json here", picked)["m-001.jpg"] == "Q3 revenue by region"


def test_for_note_copies_once_per_meeting_and_never_deletes(tmp_path: Path):
    ws = _meeting(tmp_path / "2026-11-26-1000-sync", [_pic(65, 1)])
    (ws / moments.CAPTIONS).write_text(json.dumps({"m-001.jpg": "Revenue by region"}))
    vault = tmp_path / "vault"
    picked = [{**_pic(65, 1), "said": ""}]
    shown = moments.for_note(ws, picked, vault, "_attachments/meetings")
    copy = vault / "_attachments/meetings/2026-11-26-1000-sync/m-001.jpg"
    assert copy.read_bytes() == b"jpeg-m-001.jpg"
    assert shown == [
        {
            "ts": "00:01:05",
            "caption": "Revenue by region",
            "embed": "![[_attachments/meetings/2026-11-26-1000-sync/m-001.jpg|640]]",
        }
    ]
    stale = copy.parent / "m-old.jpg"
    stale.write_bytes(b"from an earlier run")
    copy.write_bytes(b"jpeg-m-001.jpX")  # same size: left alone
    moments.for_note(ws, picked, vault, "_attachments/meetings")
    assert copy.read_bytes() == b"jpeg-m-001.jpX" and stale.exists()
    assert moments.for_note(ws, [], vault, "x") == [] and not (vault / "x").exists()


def test_meetings_with_the_same_note_name_keep_their_own_pictures(tmp_path: Path):
    vault = tmp_path / "vault"
    first = _meeting(tmp_path / "2026-11-20-1000-sync", [_pic(5, 1, "first meeting slide")])
    second = _meeting(tmp_path / "2026-11-26-1000-sync", [_pic(5, 1, "second meeting slide")])
    (second / "moments/m-001.jpg").write_bytes(b"jpeg-other.jpg")  # same size as the first meeting's picture
    a = moments.for_note(first, [{**_pic(5, 1), "said": ""}], vault, "_attachments/meetings")
    b = moments.for_note(second, [{**_pic(5, 1), "said": ""}], vault, "_attachments/meetings")
    assert a[0]["embed"] != b[0]["embed"]
    assert (vault / "_attachments/meetings/2026-11-26-1000-sync/m-001.jpg").read_bytes() == b"jpeg-other.jpg"


def test_note_shows_key_moments_before_my_notes(tmp_path: Path):
    ws = _meeting(tmp_path / "ws", [_pic(5, 1)], _words(6.0, "you can see the dashboard here"))
    vault = tmp_path / "vault"
    target = vault / "Meetings" / "Review.md"
    target.parent.mkdir(parents=True)
    target.write_text("## My notes\n\nask about Europe\n")
    st = Status("Review", "2026-11-26T10:00:00", note_path=str(target), duration_s=120)
    text = fmt.run(ws, st, "Alex", [], vault=vault).read_text()
    assert (
        "## Key moments\n\n- **00:00:05** Q3 revenue by region\n  ![[_attachments/meetings/ws/m-001.jpg|640]]\n" in text
    )
    assert text.index("## Key moments") < text.index("## My notes") < text.index("## Transcript")
    assert fmt.my_notes(target) == "## My notes\n\nask about Europe"


def test_no_key_moments_section_without_pictures(tmp_path: Path):
    (tmp_path / "work").mkdir()
    (tmp_path / "work/utterances.json").write_text(json.dumps([["Alex", 0.0, "hi"]]))
    text = fmt.run(tmp_path, Status("m", "2026-11-26T10:00:00"), "Alex", []).read_text()
    assert "Key moments" not in text


def test_summary_stage_writes_captions(tmp_path: Path):
    ws = _meeting(tmp_path, [_pic(5, 1)], _words(6.0, "you can see the dashboard here"))
    st = Status("Review", "2026-11-26T10:00:00", duration_s=120)
    summarize._caption_moments(ws, st, lambda p: '{"1": "The revenue dashboard"}')
    assert json.loads((ws / moments.CAPTIONS).read_text()) == {"m-001.jpg": "The revenue dashboard"}

    def broken(prompt):
        raise RuntimeError("model crashed")

    (ws / moments.CAPTIONS).unlink()
    summarize._caption_moments(ws, st, broken)  # only the captions are lost
    assert not (ws / moments.CAPTIONS).exists()
