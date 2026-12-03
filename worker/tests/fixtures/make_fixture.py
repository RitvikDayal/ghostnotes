"""Generate a synthetic stereo meeting WAV: L=remote (2 voices), R=me (1 voice)."""

import subprocess
import tempfile
from pathlib import Path

import numpy as np
import soundfile as sf

OUT = Path(__file__).parent / "meeting.wav"
SR = 48000
SCRIPT = [
    ("R", "Samantha", "Good morning everyone, let us start the standup."),
    ("L", "Daniel", "Yesterday I finished the billing review and today I will look at the cache."),
    ("R", "Samantha", "Great. I am working on the export pipeline today, no blockers."),
    ("L", "Karen", "I have a question about the onboarding flow, can we sync after this call?"),
    ("R", "Samantha", "Sure, ping me after lunch. That is all from my side."),
]


def say(voice: str, text: str) -> np.ndarray:
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
        subprocess.run(
            ["say", "-v", voice, "-o", f.name, "--data-format=LEI16@48000", text],
            check=True,
        )
        data, sr = sf.read(f.name, dtype="float32")
    assert sr == SR
    return data if data.ndim == 1 else data[:, 0]


def main() -> None:
    left, right = [], []
    for channel, voice, text in SCRIPT:
        audio = say(voice, text)
        gap = np.zeros(int(0.5 * SR), dtype="float32")
        if channel == "L":
            left += [audio, gap]
            right += [np.zeros_like(audio), gap]
        else:
            right += [audio, gap]
            left += [np.zeros_like(audio), gap]
    stereo = np.stack([np.concatenate(left), np.concatenate(right)], axis=1)
    sf.write(OUT, stereo, SR, subtype="PCM_16")
    print(f"wrote {OUT} ({stereo.shape[0] / SR:.1f}s)")


if __name__ == "__main__":
    main()
