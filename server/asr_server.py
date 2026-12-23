"""GPU inference server for LiveTrans. Runs on a CUDA host.

The Mac captures audio, segments it with VAD, and POSTs raw PCM here; this
process runs Whisper on the GPU and returns the Japanese text plus its English
translation. Audio never leaves your own machines, and nothing heard or
what was watched is written to the log: it counts lines, it does not quote
them.

Translation defaults to the host's ollama server (qwen-class LLMs are the only
backend here that translates colloquial speech correctly), falling back to
Whisper's own speech->English task when ollama is unreachable. Set
LIVETRANS_TRANSLATE_BACKEND=whisper to skip ollama entirely, or =nllb to use
the text->text NLLB model instead.

    python asr_server.py --host 0.0.0.0 --port 8765

POST /shutdown     exit now and release the GPU (unloads the ollama model too)
POST /prefetch     body: {"url": media or page URL, "page": page URL,
                          "headers": {"Referer": ..., "User-Agent": ...},
                          "duration": seconds or null,
                          "start": seconds into the video, 0 if absent,
                          "step": a dev step, "title": the page's, for the
                          list of processed videos, both optional,
                          "keep": false for a step job that keeps nothing
                          of the video (Incognito's), true if absent}
                   -> {"job": id}. Fetches the audio from there on with
                   ffmpeg (a page URL is resolved with yt-dlp first), and
                   finds the speech in it as it arrives, and transcribes
                   that in batches of about a minute of speech, each ending
                   in a pause (see choose_batch), the words of each put
                   into the pieces of a grid of cuts made at the pauses in
                   the audio (see CutGrid). A job running for the
                   same page is stopped.
GET  /prefetch/<id>?since=N
                   -> {"state": "running"|"paused"|"done"|"failed", "error": ...,
                       "duration": seconds or null, "start": seconds,
                       "fetched": seconds, "ready": seconds (both places in
                       the video, like "start"), "count": lines so far,
                       "lines": the lines from index N on, with absolute
                       "start"/"end"}
POST /prefetch/<id>/stop
POST /prefetch/<id>/pause, /prefetch/<id>/resume
                   holds or lets go the transcription (the GPU work); the
                   audio keeps being fetched. A paused job reports "paused".
POST /prefetch/<id>/bundle
                   body: {"title": "...", "url": "...", "duration": s}, all
                   optional: the title for the phone's list, and the media
                   playing on the page now with its length, taken in place
                   of the job's own (which may be a pre-roll ad's; a media
                   much shorter than the captions is refused). Dev mode
                   only: for a step job from the top of the video whose
                   captions have reached the end, keeps the video itself
                   beside the audio in the dev cache, its streams copied
                   as they are, and
                   writes bundle.json with the captions beside it, for the
                   phone app to download (see BundleFetch). -> {"bundle":
                   "running"}, or 409 with why not. The job's status then
                   says "bundle": "none"|"running"|"done"|"failed: <why>"
                   and "bundle_fetched": seconds of video so far, with
                   "bundle_url": where the phone fetches the bundles (the
                   dev cache served on the tailnet, set up by the server
                   itself; see ensure_bundle_serving) or null, and
                   "bundle_serve_error": why not, when it could not be.
POST /devcache/clear[?page=<url>][&bundle=1]
                   forgets what dev mode kept: every video, or the one at
                   page alone; with bundle=1 only what that one holds for
                   the phone, keeping its audio and findings.
                   -> {"cleared": how many}
POST /transcribe   body: raw PCM s16le mono 16kHz
                   query: beam_size=3, translate=1, prompt=<text said before>
                   -> {"ja": "...", "en": "...", "rtf": 0.05,
                       "lines": [{"ja": "...", "en": "...",
                                  "start": 0.3, "end": 2.1}, ...]}
                   "lines" is the same text, one sentence per entry, each
                   with where it starts and ends in the audio (seconds)
                   when its words could be placed.
GET /health       -> {"status": "ok", "asr": "...", "device": "cuda"}
GET /events?since=N
                   -> {"boot": id of this run of the server, "next": N to
                       ask from next time, "events": [{"seq": 12,
                       "at": seconds since 1970, "text": "..."}, ...]}
                   what the server told of its work (see `tell`) from N
                   on, for the app to list in dev mode. Only a dev step
                   tells anything: making captions tells nothing. It may
                   quote what was heard, as the lines of a job do, and
                   like them is only ever in memory: the last couple of
                   thousand, never in the log.
"""

import argparse
import collections
import contextlib
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import tempfile
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np

SAMPLE_RATE = 16000
ASR_MODEL = os.getenv("LIVETRANS_ASR_MODEL", "large-v3")
NLLB_DIR = os.getenv("LIVETRANS_NLLB_MODEL", "models/nllb-200-distilled-600M-ct2")
DEVICE = os.getenv("LIVETRANS_DEVICE", "cuda")
COMPUTE_TYPE = os.getenv("LIVETRANS_COMPUTE_TYPE", "float16")
# The NLLB build is int8; int8_float16 runs it natively on the GPU without
# dequantizing to fp16 first.
NLLB_COMPUTE_TYPE = os.getenv("LIVETRANS_NLLB_COMPUTE_TYPE", "int8_float16")
# "ollama" translates the transcript text with an LLM served by ollama;
# "whisper" runs a second Whisper pass over the same audio with task=translate;
# "nllb" translates the transcript text with NLLB.
TRANSLATE_BACKEND = os.getenv("LIVETRANS_TRANSLATE_BACKEND", "ollama").lower()
OLLAMA_URL = os.getenv("LIVETRANS_OLLAMA_URL", "http://localhost:11434").rstrip("/")
OLLAMA_MODEL = os.getenv("LIVETRANS_OLLAMA_MODEL", "qwen3.5:9b")
# ollama's own default unloads after 5 idle minutes; reloading qwen3.5:9b takes
# ~15s, which would stall a caption mid-session after any quiet stretch.
OLLAMA_KEEP_ALIVE = os.getenv("LIVETRANS_OLLAMA_KEEP_ALIVE", "30m")
OLLAMA_TIMEOUT = float(os.getenv("LIVETRANS_OLLAMA_TIMEOUT", "30"))

# The language the captions are translated into: "en" (English) or "zh"
# (Simplified Chinese), set by the app when it starts the server.
TARGETS = {"en": ("English", "eng_Latn"), "zh": ("Simplified Chinese", "zho_Hans")}
TARGET = os.getenv("LIVETRANS_TARGET", "en")


def _language():
    return TARGETS[TARGET][0]


def _ollama_prompt():
    return f"Translate this Japanese to natural {_language()}. Output only the translation, nothing else.\n\n"


# One VAD segment routinely holds several sentences (often several speakers),
# and Whisper frequently emits them with no punctuation at all, so there is
# nothing to split on mechanically. The LLM is translating anyway; have it mark
# the sentence boundaries in the same pass.
def _split_prompt(insist=False):
    return (
        "Below is a Japanese speech transcript. It may contain several sentences "
        "run together, often without punctuation, possibly from different speakers.\n"
        f"Split it into individual sentences and translate each into natural {_language()}.\n"
        "Output one sentence per line in exactly this format:\n"
        f"<Japanese sentence> ||| <{_language()} translation>\n"
        "Copy the Japanese characters exactly as given; do not add, drop, or change "
        "any. Output nothing else.\n"
        + (f"Before ||| copy the Japanese as given, never translated; after ||| write the "
           f"{_language()} translation, never the Japanese again.\n" if insist else "")
        + "\n"
    )


# Whisper now and then returns half a minute of speech as one segment with
# no punctuation. Among the other lines of a transcript the LLM leaves such
# a line whole; given it alone and told it is too long, it breaks it up.
def _long_prompt():
    return (
        "Below is one long stretch of Japanese speech, transcribed without sentence breaks.\n"
        "Break it into short lines, each a sentence or a clause, cutting after sentence "
        "endings and after connectives such as けど, ので, から, し, て or たら. "
        "A line should be at most about 40 Japanese characters.\n"
        f"Translate each line into natural {_language()}.\n"
        "Output one line per piece in exactly this format:\n"
        f"<Japanese> ||| <{_language()} translation>\n"
        "Copy the Japanese characters exactly as given, in order; do not add, drop, or "
        "change any. Output nothing else.\n\n"
    )


_PAIR_SEPARATOR = "|||"
# How much of the transcript the LLM's copy must match for its sentence
# breaks to be used.
_COPY_MIN_RATIO = 0.9
# Ignored when checking the LLM copied the transcript faithfully: it may add or
# drop punctuation at the boundaries it found, which is harmless.
_BOUNDARY_NOISE = set("。、，．,.!?！？…‥ 　\t\n")

_last_request_at = time.time()

# What the server tells of its work, for the app to list beside its own. A
# run of the server numbers the lines from one, and names itself so that a
# client can tell the numbering has started over.
EVENTS_KEPT = 2000
_boot = uuid.uuid4().hex[:8]
_events = collections.deque(maxlen=EVENTS_KEPT)
_events_lock = threading.Lock()
_event_count = 0


def tell(text):
    """A line for /events alone: it may quote what was heard, so it is
    never printed, and is gone with the server. For dev mode's work only:
    the production pipeline keeps no account of what it does."""
    global _event_count
    with _events_lock:
        _event_count += 1
        _events.append({"seq": _event_count, "at": round(time.time(), 3), "text": text})


def clock(seconds):
    """"4:05.3", a place in the video as the app shows it, to the tenth."""
    tenths = round(max(float(seconds), 0.0) * 10)
    return f"{tenths // 600}:{tenths % 600 / 10:04.1f}"


def events_since(since):
    with _events_lock:
        return {
            "boot": _boot,
            "next": _event_count,
            "events": [event for event in _events if event["seq"] > since],
        }


_asr = None
_nllb = None
_nllb_tok = None
# Flipped false when ollama proves unreachable. Nothing stands in for it:
# captions without their translation are no use, so from then on every
# translation fails (TranslatorDown) and so does the job asking for it.
_ollama_ok = TRANSLATE_BACKEND == "ollama"


class TranslatorDown(RuntimeError):
    """The translator, ollama, is out of reach: the job wanting it fails."""
# Whether to send "think": false. qwen-style thinking models need it or they
# burn latency on reasoning tokens; older models reject the field with a 400.
_ollama_supports_think = True
# Whisper and NLLB each hold their own CUDA context; serialize access so
# concurrent requests can't interleave batches on the same model.
_asr_lock = threading.Lock()
# Held while Whisper is loaded, so two first callers load it once.
_whisper_lock = threading.Lock()
_nllb_lock = threading.Lock()

_UNTRANSLATABLE = set("。、，．,.!?！？…‥「」『』（）()[]{}〜ー・~-—♪♬♩* \t\n")


def _whisper():
    """Whisper, loaded the first time it is wanted: at start when it
    captions (LIVETRANS_ASR whisper or hybrid), else never; it stands in
    for nothing, so ReazonSpeech leaves its few GB of the GPU free."""
    global _asr
    with _whisper_lock:
        if _asr is None:
            from faster_whisper import WhisperModel

            print(f"loading ASR {ASR_MODEL} on {DEVICE}/{COMPUTE_TYPE} ...", flush=True)
            t0 = time.time()
            _asr = WhisperModel(ASR_MODEL, device=DEVICE, compute_type=COMPUTE_TYPE)
            print(f"  ASR ready in {time.time() - t0:.1f}s", flush=True)
        return _asr


def load_models():
    global _nllb, _nllb_tok
    if ASR_BACKEND != "reazon":
        _whisper()
    elif not reazon_installed():
        print(f"ReazonSpeech k2 is not set up in {REAZON_DIR}: captions will fail", flush=True)

    if TRANSLATE_BACKEND == "ollama":
        threading.Thread(target=warm_ollama, daemon=True).start()
        return
    if TRANSLATE_BACKEND != "nllb":
        print("translation: whisper task=translate (NLLB not loaded)", flush=True)
        return

    if os.path.isdir(NLLB_DIR):
        import ctranslate2
        import transformers

        print(f"loading NLLB from {NLLB_DIR} ...", flush=True)
        t0 = time.time()
        _nllb_tok = transformers.AutoTokenizer.from_pretrained(
            NLLB_DIR, src_lang="jpn_Jpan"
        )
        _nllb = ctranslate2.Translator(
            NLLB_DIR, device=DEVICE, compute_type=NLLB_COMPUTE_TYPE
        )
        print(f"  NLLB ready in {time.time() - t0:.1f}s", flush=True)
    else:
        print(f"  NLLB dir {NLLB_DIR} missing - translation disabled", flush=True)


def _is_untranslatable(text):
    """True for segments that are only punctuation/filler markers."""
    stripped = text.strip()
    return not stripped or all(ch in _UNTRANSLATABLE for ch in stripped)


def decode_pcm(pcm_bytes):
    return np.frombuffer(pcm_bytes, dtype=np.int16).astype(np.float32) / 32768.0


# The speech recognizer that writes the Japanese, LIVETRANS_ASR, else
# The captions' recognizer, "reazon" unless LIVETRANS_ASR says "whisper"
# (faster-whisper, ASR_MODEL) or "hybrid": ReazonSpeech k2 (a zipformer trained on Japanese
# TV, run by sherpa-onnx on the CPU), which on two episodes heard the words
# right more often (227 of 287 subtitle lines against 200), mostly where
# Whisper wrote a word that sounds the same with the wrong kanji. It writes
# no punctuation and takes no prompt; Whisper still translates, when asked
# to, and hears the dev step's words.
REAZON_DIR = os.path.expanduser(os.getenv("LIVETRANS_REAZON_DIR", "~/livetrans/reazonspeech"))


def reazon_installed():
    """Whether ReazonSpeech's model files and sherpa-onnx are on the host.
    Without them the captions fail rather than fall back to Whisper: k2
    alone left the fewest captions wrong on both episodes measured (9% of
    subtitle lines against Whisper's 15-16%), and with nemo and qwen beside
    it fewer still."""
    import importlib.util

    files = ("encoder-epoch-99-avg-1.onnx", "decoder-epoch-99-avg-1.onnx", "joiner-epoch-99-avg-1.onnx", "tokens.txt")
    return all(os.path.exists(os.path.join(REAZON_DIR, f)) for f in files) and bool(importlib.util.find_spec("sherpa_onnx"))


ASR_BACKEND = (os.getenv("LIVETRANS_ASR") or "reazon").lower()
# ReazonSpeech is given a clip of speech at a time, none longer than this:
# a 30 s stretch with a long quiet part in it came out as two characters,
# where 15 s pieces of it were heard whole. A longer clip is cut at its
# quietest moment.
REAZON_PIECE = 15.0
# Silence put either side of each piece: without it the first or last word
# of a clip is now and then lost.
REAZON_PAD = 0.5
# A gap this long between two characters starts a new segment. Shorter
# gaps come inside words: the times of a word's characters can lie more
# than half a second apart (頭 0.0 s, 痛 1.7 s).
REAZON_SEGMENT_GAP = 1.0
_reazon = None
_reazon_lock = threading.Lock()


def _reazon_recognizer():
    global _reazon
    if _reazon is None:
        import sherpa_onnx

        _reazon = sherpa_onnx.OfflineRecognizer.from_transducer(
            encoder=os.path.join(REAZON_DIR, "encoder-epoch-99-avg-1.onnx"),
            decoder=os.path.join(REAZON_DIR, "decoder-epoch-99-avg-1.onnx"),
            joiner=os.path.join(REAZON_DIR, "joiner-epoch-99-avg-1.onnx"),
            tokens=os.path.join(REAZON_DIR, "tokens.txt"),
            num_threads=8, decoding_method="modified_beam_search",
        )
    return _reazon


def _reazon_pieces(audio, start, end, piece=None):
    """`start`..`end` (seconds into `audio`) in pieces of at most `piece`
    (REAZON_PIECE), each long one cut at the quietest tenth of a second in
    the second half of its first `piece`."""
    piece = piece or REAZON_PIECE
    pieces = []
    while end - start > piece:
        low, high = start + piece / 2, start + piece
        steps = np.arange(low, high - 0.1, 0.1)
        energy = [float(np.mean(audio[int(t * SAMPLE_RATE):int((t + 0.1) * SAMPLE_RATE)] ** 2)) for t in steps]
        cut = float(steps[int(np.argmin(energy))]) + 0.05
        pieces.append((start, cut))
        start = cut
    pieces.append((start, end))
    return pieces


def run_reazon(audio, words=None, breaks=None, clips=None, vad=False, piece=None):
    """run_whisper's transcription with ReazonSpeech in Whisper's place:
    the same segments, `words` (here each character, from its time to the
    next one's) and `breaks`. `clips` are [(start, end), ...] in seconds;
    without them the speech is found first, or with `vad` off the whole of
    the audio is taken. `piece`, the longest stretch heard at once
    (REAZON_PIECE)."""
    if audio.size == 0:
        return []
    length = audio.size / SAMPLE_RATE
    if clips is None:
        found = speech_clips(audio) if vad else [0.0, length]
        clips = list(zip(found[::2], found[1::2]))
    pieces = [p for a, b in clips for p in _reazon_pieces(audio, max(a, 0.0), min(b, length), piece) if p[1] - p[0] > 0.05]
    pad = np.zeros(int(REAZON_PAD * SAMPLE_RATE), dtype=np.float32)
    texts = []
    with _reazon_lock:
        recognizer = _reazon_recognizer()
        for a, b in pieces:
            stream = recognizer.create_stream()
            stream.accept_waveform(SAMPLE_RATE, np.concatenate([pad, audio[int(a * SAMPLE_RATE):int(b * SAMPLE_RATE)], pad]))
            recognizer.decode_stream(stream)
            tokens = list(stream.result.tokens)
            times = [min(max(a + t - REAZON_PAD, a), b) for t in stream.result.timestamps]
            segment = ""
            for k, (token, at) in enumerate(zip(tokens, times)):
                if k == 0 or at - times[k - 1] >= REAZON_SEGMENT_GAP:
                    if segment:
                        texts.append(segment)
                    segment = ""
                    if breaks is not None:
                        breaks.append((len(words), at))
                segment += token
                if words is not None:
                    after = times[k + 1] if k + 1 < len(times) else b
                    words.append((token, at, max(min(after, at + 1.0), at + 0.02)))
            if segment:
                texts.append(segment)
    return texts


# "hybrid": both, clip by clip: ReazonSpeech's words, except in a clip
# where it heard much less than Whisper. It now and then hears next to
# nothing in a loud, fast scene (9 characters for eight lines of shouting,
# at any window size) that Whisper hears whole.
HYBRID_RATIO = 0.6
HYBRID_MIN_CHARS = 4


def run_hybrid(audio, beam_size, prompt, words=None, breaks=None, clips=None, vad=False):
    """run_whisper's transcription by both recognizers: Whisper over all
    the clips, as it would alone, and ReazonSpeech over each; each clip's
    words, segments and breaks those of ReazonSpeech, unless it heard fewer
    than HYBRID_RATIO of Whisper's characters there (Whisper having heard
    HYBRID_MIN_CHARS or more), when they are Whisper's."""
    if audio.size == 0:
        return []
    words = [] if words is None else words
    length = audio.size / SAMPLE_RATE
    if clips is None:
        found = speech_clips(audio) if vad else [0.0, length]
        clips = list(zip(found[::2], found[1::2]))
    clips = [(max(a, 0.0), min(b, length)) for a, b in clips if min(b, length) - max(a, 0.0) > 0.05]
    if not clips:
        return []
    heard, heard_breaks = [], []
    whisper_texts = run_whisper(audio, beam_size=beam_size, prompt=prompt, words=heard, breaks=heard_breaks,
                                clips=clips, recognizer="whisper")
    # Whisper's segments, each with its words, by the clip its start is in.
    segments = []
    for k, (index, _) in enumerate(heard_breaks):
        end = heard_breaks[k + 1][0] if k + 1 < len(heard_breaks) else len(heard)
        members = heard[index:end]
        at = members[0][1] if members else heard_breaks[k][1]
        segments.append((at, whisper_texts[k] if k < len(whisper_texts) else "", members))

    def clip_of(at):
        return min(range(len(clips)), key=lambda c: 0 if clips[c][0] <= at <= clips[c][1] else min(abs(at - clips[c][0]), abs(at - clips[c][1])))

    by_clip = [[] for _ in clips]
    for segment in segments:
        by_clip[clip_of(segment[0])].append(segment)
    texts, from_whisper = [], 0
    for c, clip in enumerate(clips):
        said, said_breaks = [], []
        reazon_texts = run_reazon(audio, words=said, breaks=said_breaks, clips=[clip])
        whisper_chars = sum(len(_content(text)) for _, text, _ in by_clip[c])
        reazon_chars = sum(len(_content(text)) for text in reazon_texts)
        if whisper_chars >= HYBRID_MIN_CHARS and reazon_chars < HYBRID_RATIO * whisper_chars:
            from_whisper += 1
            for at, text, members in by_clip[c]:
                if breaks is not None:
                    breaks.append((len(words), at))
                if words is not None:
                    words.extend(members)
                texts.append(text)
        else:
            for index, at in said_breaks:
                if breaks is not None:
                    breaks.append((len(words) + index, at))
            if words is not None:
                words.extend(said)
            texts.extend(reazon_texts)
    if from_whisper:
        print(f"hybrid: {from_whisper} of {len(clips)} clips from Whisper", flush=True)
    return texts


def run_whisper(audio, beam_size=3, task="transcribe", prompt=None, words=None, vad=False, breaks=None, clips=None,
                recognizer=None):
    """task="transcribe" -> Japanese, task="translate" -> English.

    `vad` finds the speech in the audio first (Silero), and Whisper is
    given only those stretches, as clips: music and silence between the
    lines are skipped, and a stretch with no speech in it gives nothing,
    where Whisper alone invents a stock line over it. The clips are decoded
    in place, pauses and all, not cut out and glued end to end as Whisper's
    own voice filter would: glued, a grunt four seconds before a sentence
    lands on its first word and changes it, and the word times are
    stretched over the silence that was cut.

    `prompt` is what was said just before the audio, given to Whisper as
    context: a name or a term it has seen is one it is likelier to hear.

    `clips`, [(start, end), ...] in seconds, are the stretches to decode,
    each on its own, in place of `vad` finding them.

    `words`, a list, is filled with (text, start, end) for every word heard,
    the times in seconds into the audio; `breaks`, a list, with (index,
    start) for each segment: the index in `words` of its first word, and
    where it starts in the audio.

    Returns Whisper's segments as a list. It ends a segment at a pause in the
    speech, so the boundaries are worth keeping: they are the only sign of a
    sentence break or a change of speaker when there is no punctuation.
    """
    if audio.size == 0:
        return []
    recognizer = recognizer or ASR_BACKEND
    if recognizer == "reazon" and task == "transcribe":
        return run_reazon(audio, words=words, breaks=breaks, clips=clips, vad=vad)
    if recognizer == "hybrid" and task == "transcribe":
        return run_hybrid(audio, beam_size, prompt, words=words, breaks=breaks, clips=clips, vad=vad)
    if clips is not None:
        clips = [t for clip in clips for t in clip]
        if not clips:
            return []
    elif vad:
        clips = speech_clips(audio)
        if not clips:
            return []
    else:
        clips = "0"
    with _asr_lock:
        segments, _ = _whisper().transcribe(
            audio, language="ja", task=task, beam_size=beam_size, clip_timestamps=clips,
            initial_prompt=prompt or None, word_timestamps=words is not None,
        )
        texts = []
        for s in segments:
            text = s.text.strip()
            if not text:
                continue
            texts.append(text)
            if breaks is not None:
                breaks.append((len(words), s.start))
            if words is not None:
                words.extend((w.word, w.start, w.end) for w in (s.words or []))
        return texts


# Dev mode hears the words over the whole of a step job's audio with
# ReazonSpeech nemo-v2 alone (no speech finder), so the timeline can show
# where each word was said and a stretch the finder missed or made up can
# be told by ear: in pieces this long, each overlapping the next by
# WORDS_OVERLAP, a word owned by the piece it starts nearest the middle
# of. A piece of 20 s: one of 30 that opened on a song skipped and smeared
# the dialogue after it (with Whisper, which heard the words before).
# nemo-v2 rather than Whisper: over a whole episode its words lay on more
# of the subtitled lines (347 of 369 against 335) and flagged more of the
# speech the finder left out, and Whisper no longer needs to be loaded.
WORDS_PIECE = 20.0
WORDS_OVERLAP = 5.0
# How much audio the pieces are heard in at a time: each batch starts the
# hear_nemo and align tools afresh, each loading its model, so a piece at
# a time would spend more time loading than hearing.
WORDS_BATCH = 120.0
# The same one to four characters said four times or more in a row, as
# nemo-v2 hears over music (はいはいはい…): taken out, not words.
_WORD_LOOP = re.compile(r"(.{1,4}?)\1{3,}")
# One heavy job on the GPU at a time beside the translator, which stays
# loaded: Qwen3-ASR, the aligner and DiariZen take turns. DiariZen holds
# 4.6 GB over a whole episode; let in beside the other two (and an older
# server still running) it ran the card out of memory, and they with it.
class GpuGate:
    """A lock that knows who holds it and since when, so the time a job
    waits for the GPU can be put down to what kept it (see `held`)."""

    def __init__(self):
        self._lock = threading.Lock()
        self.holder, self.since = None, None

    def use(self, name):
        gate = self

        class _Use:
            def __enter__(self):
                gate._lock.acquire()
                gate.holder, gate.since = name, time.time()

            def __exit__(self, *exc):
                gate.holder, gate.since = None, None
                gate._lock.release()
        return _Use()

    def held(self):
        """Who holds the GPU now and for how long, for a log line."""
        holder, since = self.holder, self.since
        return f"{holder} for {time.time() - since:.0f}s" if holder and since else "free"


_gpu_gate = GpuGate()
# What nemo-v2 writes that is not said, which the aligner cannot place.
_UNSPOKEN = set("。、，．,.!?！？…‥「」『』（）()[]{}〜~・♪♬♩* \t\n\u3000")


def heard_words(audio, pieces):
    """The words nemo-v2 hears in each of `pieces`, [(start, length), ...]
    in seconds into `audio`, as a list per piece of (start, end, text),
    the times in seconds into the piece: each character it heard, timed by
    the aligner (nemo-v2 gives no times of its own), less any it could not
    place. Raises RuntimeError when either tool is not set up or fails."""
    # The workers the captions are heard by, their models loaded: a tool
    # started afresh for each batch loaded its model again every couple of
    # minutes (nemo ~30 s of all the CPU's cores), beside the captions
    # and their re-hearing at the speaker changes, which it slowed.
    texts = [""] * len(pieces)
    for line in _workers["hear_nemo"].ask({"clips": [[start, start + length] for start, length in pieces]}, audio):
        texts[line["i"]] = line["text"]
    chars = [[ch for ch in _WORD_LOOP.sub("", text) if ch not in _UNSPOKEN] for text in texts]
    with _gpu_gate.use("timeline words aligner"):
        timed = _workers["align"].ask({"pieces": [
            {"start": start, "length": length, "words": [[0.0, 0.0, ch, 1.0] for ch in heard_chars]}
            for (start, length), heard_chars in zip(pieces, chars)
        ]}, audio, lines=False)["pieces"]
    return [[(t[0], t[1], ch) for ch, t in zip(heard_chars, times) if t] for heard_chars, times in zip(chars, timed)]


# Dev mode's heavier tools, each in its own Python beside the server's (see
# devtools/setup.sh): "align" times the words nemo-v2 heard by CTC
# forced alignment, "diarize" tells the speakers apart. Run as workers that
# take the audio on stdin and give back times only.
DEVTOOLS_DIR = os.path.expanduser(os.getenv("LIVETRANS_DEVTOOLS", "~/livetrans/devtools"))
# A worker that takes longer than this is given up on.
DEVTOOL_TIMEOUT = 900
# The tools' temporary folder, on the disk rather than the system's /tmp,
# which on aipc is a RAM disk of 8 GB: nemo unpacks its 2.5 GB model into
# it each time its worker starts, and with /tmp nearly full it failed with
# "No space left on device" and a batch went without nemo. One folder per
# server, erased as it exits, and those of servers no longer running as the
# next starts.
DEVTOOL_TEMP = os.path.expanduser(os.getenv("LIVETRANS_DEVTOOL_TEMP", "~/livetrans/devtools-tmp"))


