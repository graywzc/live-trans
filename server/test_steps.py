"""A job that runs one step of captioning ahead over the whole of its
audio, for looking at what the step does: run with the server's Python,
`python test_steps.py`. The audio is a made-up file of noise and silence,
and Silero is stood in for by a loudness check, so the test is of the job,
not of Silero."""
import io
import json
import os
import tempfile
import threading
import time
import wave

import numpy as np

import asr_server as srv

# The step tests look at the steps; the captions a step job also makes
# have a test of their own.
srv.DEV_CAPTIONS = False
srv.DEV_SPEAKER_CUTS = False
# The recognizers are heard as equals only by the tests about that
# (test_equal.py), whatever the host has set up.
srv.EQUAL_HEARING = False

# nemo-v2 is not run here: the words a step job hears are made up by the
# tests that look at them, and none elsewhere.
_heard_words = srv.heard_words
srv.heard_words = lambda audio, pieces: [[] for _ in pieces]


def _not_set_up(name, header, audio):
    raise RuntimeError(f"{name} is not set up")


# Nor the dev tools: none of the tests but those about them see them.
srv.run_devtool = _not_set_up
srv.run_devtool_lines = lambda name, header, audio, on_line: _not_set_up(name, header, audio)


def loud_stretches(audio, model=None):
    """Where `audio` is louder than nothing, by the tenth of a second."""
    step = srv.SAMPLE_RATE // 10
    loud = [np.abs(audio[i:i + step]).mean() > 0.01 for i in range(0, audio.size, step)]
    found, start = [], None
    for i, is_loud in enumerate(loud + [False]):
        if is_loud and start is None:
            start = i
        elif not is_loud and start is not None:
            found.append((start / 10, i / 10))
            start = None
    return found


def noise_and_silence(pattern):
    """`pattern`, [(seconds, loud), ...], as 16 kHz samples."""
    rng = np.random.default_rng(1)
    parts = []
    for seconds, loud in pattern:
        n = int(seconds * srv.SAMPLE_RATE)
        parts.append((rng.standard_normal(n) * 0.2).astype(np.float32) if loud else np.zeros(n, np.float32))
    return np.concatenate(parts)


_served = None


