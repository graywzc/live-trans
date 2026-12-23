"""The three recognizers heard as equals, with each of them stood in for:
run with the server's Python, `python test_equal.py`. The sentences are
invented, and in kana, so each reads as it is written."""
import os
import stat
import sys
import tempfile
import threading

import numpy as np

import asr_server as srv


def _no_translator(*args, **kwargs):
    raise RuntimeError("no translator in these tests")


srv._ollama_generate = _no_translator
# As if each batch took too long: left untranslated, the captions go on.
srv.translate_ollama = lambda segments: None
SR = srv.SAMPLE_RATE


def silence(seconds):
    return np.zeros(int(seconds * SR), dtype=np.float32)


def heard(**versions):
    """A clip as hear_equally gives it: each version's characters spread
    over 0-1 s, read as written."""
    clip = {"versions": {}, "readings": {}}
    for name, text in versions.items():
        chars = srv._chars_of(text)
        step = 1.0 / max(len(chars), 1)
        clip["versions"][name] = [[c, k * step, (k + 1) * step, end] for k, (c, end) in enumerate(chars)]
        clip["readings"][name] = [c for c, _ in chars]
    return clip


def test_the_caption_is_the_version_nearest_the_others_and_two_must_agree():
    # k2 heard a word wrong; nemo and qwen agree, and nemo wins the tie.
    assert srv.chosen(heard(k2="あめがふるね", nemo="あめがふるよね", qwen="あめがふるよね")) == "nemo"
    # qwen alone is nearest both others.
    assert srv.chosen(heard(k2="あめがふる", nemo="あめがふるよね", qwen="あめがふるよ")) == "qwen"
    # Only one heard it at all: no caption.
    assert srv.chosen(heard(qwen="ごしちょうありがとう")) is None
    # Two heard different things: no caption.
    assert srv.chosen(heard(k2="あ", qwen="ごしちょうありがとう")) is None
    # One disagreeing with two who agree is left out of the choice.
    assert srv.chosen(heard(k2="らららららら", nemo="あめがふる", qwen="あめがふる")) == "nemo"
    # With neither nemo nor qwen to be had, k2 alone.
    alone = heard(k2="あめ")
    alone["alone"] = True
    assert srv.chosen(alone) == "k2"


def test_a_word_a_cut_falls_inside_is_read_on_both_sides():
    # The aligner reads a word on its first character: cut after いくよ,
    # the second speaker's ねえ is still read, and two agree on it.
    clip = heard(nemo="いくよねえ", qwen="いくよねえ")
    for name in clip["readings"]:
        clip["readings"][name] = ["いくよねえ", "", "", "", ""]
    assert srv._reading(clip, "nemo") == "いくよねえ"
    assert srv._reading(clip, "nemo", 0.0, 0.6) == "いくよ"
    assert srv._reading(clip, "nemo", 0.6, 1.0) == "ねえ"
    agree, _ = srv._agreeing(clip, 0.6, 1.0)
    assert agree == {"nemo", "qwen"}


def test_the_words_are_the_chosen_ones_with_a_sentence_end_only_where_another_heard_one():
    clip = heard(k2="あめだねいくよ", nemo="あめだね。いくよ。", qwen="あめだねいくよ。")
    words, breaks = [], []
    names = srv.equal_words([clip, {}], words, breaks, began=0.0)
    assert names == ["nemo", None]
    text = "".join(w[0] for w in words)
    # nemo's end after だね is its alone; the one at the end qwen heard too.
    assert text == "あめだねいくよ。", text
    assert breaks == [(0, 0.0)]


def test_where_no_two_agree_k2_is_taken_before_the_others():
    words, breaks = [], []
    names = srv.equal_words([heard(k2="あ", qwen="ごしちょうありがとう")], words, breaks)
    assert names == ["k2"] and "".join(w[0] for w in words) == "あ"


