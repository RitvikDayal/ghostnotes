import json
import shutil
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf

from ghostnotes_worker import cli, state
from ghostnotes_worker.audio import SplitResult

SR = 48000


def _cfg(mocker, **over):
    values = dict(my_name="Alex", asr_model="m", known_speakers=[], language=None, summary=True, summary_model="q")
    values.update(vault_path=Path("/vault"), people_folder="People", attachments_folder="_attachments/meetings")
    return mocker.Mock(**{**values, **over})


def _mock_all(mocker, tmp_path, bleed=False, turns=object(), system_rms=0.05, mic_rms=0.05, summary=True):
    mocker.patch("ghostnotes_worker.cli._load_config", return_value=_cfg(mocker, summary=summary))
    mocker.patch(
        "ghostnotes_worker.audio.split",
        return_value=SplitResult(tmp_path / "s.wav", tmp_path / "m.wav", bleed, system_rms, mic_rms),
    )
    mocker.patch("ghostnotes_worker.asr.run")
    mocker.patch("ghostnotes_worker.diarize.run", return_value=turns)
    mocker.patch("ghostnotes_worker.merge.run", return_value=[])
    mocker.patch("ghostnotes_worker.summarize.run", return_value={"summary": []})
    mocker.patch("ghostnotes_worker.format.run", return_value=tmp_path / "n.md")


def test_process_runs_all_stages_to_done(mocker, tmp_path: Path):
    state.init(tmp_path, "m")
    _mock_all(mocker, tmp_path)
    assert cli.process(tmp_path) == 0
    assert state.load(tmp_path).stage == "done"


def test_process_records_degradations(mocker, tmp_path: Path):
    state.init(tmp_path, "m")
    _mock_all(mocker, tmp_path, bleed=True, turns=None)
    cli.process(tmp_path)
    st = state.load(tmp_path)
    assert "echo_bleed" in st.degraded and "diarization" in st.degraded


def test_process_resumes_after_error(mocker, tmp_path: Path):
    state.init(tmp_path, "m")
    _mock_all(mocker, tmp_path)
    mocker.patch("ghostnotes_worker.asr.run", side_effect=RuntimeError("oom"))
    assert cli.process(tmp_path) == 1
    st = state.load(tmp_path)
    assert st.stage == "error" and "split" in st.completed
    # retry succeeds and does NOT rerun split
    split_spy = mocker.patch("ghostnotes_worker.audio.split")
    mocker.patch("ghostnotes_worker.asr.run")
    assert cli.process(tmp_path) == 0
    split_spy.assert_not_called()


def test_process_fallback_to_mic_diarization_when_system_silent(mocker, tmp_path: Path):
    """System channel dead, mic loud: diarize must run on the mic channel and merge must
    attribute mic words by turn (not hard-label my_name); 'single_channel' recorded as degraded."""
    state.init(tmp_path, "m")
    _mock_all(mocker, tmp_path, system_rms=0.0001, mic_rms=0.05, turns=[])
    diarize_spy = mocker.patch("ghostnotes_worker.diarize.run", return_value=[])
    merge_spy = mocker.patch("ghostnotes_worker.merge.run", return_value=[])

    assert cli.process(tmp_path) == 0

    diarize_spy.assert_called_once_with(tmp_path, channel="mic")
    _, merge_kwargs = merge_spy.call_args
    assert merge_kwargs["mic_diarized"] is True

    st = state.load(tmp_path)
    assert "single_channel" in st.degraded