def wav_file(samples):
    """`samples` as a WAV file served over HTTP on this machine: ffmpeg is
    run with options that only an HTTP input takes."""
    global _served
    if _served is None:
        import functools
        import threading
        from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

        class RangeHandler(SimpleHTTPRequestHandler):
            """Serves a byte range too: ffmpeg seeks into a served file by
            asking for one, and without that a seek gives nothing."""

            def log_message(self, *args):
                pass

            def do_GET(self):
                header = self.headers.get("Range", "")
                path = self.translate_path(self.path)
                if not header.startswith("bytes=") or not os.path.isfile(path):
                    return super().do_GET()
                size = os.path.getsize(path)
                first, last = header[6:].split("-")
                first, last = int(first or 0), int(last) if last else size - 1
                with open(path, "rb") as f:
                    f.seek(first)
                    body = f.read(last - first + 1)
                self.send_response(206)
                self.send_header("Content-Type", "audio/wav")
                self.send_header("Content-Range", f"bytes {first}-{first + len(body) - 1}/{size}")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        class QuietServer(ThreadingHTTPServer):
            def handle_error(self, request, client_address):
                pass  # ffmpeg drops its probing connection early; nothing to tell

        directory = tempfile.mkdtemp()
        handler = functools.partial(RangeHandler, directory=directory)
        server = QuietServer(("127.0.0.1", 0), handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        _served = (directory, server.server_address[1], 0)
    directory, port, count = _served
    _served = (directory, port, count + 1)
    name = f"clip{count}.wav"
    with wave.open(os.path.join(directory, name), "wb") as f:
        f.setnchannels(1)
        f.setsampwidth(2)
        f.setframerate(srv.SAMPLE_RATE)
        f.writeframes((samples * 32767).astype("<i2").tobytes())
    return f"http://127.0.0.1:{port}/{name}"


def fresh_cache():
    """A cache of its own for the test, empty."""
    srv.DEV_CACHE_DIR = tempfile.mkdtemp()
    return srv.DEV_CACHE_DIR


def wait_for(job, state, seconds=30):
    deadline = time.time() + seconds
    while job.state != state and time.time() < deadline:
        time.sleep(0.1)
    assert job.state == state, (job.state, job.error)


def test_the_speech_step_finds_the_speech_in_the_whole_audio(monkeypatch=None):
    fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = loud_stretches
    try:
        path = wav_file(noise_and_silence([(1, False), (2, True), (1, False), (1.5, True), (0.5, False)]))
        job = srv.PrefetchJob(path, "file", {}, None, step="speech")
        wait_for(job, "done")
    finally:
        srv.speech_stretches = original
    assert job.speech == [(1.0, 3.0), (4.0, 5.5)], job.speech
    assert abs(job.analysed - 6.0) < 0.01, job.analysed
    status = job.status()
    assert status["step"] == "speech" and status["lines"] == [] and abs(status["analysed"] - 6.0) < 0.01, status
    found = {k: v for k, v in job.findings().items() if k not in ("words", "worded", "aligned")}
    assert found == {"step": "speech", "analysed": 6.0, "speech": [[1.0, 3.0], [4.0, 5.5]]}, found
    # Its audio can be heard, a stretch at a time, as a WAV file.
    with wave.open(io.BytesIO(job.wav(1.0, 2.0))) as f:
        assert (f.getnchannels(), f.getsampwidth(), f.getframerate()) == (1, 2, srv.SAMPLE_RATE)
        assert f.getnframes() == srv.SAMPLE_RATE
        heard = np.frombuffer(f.readframes(f.getnframes()), dtype="<i2")
    assert np.abs(heard).mean() > 1000, "the second second is noise"
    with wave.open(io.BytesIO(job.wav(0.0, 0.5))) as f:
        assert np.abs(np.frombuffer(f.readframes(f.getnframes()), dtype="<i2")).max() == 0, "the first is silence"
    with wave.open(io.BytesIO(job.wav(10.0, 12.0))) as f:
        assert f.getnframes() == 0, "nothing past the audio"
    # Retired for another job of the same video, it keeps the audio it looked at.
    job.retire()
    assert job.state == "done" and abs(job.fetched - 6.0) < 0.01


def test_a_step_job_begins_where_it_was_told_to():
    fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = loud_stretches
    try:
        path = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        job = srv.PrefetchJob(path, "file", {}, 3.0, start=1.5, step="speech")
        wait_for(job, "done")
    finally:
        srv.speech_stretches = original
    assert job.speech == [(1.5, 2.0)], job.speech
    assert abs(job.analysed - 3.0) < 0.05
    assert job.status()["start"] == 1.5


def test_a_job_says_while_its_audio_is_still_coming():
    # The app waits on this before switching a dev job to another step, as
    # the host keeps the audio for the next step only once a fetch has
    # ended unstopped.
    fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = loud_stretches
    try:
        path = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        job = srv.PrefetchJob(path, "file", {}, 3.0, step="speech")
        assert job.status()["fetching"] is True
        wait_for(job, "done")
    finally:
        srv.speech_stretches = original
    assert job.status()["fetching"] is False


def test_a_fetch_that_ends_short_of_the_video_is_not_kept():
    # A link that stops serving partway (its signature run out, say) ends
    # ffmpeg as if the video were over; kept, every step after ran over
    # the first minutes only.
    cache = fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = loud_stretches
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        short = srv.PrefetchJob(url, "https://example.com/short", {}, 60.0, step="speech")
        wait_for(short, "done")
        assert short.speech == [(1.0, 2.0)] and not short.cached
        assert not os.path.exists(os.path.join(short.cache.dir, "audio.s16")), os.listdir(short.cache.dir)
    finally:
        srv.speech_stretches = original


def test_a_short_audio_kept_by_an_older_server_is_fetched_again():
    fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = loud_stretches
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        # Kept as if whole: 2 s of a video said to be a minute long.
        srv.DevCache("https://example.com/old", url).save_audio(srv.np.zeros(2 * srv.SAMPLE_RATE, srv.np.float32), 60.0)
        job = srv.PrefetchJob(url, "https://example.com/old", {}, 3.0, step="speech")
        wait_for(job, "done")
        assert not job.cached and job.speech == [(1.0, 2.0)], (job.cached, job.speech)
    finally:
        srv.speech_stretches = original


def test_what_a_step_found_over_a_short_audio_is_not_taken_for_the_whole():
    cache = fresh_cache()
    original = srv.speech_stretches, srv.sound_events
    srv.speech_stretches = lambda audio, model=None: loud_stretches(audio)
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        kept = srv.DevCache("https://example.com/short", url)
        # An older server kept 2 s of a 3 s video, and what Silero and
        # DiariZen found over them, with nothing to say which audio that was.
        kept.save_audio(srv.np.zeros(2 * srv.SAMPLE_RATE, srv.np.float32), 3.0)
        with open(os.path.join(kept.dir, "speech.json"), "w") as f:
            json.dump({"speech": [[0.1, 0.2]], "analysed": 2.0, "version": srv.STEP_VERSIONS["speech"]}, f)
        with open(os.path.join(kept.dir, "speakers.json"), "w") as f:
            json.dump({"speakers": [[0.1, 0.2, "S1"]], "version": srv.STEP_VERSIONS["speakers"]}, f)
        # Another step fetches the whole video again and keeps it.
        firered = srv.PrefetchJob(url, "https://example.com/short", {}, 3.0, step="speech-firered")
        wait_for(firered, "done")
        assert not firered.cached
        assert "speakers.json" not in os.listdir(kept.dir), "the new audio drops the old findings"
        # Silero, over the audio now kept: found again, not the 2 s of it.
        silero = srv.PrefetchJob(url + ".gone", "https://example.com/short", {}, 3.0, step="speech")
        wait_for(silero, "done", seconds=5)
        assert silero.cached and silero.speech == [(1.0, 2.0)], silero.speech
        # And found over the whole of it now, taken from the cache again.
        srv.speech_stretches = lambda audio, model=None: (_ for _ in ()).throw(AssertionError("the step ran again"))
        again = srv.PrefetchJob(url + ".gone", "https://example.com/short", {}, 3.0, step="speech")
        wait_for(again, "done", seconds=5)
        assert again.cached and again.speech == [(1.0, 2.0)], again.speech
        assert abs(kept.load_findings("speech")["audio_seconds"] - 3.0) < 0.01
        # A file from before findings said which audio they were over.
        found = kept.load_findings("speech")
        with open(os.path.join(kept.dir, "speech.json"), "w") as f:
            json.dump({k: v for k, v in found.items() if k != "audio_seconds"}, f)
        assert kept.load_findings("speech") is None
    finally:
        srv.speech_stretches, srv.sound_events = original
    srv.clear_dev_cache()

def test_only_a_known_step_runs():
    try:
        srv.PrefetchJob("x", "file", {}, None, step="grammar")
    except ValueError as exc:
        assert "grammar" in str(exc)
    else:
        assert False, "an unknown step was accepted"


def test_at_most_a_couple_of_minutes_of_audio_come_at_once():
    fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = lambda audio, model=None: []
    try:
        path = wav_file(noise_and_silence([(130, False)]))
        job = srv.PrefetchJob(path, "file", {}, None, step="speech")
        wait_for(job, "done")
    finally:
        srv.speech_stretches = original
    with wave.open(io.BytesIO(job.wav(0.0, 130.0))) as f:
        assert f.getnframes() == int(srv.DEV_AUDIO_LIMIT * srv.SAMPLE_RATE)


def test_a_video_fetched_once_is_kept_for_the_step_to_run_again():
    cache = fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = loud_stretches
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        first = srv.PrefetchJob(url, "https://example.com/v", {}, 3.0, step="speech")
        wait_for(first, "done")
        assert not first.cached and first.speech == [(1.0, 2.0)]
        assert sorted(os.listdir(os.path.join(cache, os.listdir(cache)[0]))) == ["audio.json", "audio.s16", "speech.json"]
        # The same page again, from a link that no longer serves: the audio
        # and the step's findings come from the cache, with no fetch.
        srv.speech_stretches = lambda audio, model=None: (_ for _ in ()).throw(AssertionError("the step ran again"))
        again = srv.PrefetchJob(url + ".gone", "https://example.com/v", {}, 3.0, step="speech")
        wait_for(again, "done", seconds=5)
        assert again.cached and again.speech == [(1.0, 2.0)] and abs(again.analysed - 3.0) < 0.05, again.speech
        assert again.status()["cached"] is True and again.duration == 3.0
        # The step's code changed: it runs again, over the cached audio.
        srv.STEP_VERSIONS["speech"] = "silero-whole-test"
        srv.speech_stretches = lambda audio, model=None: [(0.5, 2.5)]
        changed = srv.PrefetchJob(url + ".gone", "https://example.com/v", {}, 3.0, step="speech")
        wait_for(changed, "done", seconds=5)
        assert changed.cached and changed.speech == [(0.5, 2.5)], changed.speech
        # A production job keeps nothing and takes nothing.
        production = srv.PrefetchJob(url + ".gone", "https://example.com/v", {}, 3.0)
        wait_for(production, "failed", seconds=10)
        assert not production.cached
    finally:
        srv.speech_stretches = original
        srv.STEP_VERSIONS["speech"] = "silero-6.2-whole-1"
    assert srv.clear_dev_cache() == 1
    assert os.listdir(cache) == []
    assert srv.clear_dev_cache() == 0


def test_a_step_job_hears_the_words_piece_by_piece_and_keeps_them_for_next_time():
    cache = fresh_cache()
    original = srv.speech_stretches, srv.heard_words, srv.WORDS_PIECE, srv.WORDS_OVERLAP, srv.WORDS_BATCH
    srv.speech_stretches = loud_stretches
    srv.WORDS_PIECE, srv.WORDS_OVERLAP, srv.WORDS_BATCH = 4.0, 2.0, 4.0
    pieces = []
    batches = []

    def heard(audio, given):
        # A made-up word a second, each piece on its own clock. (Jobs of
        # the tests before may still be listening too: theirs are shorter.)
        batches.append(len(given))
        pieces.extend(length for _, length in given)
        return [[(t + 0.1, t + 0.5, f"w{t}") for t in range(int(np.ceil(length)))] for _, length in given]

    srv.heard_words = heard
    try:
        url = wav_file(noise_and_silence([(1, False), (6.5, True), (1, False)]))
        job = srv.PrefetchJob(url, "https://example.com/x", {}, 8.5, step="speech")
        wait_for(job, "done")
        deadline = time.time() + 10
        while job.worded < 8.5 - 0.01 and time.time() < deadline:
            time.sleep(0.1)
    finally:
        srv.speech_stretches, srv.heard_words, srv.WORDS_PIECE, srv.WORDS_OVERLAP, srv.WORDS_BATCH = original
    # Pieces of 4 s every 2 s: 0-4, 2-6, 4-8, 6-8.5 (the last to the end),
    # those starting in 4 s of audio heard together.
    assert pieces[-4:] == [4.0, 4.0, 4.0, 2.5], pieces
    assert batches[-2:] == [2, 2], batches
    starts = [w[0] for w in job.words]
    # Each word once, from the piece it starts in the middle of: the first
    # piece keeps its head, each its middle, the last its tail.
    assert starts == [0.1, 1.1, 2.1, 3.1, 4.1, 5.1, 6.1, 7.1, 8.1], starts
    assert [w[2] for w in job.words] == ["w0", "w1", "w2", "w1", "w2", "w1", "w2", "w1", "w2"], job.words
    assert abs(job.worded - 8.5) < 0.01 and job.status()["worded"] == round(job.worded, 2), (job.worded, job.status()["worded"])
    found = job.findings()
    assert found["words"][0] == [0.1, 0.5, "w0"]
    with open(os.path.join(cache, os.listdir(cache)[0], "speech.json"), encoding="utf-8") as f:
        assert "words" not in json.load(f), "the words are kept apart from the step's findings"
    # Run again over the same video, the words come from the cache, unheard.
    heard_before = len(pieces)
    srv.heard_words = heard
    try:
        again = srv.PrefetchJob(url, "https://example.com/x", {}, 8.5, step="speech")
        deadline = time.time() + 10
        while not again.words and time.time() < deadline:
            time.sleep(0.1)
    finally:
        srv.heard_words = original[1]
    assert again.cached and len(pieces) == heard_before, (again.cached, pieces)
    assert [list(w) for w in again.words] == found["words"] and abs(again.worded - job.worded) < 0.01
    # Forgetting one video leaves the others.
    os.makedirs(srv.DevCache("https://example.com/y", None).dir)
    assert srv.clear_dev_cache("https://example.com/x") == 1
    assert os.listdir(cache) == [os.path.basename(srv.DevCache("https://example.com/y", None).dir)], os.listdir(cache)
    srv.clear_dev_cache()


def test_the_words_are_heard_by_nemo_timed_by_the_aligner_and_the_speakers_told_apart():
    cache = fresh_cache()
    original = (srv.speech_stretches, srv.heard_words, srv.run_devtool, srv.run_devtool_lines,
                srv.WORDS_PIECE, srv.WORDS_OVERLAP, srv.WORDS_BATCH, dict(srv._workers))
    srv.speech_stretches = loud_stretches
    srv.heard_words = _heard_words
    srv.WORDS_PIECE, srv.WORDS_OVERLAP, srv.WORDS_BATCH = 4.0, 2.0, 60.0
    asked = []

    # nemo and the aligner are asked through their loaded workers, as the
    # captions are; a tool started afresh fails the test.
    class Worker:
        def __init__(self, name):
            self.name = name

        def available(self):
            return True

        def ask(self, header, audio, lines=True):
            asked.append((self.name, header, audio.size))
            if self.name == "align":
                assert not lines
                # The first character 0.5 s into its piece, the second
                # 2.5 s; the third one it cannot place.
                return {"pieces": [[[0.5, 0.9], [2.5, 3.5], None] for _ in header["pieces"]]}
            assert lines
            # A loop over music, punctuation, and three characters said.
            return [{"i": i, "text": "はいはいはいはい。あ、めっ"} for i, _ in enumerate(header["clips"])]

    def tool(name, header, audio):
        asked.append((name, header, audio.size))
        if name != "diarize":
            return _not_set_up(name, header, audio)
        return {"segments": [[1.0, 2.0, "S1"], [4.0, 5.5, "S2"]]}

    srv.run_devtool = tool
    srv.run_devtool_lines = lambda name, header, audio, on_line: _not_set_up(name, header, audio)
    srv._workers.update({name: Worker(name) for name in ("hear_nemo", "align")})
    try:
        url = wav_file(noise_and_silence([(1, False), (5, True), (1, False)]))
        job = srv.PrefetchJob(url, "https://example.com/y", {}, 7.0, step="speech")
        deadline = time.time() + 15
        while not (job.worded >= 7.0 - 0.01 and job.speakers is not None) and time.time() < deadline:
            time.sleep(0.1)
        # Taken from the cache again, the speakers and the words come with
        # no worker run.
        def again_tool(name, header, audio):
            asked.append((name, header, audio.size))
            return _not_set_up(name, header, audio)

        srv.run_devtool = again_tool
        srv.run_devtool_lines = lambda name, header, audio, on_line: again_tool(name, header, audio)
        srv._workers.update({name: type("Gone", (), {"ask": lambda self, header, audio, lines=True, name=name:
                                                     again_tool(name, header, audio)})() for name in ("hear_nemo", "align")})
        again = srv.PrefetchJob(url + ".gone", "https://example.com/y", {}, 7.0, step="speech")
        deadline = time.time() + 15
        # Both come once the audio is in, in either order.
        while (again.speakers is None or not again.words) and time.time() < deadline:
            time.sleep(0.1)
    finally:
        (srv.speech_stretches, srv.heard_words, srv.run_devtool, srv.run_devtool_lines,
         srv.WORDS_PIECE, srv.WORDS_OVERLAP, srv.WORDS_BATCH, workers) = original
        srv._workers.clear()
        srv._workers.update(workers)
    assert job.aligned and job.status()["aligned"] and job.status()["speakers"]
    # Pieces of 4 s every 2 s, the last to the end: 0-4, 2-6, 4-7. The
    # character at 0.5 is the first piece's, the one 2.5 s into each piece
    # that piece's; the one the aligner could not place is left out.
    assert job.words == [(0.5, 0.9, "あ"), (2.5, 3.5, "め"), (4.5, 5.5, "め"), (6.5, 7.5, "め")], job.words
    assert job.findings()["speakers"] == [[1.0, 2.0, "S1"], [4.0, 5.5, "S2"]]
    assert again.speakers == [(1.0, 2.0, "S1"), (4.0, 5.5, "S2")]
    assert again.words == job.words, (again.words, job.words)
    names = [a[0] for a in asked]
    assert sorted(set(names)) == ["align", "diarize", "hear_nemo"], names
    nemo = next(h for n, h, _ in asked if n == "hear_nemo")
    assert nemo["clips"] == [[0.0, 4.0], [2.0, 6.0], [4.0, 7.0]], nemo["clips"]
    align = next(h for n, h, _ in asked if n == "align")
    # The loop and the punctuation are not given it.
    assert [w[2] for w in align["pieces"][0]["words"]] == ["あ", "め", "っ"], align["pieces"][0]
    folder = os.path.join(cache, os.listdir(cache)[0])
    assert sorted(os.listdir(folder)) == ["audio.json", "audio.s16", "speakers.json", "speech.json", "words.json"], os.listdir(folder)
    for name in ("speakers.json", "speech.json"):
        with open(os.path.join(folder, name), encoding="utf-8") as f:
            kept = json.load(f)
        assert "words" not in kept and "\"w\"" not in json.dumps(kept), (name, kept)
    srv.clear_dev_cache()


def test_the_firered_step_finds_the_speech_with_firered_and_keeps_it_apart():
    cache = fresh_cache()
    original = srv.speech_stretches
    models = []

    def found(audio, model=None):
        models.append(model)
        return loud_stretches(audio)

    srv.speech_stretches = found
    events = srv.sound_events
    srv.sound_events = lambda audio: {"singing": [(1.2, 1.8)], "music": []}
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        silero = srv.PrefetchJob(url, "https://example.com/w", {}, 3.0, step="speech")
        wait_for(silero, "done")
        firered = srv.PrefetchJob(url + ".gone", "https://example.com/w", {}, 3.0, step="speech-firered")
        wait_for(firered, "done", seconds=10)
        # Taken from the cache again, the events come back with the speech.
        again = srv.PrefetchJob(url + ".gone", "https://example.com/w", {}, 3.0, step="speech-firered")
        wait_for(again, "done", seconds=10)
    finally:
        srv.speech_stretches = original
        srv.sound_events = events
    # The Silero job asked for Silero, the other for FireRedVAD, which ran
    # over the audio the first one kept: its own findings, not the cached ones.
    assert models and models[0] is None and models[-1] is srv._firered, models
    assert firered.cached and firered.speech == [(1.0, 2.0)], firered.speech
    assert firered.findings()["step"] == "speech-firered"
    assert firered.findings()["events"] == {"singing": [[1.2, 1.8]], "music": []}
    assert again.findings()["events"] == {"singing": [[1.2, 1.8]], "music": []}
    assert "events" not in silero.findings(), "Silero hears no events"
    kept = sorted(os.listdir(os.path.join(cache, os.listdir(cache)[0])))
    assert [k for k in kept if k != "words.json"] == ["audio.json", "audio.s16", "speech-firered.json", "speech.json"], kept
    srv.clear_dev_cache()


def test_the_mean_step_finds_the_speech_with_both_models_and_tells_the_events():
    cache = fresh_cache()
    original = srv.speech_stretches
    models = []

    def found(audio, model=None):
        models.append(model)
        return loud_stretches(audio)

    srv.speech_stretches = found
    events = srv.sound_events
    srv.sound_events = lambda audio: {"singing": [], "music": [(0.2, 0.9)]}
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        job = srv.PrefetchJob(url, "https://example.com/w", {}, 3.0, step="speech-mean")
        wait_for(job, "done", seconds=10)
    finally:
        srv.speech_stretches = original
        srv.sound_events = events
    assert models and set(models) == {srv._firered_and_segmentation}, models
    assert srv._firered_and_segmentation.models == (srv._firered, srv._segmentation)
    assert job.speech == [(1.0, 2.0)], job.speech
    assert job.findings()["step"] == "speech-mean"
    assert job.findings()["events"] == {"singing": [], "music": [[0.2, 0.9]]}
    srv.clear_dev_cache()


def test_a_step_job_captions_the_video_with_its_speech_finder_and_keeps_no_text():
    cache = fresh_cache()
    original = srv.speech_stretches, srv.hear_pieces, srv.sound_events, srv.DEV_CAPTIONS
    models = []

    def found(audio, model=None):
        models.append(model)
        return loud_stretches(audio)

    def heard(grid, audio, start, **kwargs):
        return [{"ja": "ことば", "en": "words", "start": a, "end": b} for a, b in grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)]

    srv.speech_stretches, srv.hear_pieces, srv.DEV_CAPTIONS = found, heard, True
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        job = srv.PrefetchJob(url, "https://example.com/c", {}, 3.0, step="speech-firered")
        deadline = time.time() + 15
        while not job.captioned and time.time() < deadline:
            time.sleep(0.1)
        status = job.status()
    finally:
        srv.speech_stretches, srv.hear_pieces, srv.sound_events, srv.DEV_CAPTIONS = original
    assert status["captions"] == "done", status
    assert status["count"] >= 1 and status["lines"][0]["en"] == "words", status["lines"]
    line = status["lines"][0]
    assert 0 <= line["start"] < line["end"] <= 3.0, line
    # Batches and stretches both found by the step's model.
    assert models and set(models) == {srv._firered}, models
    folder = next(entry.path for entry in os.scandir(cache) if entry.is_dir())
    for name in os.listdir(folder):
        if name.endswith(".json"):
            assert "ことば" not in open(os.path.join(folder, name), encoding="utf-8").read(), name
    srv.clear_dev_cache()