class FakeRecognizers:
    """k2 by clip start, and nemo, qwen and the aligner as workers: each
    hears what `said` gives it for the clip starting nearest, and counts
    what it was asked."""

    def __init__(self, said):
        self.said = said  # {clip start: {"k2": text, "nemo": text, "qwen": text}}
        self.asked = []

    def text(self, name, a):
        start = min(self.said, key=lambda s: abs(s - a))
        return self.said[start].get(name, "")

    def run_reazon(self, audio, words=None, breaks=None, clips=None, vad=False, piece=None):
        for a, b in clips:
            self.asked.append(("k2", round(a, 2)))
            chars = self.text("k2", a)
            step = (b - a) / max(len(chars), 1)
            words.extend((c, a + k * step, a + (k + 1) * step) for k, c in enumerate(chars))
        return []

    def worker(self, name):
        fake = self

        class Worker:
            def available(self):
                return True

            def ask(self, header, audio, lines=True):
                if name == "align":
                    fake.asked.append(("align", len(header["pieces"])))
                    return {
                        "pieces": [[[k * p["length"] / max(len(p["words"]), 1), (k + 1) * p["length"] / max(len(p["words"]), 1)]
                                    for k in range(len(p["words"]))] for p in header["pieces"]],
                        "readings": [list(text) for text in header["read"]],
                    }
                fake.asked.append((name, len(header["clips"])))
                return [{"i": i, "text": fake.text(name, a)} for i, (a, b) in enumerate(header["clips"])]

        return Worker()

    def __enter__(self):
        self.saved = srv.run_reazon, dict(srv._workers)
        srv.run_reazon = self.run_reazon
        for key, name in (("hear_nemo", "nemo"), ("hear_qwen", "qwen"), ("align", "align")):
            srv._workers[key] = self.worker(name)
        return self

    def __exit__(self, *exc):
        srv.run_reazon, workers = self.saved
        srv._workers.clear()
        srv._workers.update(workers)


def test_a_sentence_k2_dropped_is_a_caption_and_one_only_qwen_heard_is_marked_unagreed():
    grid = srv.CutGrid()
    grid.add_speech([(0.0, 2.0), (3.0, 5.0), (6.0, 7.0)], 0.0, 8.0)
    said = {
        # k2 kept only the last words of the first clip.
        0.0: {"k2": "そうだね", "nemo": "きょうはあめがふりそうだね。", "qwen": "きょうはあめがふりそうだね"},
        3.0: {"k2": "かさをもっていこうか", "nemo": "かさをもっていこうか。", "qwen": "かさをもっていこうか"},
        # Over the music only qwen heard words.
        6.0: {"qwen": "ごしちょうありがとうございました"},
    }
    cache = {}
    with FakeRecognizers(said) as fake:
        lines = srv.hear_pieces(grid, silence(8.0), 0.0, beam_size=5, prompt="", heard=cache)
        first = list(fake.asked)
        # Heard again (a caption cut where the speaker changes), no one listens.
        again = srv.hear_pieces(grid, silence(8.0), 0.0, beam_size=5, prompt="", heard=cache)
        assert fake.asked == first, fake.asked
    # (nemo's full stops are its alone, so they are not kept.) What only
    # qwen heard is a line all the same, marked as no two agreeing on it.
    assert [line["ja"] for line in lines] == ["きょうはあめがふりそうだね", "かさをもっていこうか",
                                              "ごしちょうありがとうございました"], lines
    assert [line["heard_by"] for line in lines] == ["nemo", "nemo", "qwen"]
    assert [line.get("agreed", True) for line in lines] == [True, True, False]
    assert lines[0]["heard"] == {"k2": "そうだね", "qwen": "きょうはあめがふりそうだね"}, lines[0]["heard"]
    assert [line["ja"] for line in again] == [line["ja"] for line in lines]
    # Each heard the three clips once, at the same time.
    assert sorted(set(a[0] for a in first)) == ["align", "k2", "nemo", "qwen"], first
    assert ("nemo", 3) in first and ("qwen", 3) in first


