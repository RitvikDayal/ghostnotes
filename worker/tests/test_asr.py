import json
from pathlib import Path

import numpy as np
import pytest

from ghostnotes_worker import asr

FAKE = {
    "segments": [
        {"words": [{"word": " hello", "start": 0.0, "end": 0.4}, {"word": " there", "start": 0.5, "end": 0.9}]},
        {"words": [{"word": " bye", "start": 2.0, "end": 2.3}]},
    ]
}


def test_transcribe_channel_flattens_words(mocker, tmp_path: Path):
    mocker.patch("ghostnotes_worker.asr._mlx_transcribe", return_value=FAKE)
    words = asr.transcribe_channel(tmp_path / "x.wav", "model")
    assert [w.text for w in words] == ["hello", "there", "bye"]
    assert words[2].start == 2.0


def test_transcribe_channel_skips_malformed_word(mocker, tmp_path: Path):
    fake = {
        "segments": [
            {
                "words": [
                    {"word": " hello", "start": 0.0, "end": 0.4},
                    {"word": " broken", "start": 0.5},
                    {"word": " bye", "start": 2.0, "end": 2.3},
                ]
            }
        ]
    }
    mocker.patch("ghostnotes_worker.asr._mlx_transcribe", return_value=fake)
    words = asr.transcribe_channel(tmp_path / "x.wav", "model")
    assert [w.text for w in words] == ["hello", "bye"]


def test_run_writes_transcript_json(mocker, tmp_path: Path):
    mocker.patch("ghostnotes_worker.asr._mlx_transcribe", return_value=FAKE)
    (tmp_path / "work").mkdir()
    (tmp_path / "work/system.wav").touch()
    (tmp_path / "work/mic.wav").touch()
    asr.run(tmp_path, "model")
    data = json.loads((tmp_path / "transcript.json").read_text())
    assert set(data) == {"system", "mic"} and data["mic"][0][0] == "hello"


def test_run_skips_channel_in_skip_channels(mocker, tmp_path: Path):
    mock_transcribe = mocker.patch("ghostnotes_worker.asr._mlx_transcribe", return_value=FAKE)
    (tmp_path / "work").mkdir()
    (tmp_path / "work/system.wav").touch()
    (tmp_path / "work/mic.wav").touch()
    asr.run(tmp_path, "model", skip_channels={"system"})
    data = json.loads((tmp_path / "transcript.json").read_text())
    assert data["system"] == []
    assert data["mic"][0][0] == "hello"
    # _mlx_transcribe must never be called for the skipped channel's wav
    called_paths = [call.args[0] for call in mock_transcribe.call_args_list]
    assert str(tmp_path / "work/system.wav") not in [str(p) for p in called_paths]
    assert mock_transcribe.call_count == 1


@pytest.mark.slow
def test_real_transcription_on_fixture(fixture_wav, tmp_path: Path, caplog):
    import logging
    import shutil
    from ghostnotes_worker.audio import split

    shutil.copy(fixture_wav, tmp_path / "recording.wav")
    split(tmp_path)
    with caplog.at_level(logging.INFO, logger="ghostnotes_worker.asr"):
        asr.run(tmp_path, "mlx-community/whisper-large-v3-turbo")
    assert "mic.wav: detected language en" in caplog.text
    data = json.loads((tmp_path / "transcript.json").read_text())
    mic_text = " ".join(w[0] for w in data["mic"]).lower()
    assert "standup" in mic_text or "pipeline" in mic_text


def test_mlx_transcribe_disables_conditioning_and_skips_hallucinated_silence(mocker, tmp_path: Path):
    mocker.patch("mlx_whisper.audio.load_audio", return_value=np.zeros(16000, dtype="float32"))
    spy = mocker.patch("mlx_whisper.transcribe", return_value=FAKE)
    asr._mlx_transcribe(tmp_path / "x.wav", "model", "en")
    kwargs = spy.call_args.kwargs
    assert kwargs["condition_on_previous_text"] is False
    assert kwargs["hallucination_silence_threshold"] == 2.0
    assert kwargs["word_timestamps"] is True


