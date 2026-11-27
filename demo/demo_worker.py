"""Stand-in for worker.py that plays a scripted conversation instead of listening.

Used for screenshots and demos: `IC_DEMO=demo/script.txt open InterviewCopilot.app`.
Each line of the script is «Интервьюер: …» or «Я: …»; it is typed out word by word as a live
preview, then committed as a final line. No audio is captured and no models are loaded."""
import json
import sys
import threading
import time

SPEAKERS = {"Интервьюер": "them", "Interviewer": "them", "Я": "me", "Me": "me"}


def emit(kind, **kw):
    sys.stdout.write(json.dumps({"type": kind, **kw}, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def play(path):
    time.sleep(1.0)
    for raw in open(path, encoding="utf-8"):
        name, sep, text = raw.strip().partition(":")
        if not sep or name.strip() not in SPEAKERS:
            continue
        sp, words = SPEAKERS[name.strip()], text.split()
        emit("activity", them=sp == "them", me=sp == "me")
        for i in range(1, len(words) + 1, 3):
            emit("partial", speaker=sp, text=" ".join(words[:i]))
            time.sleep(0.08)
        emit("final", speaker=sp, text=" ".join(words), ms=0)
        emit("activity", them=False, me=False)
        time.sleep(0.4)


def main():
    emit("status", msg="listening")
    emit("status", msg="demo: scripted call")
    threading.Thread(target=play, args=(sys.argv[1],), daemon=True).start()
    while sys.stdin.buffer.read(65536):     # ignore audio frames; exit when the app closes the pipe
        pass


if __name__ == "__main__":
    main()