def test_k2_s_lines_come_early_translated_on_their_own_cuts_and_are_not_translated_again():
    said = {
        0.0: {"k2": "そうだね", "nemo": "きょうはあめがふりそうだね。", "qwen": "きょうはあめがふりそうだね"},
        # k2's is nearest the other two here, so chosen.
        3.0: {"k2": "かさをもっていこうか", "nemo": "かさをもっていこうかな", "qwen": "かさをもっていこ"},
    }
    asked = []

    def translate(segments):
        asked.append(tuple(segments))
        return [(text, f"<{text}>") for text in segments]

    def early(lines):
        early.lines = lines

    def grid():
        grid = srv.CutGrid()
        grid.add_speech([(0.0, 2.0), (3.0, 5.0)], 0.0, 6.0)
        return grid

    saved = srv.translate_ollama, srv._ollama_ok, srv._translate_what_is_left
    srv.translate_ollama, srv._ollama_ok = translate, True
    srv._translate_what_is_left = lambda pairs: pairs
    try:
        with FakeRecognizers(said) as fake:
            with_early, without = grid(), grid()
            lines = srv.hear_pieces(with_early, silence(6.0), 0.0, beam_size=5, prompt="", heard={}, early=early)
            srv.hear_pieces(without, silence(6.0), 0.0, beam_size=5, prompt="", heard={})
            assert ("align", 6) in fake.asked
        # Per batch: k2's and the chosen lines over the first clip asked
        # once each, k2's over the second once, though chosen there too.
        first = list(asked)
        asked.clear()
        with FakeRecognizers({0.0: said[3.0]}):
            only = srv.CutGrid()
            only.add_speech([(0.0, 2.0)], 0.0, 3.0)
            srv.hear_pieces(only, silence(3.0), 0.0, beam_size=5, prompt="", heard={}, early=early)
    finally:
        srv.translate_ollama, srv._ollama_ok, srv._translate_what_is_left = saved
    assert [line["ja"] for line in early.lines] == ["かさをもっていこうか"], early.lines
    assert [line["en"] for line in early.lines] == ["<かさをもっていこうか>"]
    assert early.lines[0]["heard_by"] == "k2"
    assert asked == [("かさをもっていこうか",)], asked
    assert [line["ja"] for line in lines] == ["きょうはあめがふりそうだね", "かさをもっていこうか"]
    assert [line["en"] for line in lines] == ["<きょうはあめがふりそうだね>", "<かさをもっていこうか>"]
    # The early hearing's cuts were its own copy's.
    assert with_early.cuts == without.cuts and with_early.reasons == without.reasons
    assert first[0] == ("そうだね", "かさをもっていこうか"), first


def test_a_batch_sends_k2_s_lines_first_then_settles_them_with_its_own():
    job = srv.PrefetchJob.__new__(srv.PrefetchJob)
    job.id, job.offset, job.lines, job.feed, job.others = "test", 0.0, [], [], {}
    job.lines_lock, job.stop_event = threading.Lock(), threading.Event()
    job.grid, job.heard, job.equal, job.turns = srv.CutGrid(), {}, True, []
    job.jumped_from, job.jump_made, job.finding = None, False, 0.0
    job.looks, job.settled = [], []
    job._video = lambda seconds: seconds
    said = {0.0: {"k2": "あめだね", "nemo": "あめがふるね", "qwen": "あめがふるね"}}
    with FakeRecognizers(said):
        job._transcribe_batch(0.0, 3.0, silence(3.0), [(0.5, 2.5)], "the end")
    assert [(line["ja"], line.get("draft"), line.get("settles")) for line in job.feed] == [
        ("あめだね", True, None), ("", None, [0.0, 3.0]), ("あめがふるね", None, None)], job.feed
    # Only the batch's own lines are the job's captions.
    assert [line["ja"] for line in job.lines] == ["あめがふるね"]


def looking_job(seconds):
    """A job of `seconds` of audio played ahead to 103 s while the batch
    before is still heard, to look ahead in."""
    job = srv.PrefetchJob.__new__(srv.PrefetchJob)
    job.id, job.offset, job.clock, job.lines, job.feed, job.others = "test", 0.0, None, [], [], {}
    job.lines_lock, job.stretch_lock, job.audio_lock = threading.Lock(), threading.Lock(), threading.Lock()
    job.stop_event, job.paused, job.activity = threading.Event(), threading.Event(), srv.Activity()
    job.grid, job.heard, job.equal, job.turns = srv.CutGrid(), {}, True, []
    job.jumped_from, job.jump_made, job.finding, job.jumped_at = None, False, 0.0, None
    job.looks, job.settled, job.speech_model = [], [], None
    job.audio, job.fetch_done = silence(seconds), False
    job.jump_to, job.play_at, job.hearing = 100.0, None, True
    return job


