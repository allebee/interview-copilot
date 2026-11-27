# Interview Copilot — mock interview coach for macOS

[Русская версия](README.ru.md)

A translucent floating window on top of your video call: Zoom, Google Meet, Teams or anything else. The top half shows the live conversation, labelled **Interviewer** and **Me**. The bottom half shows answers from a Coach powered by your own **Claude Code** subscription:
- hints for the current question;
- architecture diagrams;
- feedback on your answer;
- a full debrief after the mock.

Speech recognition runs locally on your Mac. Claude receives text only, and only when you press a button.

> **For practice only.** Use it for mock interviews with a friend. When AI tools are not allowed in a real interview, quit the app (CC → Quit) before the call. Using it to get hidden help in a real interview is dishonest, and companies can and do reject candidates for it.

| Hint (⌘1): a line to say right away + an answer plan | Expand (⌥⌘3): the architecture as a diagram |
|---|---|
| ![Hint](docs/screenshots/hint.png) | ![Expand](docs/screenshots/expand.png) |
| **Feedback (⌥⌘2): a score and "say it like this"** | **Settings** |
| ![Feedback](docs/screenshots/feedback.png) | ![Settings](docs/screenshots/settings.png) |

<sub>These are real Coach answers from the built-in [demo mode](#demo-mode): a scripted URL-shortener interview and the sample candidate in [`demo/context.md`](demo/context.md). The background is drawn by the demo snapshot tool to show the window's translucency.</sub>

## Requirements

- Mac with Apple Silicon (M1 or newer) and macOS 14.2+. The speech models run on MLX.
- Xcode Command Line Tools: `xcode-select --install`.
- [uv](https://github.com/astral-sh/uv): `brew install uv`.
- [Claude Code](https://claude.com/claude-code) CLI with a Claude subscription (Pro/Max) or an API key: `brew install claude-code`, or `npm i -g @anthropic-ai/claude-code`.
- About 4 GB of disk for the models.

## Install

```bash
git clone https://github.com/allebee/interview-copilot.git
cd interview-copilot
./setup.sh
```

`setup.sh` does three things:
1. creates `.venv`;
2. downloads Whisper large-v3-turbo, Parakeet v3 and Silero VAD into `~/.cache/huggingface` and `models/`;
3. builds `InterviewCopilot.app` in the project folder.

Run `./setup.sh --kazakh` to also get the Kazakh / mixed kk-ru model.

Recommended, once:

```bash
./make-signing-cert.sh && ./build.sh
```

This creates a local signing certificate, «InterviewCopilot Local», in your Keychain. Without it, macOS forgets the Microphone, System Audio and Accessibility permissions after every rebuild.

Keep the project wherever you like. The app finds its scripts through the path written into it at build time, so run `./build.sh` again if you move the folder.

## First run

```bash
open InterviewCopilot.app
```

1. **Permissions.** Allow microphone and system audio recording. If the project is in `~/Desktop` or `~/Documents`, also allow folder access.
2. **Connect Claude Code.** Click **Login to Claude** at the top of the window (or CC → Login to Claude).
   - A Terminal window opens and runs `claude setup-token`.
   - Confirm in the browser. The long-lived token is saved to your Keychain as `InterviewCopilot-claude-token`.
   - A dedicated token keeps the Coach from logging out your other Claude Code sessions. If you skip this step, the Coach uses your normal `claude` login.
3. **Tell the Coach who you are.** Open Settings (⚙︎) → Prompts → **Context**. Describe:
   - the role and company you are preparing for;
   - your projects and the exact numbers you are allowed to quote;
   - hard rules, i.e. things the Coach must never claim on your behalf.

   Without this, the hints are generic.
4. Optionally, add your prep notes to **Knowledge** (`coach/knowledge/knowledge.md`) and your domain terms to **Glossary**.

## Language

The UI language and the default prompts follow **Settings → Speech language**:
- **English:** English UI, English prompts, «Interviewer» / «Me»;
- **Russian:** Russian UI and prompts, with English technical terms kept in Latin.

Prompts you have edited yourself (`coach/prompts/`) are used in any language.

## Your call app

- **Zoom** (default source): the app captures only the Zoom app's audio.
- **Google Meet, Teams, or any call in a browser:** choose CC → **Source: All system audio**, or start the app with `open InterviewCopilot.app --args --system`. In this mode everything playing on the Mac counts as the interviewer, so mute music and notifications.

Use headphones. On laptop speakers, the mic hears the other side. The echo filter cuts most of that echo, but short replies can get lost.

## Controls

| Action | Key | What it does |
|---|---|---|
| **Hint** | ⌘1 / ⌥⌘1 | A line you can say right away plus 3–4 bullet points for the last question. For system design it gives a plan: clarify → components → data flow → trade-offs |
| **Feedback** | ⌥⌘2 | Rates your last answer: score, strengths, gaps, and «say it like this» |
| **Expand** | ⌥⌘3 | Architecture answer: one-line summary, Mermaid diagram, key components, main trade-off |
| **Diagram** | ⌥⌘4 | Mermaid diagram, trade-off table, and the order to walk through it |
| **Ask** | field at the bottom | Your own question to the Coach |
| **Stop** | ⌥⌘0 / ■ | Stop the current answer |
| **Debrief** | CC menu | Review of the whole mock (by default with Opus). Saved to `sessions/<date>/` |
| Show / hide | ⌥⌘T | |
| Send to window | ⌥⌘S | Pastes the new transcript lines into another window, e.g. a terminal running `claude`. Needs Accessibility permission |

⌘1 is a global hotkey while the app runs.

Other CC menu items:
- **New mock** starts a fresh Coach session and a new transcript file.
- **`claude --resume`** continues the Coach conversation in regular Claude Code.

## Customising

Everything is editable in Settings → Prompts, with Save / Revert / Reset to default:

| File | Purpose |
|---|---|
| `coach/prompts/context.md` | You, the target role, your stories and numbers |
| `coach/prompts/system.md` | Coach rules: language, tone, formatting |
| `hint.md`, `expand.md`, `feedback.md`, `diagram.md`, `ask.md`, `debrief.md` | Format of each mode. Placeholders: `{length}`, `{length_expand}`, `{text}` |
| `coach/knowledge/knowledge.md` | Optional large knowledge base, appended to the system prompt |
| `glossary.txt` | Terms for Whisper to spell correctly (keep it ~800 characters) |
| `send_prefix.txt` | Prefix for Send to window |

Shipped defaults live in `coach/defaults/` (Russian) and `coach/defaults/en/` (English). Your own copies (`coach/prompts/`, `coach/knowledge/`, `glossary.txt`) and all transcripts and logs are git-ignored, so `git pull` never overwrites them and you never commit them by accident.

General settings also cover the Coach model (Sonnet / Haiku / Opus), answer length, live-preview model, echo filter, mic sensitivity, opacity and font size.

## How it works

```
Call audio ─ Core Audio tap ─┐                 ┌─ Parakeet v3 (MLX)  → grey live text, ~0.3 s
                             ├► worker.py ─VAD─┤
Microphone ─ AVAudioEngine ──┘   (2 channels)  └─ Whisper turbo (MLX) + glossary → final line
                                     │ JSON
                                     ▼
                     InterviewCopilot.app (Swift overlay)
                                     │ JSON
                                     ▼
                     coach.py ─► claude -p (stream-json, one session per mock, --resume)
```

- **Two STT models.** Parakeet gives near-instant live text. Whisper turbo produces the final line and spells English technical terms correctly thanks to the glossary.
- **Input cleaning.** Silero VAD v5 with an adaptive noise floor, then confidence, loop and caption-artifact filters on Whisper output. Dropped segments are logged to `worker.log`.
- **Echo filter.** A mic line that repeats what the interviewer just said is dropped. If only part of the line is echo, only that part is cut.
- **Coach.** One long-lived headless Claude Code process per mock, with tools disabled, so it remembers the whole conversation. Prompt caching keeps the first token at about 1–2 s.
- **Recovery.** Worker and coach restart automatically. Audio capture restarts on device changes and after sleep.

Automation: post the distributed notification `local.interviewcopilot.command` with object `hint`, `expand`, `feedback`, `diagram`, `stop`, `debrief` or `toggle`, e.g. from a Stream Deck.

## Demo mode

Play a scripted conversation instead of listening to a call. Handy for trying the Coach without a friend, and for screenshots:

```bash
open --env IC_DEMO="$PWD/demo/script.txt" InterviewCopilot.app --args -language en
```

Then press ⌘1 or ⌥⌘3.
- `demo/feedback.txt` contains an answer to rate with ⌥⌘2.
- For personalised hints like the ones in the screenshots, paste [`demo/context.md`](demo/context.md) into Settings → Prompts → Context.
- `-language en` applies to this launch only.

- Each line of the script is `Interviewer: …` or `Me: …` (or `Интервьюер:` / `Я:`).
- No audio is captured.
- The window is not hidden from screen capture.

The `local.interviewcopilot.command` notification also accepts these demo-only commands:
- `size:700x600` resizes the window;
- `split:150` sets the transcript height;
- `snapshot:/path.png` saves the window as translucent glass over a generated background;
- `settings` opens Settings;
- `snapshot-settings:/path.png` saves the Settings window to a PNG.

## Files

- `transcripts/`: one transcript per launch or mock.
- `sessions/<date>/`: `debrief.md` and `transcript.txt`.
- `app.log`, `worker.log`, `coach.log`: start here when something is wrong.

## Troubleshooting

- **No interviewer lines.**
  - Check that you are actually in a call and that the source matches your app (Zoom vs all system audio).
  - If you turned on Settings → «Apple Voice Processing», turn it off: during a Zoom call it can make both inputs go silent.
- **Nothing happens after launch.** macOS is probably waiting for you to allow folder access (Desktop / Documents). After 20 s the window shows a hint. `./make-signing-cert.sh` stops the prompt from coming back.
- **Coach says "нет входа" (not logged in).** Click Login to Claude again, or check that `claude` works in a terminal.
- **A term is misheard.** Add it to the glossary.

## Kazakh

There is no setting for Kazakh in the UI. Run `./setup.sh --kazakh`, then:

```bash
open --env ZC_WORKER_ARGS="--final w2v --preview final" InterviewCopilot.app
```

This uses [`alibiserikbay/kazakh-russian-mixed-stt`](https://huggingface.co/alibiserikbay/kazakh-russian-mixed-stt). The model outputs no Latin script and no punctuation.

## Third-party

- Bundled: [marked](https://github.com/markedjs/marked) (MIT), [mermaid](https://github.com/mermaid-js/mermaid) (MIT).
- Downloaded at setup: [Whisper](https://github.com/openai/whisper) via [mlx-whisper](https://github.com/ml-explore/mlx-examples), [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) via [parakeet-mlx](https://github.com/senstella/parakeet-mlx), [Silero VAD](https://github.com/snakers4/silero-vad).

## License

MIT
