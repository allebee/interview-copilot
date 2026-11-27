"""Bridge between the Interview Copilot overlay and Claude Code (headless `claude -p`).

One long-lived Claude Code session per mock interview (stream-json in/out), so the coach remembers
earlier questions and answers. The session is saved under a fixed id: after the mock you can open it
in Claude Code with `claude --resume <id>`. If the process dies or is stopped, the next request
resumes the same session.

Prompts live in coach/prompts/*.md and are re-read on every request (system.md and context.md
restart the Claude process — with --resume, so nothing is lost — when they change).

stdin (JSON lines from the app):
  {"cmd": "hint"|"expand"|"feedback"|"ask"|"diagram", "new": [lines], "current": [lines], "length": "...", "text": "..."}
  {"cmd": "debrief", "all": [lines]}
  {"cmd": "stop"} | {"cmd": "login"} | {"cmd": "auth"} | {"cmd": "restart"} | {"cmd": "new_session"}
  {"cmd": "set", "model": "...", "debrief_model": "..."}
stdout (JSON lines to the app):
  {"type": "auth", "loggedIn": bool, "subscription": str, "error": str}
  {"type": "ready", "session": "<uuid>"}           {"type": "warning", "msg": "..."}
  {"type": "start", "mode": "..."}                 {"type": "delta", "text": "..."}
  {"type": "done", "mode": "...", "first_ms": int, "total_ms": int, "path": "..."}
  {"type": "stopped", "mode": "..."}               {"type": "error", "msg": "...", "auth": bool}
"""

import argparse
import atexit
import datetime as dt
import json
import os
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
COACH_DIR = os.path.join(HERE, "coach")
PROMPTS = os.path.join(COACH_DIR, "prompts")
DEFAULTS = os.path.join(COACH_DIR, "defaults")
KNOWLEDGE = os.path.join(COACH_DIR, "knowledge", "knowledge.md")

LANG = "ru"   # --lang: "en" switches default prompts and the text this bridge adds to them


def T(ru, en):
    return en if LANG == "en" else ru


LENGTH = {   # {length} / {length_expand} placeholders in the prompt files
    "ru": {
        "concise": ("до 40 слов (system design — до 80)", "до 60 слов"),
        "default": ("до 70 слов (system design — до 130)", "до 100 слов"),
        "detailed": ("до 120 слов (system design — до 220)", "до 180 слов"),
    },
    "en": {
        "concise": ("up to 40 words (system design: up to 80)", "up to 60 words"),
        "default": ("up to 70 words (system design: up to 130)", "up to 100 words"),
        "detailed": ("up to 120 words (system design: up to 220)", "up to 180 words"),
    },
}
AUTH_MARKERS = ("Failed to authenticate", "Please run /login", "OAuth", "not logged in", "Invalid API key")

out_lock = threading.Lock()


def out(kind, **kw):
    with out_lock:
        sys.stdout.write(json.dumps({"type": kind, **kw}, ensure_ascii=False) + "\n")
        sys.stdout.flush()


def log(msg):
    sys.stderr.write(f"[coach {dt.datetime.now():%H:%M:%S}] {msg}\n")
    sys.stderr.flush()


def prompt_file(name):
    """coach/prompts/<name>.md, falling back to the shipped default for the language."""
    for d in (PROMPTS, os.path.join(DEFAULTS, "en"), DEFAULTS) if LANG == "en" else (PROMPTS, DEFAULTS):
        p = os.path.join(d, name + ".md")
        try:
            return open(p, encoding="utf-8").read().strip()
        except OSError:
            continue
    return ""


def prompts_mtime():
    m = 0.0
    for path in [os.path.join(PROMPTS, n + ".md") for n in ("system", "context")] + [KNOWLEDGE]:
        try:
            m = max(m, os.path.getmtime(path))
        except OSError:
            pass
    return m


def system_prompt():
    ctx = prompt_file("context")
    sp = prompt_file("system") + ("\n\n" + T("# Контекст кандидата", "# Candidate context") + "\n\n" + ctx if ctx else "")
    try:
        kb = open(KNOWLEDGE, encoding="utf-8").read().strip()
    except OSError:
        kb = ""
    if kb:
        sp += T("\n\n# База знаний (подготовка к интервью)\n"
                "Используй её как источник фактов о моих системах и готовых формулировок. "
                "При расхождении с разделом «Контекст кандидата» верен «Контекст кандидата».\n\n",
                "\n\n# Knowledge base (interview prep)\n"
                "Use it as the source of facts about my systems and of ready-made wording. "
                "If it disagrees with «Candidate context», «Candidate context» wins.\n\n") + kb
    return sp