def test_the_place_jumped_to_is_looked_at_by_k2_while_the_batch_before_is_heard():
    job = looking_job(200.0)
    # Speech 7-9 s and 10-18 s after the place, then more after a pause.
    saved = srv.speech_stretches
    srv.speech_stretches = lambda audio, model=None: [(7.0, 9.0), (10.0, 18.0), (19.0, 25.0)]
    try:
        # Not once the batches are free to go there themselves.
        job.hearing = False
        assert job._place_to_look() is None
        job.hearing = True
        assert job._place_to_look() == 100.0
        with FakeRecognizers({7.0: {"k2": "あめだね"}, 10.0: {"k2": "かさをもっていこう"}, 19.0: {"k2": "まだ"}}) as fake:
            job._look_at(100.0)
        assert not any(name in ("nemo", "qwen", "align") for name, _ in fake.asked), fake.asked
        # Its lines are drafts at the video's times, no captions of the
        # job's and no cuts of its grid.
        assert [(line["ja"], line["start"], line["draft"]) for line in job.feed] == [
            ("あめだね", 107.0, True), ("かさをもっていこう", 110.0, True)], job.feed
        assert not job.lines and not job.grid.cuts and not job.heard
        # Once only, until the video has played past it.
        assert job._place_to_look() is None
        job.jump_to = 117.0
        assert job._place_to_look() == 117.0
        # The batch there settles them.
        with FakeRecognizers({7.0: {"k2": "あめだね", "nemo": "あめがふるね", "qwen": "あめがふるね"}}):
            job._transcribe_batch(100.0, 109.5, silence(9.5), [(107.0, 109.0)], "the end")
        assert {"ja": "", "en": "", "settles": [100.0, 109.5]} in job.feed, job.feed
        # A look that ends after that puts no draft over its lines.
        job.feed.clear()
        with FakeRecognizers({7.0: {"k2": "あめだね"}, 10.0: {"k2": "かさをもっていこう"}}):
            job._look_at(100.0)
        assert [line["ja"] for line in job.feed] == ["かさをもっていこう"], job.feed
    finally:
        srv.speech_stretches = saved


def test_a_place_not_fetched_yet_is_looked_at_once_some_of_it_is():
    job = looking_job(105.0)
    job.jump_to, job.play_at = None, 103.0
    assert job._place_to_look() is None
    job.audio = silence(110.0)
    assert job._place_to_look() == 100.0


def test_a_change_of_speaker_is_cut_where_the_others_heard_it_when_k2_stretches_a_word():
    # One says あしたはどうかなあ (0-1.5 s), another うんいいよ (1.9-3 s). k2,
    # whose version is chosen, stretches な across the quiet and times
    # the last あ into the second turn; nemo and qwen, timed by the
    # aligner, end the first turn at 1.45 s.
    grid = srv.CutGrid()
    grid.add_speech([(0.0, 1.5), (1.9, 3.0)], 0.0, 3.5)
    (a, b), = grid.clips(0.0, 3.5)

    def spread(text, first, second):
        chars = list(text)
        cut = text.index("うん")
        times = [first[0] + k * (first[1] - first[0]) / cut for k in range(cut)]
        times += [second[0] + k * (second[1] - second[0]) / (len(chars) - cut) for k in range(len(chars) - cut)]
        ends = times[1:] + [second[1]]
        return [[c, t, min(e, t + 0.15), False] for c, t, e in zip(chars, times, ends)]

    k2 = [[c, k * 0.17, (k + 1) * 0.17, False] for k, c in enumerate("あしたはどうか")]
    k2 += [["な", 1.2, 1.8, False], ["あ", 1.95, 1.97, False]]
    k2 += [[c, 1.95 + k * 0.2, 2.15 + k * 0.2, False] for k, c in enumerate("うんいいよ")]
    versions = {"k2": k2, "nemo": spread("あしたはどうかなあうんいいよね", (0.0, 1.45), (2.0, 2.9)),
                "qwen": spread("あしたもどうかなあうんいいよ", (0.0, 1.45), (2.0, 2.9))}
    cache = {(round(a, 2), round(b, 2)): {"versions": versions, "readings": {
        name: [c for c, *_ in chars] for name, chars in versions.items()}, "alone": False}}
    turns = [(0.0, 1.5, "A"), (1.9, 3.0, "B")]
    lines = srv.hear_pieces(grid, silence(3.5), 0.0, beam_size=5, prompt="", turns=turns, heard=cache)
    assert [line["ja"] for line in lines] == ["あしたはどうかなあ", "うんいいよ"], lines
    assert [line["heard_by"] for line in lines] == ["k2", "k2"]


