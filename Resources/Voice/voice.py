"""Prepares a voice sample and reads in that voice. Reads are checked with Whisper
when available, then joined, matched to the sample's brightness, and levelled.

    voice.py sample <engine> <recording.wav> <sample.wav>
    voice.py speak <engine> <sample.wav> <words.txt> <text.txt> <output.mp3|wav> [<whisper-cli> <model>]

`words.txt` holds what is said in the sample. Prints "PROGRESS <done> <total>" while
working. Nothing here uses the network.
"""
import gc
import os
import re
import signal as signals
import subprocess
import sys
import tempfile
import time
import unicodedata
from contextlib import contextmanager
from difflib import SequenceMatcher
from pathlib import Path
from typing import NamedTuple

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TRANSFORMERS_VERBOSITY"] = "error"  # Cut shows the last line of the errors.

import numpy as np
import soundfile as sf
from scipy import fft, ndimage, signal

RATE = 48_000
SAMPLE_SECONDS = 20.0
STEPS = 16  # More steps sound cleaner and take longer.
PATCH_SECONDS = 0.16  # The model writes sound in pieces of this length.
SPOKEN = 14.0  # Characters per second at a normal pace.
BLOCK = RATE * 10
CEILING = -1.5
K_WEIGHT = np.array([
    [1.53512486, -2.69169619, 1.19839281, 1, -1.69065929, 0.73248077],
    [1, -2, 1, 1, -1.99004745, 0.99007225],
], dtype=np.float32)


def mean_square(frames):
    return np.einsum("ij,ij->i", frames, frames) / frames.shape[1]


def loudness(wav, rate):
    step = rate // 50
    count = len(wav) // step
    return np.sqrt(mean_square(wav[: count * step].reshape(count, step))), step