def write_system_prompt():
    """The prompt is ~150K chars with the knowledge base: pass it as a file, not argv."""
    path = os.path.join(COACH_DIR, ".system_prompt.md")
    with open(path, "w", encoding="utf-8") as f:
        f.write(system_prompt())
    return path


def claude_bin():
    return shutil.which("claude") or next(
        (p for p in ("/opt/homebrew/bin/claude", "/usr/local/bin/claude", os.path.expanduser("~/.local/bin/claude"),
                     os.path.expanduser("~/.claude/local/claude")) if os.path.exists(p)), None)


TOKEN_SERVICE = "InterviewCopilot-claude-token"
LEGACY_TOKEN_SERVICE = "ZoomCaptions-claude-token"   # name used before the rename


REJECTED_TOKEN = None      # a dedicated token the server refused: ignore it and fall back to the shared login


def load_token():
    """Dedicated long-lived token (claude setup-token) kept in the login keychain, if the user made one.
    Using it keeps Interview Copilot off the shared, rotating OAuth login that terminal/desktop Claude sessions use."""
    for service in (TOKEN_SERVICE, LEGACY_TOKEN_SERVICE):
        try:
            r = subprocess.run(["/usr/bin/security", "find-generic-password", "-s", service, "-w"],
                               capture_output=True, text=True, timeout=10)
        except Exception:
            continue
        t = r.stdout.strip()
        if r.returncode == 0 and t.startswith("sk-ant-") and t != REJECTED_TOKEN:
            return t
    return None


def claude_env():
    env = {k: v for k, v in os.environ.items() if not (k.startswith("ANTHROPIC_") or k.startswith("CLAUDE"))}
    token = load_token()
    if token:
        env["CLAUDE_CODE_OAUTH_TOKEN"] = token
    return env


def auth_status():
    exe = claude_bin()
    if not exe:
        return {"loggedIn": False, "subscription": "", "error": "Claude Code CLI not found (brew install claude-code)"}
    try:
        r = subprocess.run([exe, "auth", "status"], capture_output=True, text=True, timeout=20, env=claude_env())
        j = json.loads(r.stdout)
        method = j.get("authMethod") or ""
        sub = "token" if method == "oauth_token" else (j.get("subscriptionType") or method)
        return {"loggedIn": bool(j.get("loggedIn")), "subscription": sub, "error": ""}
    except Exception as e:
        return {"loggedIn": False, "subscription": "", "error": f"auth check failed: {e}"}


def stream_events(stdout, on_delta):
    """Read Claude Code stream-json until a `result` event. Returns (ok, result_text_or_error)."""
    for raw in stdout:
        try:
            ev = json.loads(raw)
        except json.JSONDecodeError:
            continue
        t = ev.get("type")
        if t == "stream_event":
            e = ev.get("event", {})
            if e.get("type") == "content_block_delta" and e.get("delta", {}).get("type") == "text_delta":
                on_delta(e["delta"]["text"])
        elif t == "result":
            res = str(ev.get("result") or ev.get("subtype") or "")
            if ev.get("is_error") or ev.get("subtype") != "success" or any(m in res for m in AUTH_MARKERS):
                return False, res
            return True, res
    return False, "Claude Code process ended"