def test_an_incognito_step_job_runs_the_step_and_keeps_nothing():
    cache = fresh_cache()
    original = srv.speech_stretches, srv.hear_pieces, srv.sound_events, srv.DEV_CAPTIONS, srv.run_devtool

    def heard(grid, audio, start, **kwargs):
        return [{"ja": "ことば", "en": "words", "start": a, "end": b} for a, b in grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)]

    srv.speech_stretches, srv.hear_pieces, srv.DEV_CAPTIONS = (lambda audio, model=None: loud_stretches(audio)), heard, True
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    srv.run_devtool = lambda name, header, audio: {"segments": [[1.0, 2.0, "S1"]]}
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        job = srv.start_prefetch(url, "https://example.com/incognito", {}, 3.0, step="speech-mean", keep=False)
        deadline = time.time() + 15
        while (not job.captioned or job.speakers is None or job.analysed < 3.0) and time.time() < deadline:
            time.sleep(0.1)
        status, found = job.status(), job.findings()
        job.stop()
    finally:
        srv.speech_stretches, srv.hear_pieces, srv.sound_events, srv.DEV_CAPTIONS, srv.run_devtool = original
    # The step's own findings and captions, as Default's ...
    assert status["captions"] == "done" and status["count"] >= 1, status
    assert found["speech"] and found["speakers"], found
    # ... with nothing kept of them, nor listed.
    assert job.cache is None and status["video"] is None and status["bundle"] == "none", status
    assert not os.listdir(cache), os.listdir(cache)