def test_a_first_character_the_aligner_puts_on_words_its_version_missed_goes_with_the_rest():
    # One says おはよう (0.2-1.0 s), another このまえはどうも (1.4-3.0 s).
    # qwen heard both, and k2 both with words wrong, so qwen's is chosen;
    # nemo only the second, and the aligner, which hears its こ nowhere,
    # puts it on the first speaker's words, a second before its の. The
    # こ goes with the second caption.
    grid = srv.CutGrid()
    grid.add_speech([(0.2, 1.0), (1.4, 3.0)], 0.0, 3.5)
    (a, b), = grid.clips(0.0, 3.5)
    second = [1.5 + 0.18 * k for k in range(8)]
    times = {"おはようこのまえはどうも": [0.25, 0.4, 0.6, 0.8] + second,
             "おはようただはどうも": [0.25, 0.4, 0.6, 0.8] + second[:2] + second[4:],
             "このまえはどうも": [0.3] + second[1:]}

    class Aligner:
        def available(self):
            return True

        def ask(self, header, audio, lines=True):
            return {"pieces": [[[t - a, t - a + 0.02] for t in times["".join(w[2] for w in p["words"])]]
                               for p in header["pieces"]],
                    "readings": [list(text) for text in header["read"]]}

    said = {a: {"k2": "おはようただはどうも", "nemo": "このまえはどうも", "qwen": "おはようこのまえはどうも"}}
    with FakeRecognizers(said):
        srv._workers["align"] = Aligner()
        clip, = srv.hear_equally(silence(3.5), [(a, b)], speech=grid.speech)
        assert [round(t, 2) for c, t, _, _ in clip["versions"]["nemo"][:2]] == [1.68, 1.68], clip["versions"]["nemo"]
        assert [round(t, 2) for c, t, _, _ in clip["versions"]["qwen"][:5]] == [0.25, 0.4, 0.6, 0.8, 1.5]
        lines = srv.hear_pieces(grid, silence(3.5), 0.0, beam_size=5, prompt="",
                                turns=[(0.2, 1.0, "A"), (1.4, 3.0, "B")], heard={})
    assert [line["ja"] for line in lines] == ["おはよう", "このまえはどうも"], lines


def test_a_stray_last_character_goes_with_the_rest_and_a_word_said_slowly_stays():
    speech = [(0.0, 1.0), (1.5, 3.0)]
    # The last character put on the next speaker's words, which this
    # version missed: back to just after the one before it.
    chars = [[c, 0.1 * k, 0.1 * k + 0.02, False] for k, c in enumerate("はれるかな")] + [["あ", 2.5, 2.52, False]]
    assert [round(c[1], 2) for c in srv._unstray(chars, speech)][-1] == 0.42
    # Characters a pause apart, with little speech between: left alone.
    chars = [["あ", 0.8, 0.82, False], ["め", 1.55, 1.57, False], ["だ", 1.7, 1.72, False]]
    assert srv._unstray(chars, speech) == chars


def test_k2_is_timed_by_the_aligner_and_by_itself_only_when_the_aligner_fails():
    said = {1.0: {"k2": "あめだね", "nemo": "あめだね", "qwen": "あめだね"}}

    class Aligner:
        """Each character a point a tenth of a second on from the last."""

        def available(self):
            return True

        def ask(self, header, audio, lines=True):
            return {"pieces": [[[0.1 * k, 0.1 * k + 0.02] for k in range(len(p["words"]))] for p in header["pieces"]],
                    "readings": [list(text) for text in header["read"]]}

    class Down(Aligner):
        def ask(self, header, audio, lines=True):
            raise RuntimeError("align failed: out of memory")

    with FakeRecognizers(said):
        srv._workers["align"] = Aligner()
        clip, = srv.hear_equally(silence(4.0), [(1.0, 3.0)], began=10.0)
        assert [round(a, 2) for c, a, b, _ in clip["versions"]["k2"]] == [11.0, 11.1, 11.2, 11.3], clip["versions"]["k2"]
        assert clip["readings"]["k2"] == list("あめだね")
        srv._workers["align"] = Down()
        clip, = srv.hear_equally(silence(4.0), [(1.0, 3.0)], began=10.0)
        # k2's own times, half a second a character here, moved by K2_LEAD.
        assert [round(a, 2) for c, a, b, _ in clip["versions"]["k2"]] == [11.15, 11.65, 12.15, 12.65], clip["versions"]["k2"]
        assert clip.get("alone"), "nemo and qwen untimed are left out"