class Coach:
    def __init__(self, model, debrief_model, sessions_dir):
        self.model, self.debrief_model = model, debrief_model
        self.sessions_dir = sessions_dir
        self.proc = None
        self.debrief_proc = None
        self.proc_lock = threading.Lock()
        self.stop_requested = False
        self.logged_in = False
        self.new_session()

    def new_session(self):
        self.kill()
        self.session_id = str(uuid.uuid4())
        self.has_history = False            # becomes True after the first successful turn
        self.proc_mtime = 0.0
        self.unacked = []                   # transcript lines sent in a turn that never completed

    # --- process management

    def kill(self):
        with self.proc_lock:
            p, self.proc = self.proc, None
        if p and p.poll() is None:
            try:
                p.kill()
                p.wait(timeout=5)
            except Exception:
                pass

    def _ensure(self):
        if self.proc and self.proc.poll() is None and self.proc_mtime >= prompts_mtime():
            return
        if self.proc and self.proc.poll() is None:
            log("prompt files changed; restarting Claude with the same session")
            self.kill()
        exe = claude_bin()
        if not exe:
            raise RuntimeError("Claude Code CLI not found (brew install claude-code)")
        cmd = [exe, "-p", "--input-format", "stream-json", "--output-format", "stream-json",
               "--include-partial-messages", "--verbose", "--model", self.model, "--tools", "",
               "--strict-mcp-config", "--system-prompt-file", write_system_prompt()]
        if self.has_history:
            cmd += ["--resume", self.session_id]
        else:
            self.session_id = str(uuid.uuid4())     # fresh id: an earlier failed start may have used the old one
            cmd += ["--session-id", self.session_id]
            out("ready", session=self.session_id)
        self.proc_mtime = prompts_mtime()
        p = subprocess.Popen(cmd, cwd=COACH_DIR, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=sys.stderr, text=True, encoding="utf-8", bufsize=1, env=claude_env())
        with self.proc_lock:
            self.proc = p
        log(f"claude started (session {self.session_id}, model {self.model}, resume={self.has_history})")

    def prewarm(self):
        if not self.logged_in:
            return
        try:
            self._ensure()
        except Exception as e:
            out("error", msg=str(e), auth=False)

    # --- requests

    def _finish_error(self, mode, res):
        if self.stop_requested:
            out("stopped", mode=mode)
            return
        auth = any(m in res for m in AUTH_MARKERS)
        if auth:
            global REJECTED_TOKEN
            bad = load_token()
            if bad:
                # the dedicated token failed: drop it, retry on the shared login, and tell the user
                REJECTED_TOKEN = bad
                self.kill()
                st = auth_status()
                self.logged_in = st["loggedIn"]
                out("auth", **st)
                out("warning", msg=T("Токен Interview Copilot не принят — временно работаю через обычный логин. Создайте новый: CC → Login to Claude.", "The Interview Copilot token was rejected; using your regular login for now. Make a new one: CC → Login to Claude."))
                out("error", msg=T("Токен отклонён, переключился на обычный логин — повторите запрос.", "Token rejected, switched to your regular login: repeat the request."), auth=False)
                return
            self.logged_in = False
            out("auth", loggedIn=False, subscription="", error="")
        out("error", msg=res[:400], auth=auth)

    def turn(self, mode, req):
        lengths = LENGTH[LANG]
        length = lengths.get(req.get("length", "default"), lengths["default"])
        template = prompt_file(mode)
        try:
            instruction = template.format(length=length[0], length_expand=length[1], text=req.get("text", ""))
        except (KeyError, IndexError, ValueError):
            instruction = template                  # user-edited prompt with stray braces: send as is
        parts = []
        new = self.unacked + list(req.get("new") or [])   # resend lines from a stopped / failed turn
        self.unacked = new
        if new:
            parts.append(T("Новые реплики:", "New lines:") + "\n" + "\n".join(new))
        if req.get("current"):
            parts.append(T("Говорится прямо сейчас (может быть оборвано):", "Being said right now (may be cut off):") + "\n"
                         + "\n".join(req["current"]))
        parts.append(instruction)
        msg = {"type": "user", "message": {"role": "user", "content": "\n\n".join(parts)}}

        out("start", mode=mode)
        self.stop_requested = False
        t0 = time.time()
        first = [None]

        answer = []

        def on_delta(d):
            if first[0] is None:
                first[0] = int((time.time() - t0) * 1000)
            answer.append(d)
            out("delta", text=d)

        for attempt in (1, 2):                  # one automatic retry if the process had died
            try:
                self._ensure()
                proc = self.proc
                proc.stdin.write(json.dumps(msg, ensure_ascii=False) + "\n")
                proc.stdin.flush()
            except RuntimeError as e:
                self._finish_error(mode, str(e))
                return
            except (BrokenPipeError, OSError, AttributeError) as e:
                self.kill()
                if attempt == 2 or self.stop_requested:
                    self._finish_error(mode, f"cannot reach Claude Code: {e}")
                    return
                continue
            ok, res = stream_events(proc.stdout, on_delta)
            if ok:
                self.has_history = True
                self.unacked = []
                log(f"{mode} done in {time.time() - t0:.1f}s: {''.join(answer)[:100]!r}")
                out("done", mode=mode, first_ms=first[0] or 0, total_ms=int((time.time() - t0) * 1000))
                return
            if self.stop_requested or first[0] is not None or attempt == 2 or res != "Claude Code process ended":
                self._finish_error(mode, res)
                if proc.poll() is not None:
                    self.kill()
                return
            log("Claude process ended before answering; retrying once")
            self.kill()

    def debrief(self, req):
        out("start", mode="debrief")
        lines = req.get("all") or []
        if not lines:
            out("error", msg=T("Транскрипт пуст — нечего разбирать.", "The transcript is empty: nothing to review."), auth=False)
            return
        exe = claude_bin()
        if not exe:
            out("error", msg="Claude Code CLI not found", auth=False)
            return
        folder = os.path.join(self.sessions_dir, dt.datetime.now().strftime("%Y-%m-%d_%H-%M-%S"))
        os.makedirs(folder, exist_ok=True)
        transcript = "\n".join(lines)
        with open(os.path.join(folder, "transcript.txt"), "w", encoding="utf-8") as f:
            f.write(transcript + "\n")
        cmd = [exe, "-p", "--output-format", "stream-json", "--include-partial-messages", "--verbose",
               "--model", self.debrief_model, "--tools", "", "--strict-mcp-config", "--no-session-persistence",
               "--system-prompt-file", write_system_prompt()]
        self.stop_requested = False
        t0 = time.time()
        p = subprocess.Popen(cmd, cwd=COACH_DIR, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=sys.stderr, text=True, encoding="utf-8", env=claude_env())
        self.debrief_proc = p
        try:                                    # prompt via stdin: no argv length limit
            p.stdin.write(prompt_file("debrief") + "\n" + transcript)
            p.stdin.close()
        except OSError:
            pass
        chunks, first = [], [None]

        def on_delta(d):
            if first[0] is None:
                first[0] = int((time.time() - t0) * 1000)
            chunks.append(d)
            out("delta", text=d)

        ok, res = stream_events(p.stdout, on_delta)
        p.wait()
        self.debrief_proc = None
        if not ok:
            self._finish_error("debrief", res)
            return
        path = os.path.join(folder, "debrief.md")
        footer = (f"\n\n---\n{T('Коуч-сессия во время mock', 'Coach session during the mock')}: `cd {COACH_DIR} && claude --resume {self.session_id}`\n"
                  if self.has_history else "\n")
        with open(path, "w", encoding="utf-8") as f:
            f.write(("".join(chunks) or res) + footer)
        out("done", mode="debrief", path=path, first_ms=first[0] or 0, total_ms=int((time.time() - t0) * 1000))

    def stop(self):
        self.stop_requested = True
        dp = self.debrief_proc
        if dp and dp.poll() is None:
            dp.kill()
        self.kill()                             # the next request resumes the session


