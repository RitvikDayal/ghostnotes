import numpy as np

from ghostnotes_worker import merge

FRAME = merge.ENVELOPE_S  # seconds per envelope frame


def _bursts(n, rng, p=0.5):
    """Speech-like envelope: on/off syllables with varying loudness."""
    on = rng.random(n // 4) < p
    return np.repeat(on * rng.uniform(0.02, 0.1, n // 4), 4)[:n].astype(np.float32)


def test_echo_frames_follow_the_system_side():
    rng = np.random.default_rng(1)
    n = 600  # 30 s
    system = _bursts(n, rng)
    system[400:] = 0  # the other side goes quiet for the last 10 s
    echo = 0.3 * np.roll(system, 2)  # the laptop speaker heard by the mic, 100 ms later
    own = np.zeros(n, np.float32)
    own[420:560] = _bursts(140, rng, p=0.8)  # you speak while the system is silent
    own[200:300] = 3 * _bursts(100, rng, p=0.8)  # and over the other side for 5 s
    mic = echo + own + rng.uniform(0, 0.001, n).astype(np.float32)

    is_echo = merge.echo_frames(system, mic)
    assert is_echo[20:180].mean() > 0.8, "pure echo is flagged"
    assert is_echo[420:560].mean() < 0.05, "your own speech with a silent system side is kept"
    assert is_echo[210:290].mean() < 0.3, "your speech over the other side is mostly kept"


def test_mic_words_inside_echo_are_dropped():
    is_echo = np.zeros(200, bool)
    is_echo[40:80] = True  # 2.0 s - 4.0 s
    words = [["ThailandX", 2.5, 3.0], ["mine", 5.0, 5.4], ["edge", 3.8, 4.6]]
    kept = merge.drop_echo_frames(words, is_echo)
    assert [w[0] for w in kept] == ["mine", "edge"]  # "edge" is mostly outside the echo window


def test_real_laptop_speaker_echo_is_dropped():
    """Two macOS voices played through the speakers (GhostNotes --e2e): the mic heard only echo, and
    Whisper turned part of it into "ThailandX"."""
    import json
    from pathlib import Path

    data = np.load(Path(__file__).parent / "fixtures" / "e2e_echo.npz")
    env, mic = data["envelopes"], json.loads(str(data["mic"]))
    kept = merge.drop_echo_frames(mic, merge.echo_frames(env[0], env[1]))
    assert "ThailandX" not in [w[0] for w in kept]
    assert len(kept) <= len(mic) * 0.15, f"most echo dropped: kept {len(kept)} of {len(mic)}"