def test_a_recognizer_that_fails_on_a_batch_is_asked_again_once():
    said = {1.0: {"k2": "あめだね", "nemo": "あめだね。", "qwen": "あめだね"}}
    with FakeRecognizers(said) as fake:
        real = srv._workers["hear_nemo"]

        class Flaky:
            """Fails the first time, as nemo's worker did starting with /tmp full."""
            asked = 0

            def available(self):
                return True

            def ask(self, header, audio, lines=True):
                Flaky.asked += 1
                if Flaky.asked == 1:
                    raise RuntimeError("hear_nemo failed: OSError: [Errno 28] No space left on device")
                return real.ask(header, audio, lines)

        srv._workers["hear_nemo"] = Flaky()
        clip, = srv.hear_equally(silence(4.0), [(1.0, 3.0)], began=10.0)
        assert Flaky.asked == 2
        assert "nemo" in clip["versions"], clip["versions"]

        class Down(Flaky):
            def ask(self, header, audio, lines=True):
                Flaky.asked += 1
                raise RuntimeError("hear_nemo failed: out of memory")

        Flaky.asked = 0
        srv._workers["hear_nemo"] = Down()
        clip, = srv.hear_equally(silence(4.0), [(2.0, 3.5)], began=10.0)
        assert Flaky.asked == srv.HEARER_TRIES == 2, "and no more"
        assert "nemo" not in clip["versions"] and "k2" in clip["versions"], clip["versions"]
        assert clip["missed"] == ["nemo"], "said, so the app shows a gap there"
        # Not kept: asked for again, it is heard again.
        cache = {}
        srv.hear_equally(silence(4.0), [(2.0, 3.5)], began=10.0, cache=cache)
        assert cache == {}, cache
        srv._workers["hear_nemo"] = real
        clip, = srv.hear_equally(silence(4.0), [(2.0, 3.5)], began=10.0, cache=cache)
        assert "nemo" in clip["versions"] and "missed" not in clip and cache, clip


def test_each_caption_has_an_entry_of_the_others_even_one_none_heard_with_who_failed():
    job = srv.PrefetchJob.__new__(srv.PrefetchJob)
    job.others = {}
    job._keep_heard([
        {"ja": "あ", "start": 1.0, "end": 2.0, "heard_by": "nemo", "heard": {"k2": "あ"}},
        {"ja": "い", "start": 3.0, "end": 4.0, "heard_by": "k2", "heard": {}},
        {"ja": "う", "start": 5.0, "end": 6.0, "heard_by": "k2", "heard": {"qwen": "う"}, "missed": ["nemo"]},
        {"ja": "え", "start": 7.0, "end": 8.0},
    ])
    assert job.others == {(1.0, 2.0): {"k2": "あ"}, (3.0, 4.0): {}, (5.0, 6.0): {"qwen": "う", "missed": ["nemo"]}}, job.others

def test_the_tools_temporary_files_are_on_the_disk_and_go_with_the_server():
    folder = tempfile.mkdtemp()
    original = srv.DEVTOOL_TEMP
    srv.DEVTOOL_TEMP = folder
    try:
        env = srv.devtool_env()
        assert env["TMPDIR"] == os.path.join(folder, str(os.getpid())) and os.path.isdir(env["TMPDIR"])
        # A server that crashed left its folder; one still running keeps its.
        os.makedirs(os.path.join(folder, "999999999", "unpacked-model"))
        assert srv.erase_devtool_temp() == 1
        assert sorted(os.listdir(folder)) == [str(os.getpid())]
        assert srv.erase_devtool_temp(os.getpid()) == 1
        assert os.listdir(folder) == []
    finally:
        srv.DEVTOOL_TEMP = original
        os.rmdir(folder)


