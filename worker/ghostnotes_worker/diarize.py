import json
import logging
import string
from dataclasses import dataclass
from pathlib import Path

log = logging.getLogger(__name__)

SENKO_SAMPLE_RATE = 16000


@dataclass
class Turn:
    speaker: str
    start: float
    end: float


def _senko_diarize(wav: Path) -> list[tuple[str, float, float]]:
    """Adapter to senko. senko.Diarizer.diarize_samples(samples, 16000) requires 16kHz mono
    samples in [-1, 1] (AudioFormatError otherwise) and returns None if no speech is
    detected, or a dict with "merged_segments": [{"speaker","start","end"}, ...].
    Resample/flatten to that exact format here; nothing else in this module knows senko."""
    import numpy as np
    import soundfile as sf
    from scipy.signal import resample_poly

    import senko

    data, sr = sf.read(str(wav), dtype="float32")
    mono = data if data.ndim == 1 else data.mean(axis=1)  # the split channels are mono: no copy
    del data
    if sr != SENKO_SAMPLE_RATE:
        from math import gcd

        g = gcd(sr, SENKO_SAMPLE_RATE)
        mono = resample_poly(mono, SENKO_SAMPLE_RATE // g, sr // g)

    # Resampling can overshoot full scale, and diarize_samples rejects samples outside [-1, 1].
    mono = np.clip(mono, -1.0, 1.0).astype(np.float32)
    result = senko.Diarizer().diarize_samples(mono, SENKO_SAMPLE_RATE, source_name=wav.name)

    if result is None:
        return []
    return [(seg["speaker"], float(seg["start"]), float(seg["end"])) for seg in result["merged_segments"]]


def run(meeting_dir: Path, channel: str = "system") -> list[Turn] | None:
    try:
        raw = sorted(_senko_diarize(meeting_dir / "work" / f"{channel}.wav"), key=lambda t: t[1])
        order: dict[str, str] = {}
        for label, _, _ in raw:
            if label not in order:
                n = len(order)
                order[label] = f"Speaker {string.ascii_uppercase[n] if n < 26 else n + 1}"
        turns = [Turn(order[label], s, e) for label, s, e in raw]
        (meeting_dir / "speakers.json").write_text(json.dumps([[t.speaker, t.start, t.end] for t in turns]))
        return turns
    except Exception as exc:  # degradation contract: never fail the pipeline
        log.warning("diarization failed, degrading to my_name/Others: %s", exc)
        return None