LOGIN_SCRIPT = r"""#!/bin/zsh
unset ANTHROPIC_BASE_URL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN
CLAUDE='__EXE__'
SVC='__SVC__'
printf '\e[8;40;220t'      # widen this Terminal window so the token prints on one line
sleep 0.3
echo "Interview Copilot: создаю отдельный долгоживущий токен Claude (claude setup-token, ~1 год, ваша подписка)."
echo "Откроется браузер — подтвердите вход. Токен сохранится в Keychain сам."
echo
REC=$(mktemp -t zc-setup)
script -q "$REC" "$CLAUDE" setup-token
# strip ANSI codes; join the token with any hard-wrapped continuation lines (lines made only of token chars)
TOKEN=$(perl -0777 -ne 's/\e\[[0-9;?]*[ -\/]*[@-~]//g; s/\e\][^\a]*\a//g; s/\r//g;
  my @all = /(sk-ant-oat01-[A-Za-z0-9_-]+(?:\n[ \t]*[A-Za-z0-9_-]+(?=\n|\z))*)/g;
  if (@all) { my $t = $all[-1]; $t =~ s/\s+//g; print $t }' "$REC")
rm -f "$REC"

check() {  # 0 = the server accepts the token
  local out
  out=$(echo ok | CLAUDE_CODE_OAUTH_TOKEN="$1" "$CLAUDE" -p --model claude-haiku-5-5 --tools "" --strict-mcp-config \
        --no-session-persistence 2>&1)
  [[ "$out" != *"Failed to authenticate"* && "$out" != *"401"* && "$out" != *"Invalid"* ]]
}

for attempt in 1 2 3; do
  if [[ "$TOKEN" == sk-ant-oat01-* ]]; then
    echo "Проверяю токен…"
    if check "$TOKEN"; then
      security add-generic-password -U -s "$SVC" -a "$USER" -l "Interview Copilot Claude token" -w "$TOKEN" -T /usr/bin/security \
        && echo "Готово: токен проверен и сохранён в Keychain («$SVC»). Interview Copilot подхватит его сам — окно можно закрыть."
      unset TOKEN
      exit 0
    fi
    echo "Сервер не принял токен (возможно, он скопировался не целиком)."
  fi
  echo
  read -rs "TOKEN?Скопируйте токен целиком из вывода выше (sk-ant-oat01-…), вставьте сюда и нажмите Enter (ввод скрыт): "
  echo
  TOKEN=${TOKEN//[[:space:]]/}
done
echo "Не получилось. Нажмите «Login to Claude» в Interview Copilot ещё раз."
unset TOKEN
"""