def test_voiced_window_picks_loudest_30s():
    sr = 16000
    audio = np.zeros(100 * sr, dtype="float32")
    audio[5 * sr : 6 * sr] = 0.9  # a short loud blip early on
    audio[61 * sr : 91 * sr] = np.random.default_rng(0).uniform(-0.3, 0.3, 30 * sr)
    window = asr._voiced_window(audio)
    assert len(window) == 30 * sr
    assert np.array_equal(window, audio[61 * sr : 91 * sr])


def test_voiced_window_returns_short_audio_whole():
    audio = np.ones(10 * 16000, dtype="float32")
    assert asr._voiced_window(audio) is audio


def test_configured_language_skips_detection(mocker, tmp_path: Path):
    mocker.patch("mlx_whisper.audio.load_audio", return_value=np.zeros(16000, dtype="float32"))
    get_model = mocker.patch("mlx_whisper.transcribe.ModelHolder.get_model")
    spy = mocker.patch("mlx_whisper.transcribe", return_value=FAKE)
    asr._mlx_transcribe(tmp_path / "x.wav", "model", "hi")
    assert spy.call_args.kwargs["language"] == "hi"
    get_model.assert_not_called()


def test_language_detected_on_voiced_window_when_unset(mocker, tmp_path: Path):
    import mlx.core as mx

    sr = 16000
    audio = np.zeros(120 * sr, dtype="float32")
    audio[80 * sr : 110 * sr] = 0.2
    mocker.patch("mlx_whisper.audio.load_audio", return_value=mx.array(audio))
    model = mocker.Mock(is_multilingual=True, dims=mocker.Mock(n_mels=128))
    model.detect_language.return_value = (None, {"en": 0.2, "hi": 0.7, "de": 0.1})
    mocker.patch("mlx_whisper.transcribe.ModelHolder.get_model", return_value=model)
    mel = mocker.patch("mlx_whisper.audio.log_mel_spectrogram", return_value=mx.zeros((3000, 128)))
    spy = mocker.patch("mlx_whisper.transcribe", return_value=FAKE)
    asr._mlx_transcribe(tmp_path / "x.wav", "model", None)
    assert np.array_equal(np.array(mel.call_args.args[0]), audio[80 * sr : 110 * sr])
    assert spy.call_args.kwargs["language"] == "hi"


def test_run_passes_language_through(mocker, tmp_path: Path):
    spy = mocker.patch("ghostnotes_worker.asr._mlx_transcribe", return_value=FAKE)
    (tmp_path / "work").mkdir()
    asr.run(tmp_path, "model", language="hi")
    assert [c.args[2] for c in spy.call_args_list] == ["hi", "hi"]


def _words(texts: list[str]) -> list[asr.Word]:
    return [asr.Word(t, float(i), i + 0.5) for i, t in enumerate(texts)]


def test_collapse_cuts_single_word_loop_to_three():
    words = _words(["so"] + ["no", "No,", "no."] * 73 + ["no", "okay"])
    out = asr._collapse_repeats(words)
    assert [w.text for w in out] == ["so", "no", "No,", "no.", "okay"]
    assert out[-1].start == words[-1].start


def test_collapse_cuts_phrase_loop_to_three():
    out = asr._collapse_repeats(_words(["I", "think", "so"] * 6 + ["right"]))
    assert [w.text for w in out] == ["I", "think", "so"] * 3 + ["right"]


def test_collapse_keeps_three_or_fewer_repeats():
    texts = ["very", "very", "very", "good", "go", "on", "go", "on", "go", "on"]
    assert [w.text for w in asr._collapse_repeats(_words(texts))] == texts


def test_transcribe_channel_collapses_loops(mocker, tmp_path: Path):
    fake = {"segments": [{"words": [{"word": " no", "start": i, "end": i + 0.2} for i in range(220)]}]}
    mocker.patch("ghostnotes_worker.asr._mlx_transcribe", return_value=fake)
    assert [w.text for w in asr.transcribe_channel(tmp_path / "x.wav", "model")] == ["no"] * 3