def devtool_env():
    """The environment a dev tool runs in: its temporary files in this
    server's folder under DEVTOOL_TEMP."""
    folder = os.path.join(DEVTOOL_TEMP, str(os.getpid()))
    os.makedirs(folder, exist_ok=True)
    return {**os.environ, "PYANNOTE_METRICS_ENABLED": "0", "TMPDIR": folder}


def erase_devtool_temp(pid=None):
    """Erases server `pid`'s folder under DEVTOOL_TEMP, or with None those
    of every server no longer running; how many."""
    try:
        names = os.listdir(DEVTOOL_TEMP)
    except OSError:
        return 0
    erased = 0
    for name in names:
        if not name.isdigit() or (pid is None and os.path.exists(f"/proc/{name}")) or (pid is not None and name != str(pid)):
            continue
        shutil.rmtree(os.path.join(DEVTOOL_TEMP, name), ignore_errors=True)
        erased += 1
    return erased


def run_devtool(name, header, audio):
    """Runs the dev tool `name` over `audio` (16 kHz mono floats), with
    `header` told it first, and gives back what it answers; raises
    RuntimeError when it is not set up or fails."""
    python = os.path.join(DEVTOOLS_DIR, name, "bin", "python")
    script = os.path.join(DEVTOOLS_DIR, f"{name}.py")
    if not (os.path.exists(python) and os.path.exists(script)):
        raise RuntimeError(f"{name} is not set up in {DEVTOOLS_DIR} (devtools/setup.sh)")
    pcm = (np.clip(audio, -1, 1) * 32767).astype("<i2").tobytes()
    request = json.dumps({**header, "samples": audio.size}).encode("utf-8") + b"\n" + pcm
    env = devtool_env()
    done = subprocess.run([python, "-I", script], input=request, capture_output=True, timeout=DEVTOOL_TIMEOUT, env=env)
    if done.returncode != 0:
        last = done.stderr.decode("utf-8", "replace").strip().splitlines()[-1:] or ["no message"]
        raise RuntimeError(f"{name} failed: {last[0][:300]}")
    return json.loads(done.stdout)


def run_devtool_lines(name, header, audio, on_line):
    """Runs the dev tool `name` as run_devtool does, for a tool that
    answers a line of JSON at a time: `on_line` is given each as it comes.
    Raises RuntimeError when it is not set up or fails."""
    python = os.path.join(DEVTOOLS_DIR, name, "bin", "python")
    script = os.path.join(DEVTOOLS_DIR, f"{name}.py")
    if not (os.path.exists(python) and os.path.exists(script)):
        raise RuntimeError(f"{name} is not set up in {DEVTOOLS_DIR} (devtools/setup.sh)")
    pcm = (np.clip(audio, -1, 1) * 32767).astype("<i2").tobytes()
    request = json.dumps({**header, "samples": audio.size}).encode("utf-8") + b"\n" + pcm
    with tempfile.TemporaryFile() as errors:
        process = subprocess.Popen([python, "-I", script], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors,
                                   env=devtool_env())

        def feed():
            try:
                process.stdin.write(request)
                process.stdin.close()
            except OSError:
                pass

        threading.Thread(target=feed, daemon=True).start()
        timer = threading.Timer(DEVTOOL_TIMEOUT, process.kill)
        timer.start()
        try:
            for line in process.stdout:
                on_line(json.loads(line))
            process.wait()
        finally:
            timer.cancel()
            if process.poll() is None:
                process.kill()
        if process.returncode != 0:
            errors.seek(0)
            last = errors.read().decode("utf-8", "replace").strip().splitlines()[-1:] or ["no message"]
            raise RuntimeError(f"{name} failed: {last[0][:300]}")


# The other recognizers, each caption's stretch heard again by each to set
# beside the caption's own text (k2's), in either mode: the name the app shows,
# and the dev tool that hears it. Not VibeVoice, which often heard garbage
# and on a blind judging of a whole episode was never better than all
# three others on any caption; without it they fit beside the translator.
# In dev mode what they heard is kept in the dev cache by the caption's
# times, so a caption cut the same way next time is not heard again.
DEV_OTHER_HEARERS = [("nemo", "hear_nemo"), ("qwen", "hear_qwen")]
DEV_OTHER_HEARING = os.getenv("LIVETRANS_OTHER_HEARERS", "1") != "0"
# Whether a production job tells the speakers apart once all the audio is
# in, then, once its captions are made, cuts them where the speaker changes
# and has the other recognizers hear each and their text translated, as a
# step job (see PrefetchJob._cut_sections).
PRODUCTION_FINISH = os.getenv("LIVETRANS_PRODUCTION_FINISH", "1") != "0"
# The speaker cuts and the other recognizers go a section of the video at a
# time, each as soon as the captions and the speakers are past it, rather
# than once all the captions are made, so on a long video the others begin
# minutes in. A section ends at the first edge of a batch (a pause) this far
# on; one that would leave less than SECTION_TAIL after it runs to the end.
# The speakers are told over as much as has been fetched: the whole of the
# rest at once when the fetch is done, else a section at a time.
SECTION_SECONDS = float(os.getenv("LIVETRANS_SECTION_SECONDS", "600"))
SECTION_TAIL = 60.0
# The video played from where the captions have not reached: the captions, the speakers, the speaker cuts and the
# other recognizers go on from there, a section at a time as from the
# start, and come back for what they passed over once they reach the end
# or what was made before (see Stretch). Where its audio is not fetched
# yet, as soon as it is. Only when they are this far
# behind the moment, so a video played on just past them is not cut into
# pieces. They begin JUMP_LEAD before it, so the sentence being spoken
# there is heard whole.
JUMP_AHEAD = 20.0
JUMP_LEAD = 3.0
# How much speech makes the first batch after a jump, so its captions are
# there in a few seconds; each batch after it takes twice the one before,
# up to PREFETCH_SPEECH.
JUMP_SPEECH = 8.0
# The place jumped to is looked at right away by k2 alone, while the batch
# before the jump is still heard (see PrefetchJob._look_ahead): in no more
# than this much audio from there, and no less, unless it is all there is.
LOOK_SPAN = 30.0
LOOK_LEAST = 8.0


class Stretch:
    """A stretch of a job's audio that its captions are made over from
    its start on, as the whole of it is from the job's start: the first
    from there, each other from where the video was played ahead of them.
    On the samples' clock: where it starts and where the next one does
    (None: to the end of the audio); up to where its captions, its
    speakers and its speaker cuts are made; its batches' ends, where a
    section may end; and whether its captions and its cuts have reached
    its end."""

    def __init__(self, start, end=None):
        self.start, self.end = start, end
        self.ready = self.told = self.cut = start
        # Within the section being cut now: up to where its captions are
        # gone through, for the bar in Activity (cut moves a section at a
        # time, after the whole of it).
        self.cut_part = start
        self.edges = []
        self.heard_all = False
        self.cut_all = False
        # How much speech its next batch gathers: little after a jump.
        self.enough = PREFETCH_SPEECH


# Each caption is heard from a little before its start to a little after
# its end, as a click on it plays it.
OTHER_LEAD, OTHER_TAIL = 0.5, 0.3


# The three recognizers as equals: each clip of speech the speech finder
# found is heard by k2, nemo-v2 and Qwen3-ASR alike, nemo's and qwen's
# text timed by the aligner (they give no times), and per clip the one
# the other two agree with most becomes the caption, the others its
# versions; a stretch only one of them heard is no caption. On a whole
# episode against its subtitles this left 24 lines wrong or missing where
# k2 alone left 63: k2 drops most of a fast exchange, keeping its last
# sentence. Off (LIVETRANS_EQUAL_HEARING=0), or with nemo, qwen or the
# aligner not set up, k2 makes the captions alone and the others hear
# them afterwards.
EQUAL_HEARING = os.getenv("LIVETRANS_EQUAL_HEARING", "1") != "0"
RECOGNIZERS = ("k2", "nemo", "qwen")
# Who a tie goes to: nemo-v2 judged best of the three on its own.
EQUAL_TIE_ORDER = ("nemo", "qwen", "k2")
# k2 hears a clip in pieces no longer than this: in longer ones it keeps
# only the last sentence of a fast exchange (an episode's characters, at
# 15 s, 5 s and 3 s: 4028, 4258, 4543, against nemo's 4449).
EQUAL_K2_PIECE = 3.0
# k2's times run this early against where the speech starts, steadily
# (median 0.15 s, the middle half within 0.05 s of it). Used only when the
# aligner cannot time k2's text: k2 gives each character the one moment it
# was emitted, the first of each piece at the start of the silence put
# before it, and a character made to last until the next one runs across
# a pause (恋なん｜て, its ん half a second long into the next speaker's turn);
# the aligner places each in the audio, none in a pause.
K2_LEAD = 0.15
# How alike two recognizers' readings must be (1 less the edit distance
# over the longer) to count as having heard the same.
EQUAL_AGREE = 0.3
# A sentence end the caption's recognizer heard is a cut only when another
# that punctuates heard one this near.
EQUAL_END_REACH = 0.4
# A version's first or last characters, at most EQUAL_STRAY_CHARS of them,
# kept from the rest of it by this much speech it has no text for, are
# timed beside the rest: a recognizer that missed one speaker's words
# (いらっしゃいませ) and heard the next one's (この前…) has its first
# character, which the aligner hears nowhere, put on the missed words, a
# second before the one after it (こ｜…｜の前), and the caption cut there.
EQUAL_STRAY_SPEECH = 0.5
EQUAL_STRAY_CHARS = 2
_SENTENCE_ENDS = set("。.!?！？")
_UNSAID = set("。、，．,.!?！？…‥「」『』（）()[]{}〜~・♪♬♩* \t\n\u3000")


class Worker:
    """A dev tool kept running in its --serve mode, its model loaded, so a
    request pays no loading: started on the first, started again after it
    dies. One request at a time. It goes with the server: its stdin ends
    when the server does, however it ends."""

    def __init__(self, name):
        self.name = name
        self.process = None
        self.errors = None
        self.lock = threading.Lock()

    def available(self):
        return all(os.path.exists(path) for path in self._command()[::2])

    def _command(self):
        return [os.path.join(DEVTOOLS_DIR, self.name, "bin", "python"), "-I", os.path.join(DEVTOOLS_DIR, f"{self.name}.py"), "--serve"]

    def _start(self):
        if not self.available():
            raise RuntimeError(f"{self.name} is not set up in {DEVTOOLS_DIR} (devtools/setup.sh)")
        self.errors = tempfile.TemporaryFile()
        self.process = subprocess.Popen(self._command(), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.errors,
                                        env=devtool_env())

    def _failed(self):
        process, self.process = self.process, None
        if process and process.poll() is None:
            process.kill()
        last = ["no message"]
        if self.errors:
            self.errors.seek(0)
            last = self.errors.read().decode("utf-8", "replace").strip().splitlines()[-1:] or last
        return RuntimeError(f"{self.name} failed: {last[0][:300]}")

    def ask(self, header, audio, lines=True):
        """`header` and `audio` (16 kHz mono floats) given to the tool: the
        lines it answers, up to its {"done": true}, or its one answer when
        not `lines`. Raises RuntimeError when it is not set up or fails."""
        pcm = (np.clip(audio, -1, 1) * 32767).astype("<i2").tobytes()
        request = json.dumps({**header, "samples": audio.size}).encode("utf-8") + b"\n" + pcm
        with self.lock:
            if self.process is None or self.process.poll() is not None:
                self._start()
            timer = threading.Timer(DEVTOOL_TIMEOUT, lambda process=self.process: process.kill())
            timer.start()
            try:
                self.process.stdin.write(request)
                self.process.stdin.flush()
                answers = []
                while True:
                    line = self.process.stdout.readline()
                    if not line:
                        raise self._failed()
                    answer = json.loads(line)
                    if "error" in answer:
                        error = RuntimeError(f"{self.name}: {answer['error']}")
                        if lines:
                            while not json.loads(self.process.stdout.readline() or b'{"done": true}').get("done"):
                                pass
                        raise error
                    if not lines:
                        return answer
                    if answer.get("done"):
                        return answers
                    answers.append(answer)
            except (OSError, ValueError) as exc:
                raise self._failed() from exc
            finally:
                timer.cancel()


_workers = {name: Worker(name) for name in ("hear_nemo", "hear_qwen", "align")}
# How many times a batch is given to nemo or qwen before it goes without.
HEARER_TRIES = 2


def version_names():
    """The recognizers whose text a caption may carry beside its own:
    the three, and any other heard afterwards (DEV_OTHER_HEARERS)."""
    return list(dict.fromkeys(list(RECOGNIZERS) + [name for name, _ in DEV_OTHER_HEARERS]))


def equal_hearing_ready():
    """Whether the captions are heard by the three as equals (EQUAL_HEARING)."""
    return EQUAL_HEARING and ASR_BACKEND == "reazon" and all(worker.available() for worker in _workers.values())


def _edit_distance(a, b):
    previous = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        current = [i]
        for j, y in enumerate(b, 1):
            current.append(min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x != y)))
        previous = current
    return previous[-1]


def _alike(a, b):
    """How alike two readings are: 1 less their edit distance over the longer."""
    return 1 - _edit_distance(a, b) / max(len(a), len(b), 1)


def _chars_of(text):
    """A recognizer's text as its spoken characters, [char, ends a sentence],
    less a phrase said over and over (_WORD_LOOP) and the punctuation."""
    chars = []
    for ch in _WORD_LOOP.sub("", text or ""):
        if ch in _UNSAID:
            if ch in _SENTENCE_ENDS and chars:
                chars[-1][1] = True
            continue
        chars.append([ch, False])
    return chars


def _place(times, a, b):
    """`times` [(start, end) or None] within `a`..`b`: each kept inside it,
    one the aligner could not place put between its neighbours, all of them
    spread over the clip when none was placed."""
    n = len(times)
    if n and all(t is None for t in times):
        step = (b - a) / n
        return [(a + k * step, a + (k + 1) * step) for k in range(n)]
    placed = []
    for k, t in enumerate(times):
        if t is None:
            before = next((times[j][1] for j in range(k - 1, -1, -1) if times[j] is not None), 0.0)
            after = next((times[j][0] for j in range(k + 1, n) if times[j] is not None), b - a)
            t = (before, max(before, after))
        placed.append((min(max(a + t[0], a), b), min(max(a + t[1], a), b)))
    return placed


def _speech_within(speech, low, high):
    """How many seconds of `speech` [(start, end)] lie in `low`..`high`."""
    return sum(max(min(end, high) - max(start, low), 0.0) for start, end in speech)


def _unstray(chars, speech):
    """`chars` [[char, start, end, ends], ...], a version's, with a stray
    first or last few (see EQUAL_STRAY_SPEECH) timed at the edge of the
    character beside them, where they were said."""
    chars = [list(c) for c in chars]
    for k in range(min(EQUAL_STRAY_CHARS, len(chars) - 1)):
        if _speech_within(speech, chars[k][2], chars[k + 1][1]) >= EQUAL_STRAY_SPEECH:
            for c in chars[:k + 1]:
                c[1] = c[2] = chars[k + 1][1]
            break
    for k in range(len(chars) - 1, max(len(chars) - 1 - EQUAL_STRAY_CHARS, 0), -1):
        if _speech_within(speech, chars[k - 1][2], chars[k][1]) >= EQUAL_STRAY_SPEECH:
            for c in chars[k:]:
                c[1] = c[2] = chars[k - 1][2]
            break
    return chars


def _k2_chars(audio, a, b):
    """What k2 hears in `a`..`b` (seconds into `audio`), as [[char, start,
    end, False], ...] on its own times, moved by K2_LEAD."""
    heard = []
    run_reazon(audio, words=heard, clips=[(a, b)], piece=EQUAL_K2_PIECE)
    return [[text, min(start + K2_LEAD, b), min(end + K2_LEAD, b), False] for text, start, end in heard if text.strip()]


def _k2_alone(chars, began, speech):
    """A clip of hear_equally's as k2 alone heard it, from _k2_chars'."""
    chars = [[c, began + start, began + end, False] for c, start, end, _ in chars]
    if speech:
        chars = _unstray(chars, speech)
    return {"versions": {"k2": chars}, "readings": {"k2": [c for c, *_ in chars]}, "alone": True}


def hear_equally(audio, clips, began=0.0, cache=None, speech=None, timing=None, early=None):
    """Each of `clips` [(start, end), ...] (seconds into `audio`, which
    starts `began` into the video) heard by the three recognizers: per
    clip {"versions": {name: [[char, start, end, ends a sentence], ...]},
    "readings": {name: [kana per char]}} with times in seconds of the
    video, or {} when no one heard anything. k2 on the CPU; nemo-v2 on the
    CPU and Qwen3-ASR on the GPU, as kept-running workers, at the same time
    as k2; all three's text then timed by the aligner, on the GPU, which
    also reads every version out in kana. k2 keeps its own times, moved by
    K2_LEAD, where the aligner fails or places none of a clip's. A recognizer that fails is left out of the clip. `cache`, a dict,
    keeps each clip heard by its times, so hearing it again (cutting a
    caption where the speaker changes) runs no recognizer. `speech`,
    [(start, end)] in seconds of the video, is where the speech is, for
    telling a stray first or last character (_unstray). `timing`, a dict,
    is given how long each took and waited for the GPU, in seconds.
    `early`, a function, is given the clips as k2 alone heard them, on its
    own times, as soon as k2 is done and while the others still hear
    (see hear_pieces' `early`); it runs before this returns."""
    cache = {} if cache is None else cache
    timing = {} if timing is None else timing
    found = {}
    key = lambda clip: (round(began + clip[0], 2), round(began + clip[1], 2))
    todo = [clip for clip in clips if key(clip) not in cache]
    if todo:
        texts = {}
        k2 = [[] for _ in todo]
        activity = getattr(_activity, "current", None)

        def hear_k2():
            t0 = time.time()
            with (activity.doing("k2 captioning") if activity else contextlib.nullcontext()):
                for k, (a, b) in enumerate(todo):
                    k2[k] = _k2_chars(audio, a, b)
            timing["k2"] = time.time() - t0

        def hear(name, worker, gate):
            t0 = time.time()
            with (activity.doing(f"{name} captioning") if activity else contextlib.nullcontext()), gate:
                got = time.time()
                if got - t0 > 0.5:
                    timing[f"{name} waited"] = got - t0
                # Asked again once when it fails, its worker started afresh:
                # a batch it never heard is a hole in its version nothing
                # later fills, and its bar in the app is never done.
                for attempt in range(HEARER_TRIES):
                    try:
                        answers = _workers[worker].ask({"clips": [list(clip) for clip in todo]}, audio)
                        texts[name] = {answer["i"]: answer["text"] for answer in answers}
                        break
                    except Exception as exc:
                        last = attempt == HEARER_TRIES - 1
                        print(f"{name} not heard{'' if last else ', asking again'}: {exc}", flush=True)
                timing[name] = time.time() - got

        threads = [threading.Thread(target=hear_k2, daemon=True)]
        threads += [threading.Thread(target=hear, args=(name, worker, gate), daemon=True)
                    for name, worker, gate in (("nemo", "hear_nemo", contextlib.nullcontext()), ("qwen", "hear_qwen", _gpu_gate.use("qwen captioning")))]
        held = _gpu_gate.held()
        if held != "free":
            timing["GPU held by"] = held
        for thread in threads:
            thread.start()
        threads[0].join()
        if early is not None and any(k2):
            first = {}
            for k, (a, b) in enumerate(todo):
                if k2[k]:
                    first[key((a, b))] = _k2_alone(k2[k], began, speech)
            try:
                early([first.get(key(clip)) or cache.get(key(clip), {}) for clip in clips])
            except TranslatorDown:
                pass  # the batch itself tells of it
            except Exception as exc:
                print(f"no early captions: {type(exc).__name__}: {exc}", flush=True)
        for thread in threads:
            thread.join()
        chars = {name: [_chars_of(heard.get(k, "")) for k in range(len(todo))] for name, heard in texts.items()}
        timed, readings = {}, None
        names = list(chars)
        try:
            t0 = time.time()
            held = _gpu_gate.held()
            with (activity.doing("Timing the three versions") if activity else contextlib.nullcontext()), \
                    _gpu_gate.use("the aligner"):
                got = time.time()
                if got - t0 > 0.5:
                    timing["aligner waited"] = got - t0
                    timing["aligner waited for"] = held
                answer = _workers["align"].ask({
                    "pieces": [{"start": a, "length": b - a, "words": [[0.0, 0.0, c, 1.0] for c, _ in chars[name][k]]}
                               for name in names for k, (a, b) in enumerate(todo)]
                              + [{"start": a, "length": b - a, "words": [[0.0, 0.0, c, 1.0] for c, *_ in k2[k]]}
                                 for k, (a, b) in enumerate(todo)],
                    "read": ["".join(c for c, *_ in k2[k]) for k in range(len(todo))]
                            + ["".join(c for c, _ in chars[name][k]) for name in names for k in range(len(todo))],
                }, audio, lines=False)
            timing["aligner"] = time.time() - got
            pieces, readings = answer["pieces"], answer["readings"]
            for n, name in enumerate(names + ["k2"]):
                timed[name] = pieces[n * len(todo):(n + 1) * len(todo)]
        except Exception as exc:
            print(f"the versions not timed: {exc}", flush=True)
            names = []
        # Those that failed on the batch (after HEARER_TRIES), or all of
        # them when they could not be timed.
        failed = [name for name in ("nemo", "qwen") if name not in texts or name not in names]
        for k, (a, b) in enumerate(todo):
            versions, reads = {}, {}
            if k2[k]:
                aligned = timed["k2"][k] if "k2" in timed else []
                if any(t is not None for t in aligned):
                    versions["k2"] = [[c, began + t0, began + t1, False] for (c, *_), (t0, t1) in zip(k2[k], _place(aligned, a, b))]
                else:
                    versions["k2"] = [[c, began + start, began + end, False] for c, start, end, _ in k2[k]]
                reads["k2"] = readings[k] if readings else [c for c, *_ in k2[k]]
            for n, name in enumerate(names):
                heard = chars[name][k]
                if heard:
                    times = _place(timed[name][k], a, b)
                    versions[name] = [[c, began + t0, began + t1, ends] for (c, ends), (t0, t1) in zip(heard, times)]
                    reads[name] = readings[len(todo) * (n + 1) + k]
            if speech:
                versions = {name: _unstray(chars, speech) for name, chars in versions.items()}
            # With neither nemo nor qwen to be had, k2 alone, as before; and
            # not kept, so the clip is heard again when it is next asked for.
            found[key((a, b))] = {"versions": versions, "readings": reads, "alone": not names} if versions else {}
            if failed and versions:
                # Said, so the app shows a gap there rather than taking it
                # for a stretch that one heard nothing in; not kept either.
                found[key((a, b))]["missed"] = failed
            if (names or not versions) and not failed:
                cache[key((a, b))] = found[key((a, b))]
    return [found.get(key(clip)) or cache.get(key(clip), {}) for clip in clips]


def _reading(heard, name, low=float("-inf"), high=float("inf")):
    """`name`'s reading of the characters it heard in `low`..`high`. The
    aligner puts a word's reading on its first character, "" on the rest,
    so a word a cut falls inside is read in proportion to its characters
    either side: else a caption cut off at a change of speaker inside
    what the aligner took for one word (なんて｜うんどうだろう) reads as
    nothing, no two agree on it, and it is dropped."""
    chars = heard["versions"][name]
    return _read_where(heard, name, lambda i: low <= (chars[i][1] + chars[i][2]) / 2 < high)


def _read_where(heard, name, keep):
    """`name`'s reading of the characters it heard whose index `keep`
    holds true of, a word a cut falls inside read in proportion (see _reading)."""
    chars, reads = heard["versions"][name], heard["readings"][name]
    parts = []
    k = 0
    while k < len(chars):
        j = k + 1
        while j < len(chars) and not reads[j]:
            j += 1
        inside = [i - k for i in range(k, j) if keep(i)]
        if inside:
            size, reading = j - k, reads[k]
            parts.append(reading[round(len(reading) * inside[0] / size):round(len(reading) * (inside[-1] + 1) / size)])
        k = j
    return "".join(parts)


def _agreeing(heard, low=float("-inf"), high=float("inf")):
    """The recognizers whose readings of `low`..`high` another one's is
    EQUAL_AGREE alike, and their readings there."""
    reads = {name: _reading(heard, name, low, high) for name in heard.get("versions", {})}
    reads = {name: r for name, r in reads.items() if r}
    agree = {name for name in reads for other in reads if other != name and _alike(reads[name], reads[other]) >= EQUAL_AGREE}
    return agree, reads


def chosen(heard):
    """The recognizer a clip's caption is heard by, of those who agree:
    the one nearest all the others, ties to EQUAL_TIE_ORDER; None when no
    two agree."""
    agree, reads = _agreeing(heard)
    if heard.get("alone"):
        return next(iter(heard["versions"]), None)
    if not agree:
        return None
    pool = [name for name in EQUAL_TIE_ORDER if name in agree]
    return min(pool, key=lambda name: (sum(_edit_distance(reads[name], reads[other]) for other in pool if other != name),
                                      EQUAL_TIE_ORDER.index(name)))


def equal_words(heard, words, breaks, began=0.0):
    """The words of each clip's chosen recognizer into `words` and
    `breaks`, as run_whisper gives them, in seconds from `began`; a
    sentence end only where another that punctuates heard one within
    EQUAL_END_REACH. Gives each clip's chosen recognizer, or None."""
    names = []
    for clip in heard:
        name = chosen(clip) if clip else None
        if name is None and clip:
            # No two agree: k2's all the same (the line is marked so), or
            # the first to hear anything of those who did.
            name = next((other for other in reversed(EQUAL_TIE_ORDER) if clip["versions"].get(other)), None)
        names.append(name)
        if name is None:
            continue
        ends = [b for other, chars in clip["versions"].items() if other != name
                for k, (c, a, b, end) in enumerate(chars) if end]
        breaks.append((len(words), clip["versions"][name][0][1] - began))
        for c, a, b, end in clip["versions"][name]:
            agreed = end and any(abs(b - other) <= EQUAL_END_REACH for other in ends)
            words.append((c + ("。" if agreed else ""), a - began, b - began))
    return names


# Silero VAD, the authors' own v6.2 ONNX file (MIT, silero_vad.LICENSE),
# in place of the one faster_whisper bundles: that is a re-export of the
# v6.0 weights, whose memory goes dull after half a minute or so of music
# or silence and then misses the first seconds of speech; v6.2 does not.
SILERO_MODEL = os.getenv(
    "LIVETRANS_SILERO_MODEL", os.path.join(os.path.dirname(os.path.abspath(__file__)), "silero_vad.onnx")
)


class OfficialSilero:
    """The official model run as its authors' wrapper runs it: 512-sample
    windows, each with the 64 samples before it as context, the (2, 1, 128)
    state carried from window to window and started from zero at the first
    window of each array given, never reset within one. Stands in for
    faster_whisper's model object: called with the padded audio, gives one
    speech probability per window."""

    def __init__(self, path):
        self.path = path
        self.session = None
        self.lock = threading.Lock()

    def __call__(self, audio, **kwargs):
        import onnxruntime

        if self.session is None:
            with self.lock:
                if self.session is None:
                    self.session = onnxruntime.InferenceSession(self.path, providers=["CPUExecutionProvider"])
        windows = audio.shape[0] // 512
        probs = np.zeros(windows, dtype=np.float32)
        state = np.zeros((2, 1, 128), dtype=np.float32)
        context = np.zeros((1, 64), dtype=np.float32)
        rate = np.array(SAMPLE_RATE, dtype=np.int64)
        for k in range(windows):
            x = np.concatenate([context, audio[k * 512:(k + 1) * 512][None, :]], axis=1).astype(np.float32)
            out, state = self.session.run(None, {"input": x, "state": state, "sr": rate})
            probs[k] = out.reshape(-1)[0]
            context = x[:, -64:]
        return probs


_silero = OfficialSilero(SILERO_MODEL)


# FireRedVAD's non-streaming model, the authors' ONNX file and the feature
# normalisation it was trained with (Apache-2.0, fireredvad.LICENSE), tried
# in dev mode against Silero. Its layers each see a bounded stretch of the
# audio around a frame, nothing carried from further back, so what it says
# of a moment does not hang on where its reading began, as Silero's does
# after a loud bed; and it was trained with music as not speech.
FIRERED_MODEL = os.getenv(
    "LIVETRANS_FIRERED_MODEL", os.path.join(os.path.dirname(os.path.abspath(__file__)), "fireredvad_vad.onnx")
)
FIRERED_CMVN = os.path.join(os.path.dirname(FIRERED_MODEL), "fireredvad_cmvn.ark")
# The model reads at most this many 10 ms frames at once, as its authors
# run it.
FIRERED_CHUNK = 30000


