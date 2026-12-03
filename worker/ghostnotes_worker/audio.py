from dataclasses import dataclass
from pathlib import Path

import numpy as np
import soundfile as sf

SPEECH_RMS = 0.01
BLEED_CORR = 0.6
BLOCK_S = 10
ENVELOPE_MS = 50


@dataclass
class SplitResult:
    system_wav: Path
    mic_wav: Path
    echo_bleed: bool
    system_rms: float
    mic_rms: float


def _envelope(x: np.ndarray, sr: int, win_ms: int = ENVELOPE_MS) -> np.ndarray:
    win = max(1, int(sr * win_ms / 1000))
    pad = (-len(x)) % win
    return np.abs(np.pad(x, (0, pad))).reshape(-1, win).mean(axis=1)


def split(meeting_dir: Path) -> SplitResult:
    """Split recording.wav into system.wav (left) and mic.wav (right), streaming in blocks to bound memory."""
    work = meeting_dir / "work"
    work.mkdir(exist_ok=True)
    system_wav, mic_wav = work / "system.wav", work / "mic.wav"
    with sf.SoundFile(meeting_dir / "recording.wav") as rec:
        if rec.channels != 2:
            raise ValueError(f"expected stereo recording.wav, got {rec.channels} channel(s)")
        sr = rec.samplerate
        win = max(1, int(sr * ENVELOPE_MS / 1000))
        # Whole envelope windows per block, so per-block envelopes join into the whole-file envelope.
        block = win * max(1, BLOCK_S * sr // win)
        sq_sum, frames = np.zeros(2), 0
        envs: tuple[list, list] = ([], [])
        with (
            sf.SoundFile(system_wav, "w", sr, 1, "PCM_16") as out_l,
            sf.SoundFile(mic_wav, "w", sr, 1, "PCM_16") as out_r,
        ):
            for data in rec.blocks(blocksize=block, dtype="float32"):
                for ch, out in enumerate((out_l, out_r)):
                    x = np.ascontiguousarray(data[:, ch])
                    out.write(x)
                    sq_sum[ch] += np.square(x, dtype=np.float64).sum()
                    envs[ch].append(_envelope(x, sr))
                frames += len(data)

    system_rms, mic_rms = (float(v) for v in np.sqrt(sq_sum / max(frames, 1)))
    el, er = np.concatenate(envs[0]), np.concatenate(envs[1])
    # Kept for merge, which drops mic words that only echo the system side.
    np.save(work / "envelopes.npy", np.stack([el, er]).astype(np.float32))
    bleed = False
    if system_rms > SPEECH_RMS and mic_rms > SPEECH_RMS:
        with np.errstate(invalid="ignore"):
            corr = float(np.corrcoef(el, er)[0, 1])
        bleed = bool(corr > BLEED_CORR) if not np.isnan(corr) else False
    return SplitResult(system_wav, mic_wav, bleed, system_rms, mic_rms)
