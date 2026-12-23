# LiveTrans

![CI](https://github.com/graywzc/live-trans/actions/workflows/ci.yml/badge.svg)
![Release](https://img.shields.io/github/v/release/graywzc/live-trans)

Live Japanese captions for whatever your Mac is playing: each line appears with
furigana above the kanji and an English translation below it.

The Mac only captures audio and draws captions. Transcription (three
recognizers heard as equals: ReazonSpeech k2, ReazonSpeech nemo-v2 and
Qwen3-ASR) and translation (an LLM served by ollama) run on **your own GPU
machine**, reached over ssh. Nothing is sent to a third-party service, except
the words you choose to look up on [Jisho](https://jisho.org). A sentence can
also be [taken apart word by word](#sentence-analysis) by an LLM of your own.

```
 Mac                                         GPU host (Linux + CUDA)
 BlackHole -> voice detection -> utterance ---- HTTP ----> asr_server.py
 captions  <- furigana        <- ja + en   <--------------  k2 + nemo + qwen, ollama
```

## Requirements

- macOS 14 or later.
- [BlackHole](https://existential.audio/blackhole/) to capture system audio
  (a microphone works too).
- A machine with an NVIDIA GPU that you can `ssh` into without a password
  prompt (key-based auth), reachable from the Mac over the network.
  [Tailscale](https://tailscale.com) works well. See [GPU host setup](#gpu-host-setup).

## Install

```
brew install graywzc/tap/livetrans
```

Homebrew re-signs the app locally during install, which clears the "damaged
app" error macOS shows for apps that aren't notarized. Because of that, macOS
asks for microphone access again after each upgrade.

<details>
<summary>Manual install</summary>

Download `LiveTrans.zip` from the
[Releases](https://github.com/graywzc/live-trans/releases) page, move
`LiveTrans.app` to `/Applications`, then:

```
xattr -cr /Applications/LiveTrans.app
codesign --force --deep --sign - /Applications/LiveTrans.app
```
</details>

## Audio setup

To caption what the Mac is playing while still hearing it:

1. In **Audio MIDI Setup**, create a Multi-Output Device containing both
   BlackHole 2ch and your speakers or headphones.
2. Set the Mac's sound **output** to that Multi-Output Device.
3. LiveTrans reads from BlackHole by default. Pick a different input in
   Settings (⌘,) to caption a microphone instead.

Step 2 is automatic: while captioning, LiveTrans moves the sound output to the
Multi-Output Device that contains both BlackHole and whatever you are
currently listening on, and moves it back when you stop. With one Multi-Output
Device per pair of headphones, the right one is picked by which is connected.
The Mac's sound *input* setting does not matter. Turn this off in Settings if
you would rather switch by hand.

The speaker menu at the top of the window shows what you are listening on,
read through any Multi-Output Device, and lists the other outputs. Choosing
one there is the same as choosing it in System Settings, so when the Mac is
left on the wrong output (the speakers after a session, say, when you want
the dock) there is no need to leave the app. Each entry says which
Multi-Output Device will carry the captions for it, or that none does.
Paired AirPods and other Bluetooth headphones are listed even when they are
not connected; choosing them connects them first, which asks for Bluetooth
access once, and they need to be out of their case for it to work.

## GPU host setup

On the GPU machine, once:

```
mkdir -p ~/livetrans && cd ~/livetrans
curl -LO https://raw.githubusercontent.com/graywzc/live-trans/main/server/asr_server.py
curl -LO https://raw.githubusercontent.com/graywzc/live-trans/main/server/silero_vad.onnx
curl -LO https://raw.githubusercontent.com/graywzc/live-trans/main/server/fireredvad_vad.onnx
curl -LO https://raw.githubusercontent.com/graywzc/live-trans/main/server/fireredvad_cmvn.ark
curl -LO https://raw.githubusercontent.com/graywzc/live-trans/main/server/fireredvad_aed.onnx
curl -LO https://raw.githubusercontent.com/graywzc/live-trans/main/server/pyannote_segmentation3.onnx
python3 -m venv ~/venvs/livetrans
~/venvs/livetrans/bin/pip install faster-whisper ctranslate2 numpy
ollama pull qwen3.5:9b
```

ReazonSpeech k2, the recognizer the server needs (without it captioning
fails; nothing stands in for it):

```
~/venvs/livetrans/bin/pip install sherpa-onnx
curl -LO https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01.tar.bz2
tar -xjf sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01.tar.bz2
mv sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01 ~/livetrans/reazonspeech
```

ReazonSpeech k2 v2 (Apache-2.0, a zipformer trained on Japanese TV, run by
sherpa-onnx on the CPU) heard the words right more often than Whisper on the
episodes we measured: 9% of subtitle lines wrong against 15-16%, mostly
where Whisper writes a word that sounds the same with the wrong kanji. It
writes no punctuation, and in a fast exchange it often keeps only the last
sentence, so with the dev tools below set up each clip of speech is heard by
it, nemo-v2 and Qwen3-ASR alike: the caption is the one the other two agree
with most, the other two its versions, and a stretch only one of them heard
is no caption (on one episode, 32 subtitle lines wrong or missing against
65 with k2 alone). `LIVETRANS_EQUAL_HEARING=0` has k2 make the captions
alone, the others hearing them afterwards. `LIVETRANS_ASR` can still pick
`whisper` or `hybrid` (ReazonSpeech, with Whisper's words for a clip where
ReazonSpeech heard much less), the only cases where Whisper is loaded;
`LIVETRANS_REAZON_DIR` points at another model folder.

`silero_vad.onnx` is Silero VAD v6.2, the authors' own file (MIT, see
`server/silero_vad.LICENSE`), which the server runs in place of the model
faster-whisper bundles: that one is a re-export of the v6.0 weights, whose
memory goes dull after half a minute of music or silence and then misses the
first seconds of speech. `LIVETRANS_SILERO_MODEL` points at another file.

`fireredvad_vad.onnx`, `fireredvad_aed.onnx` and `fireredvad_cmvn.ark` are
FireRedVAD's non-streaming speech model, its speech/singing/music event
model and their feature normalisation, the authors' own files (Apache-2.0,
see `server/fireredvad.LICENSE`). Only the dev step "Speech (FireRedVAD)"
uses them, to compare with Silero, drawing what the event model hears as
singing or as music alone over the stretches of speech; without them that
step fails and nothing else changes. `LIVETRANS_FIRERED_MODEL` points at
another model file, with `fireredvad_cmvn.ark` beside it.

`pyannote_segmentation3.onnx` is pyannote's segmentation-3.0 as the
sherpa-onnx project converted it to ONNX (MIT, see
`server/pyannote_segmentation3.LICENSE`). Only the dev step "Speech
(FireRedVAD + pyannote)" uses it, averaging its speech probability with
FireRedVAD's; without it that step fails and nothing else changes.
`LIVETRANS_SEGMENTATION_MODEL` points at another file.

The other two recognizers, the timing of their words, and, under either
mode's timeline, who speaks when and the words nemo-v2 hears over all the
audio, need heavier tools, each in its own Python beside the server's, set
up once on the GPU host with `server/devtools/setup.sh` (uv and git needed;
about 11 GB with the models, which download on first use). The server keeps
them running with their models loaded (nemo-v2 on the CPU, Qwen3-ASR and the
aligner on the GPU), and lets one GPU job in at a time beside the
translator:

- nemo-v2 (`reazon-research/reazonspeech-nemo-v2`, Apache-2.0) and
  Qwen3-ASR (`Qwen/Qwen3-ASR-1.7B`, Apache-2.0);
- their words are timed by CTC forced alignment with ReazonSpeech's
  Japanese wav2vec2 (`reazon-research/japanese-wav2vec2-large-rs35kh`,
  Apache-2.0), as they give no times of their own;
- the speakers are told apart by DiariZen
  (`BUT-FIT/diarizen-wavlm-large-s80-md-v2`; code MIT, weights CC BY-NC
  4.0, so for personal, non-commercial use).

They go in `~/livetrans/devtools` (`LIVETRANS_DEVTOOLS` points elsewhere);
after an update of the server, run `setup.sh` again to copy the new worker
scripts there. Without them k2 makes the captions alone, and the timeline
shows no words and no speakers. Only times come back from them, and the words are
never written to disk.

To caption videos ahead from their own audio, the host also needs `ffmpeg`,
and `yt-dlp` with a JavaScript runtime for sites like YouTube:

```
pip install -U yt-dlp
curl -fsSL https://deno.land/install.sh | sh -s -- --no-modify-path
```

Dev mode can also keep a video itself, beside its audio in the dev cache,
with its captions in a `bundle.json` next to it, for a companion app on the
phone to download over your own network (`POST /prefetch/<id>/bundle`; the
cache's `index.json` lists what is kept). To hand those to the phone, the
server serves the cache folder on your tailnet itself the first time a
video is kept, with `tailscale serve`, and the Mac app shows the address
(copy it from the kept video's menu into the phone app's Settings). That
makes `https://<host>.<your tailnet>.ts.net/livetrans/index.json` the list
of videos kept, reachable from your own devices only; no `index.json` means
none. Tailscale lets only root serve a folder (or an operator it can verify
may run `sudo tailscale`), so the server asks as itself and then through
`sudo -n`, which never prompts: allow the user it runs as to run tailscale
with sudo without a password, once, on the host:

```
echo "$USER ALL=(root) NOPASSWD: /usr/bin/tailscale" | sudo tee /etc/sudoers.d/livetrans-tailscale
```

Otherwise the app tells you that the host could not serve the folder, and
`sudo tailscale serve --bg --set-path /livetrans ~/livetrans/devcache` run
by hand does the same. Production keeps nothing, as before.

The iPhone plays with the Mac app and the GPU server off, so what it sends the
host goes to a small service of its own, `server/phone_service.py`, on port
8773 of the tailnet address and always running: the picks of the versions and
the captions typed in their place, which it translates with the host's ollama
(see [Default and Incognito](#default-and-incognito)), and the playback timings.
Copy it to `~/livetrans/` and run it as a user service:

```
[Service]
ExecStart=/usr/bin/python3 %h/livetrans/phone_service.py
Restart=always
RestartSec=30

[Install]
WantedBy=default.target
```

Then in LiveTrans, open Settings (⌘,) and set **SSH host** to whatever you type
after `ssh` to reach that machine. An alias from `~/.ssh/config` is fine.
`ssh <host> true` must succeed without prompting.

That is all: the app starts the server when you press Start and shuts it down
when you stop or quit, so the GPU is only held while you are captioning. The
one exception is Stop in Incognito with a video being captioned ahead: the
server stays up, the video's job held in its memory and nothing running on
the GPU, so Start goes on from where it was, as Default's Load does from
what the host kept; quitting shuts it down.

- **Clean stop or quit** - the app calls `/shutdown` and the GPU is free in
  about a second. The circular arrow in the header does the same and opens
  the app again: a fresh start with nothing kept, for when a page's stream
  link has gone stale or the window has got into a state.
- **Crash, force-quit or a closed lid** - the app's heartbeat stops and the
  server exits on its own idle timeout (3 minutes).
- **Network blip** - nothing dies. The app retries the utterance and, if the
  server is really gone, restarts it over ssh in the background. The status dot
  turns orange meanwhile.

Whichever way the server exits, it also tells ollama to unload the translation
model, so the LLM's VRAM is freed along with Whisper's instead of lingering for
the keep-alive window. Anything else using that model in ollama simply reloads
it on its next request.

If a server is already running on the port, the app uses it and leaves it
running.

The host's address for HTTP is found by running `tailscale ip -4` on it over
ssh, falling back to the ssh host name itself, so without Tailscale the SSH
host must also be a name the Mac can resolve.

The defaults expect the server in `~/livetrans` and the venv in
`~/venvs/livetrans`; both paths and the port (8770) can be changed in Settings.
The port only needs to be reachable from the Mac, not from the internet.

### Server environment variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `LIVETRANS_ASR_MODEL` | `large-v3` | Whisper model. |
| `LIVETRANS_DEVICE` | `cuda` | Inference device. |
| `LIVETRANS_COMPUTE_TYPE` | `float16` | Whisper compute type. |
| `LIVETRANS_TRANSLATE_BACKEND` | `ollama` | `ollama` (LLM; with ollama out of reach the captioning fails, nothing stands in for it), `whisper` (a second Whisper pass with `task=translate`) or `nllb`. |
| `LIVETRANS_OLLAMA_URL` | `http://localhost:11434` | ollama server. |
| `LIVETRANS_OLLAMA_MODEL` | `qwen3.5:9b` | Model used to split sentences and translate. |
| `LIVETRANS_OLLAMA_KEEP_ALIVE` | `30m` | How long ollama keeps the model loaded between requests while the server is running; it is unloaded when the server exits. |
| `LIVETRANS_OLLAMA_TIMEOUT` | `30` | Seconds before a batch is left untranslated (the session goes on). |
| `LIVETRANS_EQUAL_HEARING` | `1` | Hear each clip with k2, nemo-v2 and Qwen3-ASR as equals; `0`, k2 alone. |
| `LIVETRANS_NLLB_MODEL` | `models/nllb-200-distilled-600M-ct2` | Converted NLLB directory (`nllb` only; also needs `transformers` and `sentencepiece`). |

An LLM is the default because it is the only backend here that translates
colloquial speech well, and it splits a run-on transcript into sentences in the
same pass.

## Using it

Press **Start** (⌘↩). The status dot goes yellow while the server starts
(a few seconds once the model weights are cached), then green with the models
in use.

While someone speaks, a grey preview of the Japanese appears; when they pause,
it is replaced by the final line with furigana and its translation. The level
meter shows the input level, and the orange mark on it is the current speech
threshold. If quiet speech is missed, or background noise triggers captions,
adjust **Sensitivity** in Settings.

To look a word up, select it in the Japanese line: drag across the characters,
double-click a word, or triple-click the whole line. A **Jisho** button appears
over the selection and adds [jisho.org](https://jisho.org)'s entry for that
text to the **Analysis** thread in the panel on the right of the window, while
the captions carry on beside it. Later questions in the thread go with the
entry. The panel's **Jisho** tab is jisho.org itself, to search by hand. Drag
the divider to resize the panel; ✕ or Esc closes it. Jisho copes with
conjugated forms and short phrases, so the selection doesn't have to be a
dictionary form. The button next to the Jisho one copies the selection.

### Sentence analysis

Point at a caption and a button appears at its end. It has an LLM explain the
sentence in the same panel as Jisho (the switch at the top of the panel flips
between the two): the sentence with its readings, a Chinese translation, then a
table with a row per word giving its dictionary form, how that became the form
in the sentence (食べる → 可能形 → 否定 → 过去), and what it means here. Rows
appear as the model writes them.

Anything in the panel can be selected: the sentence, the translation, a cell of
the table, part of an answer. The **Jisho** button over the selection works
as it does in a caption: jisho.org's entry is added at the end of the thread,
and an entry's own text can be looked up in turn.

To ask more about the sentence (why は and not が, what else a word can mean,
how to say it more politely), type in the field at the bottom of the panel and
press Return. The answers collect under the table, and each question is sent
along with the analysis on screen and the earlier questions about this
sentence, so it can refer back to them.

Under **Sentence analysis** in Settings, enter an OpenAI-compatible server
(vLLM, llama.cpp's `llama-server`, or ollama) and a model:

```
LLM server   http://gpu-host:8000/v1
Model        qwen3.8-27b
```

This is separate from the GPU server above, so it works on captions that are
already on screen after you press Stop, and it can be a bigger model on another
machine than the one that translates the captions.

Nothing about an analysis is remembered. The app calls the inference server
directly and each request holds the instructions and that one sentence, never
an earlier sentence or answer. A follow-up question is the one exception to
"or answer": the server keeps no conversation, so the app sends what the panel
shows about the current sentence with it. A lookup sends the selected text and
the sentence. The analysis with its questions and entries exists only in the
panel until the next sentence replaces it: nothing is cached or written to disk. Give the address of the inference server itself; an
agent or a memory layer in front of it would see the traffic. Whether the
server logs its requests (vLLM's `--enable-log-requests`) is up to its own
configuration.

When the sound is a video playing in Chrome, each caption notes where in the
video its sentence was said, and shows when it starts and ends. Click a caption to
play its
sentence again from there; the video pauses when the sentence ends.

When the video is one whose audio the GPU host can fetch (a plain file, an
HLS or DASH stream, or a page yt-dlp knows), LiveTrans can caption it **ahead
of you** from that audio. Press **Start** and the host fetches the audio
from the video's start, wherever you are in it, finds the speech in it,
and transcribes and translates that about a minute of speech at a time, each
batch ending in a pause, so the captions are in place before the video gets there, with exact
times. The whole script is listed as it arrives, the line being spoken is
lit and kept in view. Between sentences an orange line, with the video's time
at its right end, sits after the last one spoken. Pause, seek and replay as you like; the fetch never touches the
player.

A bar above the level meter shows where you are in the Chrome video, between
the time and the video's length. Drag the orange dot, or press anywhere on
the bar, to move the video; it moves when you let go. Rest the pointer on
the bar and the time under it floats above, so a press lands where you
meant it to. The bar is there
whenever LiveTrans knows of a video in Chrome, captioning ahead or not. On
it are the stretches captioned ahead (green, yellow while paused) and the
audio fetched for the next (grey), and in either mode how far k2, nemo and
qwen have each captioned, each in its own color. What the host is running
right now is listed right of Start, each task with a swatch drawn as it is
on the bar, so the colors can be told apart. Encrypted streams (most subscription services) cannot be fetched, nor can a page
the host cannot resolve, and either mode says so under the captions. For YouTube the host needs a JavaScript runtime for
yt-dlp (`deno`), and without a YouTube token the fetch runs at playback pace,
so captions catch up rather than run ahead until you pause or go back.

### Default and Incognito

The switch in the header picks the mode. **Default**, called dev mode below,
is what the app opens in the first time, and after that it opens in the mode
last chosen. **Incognito**, called production elsewhere in this file, leaves
no trace: nothing is kept on the Mac or on the host, not even in the
server's log. Only videos kept in Default reach the iPhone. Both run the
same pipeline (the step picked on the timeline over the whole video, its
speakers, the other recognizers and their Chinese), with the same timeline
and activity under the captions; anything that needs nothing kept is in
both. What needs keeping is Default's alone: Load and the processed videos,
Re-run, Keep for iPhone and the dev cache's bin, picks kept on the host,
the official subtitles, and audio kept before when a fetch fails. A failed
captioning says so under the captions in either mode.

In Default the menu at the bottom left lists the Chrome tabs with a video and
the videos the host has processed. The button reads **Load** for one of those,
which opens a video not in a tab in Chrome and shows its captions from what
the host kept, and **Start** for any other. Incognito lists the tabs alone.
In either mode, choosing another video in the menu goes over to it: the two
are paused in Chrome, the new one's tab is brought to the front of its window
(Chrome itself is not), and the host stops work on the one left once the
piece it is at is done. Everything in the window is then the new
video's: captions, timeline, picks, the analyses and the Jisho page. One
started before is as it was left, and the host goes on with it at once, also
if it was paused by hand; any other waits for **Start** (or Load), which
plays the video on too. After Stop nothing goes on until Start. The videos left
are marked "captioning held" in the menu, their audio still being fetched.
They are held in memory, on the Mac and the host, until the app quits, the
mode is changed, or their tab is closed or goes to another page. The host
holds eight, and makes room by the one used longest ago; the captions it had
made stay on the Mac.

Another page in the same tab, the next episode say, clears the captions and,
unless captioning is paused, starts the new one at once: in Default loaded,
when the host has processed it. The side panel is left as it is.

In either mode, a caption shows the version the host chose, under its
recognizer's name, with its Chinese. A click on the name, on the Mac or the
iPhone, shows what each recognizer heard, one above the other: in that row and
on that device only, with nothing kept or sent. A click on another name there
keeps that version, the others hidden and its Chinese shown; the host's choice
again keeps nothing, as it shows anyway. When none heard it right, the pencil
after a line (on the Mac with the row hovered) opens an editor with that line's
text: what is saved there is the caption, under the name `mine`, with the
others hidden and its Chinese from the host's translator, as a pick is. A click
on `mine` drops it and shows every version; saved blank, it is dropped too and
the host's choice shows. Default's picks and typed text are kept on the GPU
host, with the video, by `server/phone_service.py`, and either app can change
them. A pick or text made
on the iPhone with the host out of reach goes there, and is translated, when
the host is next reached.

In either mode Stop holds the video's captioning and Start goes on with it:
Default from what the host kept, Incognito from the job held in the host's
memory (see above).

In either mode the work after k2 goes a section of about ten minutes at a
time (`LIVETRANS_SECTION_SECONDS` on the host, ending at the first pause k2's
batches end in past it), so on a long video nemo and qwen start minutes in
rather than after the whole of it. DiariZen tells the speakers apart a
section at a time, once the captions are past it, never more at once (its
memory grows with the audio it is given); each section's captions are then
cut where the speaker changes, by the times the recognizers heard (nothing
is heard again), and the other versions translated, while the captioning
goes on with the next. The green lane under the bar shows how far the
speakers are told apart, striped over the stretch being told. DiariZen's
names (S1, S2) are its own in each run, so on the timeline S1 in one stretch
is not always S1 in the next; the cuts only look at changes within a run. Incognito's
picks and typed text are in memory only (the host translates typed text and
keeps none of it), and go when the captions are cleared or the app quits. Choosing another step in Incognito fetches the video again, where
Default takes the audio it kept.

At the top of the tab, how the Mac and the GPU host stand: whether the Mac
is listening and how many utterances are waiting for their captions, which
models the host has loaded, and how far a step has got. At the bottom, one
list in the order things happened, each line marked with the machine it is
from; the host's are asked for every second (`GET /events`) while the tab is
shown. Only what is worth reading goes in it, so it is short. It may quote
what was heard, and is in memory only on both machines, never in the host's
log; leaving the tab, or the mode, empties it.

Dev mode runs one step of captioning ahead
on its own over the whole video, for looking at what the step does: press
**Run step** under the captions and the host fetches the video's audio from
its start and runs the step over everything it has, again as more arrives,
making no captions (the live listener goes on as it is). The first step,
Silero finding the speech, is shown on a timeline above the list: a ruler,
the audio fetched as a grey band, the speech as green bars, an orange line
where the video is. Scroll it sideways; pinch, or the slider, to zoom; drag
the divider under it for more room. Click a bar to pick it out, or the gap
between two, or drag across the band for any stretch, and its times, length
and the pauses either side are shown. The play button hears the stretch
from the fetched audio on what you are listening on (not through BlackHole,
so the live listener does not caption it), and the other play button plays
it in the Chrome video, which pauses at its end. A click also puts a white
pointer where it landed (a click on the ruler does only that), and Space
then plays the Chrome video from there; after that Space plays and pauses
as usual until the pointer is put somewhere again. Unlike everything else,
dev mode (Default; not Incognito) keeps what it fetched and found on the host's disk
(`~/livetrans/devcache`, or `LIVETRANS_DEV_CACHE`): the audio under a hash
of the page, and each step's findings with the step's version, so running
a step again on the same video, after a restart or a change to the step,
takes the audio from there and a step that has not changed gives its
findings at once. The crossed-out bin on the timeline's row has the host
forget it all. Production keeps nothing. `-sidePanel dev` starts the app in dev
mode for one run.

The pin in the header floats the captions over a video, or lets other windows
cover them; it is **Keep window on top** in Settings, which also has furigana
on/off and text size. Nothing of a session outlives the app: the
captions, analyses and lookups exist only in memory, network responses and the
Jisho panel's pages are never cached on disk, and the app empties its cache
and cookie folders at launch and at quit. On the GPU host the fetched audio
lives in the server's memory, the log names no video and quotes nothing heard,
and it is emptied when the server shuts down (a crash leaves it for a look).
The one exception is dev mode's cache, above.

## Development

```
brew install xcodegen
xcodegen generate        # the .xcodeproj is generated, not checked in
open LiveTrans.xcodeproj
```

`project.yml` carries the author's `DEVELOPMENT_TEAM`; change it to yours, or
build without a certificate:

```
xcodebuild -project LiveTrans.xcodeproj -scheme LiveTrans build \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=
```

New files under `Sources/` are picked up by re-running `xcodegen generate`.

Any setting can be overridden for one run from the command line, and a debug
build can caption an audio file instead of an input device, which exercises
the whole pipeline without BlackHole or a video playing:

```
say -v Kyoko -o clip.aiff "こんにちは、今日は天気がいいですね。"
afconvert -f WAVE -d LEI16@16000 -c 1 clip.aiff clip.wav
LiveTrans.app/Contents/MacOS/LiveTrans -demoAudioPath "$PWD/clip.wav" -autoStart YES
```

The window opens with the captions and the side panel side by side;
`-sidePanel jisho`, `-sidePanel analysis`, `-sidePanel dev` or
`-sidePanel closed` picks what the panel shows at launch, or starts with the
captions alone.

Captions are echoed to stdout. Unit tests:

```
xcodebuild test -project LiveTrans.xcodeproj -scheme LiveTrans -destination platform=macOS
```

### Release

Releases are tag-driven. Pushing a `v*` tag builds `LiveTrans.zip`, publishes
it as a GitHub release, then opens a matching cask PR in
`graywzc/homebrew-tap`.

```
git switch main && git pull
git tag v0.1.0
git push origin v0.1.0
```

## License

MIT