def kaldi_fbank(samples):
    """80-bin log mel filterbank of `samples` (on the int16 scale), one row
    per 10 ms, as Kaldi computes it with FireRedVAD's options: 25 ms frames
    with the edges snipped, no dither, the mean taken out, pre-emphasis
    0.97, the Povey window, a 512-point power spectrum, bins from 20 Hz to
    8 kHz on Kaldi's mel scale, the log floored at float32's epsilon."""
    count = 1 + (samples.size - 400) // 160 if samples.size >= 400 else 0
    if count <= 0:
        return np.zeros((0, 80), np.float32)
    window = (0.5 - 0.5 * np.cos(2 * np.pi * np.arange(400) / 399)) ** 0.85
    mel = lambda f: 1127.0 * np.log(1.0 + f / 700.0)
    low, high = mel(20.0), mel(8000.0)
    delta = (high - low) / 81
    bin_mel = mel(np.arange(256) * SAMPLE_RATE / 512)
    banks = np.zeros((80, 257))
    for b in range(80):
        left, centre, right = low + b * delta, low + (b + 1) * delta, low + (b + 2) * delta
        rising = (bin_mel > left) & (bin_mel <= centre)
        falling = (bin_mel > centre) & (bin_mel < right)
        banks[b, :256][rising] = (bin_mel[rising] - left) / (centre - left)
        banks[b, :256][falling] = (right - bin_mel[falling]) / (right - centre)
    out = np.empty((count, 80), np.float32)
    for first in range(0, count, 20000):
        rows = np.arange(first, min(first + 20000, count))
        frames = samples[(rows * 160)[:, None] + np.arange(400)].astype(np.float64)
        frames -= frames.mean(axis=1, keepdims=True)
        frames[:, 1:] -= 0.97 * frames[:, :-1].copy()
        frames[:, 0] -= 0.97 * frames[:, 0]
        power = np.abs(np.fft.rfft(frames * window, 512)) ** 2
        out[rows] = np.log(np.maximum(power @ banks.T, np.finfo(np.float32).eps))
    return out


def read_kaldi_cmvn(path):
    """The means and inverse standard deviations in a Kaldi binary CMVN
    stats file: two rows of sums and sums of squares, with the count last."""
    data = open(path, "rb").read()
    at = data.index(b"\0B") + 2
    kind = data[at:at + 3]
    rows = int.from_bytes(data[at + 4:at + 8], "little")
    cols = int.from_bytes(data[at + 9:at + 13], "little")
    stats = np.frombuffer(data, dtype="<f8" if kind == b"DM " else "<f4", count=rows * cols, offset=at + 13)
    stats = stats.reshape(rows, cols).astype(np.float64)
    count = stats[0, -1]
    mean = stats[0, :-1] / count
    variance = np.maximum(stats[1, :-1] / count - mean * mean, 1e-20)
    return mean, 1.0 / np.sqrt(variance)


class FireRedVad:
    """FireRedVAD standing in for Silero in faster_whisper's speech-timestamp
    code: called with the padded audio, gives one speech probability per
    512-sample window, read off the model's 10 ms frames at the middle of
    each window. `frames` gives the model's own output, a row per 10 ms
    frame (for the event model: speech, singing, music)."""

    def __init__(self, path, cmvn):
        self.path = path
        self.cmvn = cmvn
        self.session = None
        self.lock = threading.Lock()

    def frames(self, audio):
        import onnxruntime

        if self.session is None:
            with self.lock:
                if self.session is None:
                    self.mean, self.istd = read_kaldi_cmvn(self.cmvn)
                    self.session = onnxruntime.InferenceSession(self.path, providers=["CPUExecutionProvider"])
        feats = ((kaldi_fbank(audio * 32768.0) - self.mean) * self.istd).astype(np.float32)
        if not len(feats):
            return np.zeros((0, 1), dtype=np.float32)
        return np.concatenate([
            self.session.run(None, {"feat": feats[None, k:k + FIRERED_CHUNK]})[0][0]
            for k in range(0, len(feats), FIRERED_CHUNK)
        ])

    def __call__(self, audio, **kwargs):
        windows = audio.shape[0] // 512
        frames = self.frames(audio)[:, 0]
        if not len(frames):
            return np.zeros(windows, dtype=np.float32)
        centres = (np.arange(len(frames)) * 160 + 200) / SAMPLE_RATE
        return np.interp(np.arange(windows) * 512 / SAMPLE_RATE + 0.016, centres, frames).astype(np.float32)


# FireRedVAD's event model, beside it: per 10 ms, how likely speech,
# singing and music are, each on its own. Shown on the dev timeline over
# what the speech model found, to tell a song or a score from talk.
FIRERED_EVENTS_MODEL = os.path.join(os.path.dirname(FIRERED_MODEL), "fireredvad_aed.onnx")
# Shorter runs of an event are not told, and shorter gaps in one are
# bridged.
EVENT_MIN = 0.3


def event_runs(on, min_length=EVENT_MIN, bridge=EVENT_MIN):
    """Where `on`, one flag per 10 ms frame, holds, as [(start, end), ...]
    in seconds: gaps shorter than `bridge` closed, runs shorter than
    `min_length` dropped. A frame spans 25 ms from its start."""
    edges = np.flatnonzero(np.diff(np.r_[0, np.asarray(on, dtype=np.int8), 0]))
    runs = []
    for a, b in zip(edges[::2], edges[1::2]):
        start, end = a * 0.01, (b - 1) * 0.01 + 0.025
        if runs and start - runs[-1][1] < bridge:
            runs[-1] = (runs[-1][0], end)
        else:
            runs.append((start, end))
    return [(round(a, 3), round(b, 3)) for a, b in runs if b - a >= min_length]


def sound_events(audio):
    """Where FireRedVAD's event model hears singing, and music with neither
    singing nor speech, in `audio`: {"singing": [(start, end), ...],
    "music": [...]}, in seconds."""
    probs = _firered_events.frames(audio)
    if probs.shape[1] < 3:
        return {"singing": [], "music": []}
    speech, singing, music = probs[:, 0] > 0.5, probs[:, 1] > 0.5, probs[:, 2] > 0.5
    return {"singing": event_runs(singing), "music": event_runs(music & ~singing & ~speech)}


_firered = FireRedVad(FIRERED_MODEL, FIRERED_CMVN)
_firered_events = FireRedVad(FIRERED_EVENTS_MODEL, FIRERED_CMVN)


# pyannote's segmentation-3.0, as sherpa-onnx converted it to ONNX (MIT,
# pyannote_segmentation3.LICENSE), tried in dev mode averaged with
# FireRedVAD: on one episode the mean missed 16 words where FireRedVAD
# alone missed 23, for the same time called speech wrongly, though it
# bridges more short pauses. The model reads 10 s at a time and says, per
# 270 samples, how likely each of up to three speakers is to be talking.
SEGMENTATION_MODEL = os.getenv(
    "LIVETRANS_SEGMENTATION_MODEL",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "pyannote_segmentation3.onnx"),
)
SEGMENTATION_WINDOW = 160000
SEGMENTATION_FRAME = 270
SEGMENTATION_FRAMES = 589
# The middle of the model's first frame, in samples: its receptive field
# is 991 samples wide.
SEGMENTATION_FIRST_CENTRE = 495.5
# Windows start this far apart, and where they overlap their frames are
# averaged, the middle of each window weighed most, as pyannote does.
SEGMENTATION_HOP = SAMPLE_RATE
SEGMENTATION_BATCH = 32


class PyannoteSegmentation:
    """segmentation-3.0 standing in for Silero in faster_whisper's
    speech-timestamp code: called with the padded audio, gives one speech
    probability per 512-sample window, that of anyone talking (1 - P(nobody)
    of the model's seven classes), read off its frames at the middle of
    each window."""

    def __init__(self, path):
        self.path = path
        self.session = None
        self.lock = threading.Lock()

    def frames(self, audio):
        """1 - P(nobody) per model frame, over all of `audio`."""
        import onnxruntime

        if self.session is None:
            with self.lock:
                if self.session is None:
                    self.session = onnxruntime.InferenceSession(self.path, providers=["CPUExecutionProvider"])
        count = audio.size // SEGMENTATION_FRAME
        if not count:
            return np.zeros(0, dtype=np.float32)
        starts = list(range(0, max(audio.size - SEGMENTATION_WINDOW, 0) + 1, SEGMENTATION_HOP))
        if starts[-1] + SEGMENTATION_WINDOW < audio.size:
            starts.append(audio.size - SEGMENTATION_WINDOW)
        total = np.zeros(count + SEGMENTATION_FRAMES)
        weight = np.zeros(count + SEGMENTATION_FRAMES)
        hamming = np.hamming(SEGMENTATION_FRAMES)
        for first in range(0, len(starts), SEGMENTATION_BATCH):
            batch = starts[first:first + SEGMENTATION_BATCH]
            windows = np.zeros((len(batch), 1, SEGMENTATION_WINDOW), dtype=np.float32)
            for row, start in enumerate(batch):
                piece = audio[start:start + SEGMENTATION_WINDOW]
                windows[row, 0, :piece.size] = piece
            talking = 1 - np.exp(self.session.run(None, {"x": windows})[0][..., 0])
            for start, row in zip(batch, talking):
                at = int(round(start / SEGMENTATION_FRAME))
                total[at:at + len(row)] += row * hamming[:len(row)]
                weight[at:at + len(row)] += hamming[:len(row)]
        return (total / np.maximum(weight, 1e-9))[:count].astype(np.float32)

    def __call__(self, audio, **kwargs):
        windows = audio.shape[0] // 512
        frames = self.frames(audio)
        if not len(frames):
            return np.zeros(windows, dtype=np.float32)
        centres = (np.arange(len(frames)) * SEGMENTATION_FRAME + SEGMENTATION_FIRST_CENTRE) / SAMPLE_RATE
        return np.interp(np.arange(windows) * 512 / SAMPLE_RATE + 0.016, centres, frames).astype(np.float32)


class MeanOfModels:
    """Several speech models standing in for Silero together: per window,
    the mean of what they say."""

    def __init__(self, *models):
        self.models = models

    def __call__(self, audio, **kwargs):
        return np.mean([model(audio) for model in self.models], axis=0).astype(np.float32)


_segmentation = PyannoteSegmentation(SEGMENTATION_MODEL)
_firered_and_segmentation = MeanOfModels(_firered, _segmentation)


def _production_speech_model():
    """What finds the speech outside the dev steps: FireRedVAD and
    segmentation-3.0 averaged, where their files are on the host (on one
    episode they missed 16 words of speech, FireRedVAD alone 23, Silero
    58, at about the same time called speech wrongly); else Silero (None).
    LIVETRANS_SPEECH=silero keeps Silero."""
    if os.getenv("LIVETRANS_SPEECH", "").lower() == "silero":
        return None
    files = (FIRERED_MODEL, FIRERED_CMVN, FIRERED_EVENTS_MODEL, SEGMENTATION_MODEL)
    return _firered_and_segmentation if all(os.path.exists(f) for f in files) else None


PRODUCTION_SPEECH_MODEL = _production_speech_model()
# The model faster_whisper's code scores with on this thread, when not
# Silero: set for the length of one call.
_speech_model_here = threading.local()


def _use_official_silero():
    """Points faster_whisper's speech-timestamp code at the official model,
    once; its post-processing (thresholds, pauses, padding) is kept."""
    import faster_whisper.vad as fw_vad

    if fw_vad.get_vad_model is not _official_silero_model:
        fw_vad.get_vad_model = _official_silero_model


def _official_silero_model():
    return getattr(_speech_model_here, "model", None) or _silero


def speech_clips(audio):
    """Where the speech is in `audio`, as [start, end, start, end, ...] in
    seconds, for Whisper's `clip_timestamps`; empty when there is none.
    Found by the production speech model, with Silero's own defaults as
    its filter in Whisper would use them: a pause shorter than two seconds
    stays inside a clip."""
    from faster_whisper.vad import VadOptions, get_speech_timestamps

    _use_official_silero()
    _speech_model_here.model = PRODUCTION_SPEECH_MODEL
    try:
        found = get_speech_timestamps(audio, VadOptions())
    finally:
        _speech_model_here.model = None
    clips = []
    for chunk in found:
        clips += [chunk["start"] / SAMPLE_RATE, chunk["end"] / SAMPLE_RATE]
    return clips


def sentence_times(sentences, words):
    """Where each sentence starts and ends in the audio, as (start, end), from
    the words Whisper heard; None for a sentence whose text isn't found in
    them."""
    return [
        (words[span[0]][1], words[span[1]][2]) if span else None
        for span in sentence_word_spans(sentences, words)
    ]


def sentence_word_spans(sentences, words):
    """The first and last of `words` in each sentence, or None for one whose
    text isn't found in them. The sentences are the words' text cut up, so
    each is looked for in turn, past the one before it."""
    chars = []
    for index, (text, _, _) in enumerate(words):
        chars.extend((ch, index) for ch in text if ch not in _BOUNDARY_NOISE)
    stream = "".join(ch for ch, _ in chars)
    times = []
    cursor = 0
    for sentence in sentences:
        wanted = _content(sentence)
        position = stream.find(wanted, cursor) if wanted else -1
        if position < 0:
            times.append(None)
            continue
        times.append((chars[position][1], chars[position + len(wanted) - 1][1]))
        cursor = position + len(wanted)
    return times


# A line that runs longer than this is taken to hold more than a sentence:
# the LLM is asked to split it by itself, and what is still long after that
# is looked at for pauses to split it at.
SPLIT_MIN_SECONDS = 6.0
SPLIT_MIN_CHARS = 40
# A pause this long ends a sentence; a shorter one only where Whisper
# wrote a sentence's punctuation, so a speaker hesitating mid-sentence is
# not cut. Pauses are measured in the audio: Whisper stretches its words
# over the silence around them, so the gaps between its word times are
# mostly gone.
SPLIT_PAUSE = 0.7
SPLIT_PAUSE_AT_PUNCTUATION = 0.2
# A piece shorter than this stays with its neighbour.
SPLIT_MIN_PIECE_CHARS = 4


def _ends_sentence(text):
    """Whether `text` ends in the punctuation that ends a sentence."""
    return bool(_SENTENCE_END.search(text.rstrip(" \u3000")[-1:]))


def silences(audio):
    """The quiet stretches between speech in `audio`, as (start, end) seconds."""
    from faster_whisper.vad import VadOptions, get_speech_timestamps

    speech = get_speech_timestamps(audio, VadOptions(min_silence_duration_ms=150, speech_pad_ms=0))
    return [(a["end"] / SAMPLE_RATE, b["start"] / SAMPLE_RATE) for a, b in zip(speech, speech[1:])]


# No word lasts across a silence this long: one that does was put astride
# it by Whisper, and is taken back to the side it was said on.
STRETCH_PAUSE = 1.0


def unstretch(words, quiet):
    """`words` with none lasting across a long stretch of `quiet` (the
    silences in the audio). Whisper hears the audio with the silences cut
    out, and a word at a cut can land on either side of it when its times
    are put back: the first word of a sentence spoken after a pause gets
    the end of the sentence before as its start, half a minute early, and
    the last word before a pause can run on to the sentence after. A word
    that starts in a long silence starts where it ends; one that ends in
    one ends where it begins; one spanning it whole keeps the side more of
    it is on."""
    long = [(a, b) for a, b in quiet if b - a >= STRETCH_PAUSE]
    result = []
    for text, start, end in words:
        for qa, qb in long:
            if start < qa and end > qb:
                if end - qb >= qa - start:
                    start = qb
                else:
                    end = qa
            elif qa <= start < qb < end:
                start = qb
            elif start < qa < end <= qb:
                end = qa
        result.append((text, start, end))
    return result


def pause_between(words, i, quiet):
    """How long the speaker paused between word i and the next: the longest
    quiet stretch centred between the start of the one and the end of the
    other, which is as close as Whisper's word times place the break."""
    low, high = words[i][1], words[i + 1][2]
    return max((end - start for start, end in quiet if low <= (start + end) / 2 <= high), default=0.0)


def pause_cuts(words, first, last, quiet):
    """Where to cut the words first..last into sentences: the indices of the
    words each new piece starts with."""
    cuts = []
    piece_start = first
    for i in range(first, last):
        gap = pause_between(words, i, quiet)
        before = "".join(w[0] for w in words[piece_start:i + 1])
        after = "".join(w[0] for w in words[i + 1:last + 1])
        if (gap >= SPLIT_PAUSE or (gap >= SPLIT_PAUSE_AT_PUNCTUATION and _ends_sentence(before))) \
                and len(_content(before)) >= SPLIT_MIN_PIECE_CHARS \
                and len(_content(after)) >= SPLIT_MIN_PIECE_CHARS:
            cuts.append(i + 1)
            piece_start = i + 1
    return cuts


def _cut_text(text, counts):
    """`text` cut after each of `counts` characters of content (punctuation
    uncounted); punctuation at a cut stays with the piece before it."""
    pieces, start, seen, index = [], 0, 0, 0
    for count in counts:
        while index < len(text) and seen < count:
            if text[index] not in _BOUNDARY_NOISE:
                seen += 1
            index += 1
        while index < len(text) and text[index] in _BOUNDARY_NOISE:
            index += 1
        pieces.append(text[start:index].strip())
        start = index
    pieces.append(text[start:].strip())
    return pieces


def split_at_pauses(lines, words, quiet, translate):
    """Long lines cut into sentences where the speaker paused, each piece
    with its own times and its own translation from `translate(ja)`. A line
    that cannot be placed among the words, or whose pieces cannot be
    translated, is kept whole. `quiet()` gives the silences in the audio,
    asked for only when a line is long."""
    spans = sentence_word_spans([line["ja"] for line in lines], words)
    result = []
    silent = None
    for line, span in zip(lines, spans):
        cuts = []
        if span and _is_long(line["ja"], span, words):
            if silent is None:
                silent = quiet()
            cuts = pause_cuts(words, *span, silent)
        if not cuts:
            result.append(line)
            continue
        bounds = [span[0], *cuts, span[1] + 1]
        counts, total = [], 0
        for a, b in zip(bounds, bounds[1:-1]):
            total += len(_content("".join(w[0] for w in words[a:b])))
            counts.append(total)
        texts = _cut_text(line["ja"], counts)
        try:
            english = [translate(text) for text in texts]
        except Exception as exc:
            print(f"split kept whole, translation failed: {exc}", flush=True)
            result.append(line)
            continue
        print(f"split at pauses: one line into {len(texts)}", flush=True)
        for text, en, a, b in zip(texts, english, bounds, bounds[1:]):
            result.append({"ja": text, "en": en,
                           "start": round(float(words[a][1]), 2), "end": round(float(words[b - 1][2]), 2)})
    return result


def translate_text(ja):
    """One sentence's English, from the text alone."""
    if _is_untranslatable(ja):
        return ""
    if TRANSLATE_BACKEND == "nllb":
        return translate_nllb(ja)
    if not _ollama_ok:
        raise TranslatorDown(f"the translator (ollama {OLLAMA_MODEL}) is out of reach")
    return _ollama_generate(ja, timeout=OLLAMA_TIMEOUT)


def _ollama_answer_cap(text):
    """Tokens an answer about `text` may run to: its sentences copied and
    translated take about one per Japanese character plus the English,
    well under four per character in all."""
    return 4 * len(text) + 200


def _is_timeout(exc):
    """A request that took too long, as against ollama not being there."""
    import socket
    import urllib.error

    if isinstance(exc, urllib.error.URLError):
        exc = exc.reason
    return isinstance(exc, (TimeoutError, socket.timeout))