def test_a_step_job_s_captions_are_kept_and_shown_again_without_hearing():
    fresh_cache()
    original = srv.speech_stretches, srv.hear_pieces, srv.sound_events, srv.DEV_CAPTIONS
    calls = []

    def heard(grid, audio, start, **kwargs):
        calls.append(start)
        return [{"ja": "ことば", "en": "words", "start": a, "end": b} for a, b in grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)]

    def captions():
        job = srv.PrefetchJob(url, "https://example.com/k", {}, 3.0, step="speech")
        deadline = time.time() + 15
        while not job.captioned and time.time() < deadline:
            time.sleep(0.1)
        return job.status()

    srv.speech_stretches, srv.hear_pieces, srv.DEV_CAPTIONS = (lambda audio, model=None: loud_stretches(audio)), heard, True
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        first = captions()
        made = len(calls)
        again = captions()
    finally:
        srv.speech_stretches, srv.hear_pieces, srv.sound_events, srv.DEV_CAPTIONS = original
    assert made >= 1 and len(calls) == made, (made, calls)
    assert again["lines"] == first["lines"] and again["captions"] == "done", (first, again)
    srv.clear_dev_cache()


def test_each_caption_is_heard_again_by_the_other_recognizers_and_kept_for_next_time():
    cache = fresh_cache()
    original = (srv.speech_stretches, srv.hear_pieces, srv.sound_events, srv.DEV_CAPTIONS,
                srv.run_devtool_lines, srv.unload_ollama, srv.translate_text)
    asked = []
    translated = []

    def heard(grid, audio, start, **kwargs):
        return [{"ja": "ことば", "en": "words", "start": a, "end": b} for a, b in grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)]

    def translate(text):
        translated.append(text)
        return f"译:{text}"

    def other(name, header, audio, on_line):
        asked.append((name, header["clips"]))
        if name == "hear_qwen":
            raise RuntimeError("hear_qwen is not set up")
        for i, _ in enumerate(header["clips"]):
            on_line({"i": i, "text": f"{name}のことば"})

    def run(page_url):
        job = srv.PrefetchJob(url, page_url, {}, 3.0, step="speech")
        # (Jobs of tests before may still be about, asking too.)
        deadline = time.time() + 15
        while time.time() < deadline and not (job.others_done and job.status()["others"] >= job.status()["count"] > 0):
            time.sleep(0.1)
        time.sleep(0.3)
        return job.status(), job.findings()

    srv.speech_stretches, srv.hear_pieces, srv.DEV_CAPTIONS = (lambda audio, model=None: loud_stretches(audio)), heard, True
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    srv.run_devtool_lines, srv.unload_ollama = other, lambda: asked.append(("unload", None))
    srv.translate_text = translate
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        status, found = run("https://example.com/o")
        names, clip = [a[0] for a in asked], asked[0][1][0]
        del asked[:]
        translated_first = list(translated)
        # Again over the same video: what was heard is taken from the cache,
        # and only the recognizer that failed is asked again.
        status_again, found_again = run("https://example.com/o")
    finally:
        (srv.speech_stretches, srv.hear_pieces, srv.sound_events, srv.DEV_CAPTIONS,
         srv.run_devtool_lines, srv.unload_ollama, srv.translate_text) = original
    # nemo and qwen, with the translator kept; no VibeVoice.
    assert names[:2] == ["hear_nemo", "hear_qwen"], names
    line = status["lines"][0]
    # From half a second before the caption (or the audio's start) to 0.3 s
    # after, in the stretch of audio given, which begins at the first clip.
    assert clip[0] == 0 and abs(clip[1] - (line["end"] + 0.3 - max(line["start"] - 0.5, 0))) < 0.01, (clip, line)
    assert found["others"][0] == {"start": line["start"], "end": line["end"],
                                  "nemo": "hear_nemoのことば", "nemo_en": "译:hear_nemoのことば"}, found["others"]
    # Each caption's text and its translation, and its entry itself.
    assert status["others"] == (2 + 1) * len(status["lines"]), status["others"]
    assert [a[0] for a in asked] == ["hear_qwen"], asked
    assert found_again["others"] == found["others"], found_again
    # The translation is kept with the text, and not asked for again.
    assert translated_first and translated == translated_first, (translated_first, translated)
    srv.clear_dev_cache()


def test_the_others_are_translated_but_for_the_caption_s_own_text_and_what_fails():
    original = srv.translate_text, srv.DEV_OTHER_HEARERS
    asked, said = [], []

    def translate(text):
        asked.append(text)
        said.append(job.activity.labels())
        if text == "遅い":
            raise TimeoutError("took too long")
        return {"かな": "かなかな"}.get(text, f"译:{text}")

    span = (1.0, 2.0)
    line = {"ja": "雨だね。", "en": "下雨了", "start": 1.0, "end": 2.0}
    job = srv.PrefetchJob.__new__(srv.PrefetchJob)
    job.id, job.cache, job.caption_error = "t", None, None
    job.stop_event, job.paused, job.lines, job.others_kept = threading.Event(), threading.Event(), [line], {}
    job.activity = srv.Activity()
    srv.DEV_OTHER_HEARERS = [("a", ""), ("b", ""), ("c", ""), ("d", ""), ("e", "")]
    srv.translate_text = translate
    try:
        job.others = {span: {"a": "雨だね", "b": "遅い", "c": "かな", "d": "晴れ", "e": "晴れ"}}
        job._translate_others()
        versions = srv.with_versions([line], job.others)[0]["versions"]
    finally:
        srv.translate_text, srv.DEV_OTHER_HEARERS = original
    texts = job.others[span]
    assert texts["a_en"] == "下雨了", "the caption's own text is not asked about"
    assert "b_en" not in texts, "too slow, and it does not stop the rest"
    assert texts["c_en"] == "", "the Japanese again is no translation"
    assert texts["d_en"] == texts["e_en"] == "译:晴れ", texts
    assert asked == ["遅い", "かな", "晴れ"], asked
    # The status line names whose text is being translated.
    assert said == [["Translating b captions"], ["Translating c captions"], ["Translating d captions"]], said
    assert job.activity.labels() == []
    assert versions["a"] == {"ja": "雨だね", "en": "下雨了"} and versions["b"] == {"ja": "遅い", "en": ""}, versions


