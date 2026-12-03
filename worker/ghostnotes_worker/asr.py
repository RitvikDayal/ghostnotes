import json
import logging
import os
import re
from dataclasses import dataclass
from pathlib import Path

import numpy as np

log = logging.getLogger(__name__)

SILENT_RMS = 0.001
WHISPER_SR = 16000
LANG_WINDOW_S = 30
MAX_REPEATS = 3


@dataclass
class Word:
    text: str
    start: float
    end: float


def normalise(text: str) -> str:
    return re.sub(r"[^\w']", "", text.lower())


def _collapse_repeats(words: list[Word]) -> list[Word]:
    """Cut a word or 1-4 word phrase repeated back to back more than MAX_REPEATS times down to MAX_REPEATS."""
    keys = [normalise(w.text) for w in words]
    out: list[Word] = []
    i = 0
    while i < len(words):
        for n in range(1, 5):
            reps = 1
            while keys[i + reps * n : i + (reps + 1) * n] == keys[i : i + n]:
                reps += 1
            if reps > MAX_REPEATS:
                out += words[i : i + MAX_REPEATS * n]
                i += reps * n
                break
        else:
            out.append(words[i])
            i += 1
    return out


def _voiced_window(audio: np.ndarray, sr: int = WHISPER_SR, window_s: int = LANG_WINDOW_S) -> np.ndarray:
    """The window_s-second slice with the most energy, found on whole-second steps."""
    if len(audio) <= window_s * sr:
        return audio
    seconds = audio[: len(audio) // sr * sr].reshape(-1, sr)
    energy = np.einsum("ij,ij->i", seconds, seconds)
    start = int(np.argmax(np.convolve(energy, np.ones(window_s), mode="valid")))
    return audio[start * sr : (start + window_s) * sr]


def _mlx_transcribe(wav: Path, model: str, language: str | None) -> dict:
    import mlx.core as mx
    import mlx_whisper  # deferred: heavy import
    from mlx_whisper.audio import N_FRAMES, load_audio, log_mel_spectrogram, pad_or_trim
    from mlx_whisper.transcribe import ModelHolder

    audio = np.array(load_audio(str(wav)))
    if language is None:
        # mlx_whisper would detect on the first 30 s only, often silence or small talk.
        # ModelHolder is its own cache, so transcribe() below reuses the model loaded here.
        whisper = ModelHolder.get_model(model, mx.float16)
        if whisper.is_multilingual:
            mel = log_mel_spectrogram(_voiced_window(audio), n_mels=whisper.dims.n_mels)
            _, probs = whisper.detect_language(pad_or_trim(mel, N_FRAMES, axis=-2).astype(mx.float16))
            language = max(probs, key=probs.get)
            log.info("%s: detected language %s (p=%.2f)", wav.name, language, probs[language])
    # Both settings are mlx_whisper's own guards against repetition loops and text invented over silence.
    return mlx_whisper.transcribe(
        audio,
        path_or_hf_repo=model,
        word_timestamps=True,
        language=language,
        condition_on_previous_text=False,
        hallucination_silence_threshold=2.0,
    )


def transcribe_channel(wav: Path, model: str, language: str | None = None) -> list[Word]:
    result = _mlx_transcribe(wav, model, language)
    words: list[Word] = []
    for seg in result.get("segments", []):
        for w in seg.get("words", []):
            if not all(k in w for k in ("word", "start", "end")):
                continue
            words.append(Word(w["word"].strip(), float(w["start"]), float(w["end"])))
    return _collapse_repeats(words)


def run(meeting_dir: Path, model: str, skip_channels: set[str] = frozenset(), language: str | None = None) -> None:
    out = {}
    for ch in ("system", "mic"):
        if ch in skip_channels:
            out[ch] = []
            continue
        out[ch] = [
            [w.text, w.start, w.end] for w in transcribe_channel(meeting_dir / "work" / f"{ch}.wav", model, language)
        ]
    target = meeting_dir / "transcript.json"
    tmp = target.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(out, ensure_ascii=False, indent=1))
    os.replace(tmp, target)
