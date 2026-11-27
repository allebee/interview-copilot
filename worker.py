"""Streaming STT worker for Interview Copilot.

Two audio channels arrive on stdin: 0 = interviewer (Zoom output), 1 = me (microphone).
Each channel is segmented by the bundled Silero-style VAD. While someone speaks, a fast
model (Parakeet TDT v3) re-decodes the utterance for a live preview; when the utterance ends,
Whisper large-v3-turbo (with the glossary as its prompt) produces the final text, which keeps
English technical terms in Latin script.

stdin framing: [1 byte channel][uint32 LE byte length][payload]
  channel 0/1 -> float32 PCM, 16 kHz mono;  channel 255 -> JSON control message
    {"cmd": "new_transcript"}

stdout, one JSON object per line:
  {"type": "status",   "msg": "..."}
  {"type": "partial",  "speaker": "them"|"me", "text": "..."}
  {"type": "final",    "speaker": "them"|"me", "text": "...", "ms": decode_ms}
  {"type": "activity", "them": bool, "me": bool}         # VAD state changed
  {"type": "error",    "msg": "..."}
"""

import argparse
import datetime as dt
import difflib
import json
import os
import queue
import re
import struct
import sys
import threading
import time
import zlib

os.environ.setdefault("HF_HUB_OFFLINE", "1")   # use cached models; fall back to download if missing

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_W2V = "alibiserikbay/kazakh-russian-mixed-stt"
WHISPER_REPO = "mlx-community/whisper-large-v3-turbo"
PARAKEET_REPO = "mlx-community/parakeet-tdt-0.6b-v3"
SR = 16000
VAD_WIN = 1536                      # 96 ms
WIN_S = VAD_WIN / SR

out_lock = threading.Lock()


def emit(kind, **kw):
    with out_lock:
        sys.stdout.write(json.dumps({"type": kind, **kw}, ensure_ascii=False) + "\n")
        sys.stdout.flush()


def log(msg):
    sys.stderr.write(f"[worker {dt.datetime.now():%H:%M:%S}] {msg}\n")
    sys.stderr.flush()


def with_download(load, what):
    """Load from the local HF cache; if the model is missing, download it once."""
    try:
        return load()
    except Exception as e:
        if os.environ.get("HF_HUB_OFFLINE") != "1":
            raise
        log(f"{what} not cached ({type(e).__name__}); downloading")
        emit("status", msg=f"downloading {what} (first run, can take minutes)…")
        os.environ["HF_HUB_OFFLINE"] = "0"
        import huggingface_hub.constants as c
        c.HF_HUB_OFFLINE = False
        return load()


# --------------------------------------------------------------------------------------- models

# Phrases Whisper invents on silence/noise (subtitle credits in its training data).
HALLUCINATION = re.compile(
    r"субтитр|DimaTorzok|продолжение следует|спасибо за просмотр|подписывайтесь|"
    r"редактор субтитров|корректор|amara\.org|thanks for watching|subscribe to|"
    r"^\W*(спасибо|thank you)\W*$", re.I)


# Scripts we never expect in a ru/en(/kk) interview: Hangul, CJK, kana, Arabic, Hebrew, Devanagari, Thai, Greek…
FOREIGN_SCRIPT = re.compile(r"[\u0370-\u03ff\u0590-\u06ff\u0900-\u0e7f\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]")
SOUND_TAG = re.compile(r"[\[(](музыка|смех|аплодисменты|music|laughter|applause|шум|тишина)[\])]|\bмузык", re.I)
REPEAT = re.compile(r"(\w)\1{5,}|(\w{2,4}?)\2{5,}", re.S)   # "ЛЛЛЛЛЛ", "ТРОВТРОВТРОВ…" — not "привет, привет"