def test_a_production_job_cuts_its_captions_where_the_speaker_changes_then_has_them_heard_and_translated():
    cache = fresh_cache()
    original = (srv.speech_stretches, srv.hear_pieces, srv.run_devtool, srv.run_devtool_lines, srv.unload_ollama,
                srv.PRODUCTION_SPEECH_MODEL, srv.translate_text)
    asked = []
    # The speakers are told beside the captioning, as in a step job: the
    # captions can't all be made until DiariZen has begun.
    diarizing, beside = threading.Event(), []

    def heard(grid, audio, start, turns=None, within=None, **kwargs):
        pieces = grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)
        if turns and within:
            # Heard again with the speakers: cut where they change.
            a, b = pieces[0]
            return [{"ja": "ことば", "en": "words", "start": round(a, 2), "end": 2.0},
                    {"ja": "はい", "en": "yes", "start": 2.0, "end": round(b, 2)}]
        beside.append(diarizing.is_set())
        return [{"ja": "ことばはい", "en": "words yes", "start": round(a, 2), "end": round(b, 2)} for a, b in pieces]

    def tool(name, header, audio):
        asked.append(name)
        diarizing.set()
        return {"segments": [[1.0, 1.9, "S1"], [2.1, 2.9, "S2"]]}

    def other(name, header, audio, on_line):
        asked.append(name)
        for i, _ in enumerate(header["clips"]):
            on_line({"i": i, "text": f"{name}のことば"})

    srv.speech_stretches, srv.hear_pieces, srv.PRODUCTION_SPEECH_MODEL = (lambda audio, model=None: loud_stretches(audio)), heard, None
    srv.run_devtool, srv.run_devtool_lines, srv.unload_ollama = tool, other, lambda: asked.append("unload")
    srv.translate_text = lambda ja: asked.append(("translate", ja)) or f"译:{ja}"
    srv.DEV_SPEAKER_CUTS = True
    try:
        url = wav_file(noise_and_silence([(1, False), (2, True), (1, False)]))
        job = srv.PrefetchJob(url, "https://example.com/p", {}, 4.0)
        wait_for(job, "done")
        deadline = time.time() + 15
        while time.time() < deadline and not job.others_done:
            time.sleep(0.1)
        status, found = job.status(), job.findings()
    finally:
        (srv.speech_stretches, srv.hear_pieces, srv.run_devtool, srv.run_devtool_lines, srv.unload_ollama,
         srv.PRODUCTION_SPEECH_MODEL, srv.translate_text) = original
        srv.DEV_SPEAKER_CUTS = False
    # The line as first made, then the two it was cut into, which take its place.
    assert [l["ja"] for l in status["lines"]] == ["ことばはい", "ことば", "はい"], status["lines"]
    assert [l["ja"] for l in job.lines] == ["ことば", "はい"], job.lines
    # The speakers, then nemo and qwen once
    # each over the captions as cut, then their text translated, the same
    # text once; no VibeVoice, and the translator never let go.
    assert asked == ["diarize", "hear_nemo", "hear_qwen", ("translate", "hear_nemoのことば"),
                     ("translate", "hear_qwenのことば")], asked
    assert [(o["nemo"], o["nemo_en"], o["qwen_en"]) for o in found["others"]] == [
        ("hear_nemoのことば", "译:hear_nemoのことば", "译:hear_qwenのことば")] * 2, found["others"]
    assert status["captions"] == "done", status
    assert beside and not any(beside), "DiariZen waits for the captions over its stretch, which come first"
    assert found["speakers"], "the speakers are told, for the timeline"
    assert not os.listdir(cache), "a production job keeps nothing"


def test_a_long_video_s_speaker_cuts_and_other_recognizers_go_a_section_at_a_time_behind_the_captions():
    original = (srv.speech_stretches, srv.hear_pieces, srv.choose_batch, srv.run_devtool, srv.run_devtool_lines,
                srv.translate_text, srv.sound_events, srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL)
    asked = []
    # The captions past the third section wait for the others to begin on
    # the first: they must not need all the captions made.
    others_began, waited = threading.Event(), []
    # The job's status while a caption is heard again to be cut: the bar
    # shows the section under way, not only each section once it is done.
    jobs, while_cut = [], []

    def heard(grid, audio, start, turns=None, within=None, **kwargs):
        if start >= 3.9 and not within:
            waited.append(others_began.wait(10))
        pieces = grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)
        if within:
            if jobs:
                while_cut.append(jobs[0].status())
            a, b = pieces[0]
            return [{"ja": "ことば", "en": "words", "start": round(a, 2), "end": round((a + b) / 2, 2)},
                    {"ja": "はい", "en": "yes", "start": round((a + b) / 2, 2), "end": round(b, 2)}]
        return [{"ja": "ことばはい", "en": "words yes", "start": round(a, 2), "end": round(b, 2)} for a, b in pieces]

    def tool(name, header, audio):
        if name != "diarize":
            return _not_set_up(name, header, audio)
        asked.append((name, round(audio.size / srv.SAMPLE_RATE)))
        # Two voices in the speech of the second section only (3-3.9 s of
        # the video), told on its own clock.
        second = sum(1 for a in asked if a[0] == "diarize") == 2
        return {"segments": [[1.0, 1.45, "S1"], [1.45, 1.9, "S2"]] if second else []}

    def other(name, header, audio, on_line):
        asked.append((name, len(header["clips"])))
        others_began.set()
        for i, _ in enumerate(header["clips"]):
            on_line({"i": i, "text": f"{name}のことば"})

    srv.speech_stretches, srv.hear_pieces = (lambda audio, model=None: loud_stretches(audio)), heard
    # Batches of two seconds, each ending in a silence.
    srv.choose_batch = lambda speech, length, more, capped=False: (2.0, "test") if length >= 2.0 else (
        None if more else (length, "end of the audio"))
    srv.run_devtool, srv.run_devtool_lines = tool, other
    srv.translate_text = lambda ja: f"译:{ja}"
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    srv.DEV_CAPTIONS, srv.DEV_SPEAKER_CUTS, srv.SECTION_SECONDS, srv.SECTION_TAIL = True, True, 2.0, 0.5
    try:
        url = wav_file(noise_and_silence([(1, False), (0.9, True), (0.1, False)] * 3 + [(1, False)]))
        job = srv.start_prefetch(url, "https://example.com/long", {}, 7.0, step="speech", keep=False)
        jobs.append(job)
        deadline = time.time() + 30
        while time.time() < deadline and not job.others_done:
            time.sleep(0.1)
        status = job.status()
        job.stop()
    finally:
        (srv.speech_stretches, srv.hear_pieces, srv.choose_batch, srv.run_devtool, srv.run_devtool_lines,
         srv.translate_text, srv.sound_events, srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL) = original
        srv.DEV_SPEAKER_CUTS = False
    assert waited and all(waited), "the others began before the captions were all made"
    # Sections end at the batches' edges, the last running to the end.
    assert [(round(a), b if b == float("inf") else round(b)) for a, b in job.sections] == [
        (0, 2), (2, 4), (4, 6), (6, float("inf"))], job.sections
    # The whole audio was in at once, yet the speakers were told a section
    # at a time behind the captions, never more (DiariZen's memory grows
    # with the audio); the others heard each section's captions by themselves.
    assert [a for a in asked if a[0] == "diarize"] == [("diarize", 2)] * 3 + [("diarize", 1)], asked
    nemo = [a[1] for a in asked if a[0] == "hear_nemo"]
    assert len(nemo) == 4 and nemo[1] == 2, asked
    # The caption of the second section was cut where the voice changed,
    # before the others heard it.
    assert [l["ja"] for l in job.lines][:4] == ["ことばはい", "ことば", "はい", "ことばはい"], job.lines
    assert status["captions"] == "done" and status["speakers"] and status["spoken"] >= 6.9 and status["cut"] >= 6.9, status
    # Cut while the second section (2-4 s) was under way: striped there,
    # cut up to its start; once all are cut, nothing is under way.
    assert while_cut, "no caption was heard again with the job's status read"
    assert [round(x) for x in while_cut[0]["cutting"]] == [2, 4], while_cut[0]
    assert 1.9 <= while_cut[0]["cut"] < 3.0, while_cut[0]
    assert status["cutting"] is None, status
    assert status["others_ready"] and status["others"] == (2 * 2 + 1) * len(job.lines), status