def test_a_vowel_that_draws_out_the_one_before_is_not_aligned_on_its_own():
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "devtools"))
    import align
    # でもなあ, そう, こう, ねえ, ちゃあ, and a long-vowel mark after anything.
    for before, char in [("な", "あ"), ("そ", "う"), ("こ", "う"), ("ね", "え"), ("ちゃ", "あ"), ("ナ", "ア"), ("な", "ー")]:
        assert align.draws_out(before, char), (before, char)
    # A new vowel, ん before it, せい (said with its い), nothing before.
    for before, char in [("な", "い"), ("ん", "あ"), ("せ", "い"), ("", "ー"), ("な", "か")]:
        assert not align.draws_out(before, char), (before, char)


def test_a_job_keeps_the_other_versions_by_the_caption_and_hears_nothing_again():
    job = srv.PrefetchJob.__new__(srv.PrefetchJob)
    job.others = {}
    lines = [{"ja": "かさ", "en": "", "start": 1.0, "end": 2.0, "heard_by": "nemo", "heard": {"k2": "かさ", "qwen": "かさ"}}]
    job._keep_heard(lines)
    assert job.others == {(1.0, 2.0): {"k2": "かさ", "qwen": "かさ"}}
    assert "heard" not in lines[0] and lines[0]["heard_by"] == "nemo"
    versions = srv.with_versions(lines, job.others)[0]["versions"]
    assert set(versions) == {"k2", "qwen"}, versions
    assert srv.bundle_line({**lines[0], "versions": versions})["heard_by"] == "nemo"
    job.equal = True
    job._hear_other_texts([(1.0, 2.0)])  # runs no tool: there is none here to run


ECHO = '''import json, sys
serve = "--serve" in sys.argv
while True:
    line = sys.stdin.buffer.readline()
    if not line.strip():
        break
    header = json.loads(line)
    sys.stdin.buffer.read(header["samples"] * 2)
    if header.get("die"):
        sys.exit(3)
    if header.get("fail"):
        print(json.dumps({"error": "asked to fail"}), flush=True)
    else:
        for i, clip in enumerate(header["clips"]):
            print(json.dumps({"i": i, "text": "x" * i}), flush=True)
    print(json.dumps({"done": True}), flush=True)
'''


def test_a_worker_keeps_running_between_requests_and_starts_again_after_it_dies():
    folder = tempfile.mkdtemp()
    os.makedirs(os.path.join(folder, "echo", "bin"))
    os.symlink(sys.executable, os.path.join(folder, "echo", "bin", "python"))
    with open(os.path.join(folder, "echo.py"), "w") as f:
        f.write(ECHO)
    original = srv.DEVTOOLS_DIR
    srv.DEVTOOLS_DIR = folder
    try:
        worker = srv.Worker("echo")
        assert worker.available()
        audio = silence(0.1)
        assert worker.ask({"clips": [[0, 1], [1, 2]]}, audio) == [{"i": 0, "text": ""}, {"i": 1, "text": "x"}]
        first = worker.process.pid
        assert worker.ask({"clips": [[0, 1]]}, audio) == [{"i": 0, "text": ""}]
        assert worker.process.pid == first, "the same process, its model still loaded"
        try:
            worker.ask({"clips": [], "fail": True}, audio)
            raise AssertionError("an error answer is raised")
        except RuntimeError as exc:
            assert "asked to fail" in str(exc)
        assert worker.process.pid == first, "a request that failed leaves it running"
        try:
            worker.ask({"clips": [], "die": True}, audio)
            raise AssertionError("a worker that dies is raised")
        except RuntimeError:
            pass
        assert worker.ask({"clips": [[0, 1]]}, audio) == [{"i": 0, "text": ""}]
        assert worker.process.pid != first, "started again"
        assert not srv.Worker("missing").available()
    finally:
        srv.DEVTOOLS_DIR = original


if __name__ == "__main__":
    for name, test in list(globals().items()):
        if name.startswith("test_"):
            test()
            print("ok", name)