def open_login_terminal():
    exe = claude_bin()
    if not exe:
        out("auth", loggedIn=False, subscription="", error="Claude Code CLI not found (brew install claude-code)")
        return False
    fd, path = tempfile.mkstemp(prefix="interviewcopilot-login-", suffix=".command")
    with os.fdopen(fd, "w") as f:
        f.write(LOGIN_SCRIPT.replace("__EXE__", exe).replace("__SVC__", TOKEN_SERVICE))
    os.chmod(path, 0o700)
    subprocess.Popen(["open", "-a", "Terminal", path])
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="claude-sonnet-5-5", help="model for hint/expand/feedback/ask")
    ap.add_argument("--debrief-model", default="claude-opus-5-5")
    ap.add_argument("--sessions", default=os.path.join(HERE, "sessions"))
    ap.add_argument("--lang", default="ru", choices=["ru", "en"], help="language of default prompts")
    args = ap.parse_args()
    global LANG
    LANG = args.lang

    coach = Coach(args.model, args.debrief_model, args.sessions)
    atexit.register(coach.stop)
    signal.signal(signal.SIGTERM, lambda *_: (coach.stop(), os._exit(0)))   # app quit / restart
    q = queue.Queue()
    login_poll = threading.Event()

    def check_auth():
        st = auth_status()
        coach.logged_in = st["loggedIn"]
        out("auth", **st)
        return st["loggedIn"]

    def poll_login():
        if login_poll.is_set():
            return
        login_poll.set()
        before = load_token()
        try:
            for _ in range(150):            # up to 5 minutes
                time.sleep(2)
                tok = load_token()
                if tok and tok != before:
                    st = auth_status()
                    coach.logged_in = st["loggedIn"]
                    out("auth", **st)
                    q.put({"cmd": "restart"})   # restart Claude so it runs with the new token
                    return
        finally:
            login_poll.clear()

    def reader():
        for line in sys.stdin:
            try:
                req = json.loads(line)
            except json.JSONDecodeError:
                continue
            cmd = req.get("cmd")
            if cmd == "stop":               # handled immediately, even while a turn is streaming
                coach.stop()
                q.put({"cmd": "_prewarm"})  # get the next process ready while the user reads
            elif cmd == "login":
                if open_login_terminal():
                    threading.Thread(target=poll_login, daemon=True).start()
            else:
                q.put(req)
        q.put(None)

    threading.Thread(target=reader, daemon=True).start()
    if check_auth():
        coach.prewarm()
    if len(prompt_file("context")) < 200:
        out("warning", msg=T("context.md почти пустой — подсказки будут общими. Заполните его: Settings → Prompts → Context.",
                             "context.md is almost empty, so hints will be generic. Fill it in: Settings → Prompts → Context."))

    while True:
        req = q.get()
        if req is None:
            break
        cmd = req.get("cmd")
        try:
            if cmd == "_prewarm":
                coach.prewarm()
            elif cmd == "auth":
                if check_auth():
                    coach.prewarm()
            elif cmd == "restart":
                coach.kill()
                coach.prewarm()
            elif cmd == "new_session":
                coach.new_session()
                coach.prewarm()
            elif cmd == "set":
                coach.model = req.get("model") or coach.model
                coach.debrief_model = req.get("debrief_model") or coach.debrief_model
                coach.kill()
                coach.prewarm()
            elif cmd in ("hint", "expand", "feedback", "ask", "diagram", "debrief") and not coach.logged_in:
                if check_auth():
                    coach.prewarm()
                    q.put(req)
                else:
                    out("start", mode=cmd)
                    out("error", msg=T("Claude Code не залогинен — нажмите «Login to Claude».", "Claude Code is not logged in: click «Login to Claude»."), auth=True)
            elif cmd == "debrief":
                coach.debrief(req)
            elif cmd in ("hint", "expand", "feedback", "ask", "diagram"):
                coach.turn(cmd, req)
        except Exception as e:              # keep the bridge alive
            log(f"error handling {cmd}: {e!r}")
            out("error", msg=str(e)[:300], auth=False)
    coach.stop()


if __name__ == "__main__":
    main()