def _ollama_generate(text, timeout, prompt=None):
    global _ollama_supports_think
    prompt = _ollama_prompt() if prompt is None else prompt
    import urllib.error
    import urllib.request

    payload = {
        "model": OLLAMA_MODEL,
        "prompt": prompt + text,
        "stream": False,
        "keep_alive": OLLAMA_KEEP_ALIVE,
        # The answer is the text again with its English, a few times as
        # long; now and then the model starts explaining the text instead
        # and does not stop, and without a cap that runs on to the timeout.
        "options": {"temperature": 0, "num_predict": _ollama_answer_cap(text)},
    }
    if _ollama_supports_think:
        payload["think"] = False
    req = urllib.request.Request(
        OLLAMA_URL + "/api/generate",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.load(resp)["response"].strip()
    except urllib.error.HTTPError as exc:
        if exc.code == 400 and _ollama_supports_think:
            _ollama_supports_think = False
            return _ollama_generate(text, timeout, prompt)
        raise


def warm_ollama():
    """First generate pulls the model into memory; also proves reachability."""
    global _ollama_ok
    print(f"translation: ollama {OLLAMA_MODEL} at {OLLAMA_URL}, warming ...",
          flush=True)
    t0 = time.time()
    try:
        _ollama_generate("こんにちは", timeout=300)
        print(f"  ollama ready in {time.time() - t0:.1f}s", flush=True)
    except Exception as exc:
        _ollama_ok = False
        print(f"  ollama unreachable ({exc}); jobs will fail until it is back and the server restarted", flush=True)


def unload_ollama():
    """Ask ollama to drop the model now rather than after OLLAMA_KEEP_ALIVE.

    ollama is a separate process, so exiting this one frees only Whisper; the
    LLM would otherwise sit in GPU memory for the whole keep-alive window.
    """
    if TRANSLATE_BACKEND != "ollama":
        return
    import urllib.request

    req = urllib.request.Request(
        OLLAMA_URL + "/api/generate",
        data=json.dumps({"model": OLLAMA_MODEL, "keep_alive": 0}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            resp.read()
        print(f"unloaded ollama {OLLAMA_MODEL}", flush=True)
    except Exception as exc:
        print(f"could not unload ollama {OLLAMA_MODEL} ({exc})", flush=True)


# Files a server leaves in the temporary folder while it runs, each named
# with its process id: a fetch's packet clock, and the empty log a library
# opens on loading. Its own are erased as it exits, and those of a server
# no longer running (one that crashed) as the next starts.
TEMP_TRACES = ("livetrans-clock-{pid}-*.crc", "mat-debug-{pid}.log")
# The same, looked for whoever made them (and a clock named before the
# process id was in the name).
TEMP_TRACES_ANY = ("livetrans-clock-*.crc", "mat-debug-*.log")


def erase_temp_traces(pid=None):
    """Erases the temporary files of server `pid`, or with None of every
    server that is no longer running; how many."""
    import glob

    erased = 0
    patterns = TEMP_TRACES_ANY if pid is None else [pattern.format(pid=pid) for pattern in TEMP_TRACES]
    for pattern in patterns:
        for path in glob.glob(os.path.join(tempfile.gettempdir(), pattern)):
            owner = re.search(r"-(\d+)[-.]", os.path.basename(path))
            if pid is None and owner and os.path.exists(f"/proc/{owner.group(1)}"):
                continue
            try:
                os.remove(path)
                erased += 1
            except OSError:
                pass
    return erased


def exit_releasing_gpu():
    # A video being kept for the phone dies with the server: left to run,
    # ffmpeg would finish writing a file nothing then names.
    stop_bundle_fetches()
    unload_ollama()
    erase_temp_traces(os.getpid())
    erase_devtool_temp(os.getpid())
    # Nothing of the session is kept: the log, which the app starts afresh
    # with each launch, is emptied too. A crash leaves it for a look.
    try:
        sys.stdout.flush()
        if os.path.isfile(f"/proc/self/fd/{sys.stdout.fileno()}"):
            os.ftruncate(sys.stdout.fileno(), 0)
    except OSError:
        pass
    os._exit(0)


def _content(text):
    return "".join(ch for ch in text if ch not in _BOUNDARY_NOISE)


# A translation this much kana is the Japanese again rather than English or
# Chinese, neither of which is written in kana. (Kanji alone may be both: a
# Chinese 天才 for the Japanese 天才 is a translation.)
LEFT_IN_JAPANESE = 0.3


def _left_in_japanese(translation):
    text = _content(translation)
    kana = sum("\u3040" <= ch <= "\u30ff" for ch in text)
    return bool(text) and kana >= LEFT_IN_JAPANESE * len(text)


def _japanese_again(pairs):
    """How many of `pairs` were answered with the Japanese again, when that
    is a third of them or more (at least two): the LLM copied rather than
    translated, and the answer is not to be used; else 0."""
    left = sum(_left_in_japanese(en) for _, en in pairs)
    return left if left >= max(2, len(pairs) / 3) else 0


def _parse_pairs(response, source, why=None):
    """Parse "ja ||| en" lines. None if the LLM strayed from the format or
    rewrote the transcript instead of copying it. A copy off by a character
    or two (a particle dropped, a word respelled) is still good for where
    the sentences break: the transcript's own text is put back in them.
    `why`, a list, is given the reason an answer is not used, told in
    counts and kinds only, never the text."""
    def refuse(reason):
        if why is not None:
            why.append(reason)
        return None

    pairs = []
    lines = [line for line in response.splitlines() if line.strip()]
    for number, line in enumerate(lines, 1):
        ja, sep, en = line.partition(_PAIR_SEPARATOR)
        if not sep or not ja.strip():
            kind = "Japanese" if _has_japanese(line) else "no Japanese"
            return refuse(f"line {number} of {len(lines)} has no separator ({kind}, {len(line)} characters)")
        pairs.append((ja.strip(), en.strip()))
    copied = "".join(_content(ja) for ja, _ in pairs)
    wanted = _content(source)
    if copied == wanted:
        if any(not en for _, en in pairs):
            return refuse(f"{sum(not en for _, en in pairs)} of {len(pairs)} lines have no English")
        if left := _japanese_again(pairs):
            return refuse(f"{left} of {len(pairs)} lines left in Japanese")
        return pairs
    import difflib

    matcher = difflib.SequenceMatcher(None, copied, wanted, autojunk=False)
    if matcher.ratio() < _COPY_MIN_RATIO:
        return refuse(f"the copy matches {matcher.ratio():.0%} ({len(copied)} characters for {len(wanted)})")
    blocks = matcher.get_opcodes()

    def in_source(position):
        for tag, i1, i2, j1, j2 in blocks:
            if position <= i2:
                return j1 + position - i1 if tag == "equal" else (j2 if position == i2 else j1)
        return len(wanted)

    counts, seen = [], 0
    for ja, _ in pairs[:-1]:
        seen += len(_content(ja))
        counts.append(in_source(seen))
    texts = [text.replace("\n", "") for text in _cut_text(source, counts)]
    # A line with nothing of the transcript in it was made up, and one
    # without English was not translated: neither is a split to trust.
    restored = [(text, en) for text, (_, en) in zip(texts, pairs) if _content(text)]
    if not restored:
        return refuse("no line holds the transcript")
    if any(not en for _, en in restored):
        return refuse(f"{sum(not en for _, en in restored)} of {len(restored)} lines have no English")
    if left := _japanese_again(restored):
        return refuse(f"{left} of {len(restored)} lines left in Japanese")
    return restored


def _has_japanese(text):
    """Whether `text` holds kana or kanji."""
    return any("\u3040" <= ch <= "\u30ff" or "\u4e00" <= ch <= "\u9fff" for ch in text)


_SENTENCE_END = re.compile(r"[。？！?!]+")


def _at_sentence_ends(segments):
    """Whisper's segments cut after the punctuation that ends a sentence,
    where it wrote any: given a segment as a line, the LLM tends to keep it
    as one however many sentences it holds. A piece too short to stand
    alone ("え？") stays with what follows, and words being quoted are not
    cut from the sentence quoting them."""
    result = []
    for segment in segments:
        start = 0
        for match in _SENTENCE_END.finditer(segment):
            piece, rest = segment[start:match.end()], segment[match.end():]
            quoted = rest[:1] in "」』" or piece.count("「") + piece.count("『") > piece.count("」") + piece.count("』")
            if not quoted and len(_content(piece)) >= SPLIT_MIN_PIECE_CHARS \
                    and len(_content(rest)) >= SPLIT_MIN_PIECE_CHARS:
                result.append(piece.strip())
                start = match.end()
        result.append(segment[start:].strip())
    return result


_BREAK_IN_SPEECH = re.compile(r"(?<=[^\x00-\x7f])[ \u3000]+(?=[^\x00-\x7f])")


def _for_splitting(text):
    """`text` as the LLM is given it to split. Whisper writes a space where
    a Japanese speaker broke off; the LLM takes a line with one for two
    fields already and answers with no English. A comma says the same."""
    return _BREAK_IN_SPEECH.sub("、", text)


def _breaks_only(response, source):
    """The pieces of `source` from an answer that broke it up but did not
    translate it ("ja ||| ja ||| ja"), each translated by itself. None if
    the answer is not that."""
    fields = [field.strip() for line in response.splitlines() for field in line.split(_PAIR_SEPARATOR)]
    # The pieces of the transcript, not a translation into another
    # language written in kanji.
    whole = _content(source)
    japanese = [field for field in fields if _content(field) and _content(field) in whole]
    pieces = _parse_pairs("\n".join(f"{field} {_PAIR_SEPARATOR} -" for field in japanese), source)
    if not pieces or len(pieces) < 2:
        return None
    return [(ja, _ollama_generate(ja, timeout=OLLAMA_TIMEOUT)) for ja, _ in pieces]


def _is_long(text, span, words):
    """Whether a line runs long enough, in characters or in seconds, to hold
    more than a sentence."""
    return (len(_content(text)) > SPLIT_MIN_CHARS
            or (span is not None and words[span[1]][2] - words[span[0]][1] > SPLIT_MIN_SECONDS))


def _split_long(pairs, words):
    """`pairs` with the long ones broken up, each asked of the LLM alone:
    one long in characters into sentences and clauses, one long only by
    the clock (a few short lines shouted over half a minute) into its
    sentences. One the LLM cannot break stays whole."""
    result = []
    for (ja, en), span in zip(pairs, sentence_word_spans([ja for ja, _ in pairs], words)):
        pieces = None
        size = len(_content(ja))
        if _is_long(ja, span, words) and size >= 2 * SPLIT_MIN_PIECE_CHARS:
            prompt = _long_prompt() if size > SPLIT_MIN_CHARS else _split_prompt()
            try:
                response = _ollama_generate(_for_splitting(ja), timeout=OLLAMA_TIMEOUT, prompt=prompt)
                pieces = _parse_pairs(response, ja) or _breaks_only(response, ja)
            except Exception as exc:
                print(f"long line not split: {exc}", flush=True)
            print(f"long line of {size} characters: "
                  + (f"into {len(pieces)}" if pieces else "kept whole"), flush=True)
        result.extend(pieces or [(ja, en)])
    return result


def translate_ollama(segments):
    """Return [(japanese, english), ...] one sentence per pair, or None so the
    caller falls back to Whisper."""
    global _ollama_ok
    # One Whisper segment per line: the LLM keeps a line break as a sentence
    # boundary far more reliably than it finds one in unbroken text, where it
    # reads a short exchange between two speakers as a single sentence.
    segments = _at_sentence_ends(segments)
    text = "\n".join(segments)
    try:
        response = _ollama_generate(
            _for_splitting(text), timeout=OLLAMA_TIMEOUT, prompt=_split_prompt()
        )
        why = []
        pairs = _parse_pairs(response, text, why) or _by_position(response, segments)
        if not pairs:
            # Answered out of the format, now and then a whole batch: the
            # Japanese copied rather than translated, or translated where it
            # was to be copied, or the translations alone. Asked once more,
            # told both.
            print(f"ollama split unusable ({why[0] if why else 'no reason'}); asking again", flush=True)
            response = _ollama_generate(
                _for_splitting(text), timeout=OLLAMA_TIMEOUT, prompt=_split_prompt(insist=True)
            )
            why = []
            pairs = _parse_pairs(response, text, why) or _by_position(response, segments)
        if pairs:
            return _translate_what_is_left(pairs)
        print(f"ollama split unusable ({len(text)} characters in, {len(response)} out"
              f"{', ' + why[0] if why else ''}); translating per segment", flush=True)
        return _translate_what_is_left([
            (segment, _ollama_generate(segment, timeout=OLLAMA_TIMEOUT))
            for segment in segments
        ])
    except Exception as exc:
        if _is_timeout(exc):
            # Slow this once (the GPU shared, a long answer): the rest of the
            # session still has its translator. Turned off here, a single
            # stall left every caption after it without English.
            print(f"ollama took too long ({exc}); not translated as a whole", flush=True)
            return None
        _ollama_ok = False
        raise TranslatorDown(f"the translator (ollama {OLLAMA_MODEL}) is out of reach: {exc}") from exc


def _by_position(response, segments):
    """An answer that kept to one line per segment but not to the format
    (the translation alone, or translated where the Japanese was to be
    copied), taken line by line: each segment with its line's last field.
    None when the lines are not one per segment. The LLM's sentence breaks
    within a segment are lost, its translation in context kept."""
    lines = [line for line in response.splitlines() if line.strip()]
    if len(lines) != len(segments) or len(segments) < 2:
        return None
    pairs = [(segment, line.split(_PAIR_SEPARATOR)[-1].strip()) for segment, line in zip(segments, lines)]
    if any(not en for _, en in pairs) or _japanese_again(pairs):
        return None
    print(f"ollama answer out of its format; taken line by line ({len(lines)} lines)", flush=True)
    return pairs


# Two translations this much alike (difflib's ratio), each at least this
# long, are one meaning given to two different lines.
SAME_MEANING = 0.8
SAME_MEANING_LENGTH = 4


def _translate_what_is_left(pairs):
    """`pairs` with any line answered with the Japanese again, or given the
    same translation as a different line (the LLM now and then repeats the
    next sentence's translation for the one before it: two captions with one
    meaning), translated by itself once more. One still Japanese after that
    is left untranslated, rather than shown as its own translation."""
    import difflib

    meanings = collections.defaultdict(set)
    for ja, en in pairs:
        if _content(en):
            meanings[_content(en)].add(_content(ja))
    # Or all but the same: a word more or less ("是…" and "那是…").
    alike = set()
    for i, (ja, en) in enumerate(pairs):
        for k in range(i + 1, len(pairs)):
            other_ja, other_en = pairs[k]
            a, b = _content(en), _content(other_en)
            if (min(len(a), len(b)) >= SAME_MEANING_LENGTH and _content(ja) != _content(other_ja)
                    and difflib.SequenceMatcher(None, a, b, autojunk=False).ratio() >= SAME_MEANING):
                alike.update((i, k))
    result = []
    for i, (ja, en) in enumerate(pairs):
        if _left_in_japanese(en) or len(meanings.get(_content(en), ())) > 1 or i in alike:
            en = _ollama_generate(ja, timeout=OLLAMA_TIMEOUT)
            if _left_in_japanese(en):
                en = ""
        result.append((ja, en))
    return result


def translate_nllb(text):
    stripped = text.strip()
    if _nllb is None or _is_untranslatable(stripped):
        return ""
    with _nllb_lock:
        tokens = _nllb_tok.convert_ids_to_tokens(_nllb_tok.encode(stripped))
        results = _nllb.translate_batch(
            [tokens], target_prefix=[[TARGETS[TARGET][1]]], beam_size=2, max_decoding_length=256
        )
    hyp = results[0].hypotheses[0]
    if hyp and hyp[0] == TARGETS[TARGET][1]:
        hyp = hyp[1:]
    return _nllb_tok.decode(_nllb_tok.convert_tokens_to_ids(hyp)).strip()


def transcribe_and_translate(audio, beam_size, prompt="", want_translation=True, vad=False, words=None):
    """Japanese text, its sentences paired with English, and the lines with
    where each sits in `audio`: [{"ja", "en", "start", "end"}, ...].
    `words`, a list, is filled with the words heard and their times."""
    words = [] if words is None else words
    segments = run_whisper(audio, beam_size=beam_size, prompt=prompt, words=words, vad=vad)
    quiet = None
    # Only a word this long can lie across a long silence.
    if any(end - start >= STRETCH_PAUSE for _, start, end in words):
        quiet = silences(audio)
        words[:] = unstretch(words, quiet)
    ja = "".join(segments)
    pairs = [(ja, "")] if ja else []
    if want_translation and ja and not _is_untranslatable(ja):
        if TRANSLATE_BACKEND == "nllb":
            pairs = [(ja, translate_nllb(ja))]
        elif TRANSLATE_BACKEND == "whisper":
            # Asked for (LIVETRANS_TRANSLATE_BACKEND): English only.
            pairs = [(ja, " ".join(run_whisper(audio, beam_size=beam_size, task="translate")) if TARGET == "en" else "")]
        else:
            if not _ollama_ok:
                raise TranslatorDown(f"the translator (ollama {OLLAMA_MODEL}) is out of reach")
            pairs = translate_ollama(segments)
            # Too slow this once: the sentences go untranslated, the session on.
            pairs = [(ja, "")] if pairs is None else _split_long(pairs, words)
    lines = []
    for (j, e), span in zip(pairs, sentence_times([j for j, _ in pairs], words)):
        line = {"ja": j, "en": e}
        if span:
            line["start"], line["end"] = round(span[0], 2), round(span[1], 2)
        lines.append(line)
    if want_translation and (TRANSLATE_BACKEND == "nllb" or _ollama_ok):
        # What is still long after the LLM had its say: cut where the
        # speaker paused.
        lines = split_at_pauses(lines, words, lambda: quiet if quiet is not None else silences(audio), translate_text)
        pairs = [(line["ja"], line["en"]) for line in lines]
    return ja, pairs, lines


# ---------------------------------------------------------------------------
# Pre-fetch: the audio of a video fetched ahead of the viewer and transcribed
# a batch of speech at a time, so the captions are ready before the video
# gets there.

# How much speech, in seconds, makes a batch for Whisper: the stretches of
# it are gathered until there is this much, and the batch ends in the next
# long pause.
PREFETCH_SPEECH = float(os.getenv("LIVETRANS_PREFETCH_SPEECH", os.getenv("LIVETRANS_PREFETCH_CHUNK", "60")))
# Speech this far from the speech before it is not gathered with it: a
# batch ends at a silence this long, however little it holds. What is said
# after a scene of music is not said in the context of what was said
# before, and a fetch that only keeps up with the viewer is not held up by
# a silence for the captions it already has the audio of.
PREFETCH_FAR_GAP = 5.0
# A batch that has run this long from its first speech without ending is
# ended: at the last long pause in it, or where there is none (speech that
# never pauses for GRID_HARD_PAUSE) at the longest pause there is.
PREFETCH_SPAN_LIMIT = 90.0
# How much of the audio is looked at for a batch, from where the last
# ended: enough for one to end in, by the limits above.
PREFETCH_SCAN = PREFETCH_SPAN_LIMIT + 2 * PREFETCH_FAR_GAP
# The audio is looked at again once this much more of it has arrived.
PREFETCH_SCAN_STEP = 1.0
# What the transcription of a batch is told of the one before, so a name
# carries over; Whisper reads at most ~224 tokens of prompt.
PREFETCH_PROMPT_CHARS = 120
# Whisper's stock inventions over music or silence: a video's closing
# thanks, a request to subscribe, a subtitler's credit. A line holding one
# is dropped, and so kept out of the prompt for what follows, where it
# invites more of the same (on six episodes, invented lines 181 -> 114 and
# the error rate 19.5% -> 15.8%).
_STOCK_LINE = re.compile(r"ご視聴|ご清聴|チャンネル登録|高評価|字幕(作成|制作|提供)|最後までご覧")
PREFETCH_MAX_JOBS = 8
# The steps of captioning ahead a job can be asked to run on its own, over
# the whole of its audio, for looking at what the step does: "speech" is
# the first, Silero finding where the speech is, "speech-firered" the same
# step with FireRedVAD in Silero's place, and "speech-mean" with the mean
# of FireRedVAD and pyannote's segmentation model. More to come.
DEV_STEPS = ("speech", "speech-firered", "speech-mean")
# The steps whose finder includes FireRedVAD, which also tell what its
# event model hears.
FIRERED_STEPS = ("speech-firered", "speech-mean")


def step_speech_model(step):
    """The model a job finds the speech with, in Silero's place (None:
    Silero itself): a dev step's own stretches, and where a job's captions'
    batches are cut. A production job (no step) takes the production one;
    the "speech" step keeps Silero, to compare with."""
    if step is None:
        return PRODUCTION_SPEECH_MODEL
    return {"speech-firered": _firered, "speech-mean": _firered_and_segmentation}.get(step)
# Whether a step job's captions are also cut where DiariZen hears the
# speaker change (one line held two speakers' words: a question and its
# answer, run together with no pause), once all are made, as a production
# job's are: over two episodes that cut as well as speakers found first,
# and the captions need not wait for the whole fetch.
DEV_SPEAKER_CUTS = os.getenv("LIVETRANS_SPEAKER_CUTS", "1") != "0"
# Whether a step job also captions the video, as production would with the
# step's speech finder cutting the batches.
DEV_CAPTIONS = True
# A step job looks at the audio again once this much more has arrived.
DEV_SCAN_STEP = 2.0
# How much of a job's audio one request may ask for, in seconds.
DEV_AUDIO_LIMIT = 120.0
# Dev mode keeps what a step job fetched and found, on disk, so that
# running the step again on the same video, after a restart of the app or
# the server or a change to the step, does not fetch the video again: the
# audio under a hash of the page (the page itself is not kept), and each
# step's findings with the version of the step that found them, so a
# changed step is run again over the cached audio. Production jobs keep
# nothing. POST /devcache/clear empties it.
DEV_CACHE_DIR = os.path.expanduser(os.getenv("LIVETRANS_DEV_CACHE", "~/livetrans/devcache"))
# Bumped with a step's code, so findings cached by the old code are not
# taken for the new one's.
STEP_VERSIONS = {
    "speech": "silero-6.2-whole-1",
    "speech-firered": "firered-vad-whole-2",
    "speech-mean": "firered-seg30-mean-1",
    "speakers": "diarizen-large-v2-1",
    "others": "k2-nemo-v2-qwen3-asr-equal-1",
    "words": "nemo-v2-reazon-aligned-2",
    # A step job's captions, kept as "captions-<step>": bumped with the
    # captioning's code, so captions made by the old code are made again.
    **{f"captions-{step}": "k2-nemo-qwen-equal-aligned-4" for step in DEV_STEPS},
}


class DevCache:
    """What dev mode keeps of one video: see DEV_CACHE_DIR."""

    @staticmethod
    def is_whole(seconds, duration):
        """Whether `seconds` of audio are the whole of a video `duration`
        long (None: not known). Some HLS streams' audio comes up to a few
        tenths of a second short at each segment's end (about 10 s in a
        24-minute episode), so within 3%."""
        return not duration or duration <= 0 or seconds >= duration * 0.97

    def __init__(self, page, url, title=None):
        self.page = page or url
        self.title = title
        self.dir = os.path.join(DEV_CACHE_DIR, hashlib.sha256(self.page.encode("utf-8")).hexdigest()[:16])

    def load_audio(self, unclocked=False):
        """The whole audio kept for the video, from its start, the video's
        length, and where its packets lie in the video (PacketClock.state),
        or None. `unclocked` takes audio kept with no clock too (the clock
        then None)."""
        try:
            with open(os.path.join(self.dir, "audio.json"), encoding="utf-8") as f:
                about = json.load(f)
            audio = np.fromfile(os.path.join(self.dir, "audio.s16"), dtype="<i2").astype(np.float32) / 32768
        except (OSError, ValueError):
            return None
        if abs(audio.size / SAMPLE_RATE - about.get("seconds", -1)) > 1:
            return None
        if not self.is_whole(audio.size / SAMPLE_RATE, about.get("duration")):
            # A fetch that ended early, kept as if whole by an older server:
            # every step after it ran over its first minutes only.
            return None
        if not about.get("clock") and not unclocked:
            # Kept by a server that timed a step on the samples' clock: on an
            # HLS stream a second or more off the video's by the end.
            return None
        return audio, about.get("duration"), about.get("clock")

    def save_audio(self, audio, duration, clock=None):
        """Keeps `audio` for the video, and forgets what the steps found over
        any audio kept before it."""
        os.makedirs(self.dir, exist_ok=True)
        for name in os.listdir(self.dir):
            if name.endswith(".json") and name != "audio.json":
                os.remove(os.path.join(self.dir, name))
        (np.clip(audio, -1, 1) * 32767).astype("<i2").tofile(os.path.join(self.dir, "audio.s16.part"))
        os.replace(os.path.join(self.dir, "audio.s16.part"), os.path.join(self.dir, "audio.s16"))
        with open(os.path.join(self.dir, "audio.json"), "w", encoding="utf-8") as f:
            json.dump({"seconds": audio.size / SAMPLE_RATE, "duration": duration, "clock": clock,
                       "page": self.page, "title": self.title}, f)

    def note_video(self):
        """Its captions are kept: audio kept before pages were noted gets
        its page and title, and the list of processed videos is made again."""
        path = os.path.join(self.dir, "audio.json")
        try:
            with open(path, encoding="utf-8") as f:
                about = json.load(f)
            if about.get("page") != self.page or (self.title and about.get("title") != self.title):
                about.update(page=self.page, title=self.title or about.get("title"))
                with open(path + ".part", "w", encoding="utf-8") as f:
                    json.dump(about, f)
                os.replace(path + ".part", path)
        except (OSError, ValueError) as exc:
            print(f"video not noted: {exc}", flush=True)
        write_video_index()

    def audio_seconds(self):
        """How long the audio kept for the video is, or None."""
        try:
            with open(os.path.join(self.dir, "audio.json"), encoding="utf-8") as f:
                return json.load(f).get("seconds")
        except (OSError, ValueError):
            return None

    def load_findings(self, step):
        """What `step`, at its current version, found over the audio kept
        now, or None. Findings over other audio (kept before a fetch got the
        whole video, or by a server that did not say) are not taken."""
        try:
            with open(os.path.join(self.dir, f"{step}.json"), encoding="utf-8") as f:
                found = json.load(f)
        except (OSError, ValueError):
            return None
        if found.get("version") != STEP_VERSIONS.get(step):
            return None
        seconds = self.audio_seconds()
        if seconds is None or abs(found.get("audio_seconds", -1) - seconds) > 0.01:
            return None
        return found

    def save_findings(self, step, findings):
        """Keeps what `step` found, but not the words heard: no text the
        server hears is kept on disk, but for a step job's captions
        ("captions-<step>"), what the other recognizers heard over each
        ("others") and the words Whisper heard ("words"), kept so dev mode
        can show them again at once, to look at against the video, rather
        than making them all again; POST /devcache/clear forgets them with
        the rest."""
        os.makedirs(self.dir, exist_ok=True)
        kept = {k: v for k, v in findings.items() if k not in ("words", "worded", "aligned", "speakers") or step in ("speakers", "words")}
        with open(os.path.join(self.dir, f"{step}.json"), "w", encoding="utf-8") as f:
            json.dump({**kept, "version": STEP_VERSIONS.get(step), "audio_seconds": self.audio_seconds()}, f)


# Official subtitles read off episodes for comparing the captions with in dev
# mode (made by the tools in that folder, kept on this host only):
# index.json maps a page to its episode's folder, whose subtitles.tsv holds
# index, start, end and text per line, "-" or "(...)" where there is no
# dialogue.
REFERENCE_DIR = os.path.expanduser(os.getenv("LIVETRANS_REFERENCE_DIR", "~/subtitle-reference"))


def reference_lines(page):
    """The official subtitle lines of the episode at `page`, as [{"start",
    "end", "text"}] in seconds of the video, or None when there are none."""
    page = (page or "").split("?")[0].split("#")[0]
    try:
        with open(os.path.join(REFERENCE_DIR, "index.json"), encoding="utf-8") as f:
            folder = json.load(f).get(page)
        if not folder:
            return None
        lines = []
        with open(os.path.join(REFERENCE_DIR, folder, "subtitles.tsv"), encoding="utf-8") as f:
            next(f)
            for row in f:
                _, start, end, text = row.rstrip("\n").split("\t", 3)
                if text != "-" and not text.startswith("("):
                    lines.append({"start": float(start), "end": float(end), "text": text})
        return lines
    except (OSError, ValueError, StopIteration):
        return None


# videos.json at the top of the dev cache: the videos with captions kept, for
# the app to offer. Read over ssh, as the app lists them with no server up.
VIDEO_INDEX = "videos.json"


def write_video_index():
    """The videos whose captions are kept, by the page they were made from,
    the last processed first; a folder from before pages were noted is left
    out until its video is run again. The entries."""
    entries = []
    try:
        names = os.listdir(DEV_CACHE_DIR)
    except OSError:
        return entries
    for name in names:
        folder = os.path.join(DEV_CACHE_DIR, name)
        try:
            with open(os.path.join(folder, "audio.json"), encoding="utf-8") as f:
                about = json.load(f)
        except (OSError, ValueError):
            continue
        cache = DevCache(about.get("page"), None) if about.get("page") else None
        if cache is None or cache.dir != folder or not any(cache.load_findings(f"captions-{step}") for step in DEV_STEPS):
            continue
        entries.append((os.path.getmtime(os.path.join(folder, "audio.json")), {
            "id": name, "page": about["page"], "title": about.get("title") or "", "duration": about.get("duration"),
        }))
    entries = [entry for _, entry in sorted(entries, key=lambda e: e[0], reverse=True)]
    path = os.path.join(DEV_CACHE_DIR, VIDEO_INDEX)
    try:
        if not entries:
            if os.path.isfile(path):
                os.remove(path)
            return entries
        with open(path + ".part", "w", encoding="utf-8") as f:
            json.dump(entries, f, ensure_ascii=False)
        os.replace(path + ".part", path)
    except OSError as exc:
        print(f"video index not written: {exc}", flush=True)
    return entries


def clear_dev_cache(page=None, bundle_only=False):
    """Forgets every video dev mode kept, or the one at `page` alone; with
    `bundle_only`, only what that one holds for the phone (the video and
    bundle.json), keeping its audio and findings. How many there were."""
    if page:
        folder = DevCache(page, None).dir
        if not os.path.isdir(folder):
            return 0
        stop_bundle_fetch(folder)
        if bundle_only:
            had = int(forget_bundle(folder))
        else:
            shutil.rmtree(folder, ignore_errors=True)
            had = 1
        write_bundle_index()
        write_video_index()
        return had
    try:
        kept = [d for d in os.listdir(DEV_CACHE_DIR) if os.path.isdir(os.path.join(DEV_CACHE_DIR, d))]
    except OSError:
        return 0
    for d in kept:
        folder = os.path.join(DEV_CACHE_DIR, d)
        stop_bundle_fetch(folder)
        shutil.rmtree(folder, ignore_errors=True)
    write_bundle_index()
    write_video_index()
    return len(kept)


# The video itself, kept for the phone app beside the audio in the dev
# cache: "video.mp4", its streams copied as they are, so that its timeline
# is the stream's own, the one the browser's player and the captions are
# on (joining the segments afresh re-spaces them, seconds out by the end
# of an episode); "bundle.json" beside it with the step job's captions,
# each with the other recognizers' text and its translation (see
# with_versions);
# and "index.json" at the top of the cache listing the bundles that are
# whole, newest first, for the app to show. Whatever serves the cache
# folder on the user's own network (tailscale serve, say) hands them to
# the phone. Forgotten with the rest of the cache; production jobs keep
# nothing, as ever.
BUNDLE_VERSION = 1
BUNDLE_VIDEO = "video.mp4"
BUNDLE_FILE = "bundle.json"
BUNDLE_INDEX = "index.json"
# yt-dlp's pick for a page with no direct stream link: an mp4 the phone
# plays as it is, no taller than 1080.
BUNDLE_FORMAT = "bv*[height<=1080][ext=mp4]+ba[ext=m4a]/b[ext=mp4]/b"

_bundle_fetches = {}
_bundle_lock = threading.Lock()


def _without_urls(text):
    """`text` with any URL in it taken out, for a log line: a tool's error
    names the file it could not open."""
    return re.sub(r"https?://\S+", "<url>", text or "")


def media_seconds(path):
    """How long the media file at `path` runs, as ffprobe reads it, or None."""
    try:
        result = subprocess.run(
            [_tool("ffprobe"), "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path],
            capture_output=True, text=True, timeout=60,
        )
        return float(result.stdout.strip())
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


class BundleFetch:
    """One video fetched for the phone into `folder`, the dev cache folder
    of its page. A direct link (a file, or an HLS or DASH playlist) has
    its video and sound copied into an mp4 by ffmpeg, no re-encoding; a
    page alone goes to yt-dlp, which picks and merges an mp4 itself. Done,
    bundle.json is written beside it with `lines`, the captions, and the
    index at the top of the cache is made again. It outlives the job that
    asked for it, so a step run again meanwhile does not end it; the
    server's exit, or forgetting the video, does."""

    def __init__(self, folder, url, page, headers, duration, step, title, lines):
        self.folder = folder
        self.url = url
        self.page = page
        self.headers = headers or {}
        self.duration = duration
        self.step = step
        self.title = title or ""
        self.lines = lines
        self.state = "running"
        self.error = None
        # Seconds of video written so far, as the tool reports it.
        self.fetched = 0.0
        self.process = None
        self.stop_event = threading.Event()
        self.started = time.time()
        threading.Thread(target=self._run, daemon=True).start()

    @property
    def part(self):
        """The file while it is being written; named .mp4 so that ffmpeg
        knows the container."""
        return os.path.join(self.folder, "video.part.mp4")

    def stop(self):
        self.stop_event.set()
        if self.process and self.process.poll() is None:
            self.process.kill()

    def _discard_parts(self):
        try:
            for name in os.listdir(self.folder):
                if name.startswith("video.part"):
                    os.remove(os.path.join(self.folder, name))
        except OSError:
            pass

    def _fail(self, message):
        self.error = _without_urls(message)
        self.state = "failed"
        self._discard_parts()
        print(f"bundle {os.path.basename(self.folder)}: {self.error}", flush=True)
        tell(f"bundle: the video could not be kept ({self.error[:80]})")

    def _run(self):
        os.makedirs(self.folder, exist_ok=True)
        print(f"bundle {os.path.basename(self.folder)}: fetching the video", flush=True)
        tell("bundle: fetching the video for the phone")
        try:
            fetched = self._copy_streams() if self.url else self._download_page()
        except Exception as exc:
            self._fail(f"{type(exc).__name__}: {exc}")
            return
        if self.stop_event.is_set():
            self._fail("stopped")
            return
        if not fetched:
            return
        seconds = media_seconds(self.part)
        if seconds is None or not DevCache.is_whole(seconds, self.duration):
            self._fail(f"the video came short: {seconds or 0:.0f}s of {self.duration or 0:.0f}s")
            return
        os.replace(self.part, os.path.join(self.folder, BUNDLE_VIDEO))
        self._discard_parts()
        self._write_bundle(seconds)
        self.fetched = seconds
        self.state = "done"
        print(f"bundle {os.path.basename(self.folder)}: {seconds:.0f}s of video kept in "
              f"{time.time() - self.started:.0f}s, {len(self.lines)} captions", flush=True)
        versions = sum(bool(line.get("versions")) for line in self.lines)
        tell(f"bundle: {clock(seconds)} of video kept for the phone, with {len(self.lines)} captions, "
             f"{versions} of them in other recognizers' versions too")

    def _copy_streams(self):
        """The direct link's streams copied into the mp4; whether it ended
        well. Progress comes from ffmpeg's own report on stdout."""
        header_lines = "".join(f"{k}: {v}\r\n" for k, v in self.headers.items())
        command = [
            _tool("ffmpeg"), "-nostdin", "-loglevel", "error", "-nostats",
            *HTTP_RETRIES,
            "-headers", header_lines, "-i", self.url,
            # The video and the sound, nothing else: an HLS stream carries
            # a timed-ID3 track an mp4 cannot hold. Copied, so the
            # timestamps stay the stream's own, shifted to begin at zero
            # (no -copyts) as the captions' clock and the browser's player
            # shift them: joining the segments afresh would re-space them.
            "-map", "0:v:0", "-map", "0:a:0?", "-c", "copy", "-movflags", "+faststart",
            "-progress", "pipe:1", "-y", self.part,
        ]
        self.process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        for line in self.process.stdout:
            if line.startswith("out_time_us="):
                try:
                    self.fetched = max(self.fetched, int(line[12:]) / 1e6)
                except ValueError:
                    pass
        self.process.wait()
        if self.process.returncode != 0 and not self.stop_event.is_set():
            lines = self.process.stderr.read().strip().splitlines() or [f"exited {self.process.returncode}"]
            self._fail(f"ffmpeg: {lines[-1][-200:]}")
            return False
        return True

    def _download_page(self):
        """The page's video as yt-dlp downloads and merges it; whether it
        ended well. Progress comes from its download lines, against the
        video's length when known."""
        command = [
            _tool("yt-dlp"), "--no-cache-dir", "--no-playlist", "--newline", "--no-warnings",
            "-f", BUNDLE_FORMAT, "--merge-output-format", "mp4", "-o", self.part, self.page,
        ]
        deno = _tool("deno")
        if os.path.isabs(deno):
            command[1:1] = ["--js-runtimes", f"deno:{deno}"]
        for name, flag in (("User-Agent", "--user-agent"), ("Referer", "--referer")):
            if self.headers.get(name):
                command[1:1] = [flag, self.headers[name]]
        self.process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        for line in self.process.stdout:
            match = re.search(r"\[download\]\s+([\d.]+)%", line)
            if match and self.duration:
                self.fetched = max(self.fetched, float(match.group(1)) / 100 * self.duration)
        self.process.wait()
        if self.process.returncode != 0 and not self.stop_event.is_set():
            lines = self.process.stderr.read().strip().splitlines() or ["yt-dlp found no media"]
            self._fail(f"yt-dlp: {lines[-1][-200:]}")
            return False
        if not os.path.isfile(self.part):
            self._fail("yt-dlp wrote no file")
            return False
        return True

    def _write_bundle(self, seconds):
        bundle = {
            "version": BUNDLE_VERSION,
            "id": os.path.basename(self.folder),
            "title": self.title,
            "duration": round(seconds, 3),
            "created": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "video": BUNDLE_VIDEO,
            "size": os.path.getsize(os.path.join(self.folder, BUNDLE_VIDEO)),
            "step": self.step,
            "lines": [bundle_line(line) for line in self.lines],
        }
        path = os.path.join(self.folder, BUNDLE_FILE)
        with open(path + ".part", "w", encoding="utf-8") as f:
            json.dump(bundle, f, ensure_ascii=False)
        os.replace(path + ".part", path)
        write_bundle_index()
        ensure_bundle_serving()


def bundle_line(line):
    """A caption as the bundle holds it: "versions" only when other
    recognizers heard it."""
    kept = {key: line.get(key) for key in ("ja", "en", "start", "end")}
    if line.get("heard_by"):
        kept["heard_by"] = line["heard_by"]
    if line.get("versions"):
        kept["versions"] = line["versions"]
    return kept


def with_versions(lines, others):
    """`lines`, each with what the other recognizers heard over it and that
    text's translation: "versions": {"nemo": {"ja": ..., "en": ...}, ...}.
    `others` as a job holds them, by (start, end)."""
    result = []
    for line in lines:
        texts = others.get((line.get("start"), line.get("end")), {})
        versions = {name: {"ja": texts[name], "en": texts.get(f"{name}_en", "")}
                    for name in version_names() if texts.get(name) and name != line.get("heard_by")}
        result.append({**line, "versions": versions})
    return result


def start_bundle(job, title=None, url=None, duration=None):
    """Keeps `job`'s video for the phone (see BundleFetch): the job must be
    a step job from the top of the video whose captions have reached the
    end. `url` and `duration` are the media the Mac finds playing on the
    page now, taken in place of the job's own from when it started: a job
    restored from the cache never fetched its link, which may be a
    pre-roll ad's. The HTTP status and body to answer with; a fetch
    already running for the video is left to run."""
    if not job.step or not job.cache:
        return 409, {"error": "only a step job in dev mode keeps its video"}
    if job.caption_error:
        return 409, {"error": f"the captions failed: {job.caption_error}"}
    if not job.captioned:
        return 409, {"error": "the captions have not reached the end yet"}
    if DEV_OTHER_HEARING and not job.others_done:
        return 409, {"error": "the other recognizers are still on the captions: keep it again when they are done"}
    lines = list(job.lines)
    if not lines:
        kept = job.cache.load_findings(f"captions-{job.step}")
        lines = list((kept or {}).get("lines") or [])
    if not lines:
        return 409, {"error": "the job has no captions"}
    # How long the video is, by everything known of it: the captions'
    # end, the audio kept, the media's own length. A media much shorter
    # than that is not the video (a pre-roll ad was playing): refused
    # here; and a copy that comes shorter fails the fetch (see _run).
    known = [x for x in (job.cache.audio_seconds(), lines[-1].get("end"), job.duration) if x]
    expected = max(known) if known else None
    if url and duration and expected and duration < expected * 0.5:
        return 409, {"error": f"the page is playing something {duration:.0f}s long, not the {expected:.0f}s video: "
                              "let the video itself play, then keep again"}
    media_duration = (duration if url else job.duration) or 0
    others = job.others
    if not others:
        found = job.cache.load_findings("others") or {}
        others = {(a, b): texts for a, b, texts in found.get("others", [])}
    lines = with_versions(lines, others)
    with _bundle_lock:
        current = _bundle_fetches.get(job.cache.dir)
        if current and current.state == "running":
            return 200, {"bundle": "running"}
        _bundle_fetches[job.cache.dir] = BundleFetch(
            job.cache.dir, url or job.url, job.page, job.headers, max(expected or 0, media_duration) or None,
            job.step, title, lines
        )
    return 200, {"bundle": "running"}


def bundle_status(cache):
    """What the dev cache holds for the phone of `cache`'s video: ("none" |
    "running" | "done" | "failed: <why>", seconds of video so far)."""
    if cache is None:
        return "none", 0.0
    with _bundle_lock:
        fetch = _bundle_fetches.get(cache.dir)
    if fetch and fetch.state == "running":
        return "running", round(fetch.fetched, 1)
    if fetch and fetch.state == "failed":
        return f"failed: {fetch.error}", round(fetch.fetched, 1)
    if os.path.isfile(os.path.join(cache.dir, BUNDLE_FILE)) and os.path.isfile(os.path.join(cache.dir, BUNDLE_VIDEO)):
        return "done", round(fetch.fetched, 1) if fetch else 0.0
    return "none", 0.0


def stop_bundle_fetch(folder):
    """Ends the fetch into `folder`, if one is running, and forgets it."""
    with _bundle_lock:
        fetch = _bundle_fetches.pop(folder, None)
    if fetch:
        fetch.stop()


def stop_bundle_fetches():
    with _bundle_lock:
        fetches = list(_bundle_fetches.values())
        _bundle_fetches.clear()
    for fetch in fetches:
        fetch.stop()


def forget_bundle(folder):
    """Removes what `folder` holds for the phone, finished or not; whether
    there was anything."""
    had = False
    try:
        for name in os.listdir(folder):
            if name in (BUNDLE_VIDEO, BUNDLE_FILE) or name.startswith("video.part"):
                os.remove(os.path.join(folder, name))
                had = True
    except OSError:
        pass
    return had


def write_bundle_index():
    """index.json at the top of the dev cache: the bundles that are whole,
    newest first, for the phone app to list; taken away when there are
    none, so a cache with nothing kept holds nothing. The entries."""
    entries = []
    try:
        names = os.listdir(DEV_CACHE_DIR)
    except OSError:
        names = []
    for name in names:
        folder = os.path.join(DEV_CACHE_DIR, name)
        try:
            with open(os.path.join(folder, BUNDLE_FILE), encoding="utf-8") as f:
                bundle = json.load(f)
            size = os.path.getsize(os.path.join(folder, BUNDLE_VIDEO))
        except (OSError, ValueError):
            continue
        entries.append({
            "id": name, "title": bundle.get("title") or "", "duration": bundle.get("duration"),
            "created": bundle.get("created") or "", "size": size, "lines": len(bundle.get("lines") or []),
        })
    entries.sort(key=lambda entry: entry["created"], reverse=True)
    path = os.path.join(DEV_CACHE_DIR, BUNDLE_INDEX)
    try:
        if not entries:
            if os.path.isfile(path):
                os.remove(path)
            return entries
        with open(path + ".part", "w", encoding="utf-8") as f:
            json.dump(entries, f, ensure_ascii=False)
        os.replace(path + ".part", path)
    except OSError as exc:
        print(f"bundle index not written: {exc}", flush=True)
    return entries


# The bundles reach the phone through `tailscale serve`: the dev cache
# folder as plain files over HTTPS, under this path of the host's own
# tailnet name, reachable from the user's devices only. The phone's
# Library reads index.json there and downloads what it lists. The server
# sets that up itself when a bundle is kept (and at start, when the cache
# holds bundles from before), so nothing has to be typed on the host.
# tailscaled lets only root serve a folder, or an operator it finds able
# to run `sudo tailscale`; the server asks as itself first and then through
# `sudo -n` (which never prompts), so the user running it must be able to
# run tailscale with sudo without a password (a sudoers line, see the
# README). When tailscale refuses either way, or is not there, the bundles
# stay where they are and the job's status tells why, for the user to
# serve the folder by hand.
BUNDLE_SERVE_PATH = "/livetrans"
# _serve_lock guards what is known; _serve_attempt_lock serializes the
# attempts, so that a status read never waits behind tailscale.
_serve_lock = threading.Lock()
_serve_attempt_lock = threading.Lock()
_serve = {"url": None, "error": None, "thread": None}


def _tailscale(*args, timeout=20, as_root=False):
    """What `tailscale <args>` prints, run through `sudo -n` as root when
    asked; when it fails, its last line of complaint raised."""
    command = [_tool("tailscale"), *args]
    if as_root:
        command = [_tool("sudo"), "-n", *command]
    try:
        done = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except FileNotFoundError:
        raise RuntimeError(f"{'sudo' if as_root else 'tailscale'} is not installed on the host") from None
    if done.returncode != 0:
        lines = (done.stderr or done.stdout).strip().splitlines() or [f"tailscale exited {done.returncode}"]
        raise RuntimeError(lines[-1].strip()[-200:])
    return done.stdout


def _served_paths():
    """What `tailscale serve` has under the host's HTTPS: each path and
    what it serves there (a folder or file by its path, a proxy by its
    URL, or text)."""
    config = json.loads(_tailscale("serve", "status", "--json") or "{}")
    paths = {}
    for site in (config.get("Web") or {}).values():
        for path, handler in (site.get("Handlers") or {}).items():
            paths[path] = handler.get("Path") or handler.get("Proxy") or handler.get("Text") or ""
    return paths


def ensure_bundle_serving():
    """The URL the phone fetches the bundles at, https://<tailnet name>
    + BUNDLE_SERVE_PATH, the serve set up first when the cache folder is
    not under that path yet; None when tailscale cannot, the reason kept
    for the status."""
    with _serve_attempt_lock:
        with _serve_lock:
            if _serve["url"]:
                return _serve["url"]
        url = error = None
        try:
            folder = os.path.realpath(DEV_CACHE_DIR)
            target = _served_paths().get(BUNDLE_SERVE_PATH)
            if not target or os.path.realpath(target) != folder:
                serve = ("serve", "--bg", "--set-path", BUNDLE_SERVE_PATH, folder)
                try:
                    _tailscale(*serve, timeout=60)
                except RuntimeError as refused:
                    # Not root, and not an operator tailscaled could
                    # verify: once more as root, when sudo lets this user
                    # without a password; the first refusal is what is
                    # told when it does not.
                    try:
                        _tailscale(*serve, timeout=60, as_root=True)
                    except RuntimeError:
                        raise refused from None
                print(f"bundles: the dev cache is served to the tailnet under {BUNDLE_SERVE_PATH}", flush=True)
            name = ((json.loads(_tailscale("status", "--json")).get("Self") or {}).get("DNSName") or "").rstrip(".")
            if not name:
                raise RuntimeError("tailscale gives this host no tailnet name")
            url = f"https://{name}{BUNDLE_SERVE_PATH}"
        except (OSError, ValueError, subprocess.SubprocessError, RuntimeError) as exc:
            error = _without_urls(str(exc) or type(exc).__name__)[:200]
            print(f"bundles: not served to the phone ({error})", flush=True)
        with _serve_lock:
            _serve["url"], _serve["error"] = url, error
        return url


def ensure_bundle_serving_soon():
    """ensure_bundle_serving off this thread, one attempt at a time, when
    nothing is known yet."""
    with _serve_lock:
        if _serve["url"] or _serve["error"] or (_serve["thread"] and _serve["thread"].is_alive()):
            return
        _serve["thread"] = threading.Thread(target=ensure_bundle_serving, daemon=True)
        _serve["thread"].start()


def bundle_serving():
    """Where the phone fetches the bundles, and why not when it cannot:
    (url or None, error or None), as known so far."""
    with _serve_lock:
        return _serve["url"], _serve["error"]


PREFETCH_HEADERS = {
    "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                  "(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
}

_jobs = {}
_jobs_lock = threading.Lock()


def _tool(name):
    """A command on PATH, or in the user's own bin directories, which a
    server started over ssh may not have on its PATH."""
    import shutil

    found = shutil.which(name)
    if found:
        return found
    for directory in ("~/.local/bin", "~/.deno/bin", "/usr/local/bin"):
        candidate = os.path.expanduser(os.path.join(directory, name))
        if os.access(candidate, os.X_OK):
            return candidate
    return name


# ffmpeg's own second tries at a link: after a connection that breaks
# partway, and after one that is reset or refused as it is made (a server
# may drop the first connection and take the next). It waits 0, 1 and 3 s
# between them and gives up after the fourth, 4 s in. A refusal the server
# answers with (403, 404) is not tried again.
HTTP_RETRIES = [
    "-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_on_network_error", "1", "-reconnect_delay_max", "5",
]


def resolve_media_url(url, page):
    """A URL ffmpeg can read. A page (no direct media given) is asked of
    yt-dlp, which knows most video sites and has a generic fallback. Formats
    fetched by plain HTTP are preferred to HLS: YouTube paces HLS at
    playback speed, and its direct formats need yt-dlp to have a JavaScript
    runtime (deno)."""
    if url:
        return url, None
    command = [_tool("yt-dlp"), "--no-cache-dir", "--no-playlist", "-f", "ba[protocol!*=m3u8]/ba/b", "--get-url", page]
    deno = _tool("deno")
    if os.path.isabs(deno):
        command[1:1] = ["--js-runtimes", f"deno:{deno}"]
    result = subprocess.run(command, capture_output=True, text=True, timeout=90)
    lines = [line for line in result.stdout.splitlines() if line.strip()]
    if result.returncode != 0 or not lines:
        return None, (result.stderr.strip().splitlines() or ["yt-dlp found no media"])[-1]
    return lines[0], None


# How far into a pause a batch's edge goes, so the last word keeps its tail.
PREFETCH_CUT_LEAD = 0.3


def speech_stretches(audio, model=None):
    """Where the speech is in `audio`, as [(start, end), ...] in seconds:
    Silero's, or `model`'s in its place, with every pause of GRID_PAUSE_MIN
    or more kept and measured as it is, unpadded (its padding would take
    most of a second off each)."""
    from faster_whisper.vad import VadOptions, get_speech_timestamps

    _use_official_silero()
    _speech_model_here.model = model
    try:
        found = get_speech_timestamps(
            audio, VadOptions(min_silence_duration_ms=int(GRID_PAUSE_MIN * 1000), speech_pad_ms=0)
        )
    finally:
        _speech_model_here.model = None
    return [(s["start"] / SAMPLE_RATE, s["end"] / SAMPLE_RATE) for s in found]


def choose_batch(speech, length, more, capped=False, enough=None):
    """Where the next batch for Whisper ends, as (seconds, reason), or None
    to wait for more audio. `speech` is where the speech is in the audio
    from the end of the last batch on, `length` seconds of it; `more`,
    whether audio is still to come; `capped`, whether there is more already
    than was looked at, so that waiting would show nothing new; `enough`,
    how much speech makes a batch (PREFETCH_SPEECH).

    The stretches of speech are gathered from the first on, and the batch
    ends in the first pause of GRID_HARD_PAUSE or more by which there is
    `enough` of speech, or which is PREFETCH_FAR_GAP long: what
    follows is too far off to be heard with it. An edge is always in such a
    pause, which is a cut in the grid anyway, so no caption is cut by where
    its batch happened to end; only speech that runs PREFETCH_SPAN_LIMIT
    without one is cut elsewhere, in its longest pause, or failing any at
    PREFETCH_SPEECH. A silence of PREFETCH_FAR_GAP before the first speech
    is a batch of its own, with nothing in it. The reason is what is told
    of the cut at the edge."""
    enough = PREFETCH_SPEECH if enough is None else enough

    def edge(start, end):
        return min(start + PREFETCH_CUT_LEAD, (start + end) / 2)

    if not speech:
        if not more and not capped:
            return length, "end of the audio"
        return (length - 1.0, f"silence {length - 1.0:.0f}s") if length >= PREFETCH_FAR_GAP else None
    first = speech[0][0]
    if first >= PREFETCH_FAR_GAP:
        return first - PREFETCH_CUT_LEAD, f"silence {first:.0f}s"
    spoken = 0.0
    last_long = None
    for (start, end), following in zip(speech, speech[1:] + [None]):
        spoken += end - start
        if following is None and not more and not capped:
            return length, "end of the audio"
        # After the last stretch, the silence so far: a pause still open.
        until = following[0] if following else length
        pause = until - end
        if pause < GRID_HARD_PAUSE:
            continue
        told = f"pause {pause:.1f}s" + ("" if following else " or more")
        if spoken >= enough or pause >= PREFETCH_FAR_GAP:
            return edge(end, until), told
        if following:
            last_long = (edge(end, until), told)
    if length - first < PREFETCH_SPAN_LIMIT and not capped:
        return None
    if last_long:
        return last_long
    pauses = [(a[1], b[0]) for a, b in zip(speech, speech[1:])]
    if pauses:
        start, end = max(pauses, key=lambda p: p[1] - p[0])
        return edge(start, end), f"no long pause in {PREFETCH_SPAN_LIMIT:.0f}s, the longest {end - start:.2f}s"
    return min(first + PREFETCH_SPEECH, length), f"no pause in {PREFETCH_SPAN_LIMIT:.0f}s"


# ---------------------------------------------------------------------------
# The cut grid: where a job's audio is cut into captions.
#
# Whisper and the LLM cut a stretch of speech into sentences differently
# each time they hear it, so a caption heard again came back cut
# otherwise, and the lines took the place of its neighbours too, some of
# them lost. The cuts are kept instead, as times in the video, and the
# words of every hearing are put into the pieces between them: a line is a
# piece, and a piece heard again is the same piece with other words. A
# long pause in the audio cuts from the start, hard: the audio either side
# is decoded on its own, so a word belongs to the piece it was heard in
# whatever time Whisper gives it. A sentence heard to end between two
# words, in its punctuation or by the LLM, cuts there for good, soft; one
# that a segment of Whisper's suggests cuts when the speaker paused there
# too. The grid only gets finer, so clicking a caption converges on the
# sentences and never moves a cut back.

# A pause this long always cuts.
GRID_HARD_PAUSE = 0.5
# A pause this long is where a sentence suggested to end is cut, and
# where a sentence heard to end is cut if one lies between the words.
GRID_SOFT_PAUSE = 0.2
# The shortest pause the grid knows of.
GRID_PAUSE_MIN = 0.15
# A piece is heard again with the neighbours that follow on within this
# many seconds, for Whisper to hear it in its context.
GRID_NEIGHBOUR_GAP = 1.0
# How far from a soft cut the gap between two words may lie and still be
# the one the cut falls in, when it reads like a sentence break or
# matches the cut's marks.
GRID_SNAP = 0.4
# How many characters either side of a soft cut are kept as its marks,
# and how far from the cut a gap matching them may lie: Whisper's times
# can be out by more than GRID_SNAP, and the text says where the cut is.
GRID_MARK_CHARS = 3
GRID_MARK_REACH = 1.0
# How far into the pauses either side of a hard piece its audio is
# decoded, so the first and last words keep their edges.
GRID_CLIP_PAD = 0.15


class CutGrid:
    """The speech, pauses and cuts of a job's audio, in seconds of the
    video. `cuts` are the middles of pauses, the edges of the batches the
    audio was heard in, and where sentences were heard to end; `hard` are
    the first two kinds."""

    def __init__(self):
        self.speech = []
        self.pauses = []
        self.cuts = []
        self.hard = set()
        # For a soft cut, the last characters before it and the first
        # after, as heard when it was made: where it falls among the words
        # of a later hearing, whatever times they are given.
        self.marks = {}
        # What made each cut, in a few words, for telling why a caption
        # starts and ends where it does.
        self.reasons = {}
        self.lock = threading.Lock()

    def copy(self):
        """Another grid as this one is now, whose cuts are its own: for a
        hearing whose cuts must not stay (an early caption's)."""
        other = CutGrid()
        with self.lock:
            other.speech, other.pauses, other.cuts = list(self.speech), list(self.pauses), list(self.cuts)
            other.hard, other.marks, other.reasons = set(self.hard), dict(self.marks), dict(self.reasons)
        return other

    def add_speech(self, speech, began, end, end_reason="end of the audio"):
        """`speech`, the (start, end) stretches of it in the video from
        `began` to `end`, and the cuts the audio alone decides: at the
        edges, the end made for `end_reason` (the start is the end of the
        batch before, a cut already, or where the audio begins), and at
        every long pause."""
        pauses = [(a[1], b[0]) for a, b in zip(speech, speech[1:])]
        with self.lock:
            self.speech = sorted(self.speech + speech)
            self.pauses = sorted(self.pauses + pauses)
            self._cut(began, hard=True, reason="start of the audio")
            self._cut(end, hard=True, reason=end_reason)
            for a, b in pauses:
                if b - a >= GRID_HARD_PAUSE:
                    self._cut((a + b) / 2, hard=True, reason=f"pause {b - a:.1f}s")

    def _cut(self, at, hard=False, reason=""):
        """A cut at `at`, made for `reason`; whether it is new."""
        import bisect

        index = bisect.bisect_left(self.cuts, at)
        if (index < len(self.cuts) and abs(self.cuts[index] - at) < 1e-6) \
                or (index > 0 and abs(self.cuts[index - 1] - at) < 1e-6):
            return False
        self.cuts.insert(index, at)
        self.reasons[at] = reason
        if hard:
            self.hard.add(at)
        return True

    def cut_between(self, before, after, heard, tail="", head="", why=""):
        """A cut between the words `before` and `after`, (text, start,
        end): at the longest pause of GRID_SOFT_PAUSE or more lying under
        either word, which is as close as Whisper's word times place a
        break: the first word after a pause is timed early, into the pause
        and sometimes right up to the word before, so the pause lies under
        it rather than between the two, and the last word before a pause
        can run on into it. Without one, between the words themselves when
        the sentence was `heard` to end there, and not at all when it was
        only suggested. `tail` and `head` are the text either side, kept
        as the cut's marks; `why` is what asked for the cut, kept as its
        reason. Whether one was made."""
        low, high = before[1], after[2]
        with self.lock:
            found = max(((b - a, (a + b) / 2) for a, b in self.pauses if a < high and b > low), default=None)
            if found is not None and found[0] >= GRID_SOFT_PAUSE:
                at = found[1]
                reason = f"{why}, pause {found[0]:.2f}s"
            elif heard:
                at = min(max((before[2] + after[1]) / 2, low + 1e-3), high - 1e-3)
                reason = f"{why}, no pause"
            else:
                return False
            if not self._cut(at, reason=reason):
                return False
            self.marks[at] = (_content(tail)[-GRID_MARK_CHARS:], _content(head)[:GRID_MARK_CHARS])
            return True

    def pieces(self, low, high):
        """The pieces between cuts whose speech lies partly in `low`..`high`
        of the video (a piece without speech, by its cuts): [(from, to)].
        A piece whose speech only touches the stretch, within the
        rounding of a line's times, is not in it."""
        with self.lock:
            cuts = list(self.cuts)
        result = []
        for a, b in zip(cuts, cuts[1:]):
            inside = self.bounds(a, b) or (a, b)
            if inside[1] > low + 0.01 and inside[0] < high - 0.01:
                result.append((a, b))
        return result

    def bounds(self, a, b):
        """Where the speech in the piece `a`..`b` starts and ends, or None
        when there is none."""
        inside = [(max(s, a), min(e, b)) for s, e in self.speech if e > a and s < b]
        return (inside[0][0], inside[-1][1]) if inside else None

    def clips(self, low, high):
        """The hard pieces lying partly in `low`..`high`, as the stretches
        of the video to decode, each on its own: the speech in each, let
        run GRID_CLIP_PAD into the pauses either side but not past its
        cuts. A hard piece with no speech in it gives no clip."""
        with self.lock:
            hard = sorted(c for c in self.cuts if c in self.hard)
        result = []
        for a, b in zip(hard, hard[1:]):
            if b <= low or a >= high:
                continue
            inside = self.bounds(a, b)
            if inside:
                result.append((max(inside[0] - GRID_CLIP_PAD, a), min(inside[1] + GRID_CLIP_PAD, b)))
        return result

    def with_neighbours(self, pieces):
        """`pieces` and the ones before and after that follow on within
        GRID_NEIGHBOUR_GAP of their speech, as (from, to) of the whole."""
        with self.lock:
            cuts = list(self.cuts)
        low, high = pieces[0][0], pieces[-1][1]
        first, last = cuts.index(low), cuts.index(high)
        here = self.bounds(low, high) or (low, high)
        if first > 0:
            before = self.bounds(cuts[first - 1], low)
            if before and here[0] - before[1] <= GRID_NEIGHBOUR_GAP:
                low = cuts[first - 1]
        if last < len(cuts) - 1:
            after = self.bounds(high, cuts[last + 1])
            if after and after[0] - here[1] <= GRID_NEIGHBOUR_GAP:
                high = cuts[last + 1]
        return low, high


def _content_offsets(texts):
    """Where each of `texts` begins and ends in their content (the
    characters that are not punctuation or spaces) joined."""
    offsets, at = [], 0
    for text in texts:
        size = len(_content(text))
        offsets.append((at, at + size))
        at += size
    return offsets


# How far from where one speaker's turn ends a cut at a change of speaker
# may go to find a break between two words, in seconds.
SPEAKER_SNAP = 0.4
# A piece cut off at a change of speaker may be this short: a reply such
# as はい or ああ is a line of its own.
SPEAKER_MIN_PIECE_CHARS = 2
# A turn shorter than this, in seconds, is not a change of speaker: on a
# drama DiariZen hands a voice a few hundredths to a few tenths of a second
# in the middle of another's sentence (a breath, a sound) far more often
# than anyone gets a word in that briefly. A reply such as ああ runs half a
# second.
SPEAKER_MIN_TURN = 0.4


def speaker_at(turns, t):
    """Who has the floor at `t` among `turns` [(start, end, who)] (see
    floor_turns), else None."""
    for start, end, speaker in floor_turns(turns):
        if start <= t <= end:
            return speaker
    return None


def floor_turns(turns):
    """`turns` [(start, end, who)] as who has the floor, one at a time: a
    voice heard over someone still speaking does not take it from them,
    and one that goes on after they stop takes it only from there."""
    floor = []
    for start, end, speaker in sorted(turns):
        if floor and start < floor[-1][1]:
            if end <= floor[-1][1]:
                continue  # heard over the speaker, and gone before they stop
            if speaker == floor[-1][2]:
                floor[-1] = (floor[-1][0], end, speaker)
                continue
            start = floor[-1][1]
        if floor and floor[-1][2] == speaker and start - floor[-1][1] < 1e-9:
            floor[-1] = (floor[-1][0], end, speaker)
        else:
            floor.append((start, end, speaker))
    return floor


def steady_floor(turns):
    """floor_turns with each turn shorter than SPEAKER_MIN_TURN given to
    the speaker before it (after it, at the start), so that a moment's
    other voice is no change."""
    floor = floor_turns(turns)
    steady = []
    for start, end, speaker in floor:
        if end - start < SPEAKER_MIN_TURN and (steady or len(floor) > 1):
            if steady:
                steady[-1] = (steady[-1][0], end, steady[-1][2])
            continue
        if steady and steady[-1][2] == speaker:
            steady[-1] = (steady[-1][0], end, speaker)
        elif not steady and floor and start > floor[0][0]:
            steady.append((floor[0][0], end, speaker))  # what came before it was a moment's
        else:
            steady.append((start, end, speaker))
    return steady


def hear_pieces(grid, audio, began, beam_size, prompt, within=None, told=False, turns=None, heard=None, timing=None,
                early=None, translated=None, given=None):
    """`audio`, the video from `began` on, heard by its hard pieces, and
    its words put into the pieces of `grid`: the lines [{"ja", "en",
    "start", "end"}] of the pieces with words in them, those partly in
    `within` (seconds of the video) when given. Where a sentence ends
    inside a piece in `within`, a cut is made (see CutGrid). A piece's
    times are its speech's. `told`, for a dev step, lists each line with
    what cut it (see `tell`). `turns`, [(start, end, who)] on the samples'
    clock, cut a piece where two words in a row are different speakers'.
    `heard`, a dict, has the three recognizers hear the clips as equals
    (hear_equally), keeping what they heard in it: each line is then the
    chosen recognizer's, "heard_by" naming it and "heard" holding the
    others' text over it, and a stretch fewer than two of them heard alike
    is no line; `timing`, a dict, is given how long they took (see
    hear_equally). With `heard`, a stretch fewer than two of them heard
    alike is k2's line all the same, marked "agreed": false.
    `early`, a function, is given the lines k2 alone makes, translated,
    as soon as k2 is done and while the others still hear: cut on a copy
    of `grid`, so its cuts do not stay. `translated`, a dict, keeps the
    translator's answers by what it was asked, so the lines k2 made early
    are not translated again when k2's are chosen. `given` stands in for
    hear_equally's clips (an early hearing's)."""
    translated = {} if translated is None else translated

    def remember(kind, asked, ask):
        if (kind, asked) not in translated:
            translated[(kind, asked)] = ask()
        return translated[(kind, asked)]

    import bisect

    low, high = within or (began, began + audio.size / SAMPLE_RATE)
    clips = grid.clips(began, began + audio.size / SAMPLE_RATE)
    words, breaks = [], []
    equal = None
    if given is not None:
        equal = given
        chosen_by = equal_words(equal, words, breaks, began)
    elif heard is not None:
        with grid.lock:
            speech = list(grid.speech)

        def k2_alone(clips_heard):
            early(hear_pieces(grid.copy(), audio, began, beam_size, prompt, within=within, turns=turns,
                              translated=translated, given=clips_heard))

        equal = hear_equally(audio, [(max(a - began, 0), b - began) for a, b in clips], began, heard, speech,
                             timing=timing, early=k2_alone if early is not None else None)
        chosen_by = equal_words(equal, words, breaks, began)
    else:
        run_whisper(
            audio, beam_size=beam_size, prompt=prompt, words=words, breaks=breaks,
            clips=[(max(a - began, 0), b - began) for a, b in clips],
        )
    words = [(text, began + start, began + end) for text, start, end in words]
    if not words:
        return []
    # The clip each word was heard in: that of its segment, which Whisper
    # decoded within one clip whatever times it gave the words, so the
    # clip its words lie most in; by its start when they lie in none.
    heard_in = [0] * len(words)
    for (index, start), (next_index, _) in zip(breaks, breaks[1:] + [(len(words), None)]):
        span = (words[index][1], max(words[next_index - 1][2], words[index][1] + 1e-3))
        clip = max(
            range(len(clips)),
            key=lambda k: (max(min(span[1], clips[k][1]) - max(span[0], clips[k][0]), 0), -abs(clips[k][0] - began - start)),
        )
        for j in range(index, next_index):
            heard_in[j] = clip
    breaks = {index for index, _ in breaks}

    def grouped():
        """The words of each piece, in order: [(from, to, [word indices])].
        A hard cut lies between clips, and the words of a clip are the
        words of the hard piece it covers. A soft cut falls in the gap
        between two words nearest it, unless a gap within GRID_SNAP of it
        reads more like a sentence break: Whisper's times put a word a few
        tenths of a second off, and the first word of a sentence would
        otherwise end the one before, cut in two."""
        with grid.lock:
            cuts = list(grid.cuts)
            hard = set(grid.hard)
            marks = dict(grid.marks)
        result = []
        for clip, (clip_from, clip_to) in enumerate(clips):
            members = [j for j in range(len(words)) if heard_in[j] == clip]
            if not members:
                continue
            first = bisect.bisect_right(cuts, clip_from) - 1
            last = bisect.bisect_left(cuts, clip_to)
            soft = [c for c in cuts[first + 1:last] if c not in hard]
            gaps = [(words[members[k]][2] + words[members[k + 1]][1]) / 2 for k in range(len(members) - 1)]
            texts = [_content(words[j][0]) for j in members]
            boundaries = []  # the first member of each soft piece after the first
            for cut in soft:
                tail, head = marks.get(cut, ("", ""))

                def marked(k):
                    return bool(tail and "".join(texts[:k + 1]).endswith(tail)) \
                        or bool(head and "".join(texts[k + 1:]).startswith(head))

                def score(k):
                    return (1.0 if marked(k) else 0.0) + break_score(members[k]) - abs(gaps[k] - cut)

                candidates = [
                    k for k in range(len(gaps))
                    if abs(gaps[k] - cut) <= GRID_SNAP or (abs(gaps[k] - cut) <= GRID_MARK_REACH and marked(k))
                ]
                if candidates:
                    chosen = max(candidates, key=score) + 1
                else:
                    chosen = bisect.bisect_right([(words[j][1] + words[j][2]) / 2 for j in members], cut)
                boundaries.append(max(chosen, boundaries[-1] if boundaries else 0))
            edges = [cuts[first]] + soft + [cuts[last]]
            for piece, (a, b) in enumerate(zip(edges, edges[1:])):
                inside = members[(boundaries[piece - 1] if piece else 0):(boundaries[piece] if piece < len(soft) else None)]
                if inside:
                    result.append((a, b, inside))
        return result

    def break_score(k):
        """How much the gap after word k reads like a sentence break, in
        seconds of distance from a cut it is worth."""
        before, after = words[k][0].rstrip(" \u3000"), words[k + 1][0]
        if _SENTENCE_END.search(before[-1:]):
            return 0.5
        score = 0.0
        if after.startswith((" ", "\u3000")) or words[k][0].endswith((" ", "\u3000")):
            score += 0.3  # Whisper writes a space where the speaker broke off
        return score

    def cut_after(i, heard, why, min_chars=SPLIT_MIN_PIECE_CHARS, quiet=None):
        """A cut after word i, asked for by `why`, when the pieces either
        side can stand alone (`min_chars` each) and the cut falls in
        `within`. `quiet`, (from, to), is looked in for a pause too, as
        if under the two words: the quiet between two speakers' turns."""
        if not (low <= words[i][2] and words[i + 1][1] <= high) or heard_in[i] != heard_in[i + 1]:
            return False
        for _, _, members in grouped():
            if i in members:
                k = members.index(i)
                before = "".join(words[j][0] for j in members[:k + 1])
                after = "".join(words[j][0] for j in members[k + 1:])
                if len(_content(before)) < min_chars or len(_content(after)) < min_chars:
                    return False
                if before.count("「") + before.count("『") > before.count("」") + before.count("』"):
                    return False  # a sentence being quoted ends inside the one quoting it
                first, second = words[i], words[i + 1]
                if quiet:
                    first = (first[0], min(first[1], quiet[0]), first[2])
                    second = (second[0], second[1], max(second[2], quiet[1]))
                return grid.cut_between(first, second, heard, tail=before, head=after, why=why)
        return False

    # Where Whisper ended a sentence: heard to, in its punctuation; or
    # suggested, by a segment of its. No guess of our own from the words
    # themselves: a word that can end a sentence ends a clause as often,
    # and a guess that is wrong once is a cut for good.
    for i in range(len(words) - 1):
        so_far = "".join(words[j][0] for j in range(i + 1)).rstrip(" \u3000")
        if _SENTENCE_END.search(so_far[-1:]):
            cut_after(i, heard=True, why="Whisper's sentence end")
        elif i + 1 in breaks:
            cut_after(i, heard=False, why="Whisper's segment")
    # Where the speaker changes: one turn ends and the next speaker's
    # begins (a voice heard over someone still speaking is not a change).
    # The cut goes at the first break between words that lies in the quiet
    # between the two turns, else the break nearest it, within
    # SPEAKER_SNAP: the recognizer times a speaker's first word a little
    # early, so the first break in the quiet is the speakers' own (晴れる
    # かな｜ええ, not かなえ｜え); and a cut only between two words heard on
    # either side of it as the two speakers'.
    def heard_apart(k, end, start):
        """How unlike the others' versions a cut after word k reads: the
        edit distance of the chosen recognizer's reading either side of
        it to each other's either side of the middle of the quiet `end`..
        `start`, within the clip; None without others to go by."""
        if equal is None or not equal[heard_in[k]] or equal[heard_in[k]].get("alone"):
            return None
        clip, name = equal[heard_in[k]], chosen_by[heard_in[k]]
        if name is None or len(clip["versions"]) < 2:
            return None
        # The chosen one's own characters by their place, the words being
        # them in order: k2 can time two in a row the same.
        at, middle = k - heard_in.index(heard_in[k]), (end + start) / 2
        mine = (_read_where(clip, name, lambda i: i <= at), _read_where(clip, name, lambda i: i > at))
        return sum(_edit_distance(mine[0], _reading(clip, other, high=middle)) + _edit_distance(mine[1], _reading(clip, other, middle))
                   for other in clip["versions"] if other != name)

    if turns:
        floor = steady_floor(turns)
        for (_, end, before), (start, _, after) in zip(floor, floor[1:]):
            if before == after:
                continue
            near = [k for k in range(len(words) - 1) if end - SPEAKER_SNAP <= words[k + 1][1] <= start + SPEAKER_SNAP]
            # Each side heard as its speaker's, by the words' times; or, with
            # the others' versions to judge by, any: k2 can time the first
            # speaker's last word into the second's turn.
            breaks = near if near and all(heard_apart(k, end, start) is not None for k in near) else [
                k for k in near
                if speaker_at(floor, (words[k][1] + words[k][2]) / 2) in (before, None)
                and speaker_at(floor, (words[k + 1][1] + words[k + 1][2]) / 2) in (after, None)
            ]
            if breaks:
                # In the quiet between the two turns if one is, the first
                # such; else the nearest to it. With the other recognizers'
                # versions to hand, first the break whose text either side
                # reads most like theirs either side of the quiet: k2 can
                # stretch a speaker's last word across it (恋な｜んて, its ん
                # half a second long), where the aligner's times for the
                # others put it where it was said.
                k = min(breaks, key=lambda k: (heard_apart(k, end, start) or 0, max(end - words[k + 1][1], words[k + 1][1] - start, 0), words[k + 1][1]))
                cut_after(k, heard=True, why="a change of speaker", min_chars=SPEAKER_MIN_PIECE_CHARS, quiet=(end, start))

    pieces = grouped()
    texts = ["".join(words[j][0] for j in members).strip() for _, _, members in pieces]
    translating = time.time()
    with doing(f"Translating {recognizer_name()} captions"):
        pairs = None
        if TRANSLATE_BACKEND == "ollama" and not _ollama_ok:
            raise TranslatorDown(f"the translator (ollama {OLLAMA_MODEL}) is out of reach")
        if TRANSLATE_BACKEND != "nllb" and _ollama_ok and any(not _is_untranslatable(t) for t in texts):
            pairs = remember("sentences", tuple(texts), lambda: translate_ollama(texts))
        if pairs:
            # Where the LLM ended a sentence inside a piece: a cut there.
            chars = [j for j, (text, _, _) in enumerate(words) for ch in text if ch not in _BOUNDARY_NOISE]
            ends = [end for _, end in _content_offsets([ja for ja, _ in pairs])][:-1]
            for end in ends:
                if 0 < end < len(chars) and chars[end] == chars[end - 1] + 1:
                    cut_after(chars[end - 1], heard=True, why="the LLM's sentence end")
            pieces = grouped()
            texts = ["".join(words[j][0] for j in members).strip() for _, _, members in pieces]
            # Each piece's English: that of the LLM's sentences lying within it,
            # or its own translation where a sentence straddles two pieces.
            spans = _content_offsets(texts)
            sentences = _content_offsets([ja for ja, _ in pairs])
            english = []
            for a, b in spans:
                inside = [en for (c, d), (_, en) in zip(sentences, pairs) if a <= c and d <= b]
                straddling = any(c < a < d or c < b < d for c, d in sentences)
                english.append(None if straddling or not inside else " ".join(inside))
        else:
            english = [None] * len(texts)
        for k, (text, en) in enumerate(zip(texts, english)):
            if text and en is None:
                try:
                    english[k] = remember("piece", text, lambda: translate_text(text))
                except TranslatorDown:
                    raise
                except Exception as exc:
                    print(f"piece not translated: {exc}", flush=True)
                    english[k] = ""
        if pairs:
            # Checked again piece by piece: an answer shifted by a line gives a
            # piece the next one's meaning, which its neighbour, translated
            # alone where a sentence of the answer straddled two pieces, then
            # all but repeats.
            try:
                asked = tuple(zip(texts, english))
                english = [en for _, en in remember("checked", asked, lambda: _translate_what_is_left(list(asked)))]
            except TranslatorDown:
                raise
            except Exception as exc:
                print(f"pieces not checked: {exc}", flush=True)
    if timing is not None:
        timing["translator"] = time.time() - translating
    lines = []
    for (a, b, members), text, en in zip(pieces, texts, english):
        if not text:
            continue
        start, end = grid.bounds(a, b) or (words[members[0]][1], words[members[-1]][2])
        line = {"ja": text, "en": en, "start": round(start, 2), "end": round(end, 2)}
        if equal is not None:
            clip = equal[heard_in[members[0]]]
            if not clip.get("alone"):
                agree, _ = _agreeing(clip, a, b)
                if len(agree) < 2:
                    line["agreed"] = False
            name = chosen_by[heard_in[members[0]]]
            line["heard_by"] = name
            others = {other: "".join(c + ("。" if end else "") for c, x, y, end in chars if a <= (x + y) / 2 < b)
                      for other, chars in clip["versions"].items() if other != name}
            line["heard"] = {other: text for other, text in others.items() if text}
            if clip.get("missed"):
                line["missed"] = list(clip["missed"])
        if within is None or (a >= low - 1e-6 and b <= high + 1e-6):
            lines.append(line)
            if told:
                tell(f"{'heard again ' if within else ''}{clock(start)}–{clock(end)}  {text}\n"
                     f"   starts: {grid.reasons.get(a) or '?'} · ends: {grid.reasons.get(b) or '?'}")
    return [line for line in lines if not _STOCK_LINE.search(line["ja"])]


# What the app's status line calls the recognizers, by ASR_BACKEND.
RECOGNIZER_NAMES = {"reazon": "k2", "hybrid": "k2 + Whisper", "whisper": "Whisper"}
# And each dev step's speech finder.
STEP_FINDERS = {"speech": "Silero", "speech-firered": "FireRedVAD", "speech-mean": "FireRedVAD + pyannote"}
_activity = threading.local()


def recognizer_name():
    """The recognizer the captions are heard by, as the status line names it."""
    return RECOGNIZER_NAMES.get(ASR_BACKEND, ASR_BACKEND)


class Activity:
    """What a job is busy with right now, for the app's status line: one
    label per thread at work, the latest it was given, in the order the
    threads began. A thread waiting for audio or for another thread is at
    work on nothing. Labels only, never text heard."""

    def __init__(self):
        self._lock = threading.Lock()
        # Thread ident -> (when it began, [labels, innermost last]).
        self._now = {}

    @contextlib.contextmanager
    def doing(self, label):
        key = threading.get_ident()
        with self._lock:
            began, labels = self._now.setdefault(key, (time.monotonic(), []))
            labels.append(label)
        outer = getattr(_activity, "current", None)
        _activity.current = self
        try:
            yield
        finally:
            _activity.current = outer
            with self._lock:
                labels.pop()
                if not labels:
                    del self._now[key]

    def labels(self):
        with self._lock:
            now = sorted(self._now.values(), key=lambda entry: entry[0])
            return [labels[-1] for _, labels in now]


def doing(label):
    """Within a job's `doing`, the thread's work now named `label` until
    the block ends; outside one, nothing."""
    current = getattr(_activity, "current", None)
    return current.doing(label) if current else contextlib.nullcontext()


class PacketClock:
    """Where the audio a fetch decoded sits in the video.

    The audio of an HLS stream often has short gaps in its timestamps where
    one segment meets the next (on one site 154 of them, 10.5 s in a
    24-minute episode). Decoded to raw samples the gaps close up, so the
    samples' own clock (the offset plus samples heard) falls behind the
    video's, and every caption timed by it came that much early. The
    samples are left as they are (filled with silence or stretched to take
    the gaps up, Whisper heard them worse: 25-27% of characters wrong
    against 15-17%); ffmpeg lists each audio packet's timestamp beside them
    (framecrc, to `path`), and times cross between the two clocks by it.
    The file holds numbers only and is removed once read to its end."""

    def __init__(self, path, offset):
        self.path = path
        self.offset = offset
        self.tb = None
        self.video = []    # where each packet begins in the video
        self.at = []       # and on the samples' clock
        self.length = []   # its duration, seconds
        self.pos = 0
        self.lock = threading.Lock()

    def _read(self):
        try:
            with open(self.path, encoding="ascii", errors="replace") as f:
                f.seek(self.pos)
                for line in f:
                    if not line.endswith("\n"):
                        break
                    self.pos += len(line)
                    if line.startswith("#tb 0:"):
                        num, den = line.split(":", 1)[1].strip().split("/")
                        self.tb = int(num) / int(den)
                    elif not line.startswith("#") and self.tb:
                        fields = line.split(",")
                        pts, length = int(fields[2]) * self.tb, int(fields[3]) * self.tb
                        if not self.video:
                            self.first = pts
                        self.video.append(self.offset + pts - self.first)
                        self.at.append(self.at[-1] + self.length[-1] if self.at else self.offset)
                        self.length.append(length)
        except OSError:
            pass

    def state(self):
        """The packets' times, to keep with the audio (numbers only)."""
        with self.lock:
            return {"offset": self.offset, "video": self.video, "at": self.at, "length": self.length}

    @classmethod
    def restored(cls, state):
        """A clock from `state`, for audio kept from an earlier fetch."""
        clock = cls("", state["offset"])
        clock.video, clock.at, clock.length = state["video"], state["at"], state["length"]
        return clock

    def finish(self):
        """The fetch is over: what is left of the list read, the file gone."""
        with self.lock:
            self._read()
            try:
                os.remove(self.path)
            except OSError:
                pass

    def _lookup(self, times, t):
        """The packet that `t` lies in, on the clock of `times`."""
        import bisect

        if self.path and os.path.exists(self.path):
            self._read()
        return max(bisect.bisect_right(times, t) - 1, 0) if times else None

    def to_video(self, t):
        """`t` on the samples' clock, in seconds of the video."""
        with self.lock:
            k = self._lookup(self.at, t)
            return t if k is None else self.video[k] + (t - self.at[k])

    def to_samples(self, v):
        """`v`, seconds of the video, on the samples' clock; a moment in a
        gap goes to the end of the packet before it."""
        with self.lock:
            k = self._lookup(self.video, v)
            if k is None:
                return v
            into = v - self.video[k]
            if k + 1 < len(self.video):
                into = min(into, self.length[k])
            return self.at[k] + into


class PrefetchJob:
    def __init__(self, url, page, headers, duration, start=0.0, step=None, title=None, keep=True):
        if step is not None and step not in DEV_STEPS:
            raise ValueError(f"no such step: {step}")
        self.id = uuid.uuid4().hex[:12]
        # One of DEV_STEPS to run on its own over all the audio, or None
        # for the whole pipeline in batches, as the captions are made.
        self.step = step
        self.url = url
        self.page = page
        self.headers = {**PREFETCH_HEADERS, **(headers or {})}
        self.duration = duration
        # Where in the video the audio begins: the viewer's place when the
        # job was asked for, not always the top.
        self.offset = max(float(start or 0), 0.0)
        self.audio = np.zeros(0, dtype=np.float32)
        self.audio_lock = threading.Lock()
        self.fetch_done = False
        # The captions, in the order of the video; their changes under
        # `lines_lock`, as they are made in one place and cut in another.
        self.lines = []
        self.lines_lock = threading.Lock()
        # What the client is sent, in order: each line as it is made, and
        # again any line made anew, which takes the place of those it
        # overlaps (a caption cut where the speaker changes).
        self.feed = []
        self.grid = CutGrid()
        # Where the speech is found, for the batches and a step's findings.
        self.speech_model = step_speech_model(step)
        # A step job captions the video too, as production would with its
        # speech finder, the lines kept in memory only: whether that has
        # reached the end, or failed (the step goes on without captions).
        self.captioned = False
        self.caption_error = None
        # The grid, the audio and `ready` are on the samples' clock; the
        # lines, a step's findings, and the times asked for, are the
        # video's (see PacketClock). A dev step's audio taken from the cache
        # brings its clock with it.
        self.clock = PacketClock(
            os.path.join(tempfile.gettempdir(), f"livetrans-clock-{os.getpid()}-{uuid.uuid4().hex}.crc"), self.offset)
        # The stretches the captions are made over, in the order of the
        # video, from the job's start and from each place the video was
        # played ahead of them (see Stretch, jump); the one played into
        # last, which is worked on first; and where the next is to begin,
        # once the batch being heard is done.
        self.stretches = [Stretch(self.offset)]
        self.stretch_lock = threading.Lock()
        self.focus = self.stretches[0]
        self.jump_to = None
        # Where the video is played ahead of the audio fetched, in seconds
        # of it, for the captions to go on from once it is fetched; and the
        # last reason a jump was not made, so it is logged once.
        self.play_at = None
        self.jump_refused = None
        # For the timing lines in the log after a jump: when it was asked
        # for, where its stretch begins, and whether its first captions
        # were made and sent to the app yet.
        self.jumped_at = None
        self.jumped_from = None
        self.jump_made = self.jump_sent = False
        # Whether a batch is being heard; the stretches looked at ahead of
        # it by k2 alone, whose lines the batches there settle; and those
        # the batches have settled, in seconds of the video (under
        # `lines_lock`; see _look_ahead).
        self.hearing = False
        self.looks = []
        self.settled = []
        # How long the speech was looked for, for the last batch.
        self.finding = 0.0
        # The speech step's findings: where the speech is, in seconds of
        # the video, and up to where in it Silero (or FireRedVAD) has looked.
        self.speech = []
        self.analysed = self.offset
        # The FireRedVAD step's sound events, by kind ("singing", "music"):
        # where they are, in seconds of the video.
        self.events = {}
        # A step job's words, as nemo-v2 alone hears them, in seconds of
        # the video, and up to where it has listened: in memory only, as
        # every text the server hears.
        self.words = []
        self.worded = self.offset
        # Whether the words' times are the aligner's: always, once any
        # are heard (kept for the client, which also shows other times).
        self.aligned = False
        # Who speaks when, as DiariZen tells the voices apart: (start, end,
        # "S1"), in seconds of the video; None until it has run. `turns`,
        # the same on the samples' clock, for cutting the captions where the
        # speaker changes; [] when DiariZen could not run, None until it has.
        self.speakers = None
        self.turns = None
        # Each run of DiariZen's turns by itself, on the samples' clock: its
        # names are its own, S1 in one run maybe not S1 in the next. The
        # stretch being told now, in seconds of the video; and whether all
        # of them came from the dev cache.
        self.turn_runs = []
        self.telling = None
        # The section whose captions are being cut at the speaker changes
        # now, in seconds of the video.
        self.cutting = None
        self.speakers_kept = False
        # Whether the captions have reached the end of every stretch,
        # before they are cut where the speaker changes; and whether they
        # came whole from the dev cache (or none are made), cut already.
        self.heard_all = False
        self.captions_kept = False
        # The sections cut where the speaker changes, (start, end) in
        # seconds of the video, for the other recognizers; and whether the
        # last is among them.
        self.sections = []
        self.sections_done = False
        # Each caption heard again by the other recognizers, once all are
        # made: by the caption's (start, end), {name: text}. Kept in the dev
        # cache (DEV_OTHER_HEARERS).
        self.others = {}
        # What the cache held of the others, over captions cut as they
        # are now or not; and whether they have all been heard and
        # translated, or passed over.
        self.others_kept = {}
        self.others_done = False
        # Whether the captions are heard by the three recognizers as equals
        # (equal_hearing_ready), and what they heard, by clip: in memory
        # only, so a caption cut where the speaker changes is split by the
        # times they heard, not heard again.
        self.equal = equal_hearing_ready()
        self.heard = {}
        # Dev mode's keeping of the video, for a step job from the start
        # that is to keep it (not Incognito's, which keeps nothing anywhere);
        # `cached`, whether the audio came from it rather than a fetch.
        self.cache = DevCache(page, url, title) if step and keep and self.offset == 0 else None
        self.cached = False
        self.state = "running"
        self.error = None
        self.stop_event = threading.Event()
        self.paused = threading.Event()
        self.process = None
        self.started = time.time()
        # When the app last asked about it, or paused it or let it go on: of
        # the videos the app holds, the one shown is asked about every second.
        self.used = self.started
        # What it is busy with right now, for the app's status line.
        self.activity = Activity()
        threading.Thread(target=self._fetch, daemon=True).start()
        if not step or DEV_CAPTIONS:
            threading.Thread(target=self._transcribe, daemon=True).start()
            if self.equal:
                threading.Thread(target=self._look_ahead, daemon=True).start()
        else:
            self.captioned = self.heard_all = self.captions_kept = self.stretches[0].heard_all = True
        if step:
            threading.Thread(target=self._analyse, daemon=True).start()
            threading.Thread(target=self._hear_words, daemon=True).start()
        if step or PRODUCTION_FINISH:
            threading.Thread(target=self._tell_speakers, daemon=True).start()
            threading.Thread(target=self._cut_sections, daemon=True).start()
            if DEV_OTHER_HEARING:
                threading.Thread(target=self._hear_others, daemon=True).start()

    @property
    def _captioning(self):
        return f"{recognizer_name()} captioning"

    @property
    def fetched(self):
        """Seconds of audio held, from `offset` on."""
        return self.audio.size / SAMPLE_RATE

    def stop(self):
        self.stop_event.set()
        if self.process and self.process.poll() is None:
            self.process.kill()
        if self.clock:
            self.clock.finish()

    def _video(self, t):
        return self.clock.to_video(t) if self.clock else t

    def _samples(self, v):
        return self.clock.to_samples(v) if self.clock else v

    def _on_video_clock(self, lines):
        for line in lines:
            line["start"], line["end"] = round(self._video(line["start"]), 2), round(self._video(line["end"]), 2)
        return lines

    def retire(self):
        """Stopped for another stretch of the same video. The audio past
        what it looked at is let go."""
        self.stop()
        with self.audio_lock:
            kept = max(max(s.ready for s in self.stretches), self._samples(self.analysed)) - self.offset
            self.audio = self.audio[:int(max(kept, 0) * SAMPLE_RATE)].copy()
        if self.state == "running":
            self.state = "stopped"

    def fail(self, message):
        print(f"prefetch {self.id}: {message}", flush=True)
        self.error = message
        self.state = "failed"
        self.stop()

    def _from_cache(self, kept):
        audio, duration, clock = kept
        self.clock = PacketClock.restored(clock) if clock else None
        # (Before the audio, which _tell_speakers waits for.)
        self.cached = True
        with self.audio_lock:
            self.audio = audio
        self.fetch_done = True
        if self.duration is None or self.duration <= 0:
            self.duration = duration or self.fetched
        print(f"prefetch {self.id}: {self.fetched:.0f}s of audio from the cache", flush=True)

    def _fail_fetch(self, message):
        """The fetch failed: a dev step goes on over the audio kept from an
        older server, timed on its samples' clock, rather than over
        nothing (a page's stream link is short-lived; one read from a tab
        left open for hours is gone)."""
        if self.cache and (kept := self.cache.load_audio(unclocked=True)):
            print(f"prefetch {self.id}: {message}; the audio kept before taken instead", flush=True)
            tell(f"{self.step}: the video could not be fetched again ({message[:80]}); the audio kept before is "
                 "used, timed less exactly. Reload the page for a fresh fetch")
            self._from_cache(kept)
            return
        self.fail(message)

    def _fetch(self):
        if self.cache and (kept := self.cache.load_audio()):
            self._from_cache(kept)
            return
        with self.activity.doing("Audio download"):
            self._download()

    def _download(self):
        try:
            media, error = resolve_media_url(self.url, self.page)
        except Exception as exc:
            media, error = None, f"{type(exc).__name__}: {exc}"
        if not media:
            self._fail_fetch(error or "no media")
            return
        header_lines = "".join(f"{k}: {v}\r\n" for k, v in self.headers.items())
        command = [
            _tool("ffmpeg"), "-nostdin", "-loglevel", "error",
            *HTTP_RETRIES,
            "-headers", header_lines,
            # Without -copyts a seek into an HLS stream can land at the start
            # of the segment the moment is in, up to a segment early, and the
            # audio is then taken for later than it is. Without -seek2any it
            # can land late instead: the HLS demuxer drops everything up to
            # the next video keyframe after the moment, seconds away in a
            # segment with few of them, and the audio that starts there is
            # taken for the moment, so every caption comes early by that
            # much. With both, the seek is exact to a frame at every point
            # tried; the audio needs no keyframe to be decoded from.
            *(["-ss", f"{self.offset:.3f}", "-copyts", "-seek2any", "1"] if self.offset > 0 else []), "-i", media,
            "-vn", "-ac", "1", "-ar", str(SAMPLE_RATE), "-f", "s16le", "-",
            # Beside the samples, the decoded frames' own timestamps (see
            # PacketClock): the same decode as the samples, cut at the same
            # place by a seek, where packets copied as they are begin up to
            # a few tenths of a second before it.
            *(["-map", "0:a:0", "-f", "framecrc", self.clock.path] if self.clock else []),
        ]
        print(f"prefetch {self.id}: fetching", flush=True)
        try:
            self.process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        except OSError as exc:
            self._fail_fetch(f"ffmpeg: {exc}")
            return
        while not self.stop_event.is_set():
            chunk = self.process.stdout.read(SAMPLE_RATE * 2)  # one second
            if not chunk:
                break
            samples = decode_pcm(chunk)
            with self.audio_lock:
                self.audio = np.concatenate([self.audio, samples])
        self.process.wait()
        if self.clock:
            self.clock.finish()
        if self.process.returncode not in (0, None) and not self.stop_event.is_set() and self.fetched < 1:
            self._fail_fetch(f"ffmpeg: {self.process.stderr.read().decode(errors='replace').strip()[-200:]}")
            return
        if self.duration is None or self.duration <= 0:
            self.duration = self.offset + self.fetched
        print(f"prefetch {self.id}: fetched {self.fetched:.0f}s from {self.offset:.0f}s", flush=True)
        whole = self.process.returncode == 0 and DevCache.is_whole(self.offset + self.fetched, self.duration)
        if not whole and not self.stop_event.is_set():
            print(f"prefetch {self.id}: the fetch ended early, at {self.offset + self.fetched:.0f}s of {self.duration:.0f}s"
                  f" (ffmpeg {self.process.returncode}); not kept", flush=True)
        if self.cache and whole and not self.stop_event.is_set() and self.fetched >= 1:
            try:
                with self.audio_lock:
                    audio = self.audio.copy()
                self.cache.save_audio(audio, self.duration, self.clock.state() if self.clock else None)
            except OSError as exc:
                print(f"prefetch {self.id}: not cached: {exc}", flush=True)
        # Only now, so what the steps find over the whole of it is kept with
        # the audio it was found over.
        self.fetch_done = True

    def _transcribe(self):
        """The captions, a batch at a time as the audio comes: over the
        stretch the video was last played ahead into first, then those
        after it, then those before (see jump). A step job's own state is
        its step's, which may be done before the captions. They are cut
        where the speaker changes a section at a time behind them (see
        _cut_sections); or a step job takes the captions made before over
        the same audio, from the dev cache, and keeps those it makes
        there."""
        if self.step and self._captions_from_cache():
            return
        # How far the audio had come when each stretch was last looked at
        # for a batch.
        looked = {}
        while not self.stop_event.is_set() and self.state in (("running", "done") if self.step else ("running",)):
            self._take_jump()
            todo = [s for s in self._in_order() if not s.heard_all]
            if not todo:
                print(f"prefetch {self.id}: done, {len(self.lines)} lines", flush=True)
                self.heard_all = True
                if not self.step:
                    self.state = "done"
                return
            if self.paused.is_set():
                time.sleep(0.25)
                continue
            with self.audio_lock:
                have = self.fetched
                done = self.fetch_done
            batch = None
            for stretch in todo:
                batch = self._next_batch(stretch, have, done, looked)
                if batch:
                    break
            if batch is None:
                time.sleep(0.25)
                continue
            stretch, position, boundary, window, speech, reason = batch
            self.hearing = True
            try:
                with self.activity.doing(self._captioning):
                    self._transcribe_batch(
                        self.offset + position, self.offset + boundary, window,
                        [(self.offset + position + a, self.offset + position + min(b, boundary - position))
                         for a, b in speech if a < boundary - position],
                        reason,
                    )
            except TranslatorDown as exc:
                self.fail(str(exc))
                return
            except Exception as exc:
                if self.step:
                    self.caption_error = f"{type(exc).__name__}: {exc}"
                    print(f"prefetch {self.id}: captions: {self.caption_error}", flush=True)
                    tell(f"{self.step}: captions stopped, {self.caption_error}")
                    return
                self.fail(f"transcription: {type(exc).__name__}: {exc}")
                return
            finally:
                self.hearing = False
            if self.stop_event.is_set():
                return
            looked.pop(stretch, None)
            if any(a < boundary - position for a, _ in speech):
                stretch.enough = min(stretch.enough * 2, PREFETCH_SPEECH)
            stretch.edges.append(self.offset + boundary)
            stretch.ready = self.offset + boundary

    def _next_batch(self, stretch, have, done, looked):
        """The next batch of `stretch`'s captions, from where they are, when
        there is one to hear now, given `have` seconds of audio and whether
        that is all of it: (stretch, from, to, its audio, the speech in
        the audio looked at, why it ends there), the times from `offset`.
        None when it waits for more audio, or its captions are made to its
        end, as it is then marked."""
        position = stretch.ready - self.offset
        ahead = None
        if stretch.end is not None and stretch.end - self.offset <= have + 1e-6:
            # Up to the next stretch, whose captions were begun first.
            have, done, ahead = stretch.end - self.offset, True, "where the captions went on ahead"
        if done and have <= position + 0.05:
            stretch.heard_all = True
            return None
        window_end = min(have, position + PREFETCH_SCAN)
        capped = window_end < have
        if not done and not capped and window_end - looked.get(stretch, -1.0) < PREFETCH_SCAN_STEP:
            return None
        looked[stretch] = window_end
        with self.audio_lock:
            window = self.audio[int(position * SAMPLE_RATE):int(window_end * SAMPLE_RATE)].copy()
        found = time.time()
        with self.activity.doing(self._captioning):
            speech = speech_stretches(window, model=self.speech_model)
        self.finding = time.time() - found
        batch = choose_batch(speech, window.size / SAMPLE_RATE, more=not done, capped=capped,
                             enough=stretch.enough)
        if batch is None:
            return None
        length, reason = batch
        if ahead and reason == "end of the audio":
            reason = ahead
        return stretch, position, position + length, window[:int(length * SAMPLE_RATE)], speech, reason

    def _in_order(self):
        """The stretches in the order they are worked on: the one the video
        was last played ahead into, those after it, then those before."""
        with self.stretch_lock:
            stretches = list(self.stretches)
            at = stretches.index(self.focus)
        return stretches[at:] + stretches[:at]

    def _end_of(self, stretch):
        """Where `stretch` ends, on the samples' clock: where the next one
        begins, or the end of the audio so far."""
        return stretch.end if stretch.end is not None else self.offset + self.fetched

    def jump(self, at):
        """The video is played at `at`, in seconds of it, where there are
        no captions yet: whether they are to go on from a little before
        there, once the batch being heard is done (see JUMP_AHEAD). Where
        the audio is not fetched yet the place is kept, and they go on
        from there as soon as it is (see _take_jump); the fetch goes on
        as it was. The app says where the video is every few seconds, so
        only a change of answer is logged."""
        def refused(kind, why):
            if kind != self.jump_refused:
                print(f"prefetch {self.id}: timing: played from {float(at):.0f}s, captions stay: {why}", flush=True)
            self.jump_refused = kind
            return False

        if self.captions_kept or self.heard_all or self.stop_event.is_set() or self.caption_error \
                or self.state not in ("running", "done"):
            self.play_at = None
            return refused("over", "captions kept, done or stopped")
        point = self._samples(float(at))
        with self.stretch_lock:
            if point > self.offset + self.fetched - 1.0:
                if self.fetch_done:
                    self.play_at = None
                    return refused("past", "past the end of the audio")
                self.play_at = float(at)
                return refused("unfetched", f"audio fetched only to {self._video(self.offset + self.fetched):.0f}s; "
                               "they go on from there once it is")
            self.play_at = None
            stretch = next((s for s in self.stretches
                            if s.start <= point < (s.end if s.end is not None else float("inf"))), None)
            if stretch is None or stretch.heard_all or point <= stretch.ready:
                return refused("made", "captions made there already")
            if point - stretch.ready < JUMP_AHEAD:
                if stretch is self.focus and self.jump_to is None:
                    return refused("near", f"captions at {self._video(stretch.ready):.0f}s, within {JUMP_AHEAD:.0f}s")
                # Back in a stretch left for another: its captions go on
                # where they were, before the others'.
                self.jump_to = stretch.ready
                self.jump_refused = None
                return True
            start = max(point - JUMP_LEAD, stretch.ready)
            # Asked again while the batch before it is heard: the same jump.
            news = self.jump_to is None or abs(start - self.jump_to) >= JUMP_AHEAD
            self.jump_to = start
            self.jumped_at, self.jumped_from = time.time(), self.jump_to
            self.jump_made = self.jump_sent = False
            self.jump_refused = None
        if news:
            print(f"prefetch {self.id}: timing: played from {float(at):.0f}s, ahead of the captions at "
                  f"{self._video(stretch.ready):.0f}s; GPU {_gpu_gate.held()}", flush=True)
        return news

    def _awaited_jump(self):
        """Where the captions go on from now that the audio has come to
        where the video was played before it had (see jump), or None:
        not there yet, or the captions are. With stretch_lock held."""
        if self.play_at is None:
            return None
        point = self._samples(self.play_at)
        if point > self.offset + self.fetched - 1.0:
            if self.fetch_done:
                self.play_at = None
            return None
        at, self.play_at = self.play_at, None
        stretch = next((s for s in self.stretches
                        if s.start <= point < (s.end if s.end is not None else float("inf"))), None)
        if stretch is None or stretch.heard_all or point <= stretch.ready:
            return None
        if point - stretch.ready < JUMP_AHEAD:
            return stretch.ready
        start = max(point - JUMP_LEAD, stretch.ready)
        self.jumped_at, self.jumped_from = time.time(), start
        self.jump_made = self.jump_sent = False
        print(f"prefetch {self.id}: timing: the audio has come to {at:.0f}s, where the video was played, "
              f"ahead of the captions at {self._video(stretch.ready):.0f}s", flush=True)
        return start

    def _take_jump(self):
        """The stretch asked for by jump begun, between two batches: the one
        it falls in ends there. So is one asked for before its audio was
        fetched, once it is. When the captions have nearly reached it
        meanwhile, they go on as they are, that stretch first."""
        with self.stretch_lock:
            start, self.jump_to = self.jump_to, None
            if start is None:
                start = self._awaited_jump()
            if start is None:
                return
            stretch = next((s for s in self.stretches
                            if s.start <= start < (s.end if s.end is not None else float("inf"))), None)
            if stretch is None or stretch.heard_all:
                return
            if start < stretch.ready + 1.0:
                self.focus = stretch
                stretch.enough = JUMP_SPEECH
                return
            ahead = Stretch(start, stretch.end)
            ahead.enough = JUMP_SPEECH
            stretch.end = start
            self.stretches.insert(self.stretches.index(stretch) + 1, ahead)
            self.focus = ahead
        print(f"prefetch {self.id}: timing: captions go on from {self._video(start):.0f}s, "
              f"{len(self.stretches)} stretches, {self._since_jump()} (the batch before it heard)", flush=True)

    def _place_to_look(self):
        """Where the video was played ahead to and k2 has not looked yet,
        on the samples' clock, while the batch before it is still heard;
        None when there is no such place, or too little audio there."""
        with self.stretch_lock:
            start = self.jump_to
            if start is None and self.play_at is not None:
                start = max(self._samples(self.play_at) - JUMP_LEAD, self.offset)
        if start is None or not self.hearing or self.paused.is_set():
            return None
        if self.offset + self.fetched - start < LOOK_LEAST and not self.fetch_done:
            return None
        # A video played on moves the place along: looked at again only
        # once it is past what was.
        at = self._video(start)
        if any(a - 0.05 <= at and at + JUMP_LEAD < b for a, b in self.looks + self.settled):
            return None
        return start

    def _look_ahead(self):
        """The first captions where the video is played ahead of them, by
        k2 alone and translated, while the batch before the jump is still
        being heard, which can take half a minute: sent as drafts, as a
        batch's own early lines are, until the batches there settle them."""
        while not self.stop_event.is_set() and self.state in ("running", "done") and not self.heard_all:
            start = self._place_to_look()
            if start is None:
                time.sleep(0.1)
                continue
            try:
                self._look_at(start)
            except TranslatorDown:
                return  # the batch being heard tells of it
            except Exception as exc:
                # Not looked at again: the batch there comes all the same.
                print(f"prefetch {self.id}: no look ahead: {type(exc).__name__}: {exc}", flush=True)
                self.looks.append((self._video(start), self._video(start) + LOOK_SPAN))

    def _look_at(self, start):
        """k2's lines of the first JUMP_SPEECH of speech from `start` on."""
        t0 = time.time()
        with self.audio_lock:
            first = int((start - self.offset) * SAMPLE_RATE)
            window = self.audio[first:first + int(LOOK_SPAN * SAMPLE_RATE)].copy()
        length = window.size / SAMPLE_RATE
        with self.activity.doing("k2 captioning"):
            speech = speech_stretches(window, model=self.speech_model)
            lines = []
            if speech:
                # From the first speech on, however long the silence before.
                skipped = max(speech[0][0] - PREFETCH_CUT_LEAD, 0.0)
                length = skipped + choose_batch([(a - skipped, b - skipped) for a, b in speech], length - skipped,
                                                more=False, capped=True, enough=JUMP_SPEECH)[0]
                speech = [(start + a, start + min(b, length)) for a, b in speech if a < length]
                grid = CutGrid()
                grid.add_speech(speech, start, start + length)
                heard = []
                for a, b in grid.clips(start, start + length):
                    chars = _k2_chars(window, max(a - start, 0), b - start)
                    heard.append(_k2_alone(chars, start, speech) if chars else {})
                lines = self._on_video_clock(
                    hear_pieces(grid, window[:int(length * SAMPLE_RATE)], start, beam_size=5, prompt="", given=heard))
        low, high = self._video(start), self._video(start + length)
        with self.lines_lock:
            if self.stop_event.is_set():
                return
            self.looks.append((low, high))
            # Not over what the batches have made there meanwhile.
            lines = [{**line, "draft": True} for line in lines
                     if not any(a < line["end"] and line["start"] < b for a, b in self.settled)]
            self.feed.extend(lines)
        print(f"prefetch {self.id}: timing: k2 looked ahead at {low:.0f}-{high:.0f}s, {len(lines)} lines in "
              f"{time.time() - t0:.1f}s, {self._since_jump()}", flush=True)

    def _since_jump(self):
        """How long since the video was played ahead, for a log line."""
        return f"{time.time() - self.jumped_at:.1f}s after the jump" if self.jumped_at else "no jump"

    def _analyse(self):
        """The job's step run over the whole of its audio, from the start,
        and again as more arrives, so what it finds is seen whole rather
        than batch by batch: `speech`, Silero's stretches, as the
        transcription would have them; `speech-firered`, FireRedVAD's;
        `speech-mean`, those of FireRedVAD and segmentation-3.0 averaged."""
        looked = -1.0
        while not self.stop_event.is_set() and self.state == "running":
            with self.audio_lock:
                have = self.fetched
                done = self.fetch_done
            if self.paused.is_set():
                time.sleep(0.25)
                continue
            if done and self.cached and looked < 0 and (kept := self.cache.load_findings(self.step)):
                # Found over this very audio by this very step before.
                self.speech = [tuple(s) for s in kept.get("speech", [])]
                self.events = {k: [tuple(s) for s in v] for k, v in kept.get("events", {}).items()}
                self.analysed = float(kept.get("analysed", self.offset))
                self.state = "done"
                print(f"prefetch {self.id}: {self.step} step from the cache, {len(self.speech)} stretches", flush=True)
                tell(f"{self.step}: {len(self.speech)} stretches of speech in {clock(self.offset)}–"
                     f"{clock(self.analysed)}, from the cache")
                return
            if looked >= 0 and have <= looked + 0.05:
                if done:
                    self.state = "done"
                    print(f"prefetch {self.id}: {self.step} step done, {len(self.speech)} stretches", flush=True)
                    tell(f"{self.step}: {len(self.speech)} stretches of speech in {clock(self.offset)}–"
                         f"{clock(self.analysed)}, the whole of the audio")
                    if self.cache:
                        try:
                            self.cache.save_findings(self.step, self.findings())
                        except OSError as exc:
                            print(f"prefetch {self.id}: findings not cached: {exc}", flush=True)
                    return
                time.sleep(0.25)
                continue
            if not done and have - max(looked, 0) < DEV_SCAN_STEP:
                time.sleep(0.25)
                continue
            with self.audio_lock:
                audio = self.audio.copy()
            t0 = time.time()
            try:
                if not audio.size:
                    found = []
                else:
                    with self.activity.doing(f"Speech detection ({STEP_FINDERS.get(self.step, self.step)})"):
                        found = speech_stretches(audio, model=self.speech_model)
                        if self.step in FIRERED_STEPS:
                            events = sound_events(audio)
            except Exception as exc:
                self.fail(f"{self.step}: {type(exc).__name__}: {exc}")
                return
            self.speech = [(round(self._video(self.offset + a), 3), round(self._video(self.offset + b), 3)) for a, b in found]
            if self.step in FIRERED_STEPS and audio.size:
                self.events = {
                    kind: [(round(self._video(self.offset + a), 3), round(self._video(self.offset + b), 3)) for a, b in runs]
                    for kind, runs in events.items()
                }
            self.analysed = self._video(self.offset + audio.size / SAMPLE_RATE)
            looked = have
            # Looking again takes longer the more there is; let the fetch
            # get ahead rather than look all the time.
            time.sleep(min(3 * (time.time() - t0), 10))

    def _hear_words(self):
        """nemo-v2 over all the audio, WORDS_BATCH of it at a time as it
        arrives, for the words on the timeline; the GPU is let go between
        batches. Or the words heard before over the same audio, from the
        dev cache."""
        if self._words_from_cache():
            return
        step = WORDS_PIECE - WORDS_OVERLAP
        start = 0.0
        while not self.stop_event.is_set() and self.state in ("running", "done"):
            with self.audio_lock:
                have = self.fetched
                done = self.fetch_done
            if self.paused.is_set() or (not done and have < start + max(WORDS_BATCH, WORDS_PIECE)):
                time.sleep(0.5)
                continue
            if start >= have:
                return
            # The whole pieces from `start` on, those starting in the batch;
            # the last one to the end of the audio.
            pieces = []
            at = start
            while at < min(start + WORDS_BATCH, have) and (done or at + WORDS_PIECE <= have):
                pieces.append((at, min(WORDS_PIECE, have - at)))
                if at + WORDS_PIECE >= have:
                    break
                at += step
            low, high = pieces[0][0], pieces[-1][0] + pieces[-1][1]
            with self.audio_lock:
                audio = self.audio[int(low * SAMPLE_RATE):int(high * SAMPLE_RATE)].copy()
            try:
                with self.activity.doing("nemo words"):
                    heard = heard_words(audio, [(at - low, length) for at, length in pieces])
            except Exception as exc:
                print(f"prefetch {self.id}: words: {type(exc).__name__}: {exc}", flush=True)
                return
            self.aligned = True
            for (at, length), words in zip(pieces, heard):
                last = done and at + length >= have - 1e-6
                # A word is the piece's when it starts in its middle; the
                # first piece keeps its head and the last its tail.
                head = 0.0 if at == 0 else WORDS_OVERLAP / 2
                tail = length if last else WORDS_PIECE - WORDS_OVERLAP / 2
                for a, b, text in words:
                    if head <= a < tail:
                        self.words.append((round(self._video(self.offset + at + a), 3), round(self._video(self.offset + at + b), 3), text))
                self.worded = self._video(self.offset + at + tail)
                if last:
                    if self.cache and self.cache.audio_seconds():
                        try:
                            self.cache.save_findings("words", {
                                "words": [list(w) for w in self.words], "worded": self.worded, "aligned": self.aligned})
                        except OSError as exc:
                            print(f"prefetch {self.id}: words not cached: {exc}", flush=True)
                    return
            start = pieces[-1][0] + step

    def _words_from_cache(self):
        """Whether the words came from the dev cache: heard before over the
        same audio, which this job took from the cache."""
        if not self.cache or not self.cache.audio_seconds():
            return False
        while not self.stop_event.is_set() and not self.fetch_done:
            time.sleep(0.2)
        kept = self.cache.load_findings("words") if self.cached else None
        if not kept or "words" not in kept:
            return False
        self.words = [tuple(w) for w in kept["words"]]
        self.aligned = kept.get("aligned", False)
        self.worded = kept.get("worded", self.worded)
        print(f"prefetch {self.id}: {len(self.words)} words from the cache", flush=True)
        return True

    def _tell_speakers(self):
        """Who speaks when: DiariZen a section at a time (SECTION_SECONDS,
        ending at an edge of the captions' batches), each once the captions
        are past it, the last one of a stretch to its end once they are all
        made there; the stretches in the order the captions are made (see
        _in_order). Or all of it found before over this very audio. Never
        more at once: its memory grows with the audio given it (3.8 GB for
        ten minutes, 4.6 for twenty-four, which with the rest ran the GPU
        out of memory), and the captions come first."""
        while not self.stop_event.is_set() and not self.fetch_done and not self.audio.size:
            time.sleep(0.2)
        if self.cache and self.cached and (kept := self.cache.load_findings("speakers")):
            self.speakers = [tuple(s) for s in kept.get("speakers", [])]
            self.turns = [(self._samples(a), self._samples(b), who) for a, b, who in self.speakers]
            self.turn_runs = [self.turns]
            self.speakers_kept = True
            return
        while not self.stop_event.is_set() and self.state in ("running", "done"):
            # Read first: no stretch begins once the captions are all made.
            heard_all = self.heard_all
            work = None
            for stretch in self._in_order():
                end = self._speakers_to(stretch)
                if end is None:
                    continue
                if end > stretch.told + 0.05:
                    work = stretch, end
                    break
                stretch.told = max(stretch.told, end)
            if work:
                stretch, end = work
                if not self._wait_while_paused():
                    return
                self._speakers_over(stretch.told, end)
                stretch.told = max(stretch.told, end)
            elif heard_all and self.fetch_done and all(s.told >= self._end_of(s) - 0.05 for s in self.stretches):
                break
            else:
                time.sleep(0.5)
        else:
            return
        print(f"prefetch {self.id}: {len({s[2] for s in self.speakers or []})} speakers told apart in "
              f"{len(self.turn_runs)} runs", flush=True)
        if self.cache and self.speakers is not None:
            try:
                self.cache.save_findings("speakers", {"speakers": [list(s) for s in sorted(self.speakers)]})
            except OSError as exc:
                print(f"prefetch {self.id}: speakers not cached: {exc}", flush=True)

    def _speakers_to(self, stretch):
        """Up to where the speakers of `stretch` can be told now, on the
        samples' clock: the end of the next section the captions are past,
        or of the stretch once they are all made there; None while they
        are not."""
        # Read once, before where it ends: the fetch may end while a
        # section is being told, and the rest after it must still be.
        last = stretch.heard_all and (stretch.end is not None or self.fetch_done)
        whole = self._end_of(stretch)
        later = [e for e in list(stretch.edges) if e >= stretch.told + SECTION_SECONDS]
        if later and not (last and whole - later[0] < SECTION_TAIL):
            return later[0]
        return whole if last else None

    def _speakers_over(self, low, high):
        """DiariZen over `low`..`high` of the audio, on the samples' clock;
        its turns added to the job's, none when it fails; whether it told
        them."""
        with self.audio_lock:
            audio = self.audio[int((low - self.offset) * SAMPLE_RATE):int((high - self.offset) * SAMPLE_RATE)].copy()
        self.telling = (round(self._video(low), 2), round(self._video(high), 2))
        try:
            asked = time.time()
            with self.activity.doing("Speaker detection"), _gpu_gate.use(f"speakers {self._video(low):.0f}-{self._video(high):.0f}s"):
                got = time.time()
                found = run_devtool("diarize", {}, audio)["segments"]
            print(f"prefetch {self.id}: timing: speakers {self._video(low):.0f}-{self._video(high):.0f}s in "
                  f"{time.time() - got:.1f}s, {got - asked:.1f}s waiting for the GPU", flush=True)
        except (RuntimeError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as exc:
            print(f"prefetch {self.id}: speakers: {exc}", flush=True)
            self.turns = self.turns or []
            return False
        finally:
            self.telling = None
        turns = [(low + a, low + b, who) for a, b, who in found]
        self.turn_runs.append(turns)
        self.turns = (self.turns or []) + turns
        self.speakers = (self.speakers or []) + [
            (round(self._video(a), 3), round(self._video(b), 3), who) for a, b, who in turns]
        return True

    def _section_after(self, stretch):
        """Where the section of `stretch` from where its captions are cut
        ends, once the captions are past it, and whether it is its last;
        None while they are not."""
        low = stretch.cut
        heard_all = stretch.heard_all
        later = [e for e in list(stretch.edges) if e >= low + SECTION_SECONDS]
        if heard_all:
            end = max(self._end_of(stretch), low)
            if later and end - later[0] >= SECTION_TAIL:
                return later[0], False
            return end, True
        limit = self._video(stretch.end) if stretch.end is not None else self.duration
        if later and not (limit and limit - self._video(later[0]) < SECTION_TAIL):
            return later[0], False
        return None

    def _cut_sections(self):
        """The captions a section at a time, once they and the speakers are
        past it, the stretches in the order the captions are made (see
        _in_order): each caption a change of speaker falls inside heard
        again and cut there, then given to the other recognizers (see
        _hear_others). Once every stretch is cut to its end, the captions
        are done, and a step job keeps them."""
        while True:
            if self.stop_event.is_set() or self.state == "failed" or self.caption_error:
                return
            # Read first: no stretch begins once the captions are all made.
            heard_all = self.heard_all
            work = None
            for stretch in self._in_order():
                section = None if stretch.cut_all else self._section_after(stretch)
                if section and (self.speakers_kept or stretch.told >= section[0] - 0.05):
                    work = stretch, *section
                    break
            if work is None:
                if heard_all and all(s.cut_all for s in self.stretches):
                    break
                time.sleep(0.5)
                continue
            stretch, high, last = work
            a = self._video(stretch.cut)
            b = self._video(high) if not last else self._video(stretch.end) if stretch.end is not None else float("inf")
            if DEV_SPEAKER_CUTS and not self.captions_kept and self.turns:
                stretch.cut_part = stretch.cut
                self.cutting = (round(a, 2), round(self._video(min(high, self._end_of(stretch))), 2))

                def reached(at, stretch=stretch, high=high):
                    stretch.cut_part = max(stretch.cut_part, min(self._samples(at), high))

                try:
                    with self.activity.doing("Cutting captions at speaker changes"):
                        recut = self._cut_at_speakers(a, b, reached)
                finally:
                    self.cutting = None
                if self.stop_event.is_set():
                    return
                print(f"prefetch {self.id}: {recut} captions cut in {a:.0f}-{min(b, 1e9):.0f}s", flush=True)
            self.sections.append((a, b))
            stretch.cut = stretch.cut_part = high
            stretch.cut_all = last
        if self.step and self.turns:
            # Where the speaker cuts went, in seconds of the video (no
            # text), for measuring them.
            at = sorted(self._video(cut) for cut, why in list(self.grid.reasons.items())
                        if why.startswith("a change of speaker"))
            print(f"prefetch {self.id}: {len(at)} cuts at speaker changes: "
                  + " ".join(f"{t:.2f}" for t in at), flush=True)
        if self.step and not self.captions_kept:
            if self.cache and self.cache.audio_seconds():
                try:
                    self.cache.save_findings(f"captions-{self.step}", {"lines": self.lines})
                    self.cache.note_video()
                except OSError as exc:
                    print(f"prefetch {self.id}: captions not cached: {exc}", flush=True)
            tell(f"{self.step}: {len(self.lines)} captions, the whole of the audio")
        # The captions as they will stay, which the others' last section
        # waits for.
        self.captioned = True
        self.sections_done = True

    def _wait_while_paused(self):
        """Holds the thread while the job is paused (Stop, in either mode),
        the GPU let go and the audio still fetched; whether the job goes on
        rather than being stopped."""
        while self.paused.is_set() and not self.stop_event.is_set():
            time.sleep(0.5)
        return not self.stop_event.is_set()

    def _cut_at_speakers(self, low, high, reached=None):
        """Each caption starting in `low`..`high` of the video that a change
        of speaker falls inside heard again and cut there, the new pieces
        given to the client; `reached` told the end of each caption gone
        through, in seconds of the video. How many were cut."""
        # Each run of DiariZen by itself: its names are not the next one's.
        changes = []
        for turns in list(self.turn_runs):
            floor = steady_floor(turns)
            changes += [self._video(end) for (_, end, before), (_, _, after) in zip(floor, floor[1:]) if before != after]
        recut = 0
        for line in list(self.lines):
            if line.get("start") is None or not low <= line["start"] < high:
                continue
            if not self._wait_while_paused():
                break
            if not any(line["start"] + SPEAKER_SNAP < t < line["end"] - SPEAKER_SNAP for t in changes):
                if reached:
                    reached(line["end"])
                continue
            try:
                new = self.rehear(line["start"], line["end"])
            except TranslatorDown as exc:
                self.fail(str(exc))
                break
            except Exception as exc:
                print(f"prefetch {self.id}: not cut: {type(exc).__name__}: {exc}", flush=True)
                new = []
            if reached:
                reached(line["end"])
            with self.lines_lock:
                if len(new) > 1 and line in self.lines:
                    at = self.lines.index(line)
                    self.lines[at:at + 1] = new
                else:
                    continue
                # What was heard over it whole is no caption's now.
                self.others.pop((line["start"], line["end"]), None)
                self.feed.extend(new)
                recut += 1
        return recut

    def _captions_from_cache(self):
        """Whether the captions came from the dev cache: made before by the
        same code over the same audio, which this job took from the cache."""
        if not self.cache or not self.cache.audio_seconds():
            return False
        while not self.stop_event.is_set() and not self.fetch_done:
            time.sleep(0.2)
        kept = self.cache.load_findings(f"captions-{self.step}") if self.cached else None
        if not kept or not kept.get("lines"):
            return False
        self.lines = kept["lines"]
        self.cache.note_video()
        self.feed = list(self.lines)
        self.captions_kept = self.heard_all = self.stretches[0].heard_all = True
        print(f"prefetch {self.id}: {len(self.lines)} captions from the cache", flush=True)
        tell(f"{self.step}: {len(self.lines)} captions kept from before")
        return True

    def _hear_others(self):
        """The other recognizers' text for each caption, then its
        translation, a section at a time as each is cut (see
        _cut_sections). What they heard before over a caption cut the same
        way is given it from the cache as it comes."""
        kept = self.others_kept
        try:
            if self.cache:
                # Whether the audio came from the cache is known with its
                # first samples; a fetch at playback pace is not waited for.
                while not self.stop_event.is_set() and not self.fetch_done and not self.audio.size:
                    time.sleep(0.2)
                if self.cached and (found := self.cache.load_findings("others")):
                    # (Less what VibeVoice heard, when it was one of them.)
                    names = {key for name in version_names() for key in (name, f"{name}_en")} | {"missed"}
                    kept.update({(a, b): {n: t for n, t in texts.items() if n in names}
                                 for a, b, texts in found.get("others", [])})
            done = 0
            while not self.stop_event.is_set() and not self.caption_error:
                finished = self.sections_done
                for span in self._spans():
                    if span in kept and span not in self.others:
                        self.others[span] = dict(kept[span])
                if done < len(self.sections):
                    low, high = self.sections[done]
                    done += 1
                    spans = self._spans(low, high)
                    self._hear_other_texts(spans)
                    self._translate_others(spans)
                elif finished:
                    break
                else:
                    time.sleep(1)
        finally:
            self.others_done = True

    def _spans(self, low=float("-inf"), high=float("inf")):
        """The captions' (start, end) that start in `low`..`high` of the video."""
        return [(line["start"], line["end"]) for line in list(self.lines)
                if line.get("start") is not None and line.get("end") is not None and low <= line["start"] < high]

    def _hear_other_texts(self, spans):
        """The captions at `spans` heard again by DEV_OTHER_HEARERS, one
        after another; a recognizer that is not set up or fails is passed
        over. Heard as equals, they have heard every caption already."""
        if self.equal:
            return
        for name, tool in DEV_OTHER_HEARERS:
            if not self._wait_while_paused():
                return
            todo = [span for span in spans if name not in self.others.get(span, {})]
            if not todo:
                continue
            t0 = time.time()
            clips = [[max(self._samples(a - OTHER_LEAD) - self.offset, 0), max(self._samples(b + OTHER_TAIL) - self.offset, 0)] for a, b in todo]
            # Only the stretch they lie in, not all the audio.
            base = min(c[0] for c in clips)
            with self.audio_lock:
                audio = self.audio[int(base * SAMPLE_RATE):int(max(c[1] for c in clips) * SAMPLE_RATE)].copy()
            clips = [[a - base, b - base] for a, b in clips]

            def heard(answer, name=name, todo=todo):
                self.others.setdefault(todo[answer["i"]], {})[name] = answer["text"]

            try:
                with self.activity.doing(f"{name} captioning"):
                    run_devtool_lines(tool, {"clips": clips}, audio, heard)
                print(f"prefetch {self.id}: {len(todo)} captions heard by {name} in {time.time() - t0:.0f}s", flush=True)
            except (RuntimeError, OSError, ValueError, KeyError, IndexError) as exc:
                print(f"prefetch {self.id}: {name}: {exc}", flush=True)
            self._save_others()

    def _save_others(self):
        if not self.cache:
            return
        try:
            every = {**self.others_kept, **self.others}
            self.cache.save_findings("others", {"others": [[a, b, texts] for (a, b), texts in every.items()]})
        except OSError as exc:
            print(f"prefetch {self.id}: others not cached: {exc}", flush=True)

    def _translate_others(self, spans=None):
        """What the other recognizers heard translated, into "nemo_en" and
        the like beside the text, so the phone can show a caption's
        translation with whichever text is picked: over the captions at
        `spans`, or all of them. Each by itself, without the sentences
        around it; a text that is the caption's own but for its
        punctuation takes the caption's translation. One that takes too
        long is left for the next time the job is run."""
        if self.stop_event.is_set() or self.caption_error:
            return
        t0 = time.time()
        done, asked, added = {}, 0, 0
        spans = None if spans is None else set(spans)
        try:
            for line in list(self.lines):
                span = (line.get("start"), line.get("end"))
                if spans is not None and span not in spans:
                    continue
                texts = self.others.get(span, {})
                for name in version_names():
                    text = texts.get(name)
                    if not text or f"{name}_en" in texts:
                        continue
                    if not self._wait_while_paused():
                        return
                    content = _content(text)
                    if content == _content(line["ja"]):
                        done[content] = line.get("en") or ""
                    if content not in done:
                        try:
                            with self.activity.doing(f"Translating {name} captions"):
                                english = translate_text(text)
                        except Exception as exc:
                            if not _is_timeout(exc):
                                raise
                            continue
                        done[content] = "" if _left_in_japanese(english) else english
                        asked += 1
                    texts[f"{name}_en"] = done[content]
                    added += 1
        except TranslatorDown as exc:
            self.fail(str(exc))
        except Exception as exc:
            print(f"prefetch {self.id}: the others not translated: {exc}", flush=True)
        finally:
            if added:
                self._save_others()
            if asked:
                print(f"prefetch {self.id}: {asked} of the others translated in {time.time() - t0:.0f}s", flush=True)

    def wav(self, start, end):
        """The fetched audio from `start` to `end` of the video, as a WAV
        file, 16 kHz mono; at most DEV_AUDIO_LIMIT seconds of it. Empty
        when the stretch holds none of the audio."""
        import io
        import wave

        start = max(self._samples(float(start)), self.offset)
        end = min(self._samples(float(end)), start + DEV_AUDIO_LIMIT)
        with self.audio_lock:
            samples = self.audio[int((start - self.offset) * SAMPLE_RATE):int(max(end - self.offset, 0) * SAMPLE_RATE)]
            pcm = (np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes()
        out = io.BytesIO()
        with wave.open(out, "wb") as f:
            f.setnchannels(1)
            f.setsampwidth(2)
            f.setframerate(SAMPLE_RATE)
            f.writeframes(pcm)
        return out.getvalue()

    def _transcribe_batch(self, start, end, audio, speech, reason):
        """`audio` is the video from `start` to `end`, `speech` where the
        speech is in it (in seconds of the video), and `reason` what ended
        it there."""
        t0 = time.time()
        self.grid.add_speech(speech, start, end, end_reason=reason)
        # What was said before it, which a batch of a stretch begun ahead
        # of the captions has none of yet.
        before = self._video(start) + 0.05
        prompt = "".join(line["ja"] for line in list(self.lines) if (line.get("end") or 0) <= before)
        timing = {}
        began = time.time()
        drafts = []

        def early(lines):
            """k2's lines ahead of the chosen ones, for the app to show
            dimmed until the batch's own lines settle them."""
            if self.stop_event.is_set():
                return
            lines = [{**line, "draft": True} for line in self._on_video_clock(lines)]
            drafts.extend(lines)
            self.feed.extend(lines)
            timing["early"] = time.time() - began

        lines = self._on_video_clock(
            hear_pieces(self.grid, audio, start, beam_size=5, prompt=prompt[-PREFETCH_PROMPT_CHARS:],
                        turns=self.turns if DEV_SPEAKER_CUTS else None, heard=self.heard if self.equal else None,
                        timing=timing, early=early if self.equal else None))
        if self.stop_event.is_set():
            # Stopped while this was heard: its audio may be let go already.
            return
        unagreed = sum(line.get("agreed") is False for line in lines)
        if unagreed:
            timing["no two agreed on"] = f"{unagreed} of {len(lines)} lines"
        self._keep_heard(lines)
        with self.lines_lock:
            # In the order of the video, before the captions of any stretch
            # after it.
            at = next((i for i, line in enumerate(self.lines) if (line.get("start") or 0) >= self._video(start)),
                      len(self.lines))
            self.lines[at:at] = lines
            low, high = self._video(start), self._video(end)
            if drafts or any(a < high and low < b for a, b in self.looks):
                # The early lines of the batch, whatever they were, give way
                # to its own: a line without text, which only says so.
                self.feed.append({"ja": "", "en": "", "settles": [round(low, 2), round(high, 2)]})
            self.settled.append((low, high))
            self.feed.extend(lines)
        print(f"prefetch {self.id}: {start:.0f}-{end:.0f}s, {len(lines)} lines in {time.time() - t0:.1f}s", flush=True)
        spoken = sum(b - a for a, b in speech)
        parts = ", ".join(f"{name} {value:.1f}s" if isinstance(value, float) else f"{name} {value}"
                          for name, value in timing.items())
        first = self.jumped_from is not None and not self.jump_made and start >= self.jumped_from - 0.05
        if first:
            self.jump_made = True
        print(f"prefetch {self.id}: timing: batch {self._video(start):.0f}-{self._video(end):.0f}s "
              f"({spoken:.0f}s of speech, ends at {reason}): {time.time() - began:.1f}s heard ({parts}), "
              f"{time.time() - t0:.1f}s in all, the speech found in {self.finding:.1f}s"
              + (f"; the first after the jump, {self._since_jump()}" if first else ""),
              flush=True)

    def _keep_heard(self, lines):
        """The other recognizers' text over each of `lines` (hear_pieces's
        "heard"), taken off the line into `others`, by its times."""
        for line in lines:
            heard = line.pop("heard", None)
            missed = line.pop("missed", None)
            # Kept even when no other heard anything there, so the app can
            # tell a stretch they all heard from one still to come; with
            # those that failed on it named.
            if heard is not None:
                self.others[(line["start"], line["end"])] = {**heard, **({"missed": missed} if missed else {})}

    def rehear(self, start, end):
        """The pieces of the grid at `start`..`end` heard again from the
        fetched audio, for cutting a caption where the speaker changes,
        with the lines before them as context and the neighbours that
        follow on in the audio heard with them, so a sentence is heard
        whole; only those pieces' lines come back. `start` and `end` are
        times in the video."""
        before = [line["ja"] for line in self.lines if line.get("end", 0) <= start + 0.05][-2:]
        if self.clock:
            start, end = self.clock.to_samples(start), self.clock.to_samples(end)
        pieces = self.grid.pieces(start, end)
        if not pieces:
            return []
        low, high = self.grid.with_neighbours(pieces)
        with self.audio_lock:
            from_sample = int(max(low - self.offset, 0) * SAMPLE_RATE)
            audio = self.audio[from_sample:int(max(high - self.offset, 0) * SAMPLE_RATE)].copy()
        t0 = time.time()
        began = self.offset + from_sample / SAMPLE_RATE
        lines = self._on_video_clock(hear_pieces(
            self.grid, audio, began, beam_size=10, prompt="".join(before), within=(pieces[0][0], pieces[-1][1]),
            turns=self.turns if DEV_SPEAKER_CUTS else None, heard=self.heard if self.equal else None,
        ))
        self._keep_heard(lines)
        print(f"prefetch {self.id}: {start:.1f}-{end:.1f}s heard again, {len(lines)} lines in {time.time() - t0:.1f}s",
              flush=True)
        return lines

    def status(self, since=0):
        self.used = time.time()
        with self.audio_lock:
            last = self.audio[-SAMPLE_RATE:]
        if self.jump_made and not self.jump_sent and any(
                (line.get("start") or 0) >= self._video(self.jumped_from) - 0.05 for line in self.feed[since:]):
            self.jump_sent = True
            print(f"prefetch {self.id}: timing: the first captions after the jump sent to the app, "
                  f"{self._since_jump()}", flush=True)
        bundle, bundle_fetched = bundle_status(self.cache)
        bundle_url, bundle_serve_error = bundle_serving()
        if bundle == "done" and not bundle_url and not bundle_serve_error:
            ensure_bundle_serving_soon()  # kept before this server started
        return {
            "state": "paused" if self.state == "running" and self.paused.is_set() else self.state,
            "error": self.error,
            "duration": self.duration,
            "start": round(self.offset, 2),
            "fetched": round(self._video(self.offset + self.fetched), 2),
            # Loudness of the last second fetched, on the int16 scale: a
            # fetch that yields silence is a fetch of the wrong thing.
            "level": round(float(np.sqrt(np.mean(last * last))) * 32768, 1) if last.size else 0,
            # Up to where the captions are made from the start; and each
            # stretch they are made over, from there and from each place the
            # video was played ahead of them (see Stretch), in the order of
            # the video: up to where its captions, its speakers and its
            # speaker cuts are made.
            "ready": round(self._video(self.stretches[0].ready), 2),
            "stretches": [{
                "start": round(self._video(s.start), 2),
                "end": round(self._video(s.end), 2) if s.end is not None else None,
                "ready": round(self._video(s.ready), 2),
                "spoken": round(self._video(self._end_of(s) if self.speakers_kept else s.told), 2),
                "cut": round(self._video(min(max(s.cut, s.cut_part), self._end_of(s))), 2),
            } for s in list(self.stretches)],
            "count": len(self.feed),
            "lines": self.feed[since:],
            "step": self.step,
            "analysed": round(self.analysed, 2),
            "worded": round(self.worded, 2),
            "aligned": self.aligned,
            # Whether the speakers are told apart over all the audio; up
            # to where in the video they are so far, and the stretch being
            # told now, [start, end] or None.
            "speakers": self.fetch_done and self.telling is None and (self.speakers_kept or all(
                s.told >= self._end_of(s) - 0.05 for s in list(self.stretches))),
            "spoken": round(self._video(self._end_of(self.stretches[0]) if self.speakers_kept else self.stretches[0].told), 2),
            "telling": list(self.telling) if self.telling else None,
            # Up to where in the video the captions are cut where the
            # speaker changes, a section at a time behind the speakers.
            "cut": round(self._video(min(max(self.stretches[0].cut, self.stretches[0].cut_part),
                                         self._end_of(self.stretches[0]))), 2),
            # The section being cut now, [start, end] in the video, or None.
            "cutting": list(self.cutting) if self.cutting else None,
            # How many texts the other recognizers have given so far.
            # Each caption's entry counts, an empty one too (see _keep_heard).
            "others": sum(len(texts) + 1 for texts in list(self.others.values())),
            # Whether they are all heard and translated, which keeping the
            # video for the phone waits for.
            "others_ready": not DEV_OTHER_HEARING or self.others_done,
            "cached": self.cached,
            # The video's folder in the dev cache, what its picks are kept
            # under (see phone_service.py).
            "video": os.path.basename(self.cache.dir) if self.cache else None,
            # Whether the audio is still coming: a dev job's is kept for the
            # next step only once its fetch has ended unstopped.
            "fetching": not self.fetch_done,
            # A step job's captions: "running", "done" (to the end), or
            # "failed: <why>".
            "captions": f"failed: {self.caption_error}" if self.caption_error
            else "done" if self.captioned else "running",
            # What the job is busy with right now, in the order begun, for
            # the app's status line; the phone copy's fetch, which outlives
            # the job, last.
            "running": self.activity.labels() + (["Phone copy download"] if bundle == "running" else []),
            # The video kept for the phone, in dev mode (see BundleFetch).
            "bundle": bundle,
            "bundle_fetched": bundle_fetched,
            # Where the phone fetches it, or why it cannot yet (see
            # ensure_bundle_serving).
            "bundle_url": bundle_url,
            "bundle_serve_error": bundle_serve_error,
        }

    def findings(self):
        """What the step has found so far: the stretches of speech, up to
        where it has looked, and for FireRedVAD the sound events it heard."""
        found = {"step": self.step, "analysed": round(self.analysed, 2), "speech": [list(s) for s in self.speech]}
        if self.events:
            found["events"] = {kind: [list(s) for s in runs] for kind, runs in self.events.items()}
        if self.step:
            found["words"] = [list(w) for w in self.words]
            found["worded"] = round(self.worded, 2)
            found["aligned"] = self.aligned
        if self.speakers is not None:
            found["speakers"] = [list(s) for s in self.speakers]
        if self.others:
            found["others"] = [{"start": a, "end": b, **texts} for (a, b), texts in list(self.others.items())]
        return found


def _worth_keeping(job):
    """Orders the jobs for making room: those over first (stopped, failed),
    then those held or done, then those at work; in each, the one the app
    used longest ago. The app holds a job for each video it has gone over
    from, and the one it shows may well be the oldest."""
    if job.state in ("stopped", "failed"):
        rank = 0
    elif job.paused.is_set() or job.state == "done":
        rank = 1
    else:
        rank = 2
    return rank, job.used


def start_prefetch(url, page, headers, duration, start=0.0, step=None, title=None, keep=True):
    with _jobs_lock:
        for job in _jobs.values():
            if job.page == page and job.state == "running":
                job.retire()
        while len(_jobs) >= PREFETCH_MAX_JOBS:
            spare = min(_jobs.values(), key=_worth_keeping)
            spare.stop()
            del _jobs[spare.id]
        job = PrefetchJob(url, page, headers, duration, start, step=step, title=title, keep=keep)
        _jobs[job.id] = job
        return job


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # quieter than the default access log
        pass

    def _send(self, code, payload):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _send_bytes(self, body, content_type):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        global _last_request_at
        _last_request_at = time.time()
        if self.path.startswith("/health"):
            self._send(200, {
                "status": "ok",
                "asr": {"reazon": "reazonspeech-k2", "hybrid": f"reazonspeech-k2+{ASR_MODEL}"}.get(ASR_BACKEND, ASR_MODEL),
                "device": DEVICE,
                "translation": _ollama_ok if TRANSLATE_BACKEND == "ollama" else TRANSLATE_BACKEND != "nllb" or _nllb is not None,
                "translation_backend": TRANSLATE_BACKEND,
                "ollama_model": OLLAMA_MODEL if _ollama_ok else None,
                "prefetch": True,
                "target": TARGET,
            })
        elif self.path.startswith("/events"):
            from urllib.parse import parse_qs, urlparse

            query = parse_qs(urlparse(self.path).query)
            self._send(200, events_since(int(query.get("since", ["0"])[0])))
        elif self.path.startswith("/reference"):
            from urllib.parse import parse_qs, urlparse

            page = parse_qs(urlparse(self.path).query).get("page", [""])[0]
            lines = reference_lines(page)
            self._send(200 if lines is not None else 404, {"lines": lines or []})
        elif self.path.startswith("/prefetch/"):
            from urllib.parse import parse_qs, urlparse

            parts = urlparse(self.path)
            pieces = parts.path.split("/")
            job = _jobs.get(pieces[2])
            if job is None:
                self._send(404, {"error": "no such job"})
                return
            query = parse_qs(parts.query)
            action = pieces[3] if len(pieces) > 3 else ""
            if action == "speech":
                self._send(200, job.findings())
            elif action == "audio":
                try:
                    start, end = float(query["from"][0]), float(query["to"][0])
                except (KeyError, ValueError) as exc:
                    self._send(400, {"error": f"from and to are needed: {exc}"})
                    return
                self._send_bytes(job.wav(start, end), "audio/wav")
            elif action:
                self._send(404, {"error": "not found"})
            else:
                self._send(200, job.status(int(query.get("since", ["0"])[0])))
        else:
            self._send(404, {"error": "not found"})

    def _read_body(self):
        length = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(length) if length else b""

    def _do_prefetch(self):
        from urllib.parse import urlparse

        parts = urlparse(self.path)
        pieces = parts.path.split("/")
        if len(pieces) == 2:
            try:
                request = json.loads(self._read_body() or b"{}")
                job = start_prefetch(
                    request.get("url") or "", request.get("page") or "",
                    request.get("headers") or {}, request.get("duration"), request.get("start") or 0,
                    step=request.get("step") or None, title=request.get("title") or None,
                    keep=request.get("keep", True) is not False,
                )
            except Exception as exc:
                self._send(400, {"error": f"{type(exc).__name__}: {exc}"})
                return
            self._send(200, {"job": job.id})
            return
        job = _jobs.get(pieces[2])
        if job is None:
            self._send(404, {"error": "no such job"})
            return
        action = pieces[3] if len(pieces) > 3 else ""
        if action == "stop":
            job.stop()
            self._send(200, {"state": job.state})
        elif action in ("pause", "resume"):
            if action == "pause":
                job.paused.set()
            else:
                job.paused.clear()
            print(f"prefetch {job.id}: {action}d", flush=True)
            self._send(200, {"state": job.status(len(job.lines))["state"]})
        elif action == "jump":
            try:
                at = float(json.loads(self._read_body() or b"{}")["at"])
            except (ValueError, KeyError, TypeError) as exc:
                self._send(400, {"error": f"bad body: {exc}"})
                return
            self._send(200, {"jumped": job.jump(at)})
        elif action == "bundle":
            try:
                request = json.loads(self._read_body() or b"{}")
            except ValueError as exc:
                self._send(400, {"error": f"bad body: {exc}"})
                return
            duration = request.get("duration")
            code, payload = start_bundle(
                job, (request.get("title") or "").strip() or None, (request.get("url") or "").strip() or None,
                float(duration) if isinstance(duration, (int, float)) and duration > 0 else None,
            )
            self._send(code, payload)
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self):
        global _last_request_at
        _last_request_at = time.time()
        if self.path.startswith("/shutdown"):
            # Lets the client release the GPU immediately on a clean exit
            # instead of waiting out the idle timeout.
            self._send(200, {"status": "shutting down"})
            self.wfile.flush()
            threading.Timer(0.2, exit_releasing_gpu).start()
            return
        if self.path.startswith("/prefetch"):
            self._do_prefetch()
            return
        if self.path.startswith("/devcache/clear"):
            from urllib.parse import parse_qs, urlparse

            query = parse_qs(urlparse(self.path).query)
            page = query.get("page", [""])[0]
            bundle_only = bool(page) and query.get("bundle", ["0"])[0] == "1"
            self._send(200, {"cleared": clear_dev_cache(page or None, bundle_only=bundle_only)})
            return
        if not self.path.startswith("/transcribe"):
            self._send(404, {"error": "not found"})
            return

        from urllib.parse import parse_qs, urlparse

        query = parse_qs(urlparse(self.path).query)
        beam_size = int(query.get("beam_size", ["3"])[0])
        want_translation = query.get("translate", ["1"])[0] not in ("0", "false")
        prompt = query.get("prompt", [""])[0].strip()
        pcm = self._read_body()

        try:
            t0 = time.time()
            audio = decode_pcm(pcm)
            duration = audio.size / SAMPLE_RATE
            # The Mac cuts utterances by loudness alone, so a piano or a music
            # bed after a quiet stretch arrives here as one: Whisper's own
            # voice filter drops it, where Whisper alone invents a line.
            ja, pairs, lines = transcribe_and_translate(audio, beam_size, prompt, want_translation, vad=True)
            elapsed = time.time() - t0
            self._send(200, {
                "ja": ja,
                "en": " ".join(en for _, en in pairs if en),
                "lines": lines,
                "audio_seconds": round(duration, 2),
                "elapsed": round(elapsed, 3),
                "rtf": round(elapsed / duration, 4) if duration else None,
            })
        except Exception as exc:
            self._send(500, {"error": f"{type(exc).__name__}: {exc}"})


def start_idle_watchdog(timeout):
    """Exit after `timeout` seconds with no requests.

    The client shuts this process down over SSH when it quits, but a dropped
    network or a hard-killed laptop would otherwise leave the model pinned in
    GPU memory. This is the backstop for that.
    """
    global _last_request_at
    # Counted from now, not from when the models began to load: loading
    # them can take longer than the timeout.
    _last_request_at = time.time()

    def watch():
        while True:
            time.sleep(5)
            idle = time.time() - _last_request_at
            if idle > timeout:
                print(f"idle {idle:.0f}s > {timeout}s, shutting down", flush=True)
                exit_releasing_gpu()

    threading.Thread(target=watch, daemon=True).start()


def main():
    global TARGET
    write_video_index()
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument(
        "--idle-timeout",
        type=float,
        default=float(os.getenv("LIVETRANS_IDLE_TIMEOUT", "0")),
        help="exit after this many idle seconds (0 disables)",
    )
    parser.add_argument(
        "--target", choices=sorted(TARGETS), default=TARGET,
        help="the language captions are translated into",
    )
    parser.add_argument(
        "--forget-cache", action="store_true",
        help="forget what dev mode kept (of the video at --page alone, when given), print how many, and exit",
    )
    parser.add_argument("--page", help="with --forget-cache, the video to forget")
    args = parser.parse_args()
    if args.forget_cache:
        # Run over ssh by the app, with or without a server up: before
        # anything a starting server does, which this is not.
        print(json.dumps({"cleared": clear_dev_cache(args.page or None)}), flush=True)
        return
    TARGET = args.target
    # What a server that is no longer running left behind.
    erase_temp_traces()
    erase_devtool_temp()
    print(f"translating into {_language()}", flush=True)
    print(f"speech recognizer: {ASR_BACKEND}", flush=True)
    print(f"speech finder: {'FireRedVAD + segmentation-3.0' if PRODUCTION_SPEECH_MODEL else 'Silero'}", flush=True)

    load_models()
    # A plain `kill` should release the LLM too, not just this process.
    signal.signal(signal.SIGTERM, lambda *_: exit_releasing_gpu())
    if args.idle_timeout > 0:
        print(f"idle timeout: {args.idle_timeout:.0f}s", flush=True)
        start_idle_watchdog(args.idle_timeout)
    # Bundles kept before are served to the phone again, in case tailscale
    # forgot; a cache without any waits for the first.
    if os.path.isfile(os.path.join(DEV_CACHE_DIR, BUNDLE_INDEX)):
        ensure_bundle_serving_soon()
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    print(f"listening on {args.host}:{args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