def test_played_ahead_of_the_captions_they_go_on_from_there_and_come_back_for_what_they_passed():
    original = (srv.speech_stretches, srv.hear_pieces, srv.choose_batch, srv.run_devtool, srv.run_devtool_lines,
                srv.translate_text, srv.sound_events, srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL,
                srv.JUMP_AHEAD, srv.JUMP_LEAD)
    batches, told = [], []
    # The first batch is heard only once the video has been played ahead.
    played = threading.Event()

    def heard(grid, audio, start, turns=None, within=None, **kwargs):
        if not within:
            batches.append(round(start, 2))
            played.wait(10)
        return [{"ja": "ことば", "en": "words", "start": round(a, 2), "end": round(b, 2)}
                for a, b in grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)]

    def tool(name, header, audio):
        if name != "diarize":
            return _not_set_up(name, header, audio)
        told.append(round(audio.size / srv.SAMPLE_RATE))
        return {"segments": []}

    srv.speech_stretches, srv.hear_pieces = (lambda audio, model=None: loud_stretches(audio)), heard
    srv.choose_batch = lambda speech, length, more, capped=False: (2.0, "test") if length >= 2.0 else (
        None if more else (length, "end of the audio"))
    srv.run_devtool = tool
    srv.run_devtool_lines = lambda name, header, audio, on_line: None
    srv.translate_text = lambda ja: f"译:{ja}"
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL = True, 2.0, 0.5
    srv.JUMP_AHEAD, srv.JUMP_LEAD = 2.0, 0.0
    try:
        url = wav_file(noise_and_silence([(1, False), (0.9, True), (0.1, False)] * 4 + [(1, False)]))
        job = srv.start_prefetch(url, "https://example.com/played-ahead", {}, 9.0, step="speech", keep=False)
        deadline = time.time() + 20
        while time.time() < deadline and not (job.fetch_done and batches):
            time.sleep(0.05)
        # Not where the captions are about to be, nor past the audio.
        assert not job.jump(1.0) and not job.jump(20.0)
        assert job.jump(4.0)
        played.set()
        deadline = time.time() + 30
        while time.time() < deadline and not (job.others_done and job.status()["speakers"]):
            time.sleep(0.1)
        status = job.status()
        # All made: no more stretches.
        assert not job.jump(6.0)
        job.stop()
    finally:
        (srv.speech_stretches, srv.hear_pieces, srv.choose_batch, srv.run_devtool, srv.run_devtool_lines,
         srv.translate_text, srv.sound_events, srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL,
         srv.JUMP_AHEAD, srv.JUMP_LEAD) = original
    # The batch being heard was finished; then the captions went on from
    # where the video was played to the end, and came back for the rest.
    assert batches == [0.0, 4.0, 6.0, 8.0, 2.0], batches
    assert [(s["start"], s["end"]) for s in status["stretches"]] == [(0.0, 4.0), (4.0, None)], status["stretches"]
    assert all(s["ready"] == s["spoken"] == s["cut"] == (s["end"] or 9.0) for s in status["stretches"]), status
    # The captions in the order of the video, each heard once.
    assert [l["start"] for l in job.lines] == sorted(l["start"] for l in job.lines), job.lines
    assert len(job.lines) == 5 and len({l["start"] for l in job.lines}) == 5, job.lines
    # The speakers and the cuts a section at a time in each stretch, with
    # nothing passed over and nothing twice.
    assert sum(told) == 9 and max(told) <= 2, told
    sections = sorted(job.sections)
    assert sections[0][0] == 0.0 and sections[-1][1] == float("inf"), sections
    assert all(a[1] == b[0] for a, b in zip(sections, sections[1:])), sections
    assert status["captions"] == "done" and status["speakers"], status


def test_the_video_played_past_the_audio_fetched_they_go_on_from_there_once_it_is_fetched():
    original = (srv.speech_stretches, srv.hear_pieces, srv.choose_batch, srv.run_devtool, srv.run_devtool_lines,
                srv.translate_text, srv.sound_events, srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL,
                srv.JUMP_AHEAD, srv.JUMP_LEAD)
    batches = []

    def heard(grid, audio, start, turns=None, within=None, **kwargs):
        if not within:
            batches.append(round(start, 2))
        return [{"ja": "ことば", "en": "words", "start": round(a, 2), "end": round(b, 2)}
                for a, b in grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)]

    srv.speech_stretches, srv.hear_pieces = (lambda audio, model=None: loud_stretches(audio)), heard
    srv.choose_batch = lambda speech, length, more, capped=False: (2.0, "test") if length >= 2.0 else (
        None if more else (length, "end of the audio"))
    srv.run_devtool = lambda name, header, audio: {"segments": []} if name == "diarize" else _not_set_up(name, header, audio)
    srv.run_devtool_lines = lambda name, header, audio, on_line: None
    srv.translate_text = lambda ja: f"译:{ja}"
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL = True, 2.0, 0.5
    srv.JUMP_AHEAD, srv.JUMP_LEAD = 0.5, 0.0
    samples = noise_and_silence([(1, False), (0.9, True), (0.1, False)] * 4 + [(1, False)])
    # A second of audio a second, as a video fetched at playback pace.
    job = srv.start_prefetch(slow_wav_file(samples, srv.SAMPLE_RATE * 2), "https://example.com/played-past",
                             {}, 9.0, step="speech", keep=False)
    try:
        deadline = time.time() + 10
        while time.time() < deadline and job.fetched < 1:
            time.sleep(0.05)
        # Not yet: the place is kept, the captions go on as they were.
        assert job.fetched < 6 and not job.jump(7.0)
        assert job.jump_to is None and job.play_at == 7.0 and len(job.stretches) == 1
        # Said again every few seconds by the app: the same place, kept.
        assert not job.jump(7.0) and job.play_at == 7.0
        deadline = time.time() + 40
        while time.time() < deadline and not (job.others_done and job.status()["speakers"]):
            time.sleep(0.1)
        status = job.status()
    finally:
        job.stop()
        (srv.speech_stretches, srv.hear_pieces, srv.choose_batch, srv.run_devtool, srv.run_devtool_lines,
         srv.translate_text, srv.sound_events, srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL,
         srv.JUMP_AHEAD, srv.JUMP_LEAD) = original
    # Once the audio came to where the video was played, the captions went
    # on from there, unasked, and came back for what they passed over.
    assert job.play_at is None
    assert [(s["start"], s["end"]) for s in status["stretches"]] == [(0.0, 7.0), (7.0, None)], status["stretches"]
    assert 7.0 in batches and len(batches) == len(set(batches)), batches
    assert [l["start"] for l in job.lines] == sorted(l["start"] for l in job.lines), job.lines
    assert len({l["start"] for l in job.lines}) == len(job.lines), job.lines
    assert status["captions"] == "done" and status["speakers"], status


def test_played_back_in_a_stretch_left_for_another_its_captions_go_on_first():
    job = srv.PrefetchJob.__new__(srv.PrefetchJob)
    job.id, job.clock, job.offset = "t", None, 0.0
    job.audio, job.audio_lock = np.zeros(srv.SAMPLE_RATE * 600, dtype=np.float32), threading.Lock()
    job.captions_kept = job.heard_all = job.fetch_done = False
    job.caption_error, job.state, job.stop_event = None, "running", threading.Event()
    job.stretch_lock = threading.Lock()
    first, ahead = srv.Stretch(0.0, 300.0), srv.Stretch(300.0)
    first.ready, ahead.ready = 100.0, 400.0
    job.stretches, job.focus = [first, ahead], ahead
    job.jump_to = job.play_at = job.jump_refused = job.jumped_at = job.jumped_from = None
    job.jump_made = job.jump_sent = False
    # Just past the captions of the stretch being worked on: nothing to do.
    assert not job.jump(405.0) and job.jump_to is None
    # Just past those of the one left behind: it is worked on first.
    assert job.jump(105.0)
    job._take_jump()
    assert job.focus is first and len(job.stretches) == 2
    # Captioned already: nothing.
    assert not job.jump(50.0) and not job.jump(350.0)


def test_the_idle_timeout_is_counted_from_when_the_server_is_ready_not_from_when_it_began_to_load():
    original = srv._last_request_at
    try:
        # As after two minutes of loading the models with no request yet.
        srv._last_request_at = time.time() - 120
        srv.start_idle_watchdog(3600)
        assert time.time() - srv._last_request_at < 5, srv._last_request_at
    finally:
        srv._last_request_at = original


def slow_wav_file(samples, rate):
    """`samples` as a WAV file served over HTTP at `rate` bytes a second,
    like a video fetched at playback pace."""
    import io
    import wave
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(srv.SAMPLE_RATE)
        w.writeframes((np.clip(samples, -1, 1) * 32767).astype(np.int16).tobytes())
    data = out.getvalue()

    class Slow(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "audio/wav")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            for i in range(0, len(data), 4096):
                self.wfile.write(data[i:i + 4096])
                time.sleep(4096 / rate)

    server = ThreadingHTTPServer(("127.0.0.1", 0), Slow)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{server.server_address[1]}/slow.wav"


