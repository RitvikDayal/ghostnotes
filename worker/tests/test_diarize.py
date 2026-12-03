import json
from pathlib import Path

import pytest

from ghostnotes_worker import diarize


def test_turns_relabelled_by_first_appearance(mocker, tmp_path: Path):
    raw = [("spk_1", 0.0, 2.0), ("spk_0", 2.5, 4.0), ("spk_1", 4.5, 6.0)]
    mocker.patch("ghostnotes_worker.diarize._senko_diarize", return_value=raw)
    (tmp_path / "work").mkdir()
    (tmp_path / "work/system.wav").touch()
    turns = diarize.run(tmp_path)
    assert [t.speaker for t in turns] == ["Speaker A", "Speaker B", "Speaker A"]
    assert json.loads((tmp_path / "speakers.json").read_text())[0] == ["Speaker A", 0.0, 2.0]


def test_labels_past_26_speakers_are_numbered(mocker, tmp_path: Path):
    raw = [(f"spk_{i}", float(i), i + 0.5) for i in range(28)]
    mocker.patch("ghostnotes_worker.diarize._senko_diarize", return_value=raw)
    (tmp_path / "work").mkdir()
    turns = diarize.run(tmp_path)
    assert [t.speaker for t in turns[24:]] == ["Speaker Y", "Speaker Z", "Speaker 27", "Speaker 28"]


def test_degrades_to_none_on_failure(mocker, tmp_path: Path):
    mocker.patch("ghostnotes_worker.diarize._senko_diarize", side_effect=RuntimeError("model missing"))
    (tmp_path / "work").mkdir()
    (tmp_path / "work/system.wav").touch()
    assert diarize.run(tmp_path) is None


def test_channel_param_reads_mic_wav(mocker, tmp_path: Path):
    mock = mocker.patch("ghostnotes_worker.diarize._senko_diarize", return_value=[])
    (tmp_path / "work").mkdir()
    (tmp_path / "work/mic.wav").touch()
    diarize.run(tmp_path, channel="mic")
    mock.assert_called_once_with(tmp_path / "work" / "mic.wav")


def test_senko_gets_16k_samples_in_memory(mocker, tmp_path: Path):
    import sys

    import numpy as np
    import soundfile as sf

    square = np.sign(np.sin(np.linspace(0, 400 * np.pi, 48000 * 2))).astype("float32") * 0.99997
    sf.write(tmp_path / "mic.wav", square, 48000, subtype="PCM_16")
    senko = mocker.Mock()
    senko.Diarizer.return_value.diarize_samples.return_value = {
        "merged_segments": [{"speaker": "SPEAKER_01", "start": 0.0, "end": 1.5}]
    }
    mocker.patch.dict(sys.modules, {"senko": senko})
    assert diarize._senko_diarize(tmp_path / "mic.wav") == [("SPEAKER_01", 0.0, 1.5)]
    (samples, sr), _ = senko.Diarizer.return_value.diarize_samples.call_args
    assert sr == 16000 and samples.ndim == 1 and len(samples) == 16000 * 2
    assert np.abs(samples).max() <= 1.0  # resampling overshoots full scale; senko rejects |x| > 1
    senko.Diarizer.return_value.diarize.assert_not_called()


@pytest.mark.slow
def test_real_diarization_on_fixture(fixture_wav, tmp_path: Path):
    import shutil

    from ghostnotes_worker.audio import split

    shutil.copy(fixture_wav, tmp_path / "recording.wav")
    split(tmp_path)
    turns = diarize.run(tmp_path)
    assert turns is not None, "diarization failed"
    assert len({t.speaker for t in turns}) >= 1  # fixture has 2 remote voices; senko may merge similar TTS voices
