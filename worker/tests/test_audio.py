import numpy as np
import pytest
import soundfile as sf
from pathlib import Path
from ghostnotes_worker.audio import split

SR = 48000


def _write_stereo(path: Path, left: np.ndarray, right: np.ndarray) -> None:
    sf.write(path, np.stack([left, right], axis=1), SR, subtype="PCM_16")


def test_split_writes_mono_channels(tmp_path: Path):
    t = np.linspace(0, 1, SR, dtype="float32")
    _write_stereo(tmp_path / "recording.wav", np.sin(2 * np.pi * 440 * t) * 0.5, np.zeros(SR, dtype="float32"))
    res = split(tmp_path)
    sys_d, _ = sf.read(res.system_wav)
    mic_d, _ = sf.read(res.mic_wav)
    assert sys_d.ndim == 1 and mic_d.ndim == 1
    assert abs(sys_d).max() > 0.3 and abs(mic_d).max() < 0.01
    assert res.echo_bleed is False


def test_echo_bleed_detected_when_channels_correlate(tmp_path: Path):
    rng = np.random.default_rng(42)
    speech = (rng.standard_normal(SR * 2) * np.sin(np.linspace(0, 12, SR * 2)) ** 2).astype("float32") * 0.4
    _write_stereo(tmp_path / "recording.wav", speech, speech * 0.5)  # same signal both sides = bleed
    assert split(tmp_path).echo_bleed is True


def test_split_reports_rms_per_channel(tmp_path: Path):
    t = np.linspace(0, 1, SR, dtype="float32")
    loud = np.sin(2 * np.pi * 440 * t) * 0.5
    silent = np.zeros(SR, dtype="float32")
    _write_stereo(tmp_path / "recording.wav", loud, silent)
    res = split(tmp_path)
    expected_loud_rms = float(np.sqrt((loud**2).mean()))
    assert res.system_rms == pytest.approx(expected_loud_rms, rel=1e-3)
    assert res.mic_rms == pytest.approx(0.0, abs=1e-6)


def _old_in_memory_split(meeting_dir: Path):
    """The pre-streaming split, kept verbatim as the reference for the streamed one."""
    from ghostnotes_worker.audio import BLEED_CORR, SPEECH_RMS, _envelope

    data, sr = sf.read(meeting_dir / "recording.wav", dtype="float32")
    left, right = data[:, 0], data[:, 1]
    system_rms = float(np.sqrt((left**2).mean()))
    mic_rms = float(np.sqrt((right**2).mean()))
    bleed = False
    if system_rms > SPEECH_RMS and mic_rms > SPEECH_RMS:
        el, er = _envelope(left, sr), _envelope(right, sr)
        with np.errstate(invalid="ignore"):
            corr = float(np.corrcoef(el, er)[0, 1])
        bleed = bool(corr > BLEED_CORR) if not np.isnan(corr) else False
    return left, right, bleed, system_rms, mic_rms


@pytest.mark.parametrize("bleed", [True, False])
def test_streamed_split_matches_in_memory_split(mocker, tmp_path: Path, bleed: bool):
    rng = np.random.default_rng(7)
    n = int(SR * 23.37)  # several blocks plus a partial block and a partial 50 ms window
    gate = (np.sin(np.linspace(0, 40, n)) > 0).astype("float32")
    left = (rng.standard_normal(n) * gate * 0.3).astype("float32")
    right = left * 0.6 if bleed else (rng.standard_normal(n) * (1 - gate) * 0.3).astype("float32")
    _write_stereo(tmp_path / "recording.wav", np.clip(left, -1, 1), np.clip(right, -1, 1))

    corrcoef = mocker.spy(np, "corrcoef")
    ref_left, ref_right, ref_bleed, ref_sys_rms, ref_mic_rms = _old_in_memory_split(tmp_path)
    res = split(tmp_path)
    ref_envs, envs = (c.args for c in corrcoef.call_args_list)
    assert all(np.array_equal(a, b) for a, b in zip(envs, ref_envs, strict=True))
    assert np.array_equal(
        sf.read(res.system_wav, dtype="int16")[0], sf.read(tmp_path / "recording.wav", dtype="int16")[0][:, 0]
    )
    assert np.array_equal(
        sf.read(res.mic_wav, dtype="int16")[0], sf.read(tmp_path / "recording.wav", dtype="int16")[0][:, 1]
    )
    assert np.array_equal(sf.read(res.system_wav, dtype="float32")[0], ref_left)
    assert res.echo_bleed is ref_bleed is bleed
    assert res.system_rms == pytest.approx(ref_sys_rms, rel=1e-5)
    assert res.mic_rms == pytest.approx(ref_mic_rms, rel=1e-5)


def test_split_memory_is_bounded(tmp_path: Path):
    import tracemalloc

    n = SR * 120
    tone = (np.sin(np.arange(n, dtype="float32") * 0.05) * 0.3).astype("float32")
    _write_stereo(tmp_path / "recording.wav", tone, tone * 0.5)
    del tone
    tracemalloc.start()
    split(tmp_path)
    _, peak = tracemalloc.get_traced_memory()
    tracemalloc.stop()
    whole_recording_f32 = n * 2 * 4  # 46 MB: what reading the whole file costs
    assert peak < whole_recording_f32 / 2, f"peak {peak / 1e6:.1f} MB"