def speakers_of_a_long_video(url, diarize):
    """Runs a 7 s step job in sections of 2 s with `diarize` for DiariZen;
    the lengths of audio it was given, and the job's status at the end."""
    original = (srv.speech_stretches, srv.hear_pieces, srv.choose_batch, srv.run_devtool, srv.run_devtool_lines,
                srv.translate_text, srv.sound_events, srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL)
    told = []

    def heard(grid, audio, start, turns=None, within=None, **kwargs):
        return [{"ja": "ことば", "en": "words", "start": round(a, 2), "end": round(b, 2)}
                for a, b in grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)]

    def tool(name, header, audio):
        if name != "diarize":
            return _not_set_up(name, header, audio)
        told.append(round(audio.size / srv.SAMPLE_RATE))
        return diarize(job, audio)

    srv.speech_stretches, srv.hear_pieces = (lambda audio, model=None: loud_stretches(audio)), heard
    srv.choose_batch = lambda speech, length, more, capped=False: (2.0, "test") if length >= 2.0 else (
        None if more else (length, "end of the audio"))
    srv.run_devtool = tool
    srv.run_devtool_lines = lambda name, header, audio, on_line: None
    srv.translate_text = lambda ja: f"译:{ja}"
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL = True, 2.0, 0.5
    job = None
    try:
        job = srv.start_prefetch(url, "https://example.com/long-speakers", {}, 7.0, step="speech", keep=False)
        deadline = time.time() + 40
        while time.time() < deadline and not job.status()["speakers"]:
            time.sleep(0.1)
        status = job.status()
        job.stop()
    finally:
        (srv.speech_stretches, srv.hear_pieces, srv.choose_batch, srv.run_devtool, srv.run_devtool_lines,
         srv.translate_text, srv.sound_events, srv.DEV_CAPTIONS, srv.SECTION_SECONDS, srv.SECTION_TAIL) = original
    return told, status


def test_the_speakers_past_the_first_section_are_told_when_the_fetch_ends_while_it_is_being_told():
    samples = noise_and_silence([(1, False), (0.9, True), (0.1, False)] * 3 + [(1, False)])
    # 2 s of audio take a second to come; DiariZen on the first section
    # holds on until all of it is in.
    url = slow_wav_file(samples, 2 * srv.SAMPLE_RATE * 2)

    def diarize(job, audio):
        deadline = time.time() + 10
        while not job.fetch_done and time.time() < deadline:
            time.sleep(0.05)
        return {"segments": [[0.0, 0.5, "S1"]]}

    told, status = speakers_of_a_long_video(url, diarize)
    assert told[0] == 2 and sum(told) == 7, told
    assert status["speakers"] and status["spoken"] >= 6.9, status


def test_a_video_all_in_at_once_has_its_speakers_told_a_section_at_a_time():
    url = wav_file(noise_and_silence([(1, False), (0.9, True), (0.1, False)] * 3 + [(1, False)]))

    def diarize(job, audio):
        if audio.size > 3 * srv.SAMPLE_RATE:
            raise RuntimeError("diarize failed: MemoryError: batch_size ( 8) is probably too large")
        return {"segments": [[0.0, 0.5, "S1"]]}

    told, status = speakers_of_a_long_video(url, diarize)
    # Never all of it at once, which runs DiariZen out of memory: sections
    # ending at the captions' batches, the last running to the end.
    assert told == [2, 2, 2, 1], told
    assert status["speakers"] and status["spoken"] >= 6.9, status


def test_a_job_fails_when_the_translator_is_out_of_reach():
    original = srv.speech_stretches, srv.hear_pieces

    def heard(grid, audio, start, **kwargs):
        raise srv.TranslatorDown("the translator (ollama qwen3.5:9b) is out of reach")

    srv.speech_stretches, srv.hear_pieces = (lambda audio, model=None: loud_stretches(audio)), heard
    try:
        url = wav_file(noise_and_silence([(1, False), (2, True), (1, False)]))
        job = srv.PrefetchJob(url, "https://example.com/untranslated", {}, 4.0)
        wait_for(job, "failed")
    finally:
        srv.speech_stretches, srv.hear_pieces = original
    assert "out of reach" in job.status()["error"], job.status()


def test_a_paused_production_job_runs_nothing_until_it_is_resumed_and_then_goes_on():
    original = (srv.speech_stretches, srv.hear_pieces, srv.run_devtool, srv.run_devtool_lines, srv.translate_text)
    asked = []

    def heard(grid, audio, start, turns=None, within=None, **kwargs):
        asked.append("k2")
        pieces = grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)
        return [{"ja": "ことば", "en": "words", "start": round(a, 2), "end": round(b, 2)} for a, b in pieces]

    def other(name, header, audio, on_line):
        asked.append(name)
        for i, _ in enumerate(header["clips"]):
            on_line({"i": i, "text": f"{name}のことば"})

    srv.speech_stretches, srv.hear_pieces = (lambda audio, model=None: loud_stretches(audio)), heard
    srv.run_devtool = lambda name, header, audio: asked.append(name) or {"segments": [[1.0, 2.9, "S1"]]}
    srv.run_devtool_lines, srv.translate_text = other, lambda ja: asked.append("translate") or "译"
    try:
        url = wav_file(noise_and_silence([(1, False), (2, True), (1, False)]))
        job = srv.PrefetchJob(url, "https://example.com/held", {}, 4.0)
        # Stop in Incognito: held at once, the audio still fetched.
        job.paused.set()
        deadline = time.time() + 15
        while not job.fetch_done and time.time() < deadline:
            time.sleep(0.05)
        time.sleep(1.5)
        held = list(asked)
        assert job.status()["state"] == "paused", job.status()
        # Start again: it goes on from where it was, to the end.
        job.paused.clear()
        wait_for(job, "done")
        while time.time() < deadline and not job.others_done:
            time.sleep(0.1)
    finally:
        (srv.speech_stretches, srv.hear_pieces, srv.run_devtool, srv.run_devtool_lines,
         srv.translate_text) = original
    assert job.fetch_done, "the audio came in while it was held"
    assert held == [], held
    assert asked[0] in ("k2", "diarize") and {"k2", "diarize", "hear_nemo", "hear_qwen", "translate"} <= set(asked), asked
    assert [l["ja"] for l in job.lines] == ["ことば"], job.lines


def test_a_step_job_s_captions_come_at_once_and_are_cut_and_kept_when_the_speakers_are_told():
    fresh_cache()
    original = srv.speech_stretches, srv.hear_pieces, srv.run_devtool, srv.DEV_CAPTIONS, srv.sound_events
    speakers = threading.Event()

    def heard(grid, audio, start, turns=None, within=None, **kwargs):
        pieces = grid.pieces(start, start + audio.size / srv.SAMPLE_RATE)
        if within:
            a, b = pieces[0]
            return [{"ja": "ことば", "en": "words", "start": round(a, 2), "end": 2.0},
                    {"ja": "はい", "en": "yes", "start": 2.0, "end": round(b, 2)}]
        return [{"ja": "ことばはい", "en": "words yes", "start": round(a, 2), "end": round(b, 2)} for a, b in pieces]

    def tool(name, header, audio):
        if name != "diarize":
            raise RuntimeError(f"{name} is not set up")
        speakers.wait(15)
        return {"segments": [[1.0, 1.9, "S1"], [2.1, 2.9, "S2"]]}

    srv.speech_stretches, srv.hear_pieces, srv.run_devtool = (lambda audio, model=None: loud_stretches(audio)), heard, tool
    srv.DEV_CAPTIONS, srv.DEV_SPEAKER_CUTS = True, True
    srv.sound_events = lambda audio: {"singing": [], "music": []}
    try:
        url = wav_file(noise_and_silence([(1, False), (2, True), (1, False)]))
        job = srv.PrefetchJob(url, "https://example.com/first", {}, 4.0, step="speech")
        deadline = time.time() + 15
        while not job.lines and time.time() < deadline:
            time.sleep(0.05)
        # Made while the speakers are still being told, and not done yet.
        assert [l["ja"] for l in job.lines] == ["ことばはい"], job.lines
        time.sleep(0.5)
        assert job.status()["captions"] == "running", "kept only once cut"
        assert job.cache.load_findings("captions-speech") is None
        speakers.set()
        while not job.captioned and time.time() < deadline:
            time.sleep(0.05)
        status = job.status()
    finally:
        speakers.set()
        srv.speech_stretches, srv.hear_pieces, srv.run_devtool, srv.DEV_CAPTIONS, srv.sound_events = original
        srv.DEV_SPEAKER_CUTS = False
    assert status["captions"] == "done", status
    assert [l["ja"] for l in status["lines"]] == ["ことばはい", "ことば", "はい"], status["lines"]
    assert [l["ja"] for l in job.cache.load_findings("captions-speech")["lines"]] == ["ことば", "はい"]


def test_a_server_s_temporary_files_are_erased_at_its_exit_and_by_the_next_after_a_crash():
    tmp = tempfile.gettempdir()
    mine, gone, running = os.getpid(), 999999999, os.getppid()
    names = [f"livetrans-clock-{mine}-a.crc", f"mat-debug-{mine}.log", f"livetrans-clock-{gone}-b.crc",
             f"mat-debug-{gone}.log", "livetrans-clock-0f1e2d.crc", f"livetrans-clock-{running}-c.crc"]
    for name in names:
        open(os.path.join(tmp, name), "w").close()
    try:
        assert srv.erase_temp_traces(mine) == 2
        assert not os.path.exists(os.path.join(tmp, names[0])) and not os.path.exists(os.path.join(tmp, names[1]))
        # At the next start: a server no longer running, and a clock named
        # before the process id was; not a running server's.
        srv.erase_temp_traces()
        assert [n for n in names if os.path.exists(os.path.join(tmp, n))] == [names[5]]
    finally:
        for name in names:
            try:
                os.remove(os.path.join(tmp, name))
            except OSError:
                pass