def test_process_skips_asr_for_silent_system_channel(mocker, tmp_path: Path):
    """Real split() on a loud-mic/silent-system recording; only asr._mlx_transcribe is mocked.
    Proves the silent system channel never reaches transcription and transcript.json ends up
    with system=[] — the actual bug from the E2E (whisper hallucinating on silence)."""
    t = np.linspace(0, 1, SR, dtype="float32")
    mic = np.sin(2 * np.pi * 440 * t) * 0.5
    system = np.zeros(SR, dtype="float32")
    sf.write(tmp_path / "recording.wav", np.stack([system, mic], axis=1), SR, subtype="PCM_16")

    mocker.patch("ghostnotes_worker.cli._load_config", return_value=_cfg(mocker, summary=False))
    mock_transcribe = mocker.patch(
        "ghostnotes_worker.asr._mlx_transcribe",
        return_value={"segments": [{"words": [{"word": " hi", "start": 0.0, "end": 0.2}]}]},
    )
    mocker.patch("ghostnotes_worker.format.run", return_value=tmp_path / "n.md")

    state.init(tmp_path, "m")
    assert cli.process(tmp_path) == 0

    st = state.load(tmp_path)
    assert "diarization" not in st.degraded  # silence is not a failure

    transcript = json.loads((tmp_path / "transcript.json").read_text())
    assert transcript["system"] == []
    assert transcript["mic"][0][0] == "hi"

    # _mlx_transcribe must only have been called for mic.wav, never system.wav
    called = [str(call.args[0]) for call in mock_transcribe.call_args_list]
    assert str(tmp_path / "work" / "system.wav") not in called
    assert str(tmp_path / "work" / "mic.wav") in called


@pytest.mark.slow
def test_worker_end_to_end_on_fixture(mocker, fixture_wav, tmp_path: Path):
    from ghostnotes_worker.config import DEFAULT_SUMMARY_MODEL

    cfg = _cfg(mocker, asr_model="mlx-community/whisper-large-v3-turbo", summary_model=DEFAULT_SUMMARY_MODEL)
    mocker.patch("ghostnotes_worker.cli._load_config", return_value=cfg)
    shutil.copy(fixture_wav, tmp_path / "recording.wav")
    state.init(tmp_path, "fixture-meeting")
    assert cli.process(tmp_path) == 0
    note = (tmp_path / "fixture-meeting.md").read_text()
    assert "type: meeting" in note and "Alex" in note
    # whisper and the summary model load in one process here, so this also covers releasing whisper first
    assert "summary" not in state.load(tmp_path).degraded and "## Summary" in note


def test_retry_between_diarize_and_merge_keeps_mic_diarized(mocker, tmp_path: Path):
    state.init(tmp_path, "m")
    _mock_all(mocker, tmp_path, system_rms=0.0001, mic_rms=0.05, turns=[])
    mocker.patch("ghostnotes_worker.merge.run", side_effect=RuntimeError("merge crashed"))
    assert cli.process(tmp_path) == 1
    assert state.load(tmp_path).completed == ["split", "asr", "diarize"]
    merge_spy = mocker.patch("ghostnotes_worker.merge.run", return_value=[])
    assert cli.process(tmp_path) == 0
    assert merge_spy.call_args.kwargs["mic_diarized"] is True


def test_bad_config_marks_meeting_error(mocker, tmp_path: Path):
    state.init(tmp_path, "m")
    mocker.patch("ghostnotes_worker.cli._load_config", side_effect=KeyError("asr_model"))
    assert cli.process(tmp_path) == 1
    st = state.load(tmp_path)
    assert st.stage == "error" and "asr_model" in st.error


def test_second_worker_exits_3_while_lock_held(mocker, tmp_path: Path):
    import fcntl

    state.init(tmp_path, "m")
    _mock_all(mocker, tmp_path)
    with open(tmp_path / ".lock", "a") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert cli.process(tmp_path) == 3
        assert state.load(tmp_path).completed == []
    assert cli.process(tmp_path) == 0
    with open(tmp_path / ".lock", "a") as after:
        fcntl.flock(after, fcntl.LOCK_EX | fcntl.LOCK_NB)  # released once the worker returns


