import json
from pathlib import Path
from ghostnotes_worker import merge


def _setup(tmp_path: Path, turns) -> None:
    transcript = {
        "system": [["hello", 0.0, 0.4], ["alex", 0.5, 0.9], ["thanks", 10.0, 10.4]],
        "mic": [["hi", 1.5, 1.8], ["omar", 1.9, 2.4]],
    }
    (tmp_path / "transcript.json").write_text(json.dumps(transcript))
    if turns is not None:
        (tmp_path / "speakers.json").write_text(json.dumps(turns))


def test_merge_attributes_and_groups(tmp_path: Path):
    _setup(tmp_path, [["Speaker A", 0.0, 1.0], ["Speaker B", 9.5, 11.0]])
    utts = merge.run(tmp_path, "Alex", turns_available=True)
    assert [(u.speaker, u.text) for u in utts] == [
        ("Speaker A", "hello alex"),
        ("Alex", "hi omar"),
        ("Speaker B", "thanks"),
    ]
    assert utts[0].start == 0.0


def test_merge_degraded_labels_others(tmp_path: Path):
    _setup(tmp_path, None)
    utts = merge.run(tmp_path, "Alex", turns_available=False)
    assert {u.speaker for u in utts} == {"Alex", "Others"}


def test_gap_splits_same_speaker(tmp_path: Path):
    transcript = {"system": [], "mic": [["one", 0.0, 0.3], ["two", 8.0, 8.3]]}
    (tmp_path / "transcript.json").write_text(json.dumps(transcript))
    utts = merge.run(tmp_path, "Alex", turns_available=False)
    assert len(utts) == 2


def test_mic_diarized_attributes_by_turn_not_my_name(tmp_path: Path):
    transcript = {"system": [], "mic": [["hi", 0.0, 0.4], ["omar", 0.5, 0.9], ["thanks", 10.0, 10.4]]}
    (tmp_path / "transcript.json").write_text(json.dumps(transcript))
    (tmp_path / "speakers.json").write_text(json.dumps([["Speaker A", 0.0, 1.0], ["Speaker B", 9.5, 11.0]]))
    utts = merge.run(tmp_path, "Alex", turns_available=True, mic_diarized=True)
    assert [(u.speaker, u.text) for u in utts] == [
        ("Speaker A", "hi omar"),
        ("Speaker B", "thanks"),
    ]
    assert "Alex" not in {u.speaker for u in utts}


def test_mic_diarized_falls_back_to_others_without_turns(tmp_path: Path):
    transcript = {"system": [], "mic": [["hi", 0.0, 0.4]]}
    (tmp_path / "transcript.json").write_text(json.dumps(transcript))
    utts = merge.run(tmp_path, "Alex", turns_available=False, mic_diarized=True)
    assert [(u.speaker, u.text) for u in utts] == [("Others", "hi")]


def test_word_in_gap_gets_nearest_turn_speaker(tmp_path: Path):
    transcript = {"system": [["near", 2.0, 2.4], ["a", 4.0, 4.2], ["far", 8.0, 8.4], ["late", 30.0, 30.4]], "mic": []}
    (tmp_path / "transcript.json").write_text(json.dumps(transcript))
    (tmp_path / "speakers.json").write_text(json.dumps([["Speaker A", 0.0, 1.0], ["Speaker B", 9.5, 11.0]]))
    utts = merge.run(tmp_path, "Alex", turns_available=True)
    assert [(u.speaker, u.text) for u in utts] == [("Speaker A", "near a"), ("Speaker B", "far"), ("Speaker B", "late")]


def test_crosstalk_does_not_shred_lines(tmp_path: Path):
    remote = [[f"w{i}", i * 0.5, i * 0.5 + 0.4] for i in range(20)]  # Speaker A talks 0-10 s
    transcript = {"system": remote, "mic": [["yeah", 3.0, 3.3], ["right", 6.1, 6.4]]}
    (tmp_path / "transcript.json").write_text(json.dumps(transcript))
    (tmp_path / "speakers.json").write_text(json.dumps([["Speaker A", 0.0, 10.0]]))
    utts = merge.run(tmp_path, "Alex", turns_available=True)
    assert [(u.speaker, u.start, u.text) for u in utts] == [
        ("Speaker A", 0.0, " ".join(f"w{i}" for i in range(20))),
        ("Alex", 3.0, "yeah right"),
    ]


def test_mic_echo_of_system_word_dropped(tmp_path: Path):
    transcript = {
        "system": [["Hello", 1.0, 1.4], ["team", 1.5, 1.9]],
        "mic": [["hello,", 1.3, 1.6], ["bye", 1.1, 1.3], ["hello", 3.0, 3.4], ["TEAM.", 2.1, 2.4]],
    }
    (tmp_path / "transcript.json").write_text(json.dumps(transcript))
    utts = merge.run(tmp_path, "Alex", turns_available=False)
    mic_words = " ".join(u.text for u in utts if u.speaker == "Alex").split()
    assert mic_words == ["bye", "hello"]  # 'hello,' at 1.3 and 'TEAM.' at 2.1 echo the remote side