def test_the_official_subtitles_of_a_page_are_found_by_its_index():
    folder = tempfile.mkdtemp()
    os.makedirs(os.path.join(folder, "site", "ep1"))
    with open(os.path.join(folder, "index.json"), "w") as f:
        json.dump({"https://example.com/play/1.html": "site/ep1"}, f)
    with open(os.path.join(folder, "site", "ep1", "subtitles.tsv"), "w", encoding="utf-8") as f:
        f.write("index\tstart\tend\ttext\n0\t1.5\t3.0\t-\n1\t4.0\t6.5\t今天下雨了\n2\t7.0\t9.0\t(credits)\n")
    kept = srv.REFERENCE_DIR
    srv.REFERENCE_DIR = folder
    try:
        assert srv.reference_lines("https://example.com/play/1.html?from=list") == [{"start": 4.0, "end": 6.5, "text": "今天下雨了"}]
        assert srv.reference_lines("https://example.com/play/2.html") is None
    finally:
        srv.REFERENCE_DIR = kept

def test_a_dev_job_is_timed_on_the_video_s_clock_and_its_cache_keeps_it():
    fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = lambda audio, model=None: loud_stretches(audio)
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        first = srv.PrefetchJob(url, "https://example.com/clock", {}, 3.0, step="speech")
        wait_for(first, "done")
        assert first.clock and first.clock.at, "the fetch timed its packets"
        kept = srv.DevCache("https://example.com/clock", url).load_audio()
        assert kept and kept[2]["at"] == first.clock.at, "the cache keeps the clock"
        again = srv.PrefetchJob(url + ".gone", "https://example.com/clock", {}, 3.0, step="speech")
        wait_for(again, "done", seconds=5)
        assert again.cached and again.clock.at == first.clock.at
        # Audio kept with no clock (by an older server) is fetched again.
        older = srv.DevCache("https://example.com/older", url)
        older.save_audio(srv.np.zeros(3 * srv.SAMPLE_RATE, srv.np.float32), 3.0)
        assert older.load_audio() is None
    finally:
        srv.speech_stretches = original
    srv.clear_dev_cache()

def test_a_failed_fetch_falls_back_to_audio_kept_without_a_clock():
    fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = lambda audio, model=None: loud_stretches(audio)
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        kept = srv.DevCache("https://example.com/stale", url)
        kept.save_audio(noise_and_silence([(1, False), (1, True), (1, False)]), 3.0)
        job = srv.PrefetchJob(url + ".gone", "https://example.com/stale", {}, 3.0, step="speech")
        wait_for(job, "done", seconds=10)
        assert job.cached and job.clock is None and job.speech == [(1.0, 2.0)], (job.cached, job.speech)
    finally:
        srv.speech_stretches = original
    srv.clear_dev_cache()


def test_a_short_clip_kept_for_a_page_gives_way_to_the_longer_video():
    # A page played a 2-second clip before its 6-second video, in the same
    # player: the job begun over the clip kept it as the page's.
    fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = lambda audio, model=None: loud_stretches(audio)
    try:
        page = "https://example.com/watch/clip-first"
        clip = wav_file(noise_and_silence([(1, True), (1, False)]))
        video = wav_file(noise_and_silence([(2, False), (3, True), (1, False)]))
        first = srv.PrefetchJob(clip, page, {}, 2.0, step="speech")
        wait_for(first, "done")
        assert first.speech == [(0.0, 1.0)] and first.cache.audio_seconds() == 2.0, first.speech
        # The video's job is not given the clip's audio or what was found
        # over it: the video is fetched, and kept in the clip's place.
        second = srv.PrefetchJob(video, page, {}, 6.0, step="speech")
        wait_for(second, "done")
        assert not second.cached and second.speech == [(2.0, 5.0)], (second.cached, second.speech)
        assert second.cache.audio_seconds() == 6.0
        # Opened again with the clip playing first: the job is the kept
        # video's, its length too, and the clip is not fetched over it.
        again = srv.PrefetchJob(clip, page, {}, 2.0, step="speech")
        wait_for(again, "done")
        assert again.cached and again.duration == 6.0 and again.speech == [(2.0, 5.0)], (again.duration, again.speech)
        assert again.cache.audio_seconds() == 6.0
    finally:
        srv.speech_stretches = original
    srv.clear_dev_cache()


def resetting(url, resets):
    """A link that sends on to `url`, after resetting its first `resets`
    connections; and the count of the connections made to it."""
    import socket
    import struct

    front = socket.socket()
    front.bind(("127.0.0.1", 0))
    front.listen()
    made = []

    def serve():
        while True:
            connection, _ = front.accept()
            made.append(connection)
            if len(made) <= resets:
                # Closed with nothing waited for: the other end gets a reset.
                connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            else:
                connection.recv(4096)
                connection.sendall(f"HTTP/1.1 302 Found\r\nLocation: {url}\r\nContent-Length: 0\r\n"
                                   "Connection: close\r\n\r\n".encode())
            connection.close()

    threading.Thread(target=serve, daemon=True).start()
    return f"http://127.0.0.1:{front.getsockname()[1]}/clip", made


def test_a_link_that_resets_the_first_connections_is_tried_again():
    fresh_cache()
    original = srv.speech_stretches
    srv.speech_stretches = lambda audio, model=None: loud_stretches(audio)
    try:
        url = wav_file(noise_and_silence([(1, False), (1, True), (1, False)]))
        link, made = resetting(url, 2)
        job = srv.PrefetchJob(link, "https://example.com/reset-twice", {}, 3.0, step="speech")
        wait_for(job, "done", seconds=20)
        assert job.speech == [(1.0, 2.0)] and len(made) > 2, (job.speech, len(made))
        # One that goes on resetting is given up on, and said.
        link, made = resetting(url, 100)
        job = srv.PrefetchJob(link, "https://example.com/reset-always", {}, 3.0, step="speech")
        wait_for(job, "failed", seconds=20)
        assert "Connection reset by peer" in job.error and len(made) > 1, (job.error, len(made))
    finally:
        srv.speech_stretches = original
    srv.clear_dev_cache()


def test_a_job_says_what_it_is_busy_with_right_now():
    fresh_cache()
    original = srv.speech_stretches, srv.run_devtool
    srv.speech_stretches = loud_stretches
    let_go = threading.Event()

    def tool(name, header, audio):
        if name != "diarize":
            return _not_set_up(name, header, audio)
        let_go.wait(10)
        return {"segments": [[1.0, 2.0, "S1"]]}

    srv.run_devtool = tool
    try:
        url = wav_file(noise_and_silence([(1, False), (2, True)]))
        job = srv.PrefetchJob(url, "https://example.com/busy", {}, 3.0, step="speech")
        # (Polled: a job of an earlier test may be the one let into the tool.)
        deadline = time.time() + 15
        while "Speaker detection" not in job.status()["running"] and time.time() < deadline:
            time.sleep(0.05)
        assert "Speaker detection" in job.status()["running"], job.status()["running"]
        let_go.set()
        deadline = time.time() + 15
        while (job.speakers is None or job.status()["running"]) and time.time() < deadline:
            time.sleep(0.1)
        assert job.status()["running"] == [], job.status()["running"]
    finally:
        let_go.set()
        srv.speech_stretches, srv.run_devtool = original
    srv.clear_dev_cache()


def test_the_innermost_work_names_a_thread_s_activity_in_the_order_begun():
    activity = srv.Activity()
    inside, done = threading.Event(), threading.Event()

    def other():
        with activity.doing("Audio download"):
            inside.set()
            done.wait(5)

    with activity.doing("k2 captioning"):
        thread = threading.Thread(target=other)
        thread.start()
        assert inside.wait(5)
        assert activity.labels() == ["k2 captioning", "Audio download"]
        with srv.doing("Translating k2 captions"):
            assert activity.labels() == ["Translating k2 captions", "Audio download"]
        assert activity.labels() == ["k2 captioning", "Audio download"]
        done.set()
        thread.join()
        assert activity.labels() == ["k2 captioning"]
    assert activity.labels() == []
    with srv.doing("outside any job"):
        assert activity.labels() == []


if __name__ == "__main__":
    for name, test in list(globals().items()):
        if name.startswith("test_"):
            test()
            print(f"ok {name}")