@pytest.mark.parametrize("tty", [False, True])
def test_logging_rotates_and_streams_only_on_tty(mocker, tmp_path: Path, tty: bool):
    import logging
    from logging.handlers import RotatingFileHandler

    mocker.patch("ghostnotes_worker.cli.LOG_DIR", tmp_path)
    mocker.patch("sys.stderr").isatty.return_value = tty
    basic = mocker.patch("logging.basicConfig")
    cli._setup_logging()
    handlers = basic.call_args.kwargs["handlers"]
    (rot,) = [h for h in handlers if isinstance(h, RotatingFileHandler)]
    assert (rot.baseFilename, rot.maxBytes, rot.backupCount) == (str(tmp_path / "worker.log"), 5 * 1024 * 1024, 3)
    streams = [h for h in handlers if type(h) is logging.StreamHandler]
    assert len(streams) == (1 if tty else 0)
    rot.close()


def test_success_deletes_split_wavs_only(mocker, tmp_path: Path):
    state.init(tmp_path, "m")
    _mock_all(mocker, tmp_path)
    work = tmp_path / "work"
    work.mkdir()
    for name in ("system.wav", "mic.wav", "utterances.json"):
        (work / name).touch()
    (tmp_path / "recording.wav").touch()
    mocker.patch("ghostnotes_worker.merge.run", side_effect=RuntimeError("boom"))
    assert cli.process(tmp_path) == 1
    assert (work / "system.wav").exists() and (work / "mic.wav").exists()  # a retry still needs them
    mocker.patch("ghostnotes_worker.merge.run", return_value=[])
    assert cli.process(tmp_path) == 0
    assert sorted(p.name for p in work.iterdir()) == ["channel_stats.json", "utterances.json"]
    assert (tmp_path / "recording.wav").exists()


def test_failed_summary_degrades_and_still_writes_note(mocker, tmp_path: Path):
    state.init(tmp_path, "m")
    _mock_all(mocker, tmp_path)
    (tmp_path / "summary.json").write_text("{}")  # stale output from an earlier run
    summarize_spy = mocker.patch("ghostnotes_worker.summarize.run", return_value=None)
    format_spy = mocker.patch("ghostnotes_worker.format.run", return_value=tmp_path / "n.md")
    assert cli.process(tmp_path) == 0
    st = state.load(tmp_path)
    assert summarize_spy.call_args.args == (tmp_path, mocker.ANY, "Alex", "q")
    assert "summary" in st.degraded and st.stage == "done"
    assert format_spy.call_args.kwargs == {
        "vault": Path("/vault"),
        "people_folder": "People",
        "attachments_folder": "_attachments/meetings",
    }
    assert not (tmp_path / "summary.json").exists()


def test_summary_off_skips_model_and_clears_old_summary(mocker, tmp_path: Path):
    state.init(tmp_path, "m")
    _mock_all(mocker, tmp_path, summary=False)
    (tmp_path / "summary.json").write_text("{}")
    summarize_spy = mocker.patch("ghostnotes_worker.summarize.run")
    assert cli.process(tmp_path) == 0
    summarize_spy.assert_not_called()
    assert not (tmp_path / "summary.json").exists() and "summary" not in state.load(tmp_path).degraded


def test_speakers_prints_json_and_respects_the_lock(mocker, tmp_path: Path, capsys):
    import fcntl

    state.init(tmp_path, "m")
    (tmp_path / "work").mkdir()
    (tmp_path / "work" / "utterances.json").write_text(json.dumps([["Speaker A", 1.0, "hi"], ["Alex", 2.0, "yo"]]))
    mocker.patch("ghostnotes_worker.cli._load_config", return_value=_cfg(mocker))
    assert cli.speakers(tmp_path) == 0
    assert json.loads(capsys.readouterr().out) == [{"label": "Speaker A", "name": None, "sample": "(00:00:01) hi"}]
    with open(tmp_path / ".lock", "a") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert cli.speakers(tmp_path) == 3
    assert cli.speakers(tmp_path / "missing") == 1
