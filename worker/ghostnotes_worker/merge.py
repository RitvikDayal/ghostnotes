import json
import math
from bisect import bisect_right
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from ghostnotes_worker.asr import normalise

GAP_SPLIT_S = 3.0
ECHO_S = 0.5
ENVELOPE_S = 0.05  # one envelope frame; matches audio.ENVELOPE_MS
ECHO_WINDOW = 20  # frames of local correlation (1 s)
ECHO_MAX_LAG = 5  # frames (250 ms) the speaker sound may take to reach the mic
ECHO_SIMILARITY = 0.9  # real laptop-speaker echo measured 0.93-0.99; your voice over it stays below
SYSTEM_ACTIVE = 0.004  # mean absolute level of the system side that counts as sound


@dataclass
class Utterance:
    speaker: str
    start: float
    text: str


def _speaker_for(midpoint: float, turns: list[tuple[str, float, float]], starts: list[float]) -> str:
    """Speaker of the turn containing midpoint, else of the nearest turn; turns are sorted and disjoint."""
    if not turns:
        return "Others"
    i = bisect_right(starts, midpoint) - 1
    if i >= 0 and midpoint <= turns[i][2]:
        return turns[i][0]
    near = [j for j in (i, i + 1) if 0 <= j < len(turns)]
    return turns[min(near, key=lambda j: max(turns[j][1] - midpoint, midpoint - turns[j][2]))][0]


def _window_similarity(x: np.ndarray, y: np.ndarray, w: int) -> np.ndarray:
    """Cosine similarity of x and y over a centred window of w frames, at every frame. Not mean-centred
    on purpose: your own voice adds energy the system side cannot explain, which lowers it."""
    k = np.ones(w)
    xy, xx, yy = np.convolve(x * y, k, "same"), np.convolve(x * x, k, "same"), np.convolve(y * y, k, "same")
    with np.errstate(invalid="ignore", divide="ignore"):
        r = xy / np.sqrt(xx * yy)
    return np.nan_to_num(r)


def echo_frames(system: np.ndarray, mic: np.ndarray) -> np.ndarray:
    """Frames where the mic only carries the other side played through the speakers: the system side is
    sounding and the mic's loudness follows it (allowing a short delay). Your own voice, alone or over
    the other side, does not follow the system envelope, so it is not flagged."""
    n = min(len(system), len(mic))
    s, m = system[:n].astype(np.float64), mic[:n].astype(np.float64)
    best = np.zeros(n)
    for lag in range(ECHO_MAX_LAG + 1):
        delayed = np.concatenate([np.zeros(lag), s[: n - lag]])
        best = np.maximum(best, _window_similarity(delayed, m, ECHO_WINDOW))
    active = np.convolve((s > SYSTEM_ACTIVE).astype(float), np.ones(ECHO_WINDOW), "same") > 0
    return (best > ECHO_SIMILARITY) & active


def drop_echo_frames(mic: list[list], is_echo: np.ndarray) -> list[list]:
    """Drop mic words that sit mostly inside echo frames."""
    kept = []
    for text, start, end in mic:
        i0 = int(start / ENVELOPE_S)
        i1 = max(i0 + 1, math.ceil(end / ENVELOPE_S))
        span = is_echo[i0:i1]
        if span.size and span.mean() > 0.5:
            continue
        kept.append([text, start, end])
    return kept


def _drop_echo(mic: list[list], system: list[list]) -> list[list]:
    """Drop mic words that repeat a system word with the same text within ECHO_S: remote audio heard by the mic."""
    by_text: dict[str, list[tuple[float, float]]] = defaultdict(list)
    for text, start, end in system:
        by_text[normalise(text)].append((start, end))
    for spans in by_text.values():
        spans.sort()
    kept = []
    for text, start, end in mic:
        spans = by_text.get(normalise(text), [])
        i = bisect_right(spans, (end + ECHO_S, float("inf")))
        # one ASR stream's words do not overlap, so the latest span starting in range ends last
        if i and spans[i - 1][1] >= start - ECHO_S:
            continue
        kept.append([text, start, end])
    return kept


def _utterances(tagged: list[tuple[str, float, float, str]]) -> list[Utterance]:
    """Group one side's (speaker, start, end, word) into utterances split on speaker change or a long gap."""
    utts: list[Utterance] = []
    last_end = 0.0
    for speaker, start, end, word in sorted(tagged, key=lambda t: t[1]):
        if utts and utts[-1].speaker == speaker and (start - last_end) <= GAP_SPLIT_S:
            utts[-1].text += f" {word}"
        else:
            utts.append(Utterance(speaker, start, word))
        last_end = end
    return utts


def run(meeting_dir: Path, my_name: str, turns_available: bool, mic_diarized: bool = False) -> list[Utterance]:
    transcript = json.loads((meeting_dir / "transcript.json").read_text())
    turns: list[tuple[str, float, float]] = []
    if turns_available and (meeting_dir / "speakers.json").exists():
        turns = sorted((tuple(t) for t in json.loads((meeting_dir / "speakers.json").read_text())), key=lambda t: t[1])
    starts = [t[1] for t in turns]

    mic_words = transcript["mic"]
    envelopes = meeting_dir / "work" / "envelopes.npy"
    if envelopes.exists() and transcript["system"]:
        env = np.load(envelopes)
        mic_words = drop_echo_frames(mic_words, echo_frames(env[0], env[1]))
    mic = [
        (_speaker_for((start + end) / 2, turns, starts) if mic_diarized else my_name, start, end, text)
        for text, start, end in _drop_echo(mic_words, transcript["system"])
    ]
    system = [
        (_speaker_for((start + end) / 2, turns, starts), start, end, text) for text, start, end in transcript["system"]
    ]
    # Grouping each side before interleaving keeps crosstalk from shredding lines into single words.
    utts = sorted(_utterances(mic) + _utterances(system), key=lambda u: u.start)

    (meeting_dir / "work" / "utterances.json").parent.mkdir(exist_ok=True)
    (meeting_dir / "work" / "utterances.json").write_text(
        json.dumps([[u.speaker, u.start, u.text] for u in utts], ensure_ascii=False)
    )
    return utts