def reduce_noise(wav):
    """Lowers steady background noise, such as a fan, by at most 14 dB."""
    size, hop = 2048, 512
    window = np.hanning(size + 1)[:-1].astype(np.float32)
    padded = np.pad(wav, (size, size + hop))
    frames = np.lib.stride_tricks.sliding_window_view(padded, size)[::hop] * window
    spectrum = fft.rfft(frames, axis=1)
    power = np.abs(spectrum) ** 2
    inside = slice(size // hop, len(power) - size // hop - 1)
    energy = power[inside].sum(axis=1)
    quiet = np.argsort(energy)[: max(8, len(energy) // 10)]
    noise = power[inside][quiet].mean(axis=0)
    smooth = ndimage.uniform_filter(power, size=(5, 3), mode="constant")
    gain = np.maximum(1 - 1.8 * noise / (smooth + 1e-12), 10 ** (-14 / 20))
    pieces = fft.irfft(spectrum * gain, n=size, axis=1) * window
    result, weight = np.zeros_like(padded), np.zeros_like(padded)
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


def vietnamese(text):
    return bool(re.search(r"[ăâđêôơưạ-ỹ]", text, re.IGNORECASE))


END_MARK = r"""[.!?…]["'”’»)\]]*"""
PICTOGRAPHS = re.compile(
    r"[©®™ℹ\u2190-\u21ff\u231a-\u231b\u23e9-\u23fa\u24c2\u25a0-\u27bf"
    r"\u2934\u2935\u2b00-\u2bff\u3030\u303d\u3297\u3299\U0001f000-\U0001faff]"
)
INVISIBLE = re.compile(r"[\u034f\u115f\u1160\u17b4\u17b5\u3164\uffa0\ufe00-\ufe0f\U000e0100-\U000e01ef]")


def sentences(text):
    start = 0
    for end in re.finditer(END_MARK + r"\s+", text):
        yield text[start : end.start() + len(end[0].rstrip())]
        start = end.end()
    if start < len(text):
        yield text[start:]


def clean_line(line):
    line = re.sub(r"^\s*(?:[•‣⁃∙·]+\s*|[-*+–—]\s+)", "", line)
    line = re.sub(r"[#*0-9]\ufe0f?\u20e3", " ", line)
    line = INVISIBLE.sub("", PICTOGRAPHS.sub(" ", line))
    line = "".join(c for c in line if c.isspace() or unicodedata.category(c) not in {"Cc", "Cf"})
    line = " ".join(unicodedata.normalize("NFC", line).split())
    if line and not re.search(END_MARK + "$", line):
        line = line.rstrip(" ,;:–—-") + "."
    return line


def spoken(text, vi=False):
    """Writes numbers, dates and prices in Vietnamese text as words."""
    if not (vi or vietnamese(text) or re.search(r"\b(?:phút|giờ|ngày|tháng)\b", text, re.IGNORECASE)):
        return text
    if not re.search(r"\d|[%&@/]|[A-ZĐ]\.[A-ZĐ]", text):
        return text
    from sea_g2p import Normalizer

    normalizer = Normalizer()
    return " ".join(normalizer.normalize(s) if re.search(r"\d|[%&@/]|[A-ZĐ]\.[A-ZĐ]", s) else s for s in sentences(text))


def split(text, limit=200):
    """Returns (piece, seconds of silence after it). Pieces end at sentences where possible."""
    pieces = []
    paragraphs = list(filter(None, map(clean_line, text.splitlines())))
    vi = any(map(vietnamese, paragraphs))
    for paragraph in paragraphs:
        parts = []
        for sentence in sentences(spoken(paragraph, vi)):
            while len(sentence) > limit:
                cut = max(sentence.rfind(mark, limit // 3, limit) for mark in ",;:") + 1
                cut = cut or sentence.rfind(" ", 0, limit) + 1 or limit
                parts.append(sentence[:cut].strip())
                sentence = sentence[cut:].strip()
            if parts and len(parts[-1]) + len(sentence) < limit and re.search(END_MARK + "$", parts[-1]):
                parts[-1] += " " + sentence
            else:
                parts.append(sentence)
        parts = [part for part in parts if re.search(r"\w", part)]
        pieces += [(part, 0.45 if re.search(END_MARK + "$", part) else 0.15) for part in parts[:-1]]
        pieces += [(part, 0.7) for part in parts[-1:]]
    return pieces


def trim(audio):
    level, step = loudness(audio, RATE)
    active = np.flatnonzero(level > max(0.004, np.max(level, initial=0) * 0.02))
    if len(active) == 0:
        return audio[:0], 0, 0
    first, last = active[0] * step, (active[-1] + 1) * step
    start, end = max(0, first - 2 * step), min(len(audio), last + 7 * step)
    audio = audio[start:end].copy()
    tail = end - last
    fade_in = RATE // 100
    fade_out = min(4 * step, max(fade_in, tail))
    audio[:fade_in] *= fade(fade_in)
    audio[-fade_out:] *= fade(fade_out)[::-1]
    return audio, first - start, tail


def fade(length):
    return 0.5 - 0.5 * np.cos(np.linspace(0, np.pi, length, dtype=np.float32))


def speech_spectrum(audio, rate):
    """Welch power and duration over frames loud enough to carry speech."""
    size, hop, length = 4096, 2048, len(audio)
    if len(audio) < size:
        audio = np.pad(audio, (0, size - len(audio)))
    frames = np.lib.stride_tricks.sliding_window_view(audio, size)[::hop]
    level = np.sqrt(mean_square(frames))
    active = level > max(np.percentile(level, 95) * 0.1, level.max() * 0.04, 1e-6)
    window = np.hanning(size + 1)[:-1].astype(np.float32)
    power = np.zeros(size // 2 + 1, dtype=np.float32)
    count = int(active.sum())
    for start in range(0, len(frames), 128):
        batch = frames[start : start + 128][active[start : start + 128]]
        if len(batch):
            power += (np.abs(fft.rfft(batch * window)) ** 2).sum(axis=0)
    power /= max(1, count) * rate * np.dot(window, window)
    edge_samples = int(active[0]) * (hop // 2) + int(active[-1]) * (hop // 2 + (len(audio) - size) % hop)
    return fft.rfftfreq(size, 1 / rate), power, min(length, count * hop + edge_samples) / rate


def filter_in_place(audio, taps):
    """Centres the FIR on each sample, keeping the original edges between blocks."""
    half = len(taps) // 2
    previous = np.zeros(half, dtype=np.float32)
    for start in range(0, len(audio), BLOCK):
        end = min(start + BLOCK, len(audio))
        section = audio[start : end + half]
        block = np.pad(section, (half, max(0, end + half - len(audio))))
        block[:half] = previous
        previous = block[end - start : end - start + half].copy()
        audio[start:end] = signal.oaconvolve(block, taps, mode="valid")


def match_brightness(audio, sample):
    """Applies one boost curve to the entire reading, in place."""
    reference, rate = sf.read(sample, dtype="float32", always_2d=True)
    rf, ref, ref_seconds = speech_spectrum(reference.mean(axis=1), rate)
    af, read, seconds = speech_spectrum(audio, RATE)
    if not (ref_seconds and seconds):
        return audio
    bands = 250 * 2 ** (np.arange(20) / 3)
    edge = 2 ** (1 / 6)
    bands = bands[bands * edge < min(rate, RATE) / 2]
    if not len(bands):
        return audio

    def levels(frequency, power):
        base = power[(frequency >= 250) & (frequency <= 2000)].sum() * frequency[1]
        return np.array([power[(frequency >= b / edge) & (frequency < b * edge)].mean()
                         for b in bands]) / max(base, 1e-12)

    difference = 10 * (np.log10(np.maximum(levels(rf, ref), 1e-12))
                       - np.log10(np.maximum(levels(af, read), 1e-12)))
    highs = difference[(bands >= 2000) & (bands <= 14000)]
    if not len(highs) or highs.mean() <= 0:
        return audio
    smooth = np.convolve(np.pad(difference, 1, mode="edge"), [0.25, 0.5, 0.25], mode="valid")
    boost = np.clip(smooth, 0, 7) * min(1, seconds / 12)
    if not np.any(boost[bands > 1400] > 0.05):
        return audio
    frequency = np.linspace(0, RATE / 2, 8193)
    gain = np.interp(np.log2(np.maximum(frequency, 1)), np.log2(np.r_[bands, bands[-1] * 2 ** (1 / 3)]),
                     np.r_[boost, 0])
    gain *= np.clip((frequency - 1500) / 500, 0, 1) * np.clip((18000 - frequency) / 4000, 0, 1)
    taps = signal.firwin2(4097, frequency, 10 ** (gain / 20), fs=RATE, window="bartlett").astype(np.float32)
    filter_in_place(audio, taps)
    return audio


def integrated_loudness(audio):
    """BS.1770 mono K-weighting and absolute and relative gates at 48 kHz."""
    if not len(audio):
        return -np.inf
    step = RATE // 10
    state = np.zeros((2, 2), dtype=np.float32)
    blocks = []
    for start in range(0, len(audio), BLOCK):
        weighted, state = signal.sosfilt(K_WEIGHT, audio[start : start + BLOCK], zi=state)
        frames = weighted[: len(weighted) // step * step].reshape(-1, step)
        blocks.append(mean_square(frames))
    if len(audio) < 4 * step:
        power = np.array([np.dot(weighted, weighted) / len(audio)])
    else:
        power = np.convolve(np.concatenate(blocks), np.full(4, 0.25, dtype=np.float32), "valid")
    absolute = power[power > 10 ** ((-70 + 0.691) / 10)]
    if not len(absolute):
        return -np.inf
    return -0.691 + 10 * np.log10(absolute[absolute > absolute.mean() * 0.1].mean())


def master_level(audio):
    """Raises the reading toward -16 LUFS with a 5 ms look-ahead and an 80 ms release."""
    level = integrated_loudness(audio)
    if not np.isfinite(level):
        return
    step = RATE // 1000
    peaks = np.empty((len(audio) + step - 1) // step, dtype=np.float32)
    for start in range(0, len(audio), BLOCK):
        section = audio[start : start + BLOCK]
        frames = np.pad(section, (0, -len(section) % step)).reshape(-1, step)
        offset = start // step
        peaks[offset : offset + len(frames)] = np.abs(frames).max(axis=1)
    peak_db = 20 * np.log10(np.maximum(peaks, 1e-12))
    gain = min(-16 - level, CEILING + 7 - peak_db.max())

    # A 2 dB knee eases into limiting. Both ends of a bin must cover its peak.
    over = peak_db + gain - CEILING
    demand = np.maximum(over, np.clip(over + 1, 0, 2) ** 2 / 4)
    edges = np.r_[np.float32(0), demand]
    np.maximum(edges[:-1], demand, out=edges[:-1])
    envelope = edges.copy()
    for ahead in range(1, 5):
        np.maximum(envelope[:-ahead], edges[ahead:] * (1 - ahead / 5), out=envelope[:-ahead])
    release, held = np.exp(-1 / 80), 0.0
    for index, needed in enumerate(envelope):
        held = max(float(needed), held * release)
        envelope[index] = held
    gains = (10 ** ((gain - envelope) / 20)).astype(np.float32)
    position = np.arange(step, dtype=np.float32) / step
    for start in range(0, len(audio), BLOCK):
        section = audio[start : start + BLOCK]
        first, last = start // step, (start + len(section) + step - 1) // step
        ramp = gains[first:last, None] + np.diff(gains[first : last + 1])[:, None] * position
        section *= ramp.ravel()[: len(section)]


class Take(NamedTuple):
    file: Path
    length: int
    head: int
    tail: int


def join(takes, pieces, rng):
    """Places takes so the pause includes the quiet sound already on either side."""
    layout, gaps = [], []
    for take, (_, pause) in zip(takes, pieces):
        if not take.length:
            continue
        start = 0
        if layout:
            before, previous, pause_before = layout[-1]
            end = before + previous.length
            start = end + round(pause_before * rng.uniform(0.85, 1.15) * RATE) - previous.tail - take.head
            gaps.append((min(start, end), max(start, end)))
        layout.append((start, take, pause))
    audio = np.zeros(layout[-1][0] + layout[-1][1].length if layout else 0, dtype=np.float32)
    end = 0
    for start, take, _ in layout:
        wav, _ = sf.read(take.file, dtype="float32")
        overlap = max(0, end - start)
        if overlap:
            length = min(overlap, max(take.head, RATE // 100))
            crossfade = fade(length)
            wav[:length] = audio[start : start + length] * (1 - crossfade) + wav[:length] * crossfade
        end = start + len(wav)
        audio[start:end] = wav
    return audio, gaps


def room_tone(audio, gaps, rng):
    """Fills joins with decorrelated sound from the reading's quietest frames."""
    size, crossfade = 2048, RATE // 100
    frames = audio[: len(audio) // size * size].reshape(-1, size)
    level = mean_square(frames)
    for start, end in gaps:
        level[max(0, start - crossfade) // size : (end + crossfade + size - 1) // size] = 0
    eligible = np.flatnonzero(level > 1e-14)
    if not len(eligible):
        return
    count = min(64, max(1, len(eligible) // 10))
    quiet = eligible[np.argpartition(level[eligible], count - 1)[:count]]
    target = min(0.001, np.sqrt(level[quiet].mean()))
    spectrum = np.abs(fft.rfft(frames[quiet] * np.hanning(size).astype(np.float32))) ** 2
    magnitude = np.sqrt(spectrum.mean(axis=0))
    band = fft.rfftfreq(size)
    ceiling = 10 ** (CEILING / 20)
    for start, end in gaps:
        lo, hi = max(0, start - crossfade), min(len(audio), end + crossfade)
        length = hi - lo
        amplitude = np.interp(fft.rfftfreq(length), band, magnitude).astype(np.float32)
        phase = rng.uniform(-np.pi, np.pi, len(amplitude)).astype(np.float32)
        tone = fft.irfft(amplitude * np.exp(1j * phase), n=length)
        tone *= target / max(np.sqrt(np.dot(tone, tone) / length), 1e-12)
        edge = min(crossfade, length // 2)
        tone[:edge] *= fade(edge)
        tone[length - edge :] *= fade(edge)[::-1]
        section = audio[lo:hi]
        section += np.clip(tone, -ceiling - section, ceiling - section)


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
            take = trim(reduce_noise(audio))  # The reading copies the room noise of the sample.
            length = len(take[0]) / RATE
            if not ran_on and length > expected * 0.45:
                return take
            if best is None or abs(length - expected) < abs(len(best[0]) / RATE - expected):
                best = take
        return best


def read_takes(engine, sample, words, jobs, report):
    reader = Reader(engine, sample, words)
    total = sum(len(piece) for piece, _, _ in jobs)
    takes, done = [], 0
    try:
        for piece, seed, file in jobs:
            patches = 0

            def patch():
                nonlocal patches
                patches += 1
                share = min(0.98, patches * PATCH_SECONDS * SPOKEN / len(piece))
                report((done + share * len(piece)) / total)

            reader.on_patch = patch
            audio, head, tail = reader.read(piece, seed)
            sf.write(file, normalize_level(audio), RATE, subtype="FLOAT")
            takes.append(Take(file, len(audio), head, tail))
            done += len(piece)
            report(done / total)
    finally:
        # The decoder callbacks retain the model. Collect the cycle before Whisper starts.
        mx = reader.mx
        del reader
        gc.collect()
        mx.clear_cache()
    return takes


def comparison_words(text, vi):
    text = unicodedata.normalize("NFC", spoken(text, vi))
    raw = re.findall(r"[^\W_]+", text)
    plain = [re.sub(r"[\u0300-\u036f]", "", unicodedata.normalize("NFD", w.lower().replace("đ", "d")))
             for w in raw]
    return raw, plain


def southern(word):
    word = re.sub(r"^gi(?=[aeiouy])|^[dvr]", "d", word)
    word = re.sub(r"^gh?|^h", "g", "di" if word == "gi" else word)
    word = re.sub(r"^tr|^ch", "ch", word)
    word = re.sub(r"^[sx]", "s", word)
    word = re.sub(r"(?:ng|nh|n)$", "n", word)
    return re.sub(r"(?:ch|c|t)$", "t", word)


VI_SYLLABLE = re.compile(
    r"(?:ngh|ng|nh|ch|gh|gi|kh|ph|qu|th|tr|[bcdghklmnprstvx])?"
    r"(?:[aeiouy]|ai|ao|au|ay|eo|eu|ia|ie|iu|oa|oe|oi|ua|ue|ui|uo|uu|uy|ya|ye|"
    r"ieu|oai|oao|oay|oeo|uai|uao|uay|uoi|uou|uya|uye|uyu|yeu)(?:ch|ng|nh|[cmnpt])?"
)


def foreign_word(raw, plain):
    return raw.isascii() and ((len(raw) > 1 and raw.isupper()) or not VI_SYLLABLE.fullmatch(plain))


def close_word(left, right):
    return left == right or (min(len(left), len(right)) >= 4
                             and SequenceMatcher(None, left, right).ratio() >= 0.8)


def word_errors(expected, heard, vi):
    """Aligns words so a pair of skipped or extra words can be told from substitutions."""
    raw, want = comparison_words(expected, vi)
    _, got = comparison_words(heard, vi)
    foreign = [vi and foreign_word(r, w) for r, w in zip(raw, want)]
    if not want or all(foreign):
        return False, 0
    want_dialect = list(map(southern, want)) if vi else want
    got_dialect = list(map(southern, got)) if vi else got
    rows = [[(j, 0, 1) for j in range(len(got) + 1)]]
    for i, word in enumerate(want):
        previous = rows[-1]
        row = [(previous[0][0] + int(not foreign[i]), 1, 0)]
        for j, heard_word in enumerate(got, 1):
            if foreign[i]:
                # Whisper can hear a loanword as several Vietnamese syllables.
                width = min(j, max(3, (len(word) + 2) // 3))
                options = [(previous[j - used][0], 1, used) for used in range(width + 1)]
            else:
                same = close_word(word, heard_word) or close_word(want_dialect[i], got_dialect[j - 1])
                options = [(previous[j - 1][0] + int(not same), 1, 1), (previous[j][0] + 1, 1, 0)]
            options.append((row[-1][0] + 1, 0, 1))
            row.append(min(options, key=lambda option: option[0]))
        rows.append(row)
    i, j = len(want), len(got)
    wrong = rows[i][j][0]
    consecutive, last = False, 0
    while i or j:
        _, left, right = rows[i][j]
        edit = left - right if not (left and foreign[i - 1]) else 0
        consecutive |= edit != 0 and edit == last
        last = edit
        i, j = i - left, j - right
    return consecutive or wrong > 0.25 * len(want), wrong


@contextmanager
def starting():
    """Lets the owner record a temporary directory or child before handling termination."""
    pending = []
    handler = signals.signal(signals.SIGTERM, lambda *event: pending.append(event))
    try:
        yield
    finally:
        signals.signal(signals.SIGTERM, handler)
        if pending:
            handler(*pending[0])


def whisper_checks(cli, model, takes, pieces, vi):
    child = None
    try:
        command = [cli, "-m", model, "-l", "vi" if vi else "auto", "-nt", "-np", "-otxt"]
        outputs = []
        for take in takes:
            wav, _ = sf.read(take.file, dtype="float32")
            input_file = take.file.with_name(take.file.stem + "-16k.wav")
            wav = signal.resample_poly(wav, 1, 3) if len(wav) else np.zeros(1600, dtype=np.float32)
            sf.write(input_file, wav, 16_000)
            command += ["-f", str(input_file)]
            outputs.append(input_file.with_suffix(".wav.txt"))
        with starting():
            child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)
        if child.wait() == 0:
            return [word_errors(piece, file.read_text(encoding="utf-8"), vi) for piece, file in zip(pieces, outputs)]
    except (OSError, RuntimeError, UnicodeError):
        return None
    finally:
        if child is not None and child.poll() is None:
            child.kill()
            child.wait()


def checked_takes(engine, sample, words, pieces, folder, seed, vi, cli, model, progress):
    jobs = [(piece, seed + i * 10, folder / f"{i}-0.wav") for i, (piece, _) in enumerate(pieces)]
    takes = read_takes(engine, sample, words, jobs, lambda share: progress(share * 0.92))
    if not (cli and model and os.access(cli, os.X_OK) and Path(model).is_file()):
        return takes
    scores = whisper_checks(cli, model, takes, [piece for piece, _, _ in jobs], vi)
    progress(0.94)
    if not scores:
        return takes
    flagged = [i for i, (flag, _) in enumerate(scores) if flag]
    if flagged:
        retries = [(jobs[i][0], jobs[i][1] + attempt * 3, folder / f"{i}-{attempt}.wav")
                   for i in flagged for attempt in (1, 2)]
        alternatives = read_takes(engine, sample, words, retries, lambda share: progress(0.94 + share * 0.04))
        checked = whisper_checks(cli, model, alternatives, [piece for piece, _, _ in retries], vi)
        if checked:
            for k, (take, (_, wrong)) in enumerate(zip(alternatives, checked)):
                i = flagged[k // 2]
                if wrong < scores[i][1]:
                    takes[i], scores[i] = take, (False, wrong)
    progress(0.99)
    return takes


def speak(engine, sample, words, text, output, cli=None, model=None):
    text = Path(text).read_text(encoding="utf-8")
    pieces = split(text)
    if not pieces:
        raise SystemExit("There is no text to read.")
    total = sum(len(piece) for piece, _ in pieces)

    def progress(share):
        print(f"PROGRESS {share * total:.3f} {total}", flush=True)

    def stop(signum, _frame):
        signals.signal(signum, signals.SIG_IGN)
        raise SystemExit(128 + signum)

    progress(0)
    words = spoken(" ".join(Path(words).read_text(encoding="utf-8").split()))
    seed = int(os.environ.get("CUT_VOICE_SEED") or time.time_ns() % 2 ** 31)
    rng = np.random.default_rng(seed % 2 ** 64)
    handler = signals.signal(signals.SIGTERM, stop)
    scratch = None
    try:
        with starting():
            scratch = tempfile.TemporaryDirectory(prefix="cut-voice-")
        takes = checked_takes(engine, sample, words, pieces, Path(scratch.name), seed,
                              vietnamese(unicodedata.normalize("NFC", text)), cli, model, progress)
        audio, gaps = join(takes, pieces, rng)
        if not audio.any():
            raise SystemExit("The engine returned no sound. Try again.")
        match_brightness(audio, sample)
        master_level(audio)
        if gaps:
            room_tone(audio, gaps, rng)
        options = {"bitrate_mode": "CONSTANT", "compression_level": 0.6} if Path(output).suffix.lower() == ".mp3" else {}
        sf.write(output, audio, RATE, **options)
        progress(1)
    finally:
        if scratch is not None:
            scratch.cleanup()
        signals.signal(signals.SIGTERM, handler)


if __name__ == "__main__":
    {"sample": sample, "speak": speak}[sys.argv[1]](*sys.argv[2:])