def garbage_reason(text):
    """Why a decoded text should be dropped (None = keep)."""
    t = text.strip()
    letters = sum(ch.isalpha() for ch in t)
    if letters < 2:
        return "too short"
    if HALLUCINATION.search(t):
        return "subtitle/credits hallucination"
    if FOREIGN_SCRIPT.search(t):
        return "foreign script"
    if SOUND_TAG.search(t) or (letters >= 6 and not any(ch.islower() for ch in t)):
        return "sound-event caption"
    if REPEAT.search(t):
        return "repetition loop"
    if len(t) > 60 and len(t.encode()) / max(1, len(zlib.compress(t.encode()))) > 2.6:
        return "highly repetitive"
    words = t.lower().split()
    if len(words) >= 8 and len(set(words)) <= max(2, len(words) // 6):
        return "phrase loop"
    return None


def looks_hallucinated(text):
    return garbage_reason(text) is not None


class WhisperFinal:
    """Whisper large-v3-turbo via MLX; glossary.txt is its initial_prompt."""

    def __init__(self, language, glossary_path):
        import mlx_whisper
        self.mw = mlx_whisper
        self.language = language or None
        self.glossary_path = glossary_path
        self._mtime = None
        self.prompt = None
        self._load_glossary()
        with_download(lambda: self.mw.transcribe(np.zeros(SR, np.float32), path_or_hf_repo=WHISPER_REPO,
                                                 language=self.language, verbose=None), "Whisper turbo")

    def _load_glossary(self):
        p = self.glossary_path
        if not os.path.exists(p):                   # fresh checkout: use the shipped default
            p = os.path.join(HERE, "coach", "defaults", "glossary.txt")
        try:
            m = os.path.getmtime(p)
        except OSError:
            self.prompt, self._mtime = None, None
            return
        if m == self._mtime:
            return
        self._mtime = m
        lines = [l.strip() for l in open(p, encoding="utf-8") if l.strip() and not l.lstrip().startswith("#")]
        # Whisper keeps only the last ~224 prompt tokens; keep it short.
        self.prompt = " ".join(lines)[-1000:] or None   # keep the END: Whisper keeps the last ~223 tokens too
        log(f"glossary loaded ({len(lines)} lines)")

    def __call__(self, wav):
        if len(wav) < SR // 2:
            return ""
        self._load_glossary()
        r = self.mw.transcribe(
            np.ascontiguousarray(wav, dtype=np.float32), path_or_hf_repo=WHISPER_REPO,
            language=self.language, initial_prompt=self.prompt, condition_on_previous_text=False,
            temperature=(0.0, 0.2, 0.4), compression_ratio_threshold=2.2, logprob_threshold=-1.0,
            no_speech_threshold=0.6, verbose=None,
        )
        keep = []
        for sg in r.get("segments", []):
            lp, ns, cr = sg.get("avg_logprob", 0.0), sg.get("no_speech_prob", 0.0), sg.get("compression_ratio", 1.0)
            # Whisper's own confidence: low log-prob, "probably silence" or looping segments are noise
            seg_len = len(sg["text"].strip())
            if lp < -1.0 or (ns > 0.45 and lp < -0.6) or (cr > 2.4 and seg_len > 60):
                log(f"dropped low-confidence segment (logprob {lp:.2f}, no_speech {ns:.2f}, cr {cr:.1f}): {sg['text'].strip()!r}")
                continue
            keep.append(sg["text"].strip())
        text = " ".join(keep).strip()
        if not text:
            return ""
        why = garbage_reason(text) or ("echo of the glossary prompt" if self.prompt and text in self.prompt else None)
        if why:
            log(f"dropped ({why}): {text[:120]!r}")
            return ""
        return text


class ParakeetPreview:
    """Parakeet TDT 0.6B v3 via MLX: ~5-10x faster than Whisper, used for the live preview."""

    def __init__(self):
        from parakeet_mlx import from_pretrained
        from parakeet_mlx.audio import get_logmel
        import mlx.core as mx
        self.mx, self.get_logmel = mx, get_logmel
        self.model = with_download(lambda: from_pretrained(PARAKEET_REPO), "Parakeet v3")
        self(np.zeros(SR, np.float32) + 1e-4)           # compile kernels

    def __call__(self, wav):
        if len(wav) < SR // 4:
            return ""
        mel = self.get_logmel(self.mx.array(np.ascontiguousarray(wav, dtype=np.float32)), self.model.preprocessor_config)
        return self.model.generate(mel)[0].text.strip()


class W2VRecognizer:
    """alibiserikbay/kazakh-russian-mixed-stt (wav2vec2 CTC) — for Kazakh / mixed kk-ru speech."""

    def __init__(self, lang="rukk"):
        import torch
        from huggingface_hub import hf_hub_download
        self.torch = torch
        torch.set_num_threads(4)
        mp = with_download(lambda: hf_hub_download(REPO_W2V, f"asr/{lang}/model.pt"), "w2v model")
        tp = hf_hub_download(REPO_W2V, f"asr/{lang}/tokens.lst")
        self.tokens = {}
        for line in open(tp, encoding="utf-8"):
            if line.strip():
                sym, idx = line.rstrip("\n").split("\t")
                self.tokens[int(idx)] = sym
        self.blank = max(self.tokens) + 1
        self.device = "mps" if torch.backends.mps.is_available() else "cpu"
        self.model = torch.jit.load(mp, map_location="cpu").eval()
        try:
            self.model = self.model.to(self.device)
            self(np.zeros(SR, np.float32))
        except Exception as e:
            log(f"mps failed ({e}); using cpu")
            self.device = "cpu"
            self.model = self.model.to("cpu")

    def __call__(self, wav):
        if len(wav) < SR // 4:
            return ""
        with self.torch.inference_mode():
            x = self.torch.from_numpy(np.ascontiguousarray(wav, dtype=np.float32)).unsqueeze(0).to(self.device)
            ids = self.model(x)[0][0].argmax(-1).tolist()
        out, prev = [], None
        for i in ids:
            if i != prev and i != self.blank:
                out.append(self.tokens.get(i, ""))
            prev = i
        text = "".join(out).replace("[UNK]", "").replace("|", " ").replace("_", " ")
        return re.sub(r"\s+", " ", text).strip()


class VAD:
    """Silero VAD v5 (models/silero_vad_v5.onnx) plus an adaptive energy gate.

    Returns a speech probability per 96 ms window (3 × 512-sample Silero steps, averaged).
    A window only counts as speech if it is also louder than the channel's noise floor, so
    steady background (fans, music bed, keyboard hum) does not open utterances."""

    V5 = os.path.join(HERE, "models", "silero_vad_v5.onnx")

    def __init__(self, min_db=-55.0):
        import onnxruntime as ort
        self.min_db = min_db                    # absolute loudness floor (dBFS) for speech
        so = ort.SessionOptions()
        so.intra_op_num_threads = 1
        so.inter_op_num_threads = 1
        self.v5 = os.path.exists(self.V5)
        if self.v5:
            self.sess = ort.InferenceSession(self.V5, so, providers=["CPUExecutionProvider"])
            self.state = np.zeros((2, 1, 128), np.float32)
            self.context = np.zeros(64, np.float32)
        else:                                   # fallback: the VAD bundled with the w2v repo
            from huggingface_hub import hf_hub_download
            path = with_download(lambda: hf_hub_download(REPO_W2V, "vad/vad.onnx"), "VAD")
            self.sess = ort.InferenceSession(path, so, providers=["CPUExecutionProvider"])
            self.h = np.zeros((2, 1, 64), np.float32)
            self.c = np.zeros((2, 1, 64), np.float32)
        self.sr = np.array(SR, dtype=np.int64)
        self.floor_db = -60.0                   # adaptive noise floor (dBFS)

    def _v5(self, chunk):
        x = np.concatenate([self.context, chunk])[None, :].astype(np.float32)
        out, self.state = self.sess.run(None, {"input": x, "state": self.state, "sr": self.sr})
        self.context = chunk[-64:]
        return float(out.reshape(-1)[0])

    def __call__(self, win):
        if self.v5:
            p = sum(self._v5(win[i:i + 512]) for i in range(0, VAD_WIN, 512)) / (VAD_WIN // 512)
        else:
            out, self.h, self.c = self.sess.run(None, {"input": win[None, :].astype(np.float32),
                                                       "sr": self.sr, "h": self.h, "c": self.c})
            p = float(out.reshape(-1)[0])
        db = 20 * np.log10(np.sqrt(np.mean(win * win)) + 1e-9)
        if p < 0.3:                             # learn the floor from non-speech windows
            self.floor_db = 0.97 * self.floor_db + 0.03 * db if db > self.floor_db else 0.8 * self.floor_db + 0.2 * db
        if db < max(self.min_db, self.floor_db + 6.0):
            p = min(p, 0.2)                     # too quiet relative to the room: not speech
        return p


# ----------------------------------------------------------------------------------- segmenting

class Segmenter:
    """Builds utterances for one speaker from VAD windows.

    End of utterance: `end_silence` of silence. Past `soft_max` seconds a shorter pause (0.25 s)
    is enough, so long answers are split at natural pauses; at `hard_max` the cut goes to the
    quietest window of the last 2 s (Whisper's window is 30 s)."""

    def __init__(self, speaker, args, on_final):
        self.speaker, self.args, self.on_final = speaker, args, on_final
        self.thr = args.mic_threshold if speaker == "me" else args.threshold
        # the mic hears the whole room: distant voices/TV are quieter than you, so gate them by level
        self.vad = VAD(min_db=args.mic_min_db if speaker == "me" else -55.0)
        self.pending = np.zeros(0, np.float32)
        self.pre = []                       # recent (window, prob) before speech started: pre-roll + onset
        self.utt, self.probs = [], []
        self.in_speech = False
        self.silence_run = self.speech_run = 0
        self.last_partial = 0.0
        self.last_partial_text = ""
        self.speech_until = -1e9            # monotonic time of the last speech window
        self.pre_n = max(1, round(args.preroll / WIN_S))
        self.end_n = max(1, round(args.end_silence / WIN_S))
        self.soft_n = round(args.soft_max / WIN_S)
        self.hard_n = round(args.hard_max / WIN_S)
        self.short_pause_n = max(1, round(0.25 / WIN_S))

    def feed(self, samples):
        self.pending = np.concatenate([self.pending, samples])
        while len(self.pending) >= VAD_WIN:
            win, self.pending = self.pending[:VAD_WIN], self.pending[VAD_WIN:]
            self._window(win)

    def _window(self, win):
        p = self.vad(win)
        speech = p >= self.thr
        if speech:
            self.speech_until = time.monotonic()
        if not self.in_speech:
            self.pre.append((win, p))
            if len(self.pre) > self.pre_n + 3:   # keep the onset windows *and* the pre-roll before them
                self.pre.pop(0)
            self.speech_run = self.speech_run + 1 if speech else 0
            if self.speech_run >= 3:        # ~300 ms of speech starts an utterance
                self.in_speech = True
                self.utt = [w for w, _ in self.pre]
                self.probs = [q for _, q in self.pre]   # real probabilities: the onset is speech, not silence
                self.pre = []
                self.silence_run = 0
                self.last_partial = time.monotonic()
                self.last_partial_text = ""
            return
        self.utt.append(win)
        self.probs.append(p)
        self.silence_run = 0 if speech else self.silence_run + 1
        n = len(self.utt)
        if self.silence_run >= self.end_n or (n >= self.soft_n and self.silence_run >= self.short_pause_n):
            self.finalize()
        elif n >= self.hard_n:
            tail = self.probs[-round(2 / WIN_S):]
            cut = n - len(tail) + int(np.argmin(tail)) + 1
            self.finalize(cut=cut)

    def audio(self, upto=None):
        w = self.utt[:upto] if upto else self.utt
        return np.concatenate(w) if w else np.zeros(0, np.float32)

    def speech_stats(self, upto=None):
        probs = self.probs[:upto] if upto else self.probs
        voiced = sum(1 for p in probs if p >= self.thr)
        return voiced * WIN_S, (voiced / len(probs) if probs else 0.0)

    def finalize(self, cut=None):
        voiced_s, ratio = self.speech_stats(cut)
        max_p = max(self.probs[:cut] if cut else self.probs, default=0.0)
        audio = self.audio(cut)
        rest = self.utt[cut:] if cut else []
        rest_p = self.probs[cut:] if cut else []
        # reset state *before* decoding so the echo check sees this speaker as no longer speaking
        self.utt, self.probs = list(rest), list(rest_p)
        self.in_speech = bool(rest)
        self.pre = []
        self.silence_run = self.speech_run = 0
        self.last_partial_text = ""
        self.last_partial = time.monotonic()
        # mostly-noise "utterances" never reach Whisper (that is where invented words come from)
        if voiced_s < self.args.min_voiced or ratio < self.args.min_speech_ratio:
            rms = 20 * np.log10(np.sqrt(np.mean(audio * audio)) + 1e-9) if len(audio) else -99
            pk = max_p
            log(f"{self.speaker}: skipped non-speech segment ({len(audio) / SR:.1f}s, voiced {voiced_s:.2f}s, "
                f"ratio {ratio:.2f}, level {rms:.0f} dBFS, max p {pk:.2f}, floor {self.vad.floor_db:.0f})")
            emit("partial", speaker=self.speaker, text="")
            return
        self.on_final(self.speaker, audio)


class Transcript:
    LABEL = {"them": "Интервьюер", "me": "Я"}

    def __init__(self, directory):
        self.directory = directory
        self.f = None
        self.new_file()

    def new_file(self):
        if self.f:
            self.f.close()
        self.f = None
        self.path = None
        if self.directory:
            os.makedirs(self.directory, exist_ok=True)
            self.path = os.path.join(self.directory, dt.datetime.now().strftime("%Y-%m-%d_%H-%M-%S") + ".txt")

    def write(self, speaker, text):
        if not self.path:
            return
        if self.f is None:
            self.f = open(self.path, "a", encoding="utf-8")
        self.f.write(f"[{dt.datetime.now():%H:%M:%S}] {self.LABEL.get(speaker, speaker)}: {text}\n")
        self.f.flush()


# --------------------------------------------------------------------------------------- engine

class Engine:
    """Owns the models and both speakers. Everything runs on one thread (MLX is not thread-safe)."""

    def __init__(self, args):
        self.args = args
        t0 = time.time()
        emit("status", msg="loading models…")
        if args.final == "w2v":
            self.final_model = W2VRecognizer()
        else:
            self.final_model = WhisperFinal(args.language, args.glossary)
        self.preview_model = None
        if args.preview == "parakeet":
            try:
                self.preview_model = ParakeetPreview()
            except Exception as e:
                log(f"Parakeet unavailable ({e!r}); preview falls back to the final model")
                args.preview = "final"
        if args.preview == "final":
            self.preview_model = self.final_model
        log(f"models ready in {time.time() - t0:.1f}s (final={args.final}, preview={args.preview})")
        self.transcript = Transcript(args.transcripts)
        self.dump_n = 0
        self.segs = {0: Segmenter("them", args, self.on_final), 1: Segmenter("me", args, self.on_final)}
        self.recent_them = []               # (time, text) interviewer finals
        self.held_me = []                   # (time, text, ms) mic finals waiting for the echo check
        self.preview_ema = 0.25
        self.activity = {"them": False, "me": False}

    # --- finals and echo handling

    def on_final(self, speaker, audio):
        if self.args.dump_dir and len(audio):
            import soundfile as sf
            self.dump_n += 1
            sf.write(os.path.join(self.args.dump_dir, f"{self.dump_n:03d}_{speaker}.wav"), audio, SR)
        t = time.time()
        text = self.final_model(audio)
        ms = int((time.time() - t) * 1000)
        rms = 20 * np.log10(np.sqrt(np.mean(audio * audio)) + 1e-9) if len(audio) else -99
        log(f"{speaker}: {len(audio) / SR:.1f}s, level {rms:.0f} dBFS → {text[:80]!r}")
        if not text:
            emit("partial", speaker=speaker, text="")
            return
        now = time.monotonic()
        if speaker == "them":
            self.recent_them.append((now, text))
            self._emit_final("them", text, ms)
        else:
            # Checked right away against recent interviewer lines; held only while the interviewer
            # is still mid-utterance (their final text, needed for the comparison, isn't ready yet).
            self.held_me.append((now, text, ms))
        self.flush_held()

    def _them_active(self, now=None):
        return self.args.echo_filter and self.segs[0].in_speech

    @staticmethod
    def _norm(t):
        return re.sub(r"[^\w ]+", "", t.lower()).strip()

    def _is_echo(self, me_text):
        n = self._norm(me_text)
        for _, s in self.recent_them:
            t = self._norm(s)
            if not n or not t:
                continue
            sm = difflib.SequenceMatcher(None, n, t)
            if sm.ratio() >= 0.55:
                return True
            matched = sum(b.size for b in sm.get_matching_blocks())
            if min(len(n), len(t)) > 8 and matched >= 0.7 * min(len(n), len(t)):
                return True
        return False

    def _strip_echo(self, me_text):
        """On speakers one mic final often holds the interviewer's tail AND my answer.
        Returns my words with the echoed runs cut out, '' when it is all echo, or None when
        nothing (word-level) matched."""
        words = me_text.split()
        nw = [self._norm(w) for w in words]
        covered = [False] * len(words)
        for _, s in self.recent_them:
            tw = [self._norm(w) for w in s.split()]
            sm = difflib.SequenceMatcher(None, nw, tw, autojunk=False)
            for b in sm.get_matching_blocks():
                if b.size >= 2 or (b.size == 1 and len(nw) <= 3 and len(nw[b.a]) > 3):
                    for i in range(b.a, b.a + b.size):
                        covered[i] = True
        if not any(covered):
            return None
        for i in range(1, len(words) - 1):          # one misheard word inside an echoed run ("клада"/"склада")
            if not covered[i] and covered[i - 1] and covered[i + 1]:
                covered[i] = True
        rest = [w for w, c in zip(words, covered) if not c]
        if len(rest) < 4 or len(rest) < 0.3 * len(words):
            return ""
        return " ".join(rest)

    def flush_held(self, force=False):
        now = time.monotonic()
        self.recent_them = [(t, s) for t, s in self.recent_them if now - t < 10]
        them_busy = self._them_active()
        keep = []
        for t, text, ms in self.held_me:
            rest = self._strip_echo(text) if self.args.echo_filter else None
            if rest:                                 # partly echo: keep only my words
                if rest != text:
                    log(f"trimmed mic echo: {text!r} → {rest!r}")
                text = rest
            if self.args.echo_filter and (rest == "" or (rest is None and self._is_echo(text))):
                log(f"dropped mic echo: {text!r}")
                emit("partial", speaker="me", text="")
            elif force or (not them_busy) or now - t > 4.0:
                self._emit_final("me", text, ms)
            else:
                keep.append((t, text, ms))
        self.held_me = keep

    def _emit_final(self, speaker, text, ms):
        emit("final", speaker=speaker, text=text, ms=ms)
        self.transcript.write(speaker, text)

    # --- live preview with adaptive pacing

    def maybe_preview(self):
        if self.args.preview == "off":
            return
        interval = max(self.args.partial_every, 2.5 * self.preview_ema)
        now = time.monotonic()
        due = [s for s in self.segs.values()
               if s.in_speech and now - s.last_partial >= interval and s.speech_stats()[0] >= 0.4]
        if not due:
            return
        s = min(due, key=lambda x: x.last_partial)
        s.last_partial = now
        t = time.time()
        text = self.preview_model(s.audio())
        self.preview_ema = 0.7 * self.preview_ema + 0.3 * (time.time() - t)
        if text and text != s.last_partial_text and s.in_speech:
            s.last_partial_text = text
            if s.speaker == "me" and self.args.echo_filter and self._is_echo(text):
                return                              # don't flash the interviewer's words as "Я"
            emit("partial", speaker=s.speaker, text=text)

    def report_activity(self):
        now = time.monotonic()
        act = {"them": now - self.segs[0].speech_until < 0.5, "me": now - self.segs[1].speech_until < 0.5}
        if act != self.activity:
            self.activity = act
            emit("activity", **act)

    def control(self, msg):
        if msg.get("cmd") == "new_transcript":
            self.transcript.new_file()
            log("new transcript file")


# --------------------------------------------------------------------------------------- inputs

def stdin_reader(q):
    fd = sys.stdin.buffer

    def read_exact(n):
        buf = bytearray()
        while len(buf) < n:
            chunk = fd.read(n - len(buf))
            if not chunk:
                return None
            buf += chunk
        return bytes(buf)

    while True:
        hdr = read_exact(5)
        if hdr is None:
            break
        ch, n = hdr[0], struct.unpack("<I", hdr[1:5])[0]
        if n > 64 * 1024 * 1024:
            log(f"bad frame length {n}; stopping")
            break
        payload = read_exact(n)
        if payload is None:
            break
        if ch == 255:
            try:
                q.put(("ctl", json.loads(payload)))
            except json.JSONDecodeError:
                pass
        elif ch in (0, 1) and n >= 4:
            q.put((ch, np.frombuffer(payload[: n - n % 4], dtype=np.float32).copy()))
    q.put(None)


def load_wav(path):
    import soundfile as sf
    wav, sr = sf.read(path, dtype="float32")
    if wav.ndim > 1:
        wav = wav.mean(1)
    if sr != SR:
        from scipy.signal import resample_poly
        g = np.gcd(sr, SR)
        wav = resample_poly(wav, SR // g, sr // g).astype(np.float32)
    return wav


def file_reader(q, files, speed):
    try:
        wavs = {ch: load_wav(p) for ch, p in files.items()}
    except Exception as e:                  # never leave the main loop waiting forever
        log(f"cannot read test file: {e}")
        q.put(None)
        return
    step = SR // 10
    total = max(len(w) for w in wavs.values()) + SR * 2
    for i in range(0, total, step):
        for ch, w in wavs.items():
            chunk = w[i:i + step]
            if len(chunk) < step:
                chunk = np.concatenate([chunk, np.zeros(step - len(chunk), np.float32)])
            q.put((ch, chunk))
        if speed > 0:
            time.sleep(0.1 / speed)
    q.put(None)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--final", default="whisper", choices=["whisper", "w2v"], help="model for final text")
    ap.add_argument("--preview", default="parakeet", choices=["parakeet", "final", "off"], help="live preview model")
    ap.add_argument("--backend", help=argparse.SUPPRESS)            # old flag: --backend w2v
    ap.add_argument("--language", default="ru", help="Whisper language hint ('' = auto-detect)")
    ap.add_argument("--glossary", default=os.path.join(HERE, "glossary.txt"))
    ap.add_argument("--threshold", type=float, default=0.5, help="VAD threshold, interviewer (Zoom) channel")
    ap.add_argument("--mic-threshold", type=float, default=0.6, help="VAD threshold, microphone channel")
    ap.add_argument("--mic-min-db", type=float, default=-50.0, help="mic speech must be louder than this (dBFS)")
    ap.add_argument("--min-voiced", type=float, default=0.25, help="drop utterances with less voiced audio (s)")
    ap.add_argument("--min-speech-ratio", type=float, default=0.2, help="drop utterances that are mostly non-speech")
    ap.add_argument("--end-silence", type=float, default=0.6)
    ap.add_argument("--soft-max", type=float, default=15.0, help="after this many seconds a short pause ends the utterance")
    ap.add_argument("--hard-max", type=float, default=27.0, help="never let an utterance exceed this")
    ap.add_argument("--preroll", type=float, default=0.3)
    ap.add_argument("--partial-every", type=float, default=0.6, help="minimum seconds between preview updates")
    ap.add_argument("--no-echo-filter", dest="echo_filter", action="store_false", help="headphones: never drop mic lines")
    ap.add_argument("--transcripts", default="")
    ap.add_argument("--dump-dir")
    ap.add_argument("--file", help="test: stream this file as the interviewer channel")
    ap.add_argument("--file-me", help="test: stream this file as the mic channel")
    ap.add_argument("--speed", type=float, default=1.0)
    args = ap.parse_args()
    if args.backend == "w2v":
        args.final, args.preview = "w2v", "final"
    if args.dump_dir:
        os.makedirs(args.dump_dir, exist_ok=True)

    try:
        engine = Engine(args)
    except Exception as e:
        log(f"model load failed: {e!r}")
        emit("error", msg=f"model load failed: {e}. Run ./setup.sh")
        sys.exit(2)

    q = queue.Queue()
    files = {ch: p for ch, p in ((0, args.file), (1, args.file_me)) if p}
    if files:
        threading.Thread(target=file_reader, args=(q, files, args.speed), daemon=True).start()
    else:
        threading.Thread(target=stdin_reader, args=(q,), daemon=True).start()
    emit("status", msg="listening")

    done = False
    while not done:
        try:
            item = q.get(timeout=0.2)
        except queue.Empty:
            item = "tick"
        if item is None:
            break
        batch = {0: [], 1: []}
        items = [] if item == "tick" else [item]
        while not q.empty() and len(items) < 400:
            nxt = q.get_nowait()
            if nxt is None:
                done = True
                break
            items.append(nxt)
        for ch, data in items:
            if ch == "ctl":
                engine.control(data)
            else:
                batch[ch].append(data)
        # if we fell far behind (e.g. machine was busy), drop the oldest audio rather than lag forever
        for ch, parts in batch.items():
            if not parts:
                continue
            audio = np.concatenate(parts)
            if len(audio) > SR * 20 and not files:
                log(f"channel {ch} backlog {len(audio) / SR:.0f}s; dropping oldest")
                audio = audio[-SR * 5:]
            engine.segs[ch].feed(audio)
        engine.maybe_preview()
        engine.flush_held()
        engine.report_activity()
    for s in engine.segs.values():
        if s.in_speech:
            s.finalize()
    engine.flush_held(force=True)
    emit("status", msg="stopped")


if __name__ == "__main__":
    main()
