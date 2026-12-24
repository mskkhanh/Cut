"""Prepares a voice sample and reads text in that voice. Cut runs this as a separate
process, so the model leaves memory as soon as the work is done.

    voice.py sample <engine> <recording.wav> <sample.wav>
    voice.py speak <engine> <sample.wav> <words.txt> <text.txt> <output.mp3|wav>

`words.txt` holds what is said in the sample. Prints "PROGRESS <done> <total>" while
reading. Nothing here uses the network.
"""
import os
import re
import sys
import time
from pathlib import Path

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_VERBOSITY"] = "error"  # Cut shows the last line of the errors.

import numpy as np
import soundfile as sf

RATE = 48_000
SAMPLE_SECONDS = 20.0
STEPS = 16  # More steps sound cleaner and take longer.
PATCH_SECONDS = 0.16  # The model writes sound in pieces of this length.
SPOKEN = 14.0  # Characters per second at a normal pace.


def loudness(wav, rate):
    step = rate // 50
    count = len(wav) // step
    return np.sqrt(np.mean(wav[: count * step].reshape(count, step) ** 2, axis=1)), step


def reduce_noise(wav):
    """Lowers steady background noise, such as a fan, by at most 14 dB."""
    size, hop = 2048, 512
    window = np.hanning(size + 1)[:-1]
    padded = np.pad(wav, (size, size + hop))
    frames = np.lib.stride_tricks.sliding_window_view(padded, size)[::hop] * window
    spectrum = np.fft.rfft(frames, axis=1)
    power = np.abs(spectrum) ** 2
    inside = slice(size // hop, len(power) - size // hop - 1)
    energy = power[inside].sum(axis=1)
    quiet = np.argsort(energy)[: max(8, len(energy) // 10)]
    noise = power[inside][quiet].mean(axis=0)
    smooth = np.apply_along_axis(np.convolve, 0, power, np.ones(5) / 5, "same")
    smooth = np.apply_along_axis(np.convolve, 1, smooth, np.ones(3) / 3, "same")
    gain = np.maximum(1 - 1.8 * noise / (smooth + 1e-12), 10 ** (-14 / 20))
    pieces = np.fft.irfft(spectrum * gain, n=size, axis=1) * window
    result, weight = np.zeros(len(padded)), np.zeros(len(padded))
    for index, piece in enumerate(pieces):
        result[index * hop : index * hop + size] += piece
        weight[index * hop : index * hop + size] += window ** 2
    return (result / np.maximum(weight, 1e-3))[size : size + len(wav)].astype(np.float32)


def drop_clicks(speech):
    """Forgets sounds shorter than 0.4 s that stand a second or more from other sound."""
    edges = np.flatnonzero(np.diff(np.concatenate([[False], speech, [False]]).astype(int)))
    runs = edges.reshape(-1, 2)
    if len(runs) == 0:
        return
    breaks = np.flatnonzero(runs[1:, 0] - runs[:-1, 1] >= 50) + 1
    for group in np.split(runs, breaks):
        if group[-1, 1] - group[0, 0] < 20:
            speech[group[0, 0] : group[-1, 1]] = False


def best_sample(wav, rate):
    """The stretch of a recording that holds the most speech, cut at quiet points."""
    level, step = loudness(wav, rate)
    count = len(level)
    if count == 0:
        raise SystemExit("The recording is too short. Read for about 15 seconds.")
    loud = np.percentile(level, 95)
    if loud < 0.004:
        raise SystemExit("The recording is too quiet. Move closer to the microphone and try again.")
    speech = level > max(loud * 0.08, np.percentile(level, 5) * 1.5)
    drop_clicks(speech)
    if speech.sum() / 50 < 2.5:
        raise SystemExit("There is too little speech in the recording. Read for about 15 seconds.")
    active = np.flatnonzero(speech)
    first, last = max(0, active[0] - 5), min(count, active[-1] + 6)
    window = int(SAMPLE_SECONDS * 50)
    if last - first > window:
        total = np.concatenate([[0], np.cumsum(speech)])
        starts = np.arange(first, last - window + 1)
        # Prefer a start inside a pause, so the sample does not begin mid-word.
        score = total[starts + window] - total[starts] - 25 * speech[starts]
        first = int(starts[np.argmax(score)])
        last = first + window
        pause = np.flatnonzero(~speech[first + window // 2 : last])
        if len(pause):
            last = first + window // 2 + int(pause[-1]) + 1
    return wav[first * step : last * step]


def normalize_level(audio):
    """Brings speech to a normal level without clipping."""
    peak = float(np.max(np.abs(audio), initial=0))
    if peak == 0:
        return audio
    voiced = audio[np.abs(audio) > peak * 0.05]
    return audio * min(0.13 / float(np.sqrt(np.mean(voiced ** 2))), 0.95 / peak)


def sample(engine, recording, output):
    wav, rate = sf.read(recording, dtype="float32", always_2d=True)
    wav = wav.mean(axis=1)
    best_sample(wav, rate)  # Reports an unusable recording before the noise is touched.
    speech = best_sample(reduce_noise(wav), rate)
    patch = round(PATCH_SECONDS * rate)
    sf.write(output, normalize_level(np.pad(speech, (0, -len(speech) % patch))), rate)


def spoken(text):
    """Writes numbers, dates and prices in Vietnamese text as words."""
    if not re.search(r"[ăâđêôơưạ-ỹ]", text, re.IGNORECASE):
        return text
    from sea_g2p import Normalizer

    normalizer = Normalizer()
    sentences = re.split(r"(?<=[.!?…])\s+", text)
    return " ".join(normalizer.normalize(s) if re.search(r"\d|[%&@/]|[A-ZĐ]\.[A-ZĐ]", s) else s for s in sentences)


def split(text, limit=200):
    """Returns (piece, seconds of silence after it). Pieces end at sentences where possible."""
    pieces = []
    for paragraph in filter(None, (" ".join(line.split()) for line in text.splitlines())):
        parts = []
        for sentence in re.split(r"(?<=[.!?…])\s+", spoken(paragraph)):
            while len(sentence) > limit:
                cut = max(sentence.rfind(mark, limit // 3, limit) for mark in ",;:") + 1
                cut = cut or sentence.rfind(" ", 0, limit) + 1 or limit
                parts.append(sentence[:cut].strip())
                sentence = sentence[cut:].strip()
            if parts and len(parts[-1]) + len(sentence) < limit and re.search(r"[.!?…]$", parts[-1]):
                parts[-1] += " " + sentence
            else:
                parts.append(sentence)
        parts = [part for part in parts if re.search(r"\w", part)]
        pieces += [(part, 0.3 if re.search(r"[.!?…]$", part) else 0.12) for part in parts[:-1]]
        pieces += [(part, 0.6) for part in parts[-1:]]
    return pieces


def trim(audio):
    level, step = loudness(audio, RATE)
    active = np.flatnonzero(level > max(0.004, np.max(level, initial=0) * 0.02))
    if len(active) == 0:
        return audio[:0]
    audio = audio[max(0, active[0] - 2) * step : (active[-1] + 4) * step].copy()
    fade = np.linspace(0, 1, RATE // 100, dtype=np.float32)
    audio[: len(fade)] *= fade
    audio[-len(fade) :] *= fade[::-1]
    return audio


class Reader:
    def __init__(self, engine, sample, words):
        import mlx.core as mx
        from mlx_audio.tts.utils import load

        self.mx = mx
        mx.set_cache_limit(256 << 20)
        self.model = load(str(Path(engine) / "model"))
        self.sample, self.words = sample, words
        self.on_patch = lambda: None

        # The sample is the same for every piece of text, so it is encoded once. It holds
        # a whole number of patches, so the padding side makes no difference.
        encode_wav, encoded = self.model._encode_wav, []

        def encode_once(audio, **options):
            if not encoded:
                encoded.append(encode_wav(audio, **options))
            return encoded[0]

        # The audio model only looks back, by fewer than 16 frames. Working in short windows
        # gives the same sound with about 2 GB less memory.
        audio_model = self.model.audio_vae
        encode, decode = audio_model.encode, audio_model.decode

        def windows(length, size, context=16):
            for start in range(0, length, size):
                yield max(0, start - context), start, min(start + size, length)

        def encode_in_windows(wav, rate, hop=640):
            parts = []
            for first, start, end in windows(wav.shape[-1] // hop, 32):
                part = encode(wav[..., first * hop : end * hop], rate)[:, start - first :]
                mx.eval(part)
                parts.append(part)
                mx.clear_cache()
            return mx.concatenate(parts, axis=1)

        def decode_in_windows(latent, hop=1920):
            parts = []
            for first, start, end in windows(latent.shape[1], 16):
                part = decode(latent[:, first:end]).flatten()[(start - first) * hop : (end - first) * hop]
                parts.append(np.array(part.astype(mx.float32)))
                mx.clear_cache()
            return mx.array(np.concatenate(parts))

        draw = self.model.feat_decoder.sample

        def draw_and_report(*arguments, **options):
            self.on_patch()
            return draw(*arguments, **options)

        self.model._encode_wav = encode_once
        audio_model.encode = encode_in_windows
        audio_model.decode = decode_in_windows
        self.model.feat_decoder.sample = draw_and_report

    def read(self, text, seed):
        """Reads one piece. A reading that runs on or stops early is made again."""
        expected = len(text) / SPOKEN
        limit = int((expected * 2 + 3) / PATCH_SECONDS)
        best = None
        for attempt in range(3):
            self.mx.random.seed(seed + attempt)
            result = next(self.model.generate(
                " " + text, ref_audio=self.sample, prompt_audio=self.sample, prompt_text=self.words,
                inference_timesteps=STEPS, max_tokens=limit))
            audio = np.array(result.audio.astype(self.mx.float32)).reshape(-1)
            ran_on = len(audio) / RATE > (limit - 1) * PATCH_SECONDS
            audio = trim(reduce_noise(audio))  # The reading copies the room noise of the sample.
            if not ran_on and len(audio) / RATE > expected * 0.45:
                return audio
            if best is None or abs(len(audio) / RATE - expected) < abs(len(best) / RATE - expected):
                best = audio
        return best


def speak(engine, sample, words, text, output):
    pieces = split(Path(text).read_text(encoding="utf-8"))
    if not pieces:
        raise SystemExit("There is no text to read.")
    total = sum(len(piece) for piece, _ in pieces)
    print(f"PROGRESS 0 {total}", flush=True)
    reader = Reader(engine, sample, " ".join(Path(words).read_text(encoding="utf-8").split()))
    seed = int(os.environ.get("CUT_VOICE_SEED") or time.time_ns() % 2 ** 31)
    parts, done = [], 0
    for index, (piece, pause) in enumerate(pieces):
        patches = 0

        def report():
            nonlocal patches
            patches += 1
            share = min(0.98, patches * PATCH_SECONDS * SPOKEN / len(piece))
            print(f"PROGRESS {done + share * len(piece):.1f} {total}", flush=True)

        reader.on_patch = report
        parts.append(normalize_level(reader.read(piece, seed + index * 10)))
        done += len(piece)
        if index < len(pieces) - 1:
            parts.append(np.zeros(int(pause * RATE), dtype=np.float32))
    audio = np.concatenate(parts)
    if not audio.any():
        raise SystemExit("The engine returned no sound. Try again.")
    print(f"PROGRESS {total} {total}", flush=True)
    sf.write(output, audio, RATE)


if __name__ == "__main__":
    {"sample": sample, "speak": speak}[sys.argv[1]](*sys.argv[2:])
