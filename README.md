# Star Dive

Talk and Claude takes the action, like OpenAI Skydive!

Hold right option to speak, let go and Claude takes action. This worked surprisingly well when I used it with Sonnet 5.5!
It is a menu bar app.

Everything below is typed by Claude Opus 5.5:

Stardive starts the unmodified `claude -p` CLI with your Claude subscription and gives it one MCP server: Stardive's own screen tools.
Claude takes screenshots, clicks, types, and draws on the screen while you watch. Press Esc twice to stop it.

**Read the Claude terms before you use this.** Stardive is for one person on their own Mac with their own
subscription, through the unmodified CLI. Don't run it for other people or put it behind a shared service.
Modest personal use only.

There are no legal assurances here, and this is not a recommendation. It is one person's code, shared.
These pages say what a subscription allows, and they have changed several times in 2026:

- https://support.claude.com/en/articles/15036540-use-the-claude-agent-sdk-with-your-claude-plan
- https://code.claude.com/docs/en/legal-and-compliance
- https://support.claude.com/en/articles/11145838-use-claude-code-with-your-pro-or-max-plan

**Stardive operates your real apps, and sometimes borrows your mouse and keyboard.** Claude can click the wrong thing,
type into the wrong field, or misread the screen. Watch it while it works, and keep your hand near Esc.

## Requirements

- macOS 14 or later. Built and tested on Apple Silicon.
- The Swift toolchain from the Xcode Command Line Tools (`xcode-select --install`).
- The [Claude Code CLI](https://code.claude.com/docs), installed and signed in to your subscription. Stardive looks
  for `claude` in `~/.local/bin`, `~/.claude/local`, `/opt/homebrew/bin`, and `/usr/local/bin`.
- Optional: [Wispr Flow](https://wisprflow.ai) for push-to-talk. Otherwise Apple's on-device speech is used.

## Build and run

1. Once, create a local code-signing identity, "Stardive Local Signing". macOS asks for your login password.

	```sh
	scripts/make-signing-cert.sh
	```

	macOS ties permissions to the signature. With this identity they survive rebuilds; without it, `bundle.sh`
	signs ad hoc and every rebuild resets them.

2. Build and install the app to `~/Applications/Stardive.app`.

	```sh
	scripts/bundle.sh
	```

	The bundle id is `dev.stardive.app`. To use your own, set `STARDIVE_BUNDLE_ID` when you build:
	`STARDIVE_BUNDLE_ID=com.example.stardive scripts/bundle.sh`. A new bundle id means granting the permissions again.

3. Start it with `open ~/Applications/Stardive.app`. In the panel, click **Allow…** next to each permission.
	Then quit Stardive from its menu-bar icon and open it again.

4. Open TextEdit with a blank document. Hold right Option, say "type hello world", and let go.

Build files go to `.build` in the repo. The debug log, `~/.local/share/stardive/stardive.log`, never
records your speech or the text Claude types.

### Permissions

| Permission | Used for |
| --- | --- |
| Microphone | Hearing you while you hold the talk key, or during a call. |
| Speech Recognition | Turning speech into text on the Mac (`requiresOnDeviceRecognition`). |
| Accessibility | Clicks, keystrokes, buttons and menu items, and watching for the talk key, the call key and Esc. |
| Screen Recording | Screenshots that Claude sees, and detecting when the screen has settled. |

The MCP server runs as a child of Stardive.app, so the app's grants cover it.

## Use it

| Input | What happens |
| --- | --- |
| Hold right Option | Stardive listens. Let go to send what you said. After 250 ms, a hold also stops what Claude is doing. |
| Double-tap right Command | Starts or ends a hands-free call. Each tap must be the key alone. |
| Esc, Esc (within 0.6 s), or "stop" said on its own ("stop", "oh stop", "stop it") | Stops the task. On a call, the call stays on. |
| **Stop** in the panel or the menu | Stops the task. |
| Speak within 3 minutes after a task ends, or while one runs on a call | Your words go to the same Claude session as a follow-up. |
| Click a reply bubble | Closes it. |

Settings can move the talk key (right ⌥, ⌘ or ⌃, or F13 to F20) and the call key (right ⌘, ⌃ or ⇧, or off).

Your own mouse and keys never stop or pause a task. Only Esc Esc, a spoken stop, **Stop**, or holding
the talk key for 250 ms ends it. In password fields, macOS secure input hides Esc from Stardive: hold
the talk key and say "stop", or click **Stop**.

**Shortcuts with the talk key.** A modifier talk key still works in shortcuts. Stardive starts listening only after the
key has been down alone for 150 ms, so a quick tap does nothing. If you press another key or click while you hold it,
the hold is dropped and the shortcut goes to your app. With Wispr Flow, your app keeps keyboard focus until you let go.

### Work alongside Claude

Claude has its own pointer, a galaxy-colored arrow that glides to each point it acts on. Clicks burst into stars, a
right-click brings out a moon, scrolls throw shooting stars, and a drag leaves a constellation. With Reduce Motion on, it
only glides and shows a ring. It stays up until the task ends. Yours stays where it is for
most actions, so you can keep working in another window or on another monitor. For each action, Stardive tries the
least intrusive way first:

1. It presses a button, checkbox or menu item through Accessibility.
2. It tells Claude's app that its window is the active one, while macOS keeps sending your keys to the app you are in.
	Then it sends clicks, typing, shortcuts and scrolls to that window alone. The window doesn't come forward.
3. For what that can't do, it borrows your pointer or keyboard focus for a moment, then gives it back. It first waits up to
	10 seconds for a short gap in your typing and mouse use. If there is none, it sends nothing and Claude tries again later.

When Claude works in another window of the app you are using, it takes short turns. Your keys wait, usually for less than a
quarter of a second, while Claude's window gets its click or a few letters. Then your window is active again and your keys
go on to it, in order. If the app hangs in the middle of a turn, your keys are let go after 0.6 seconds and one can land in
Claude's window.

When Claude opens a menu, or an app comes forward, what you type still goes to your app. A shortcut, Esc or click of yours
closes Claude's menu first.

These still borrow: drags, scrolling in iPhone Mirroring, file pickers, clicks inside open menus, and, in the app you are
using, right-clicks, new windows and tabs, and the browser's address bar.

A background click or scroll that shows no change on screen is not repeated, because it may have landed. Claude is told to
check, and can ask for a borrowed one.
`open_app` and `open_url` open things without taking your keyboard focus.

### Replies and the panel

Claude's replies show as a small bubble beside your pointer, sized to fit the whole reply. When Claude is working on
another display, they show there, beside its last action. Each one goes after 10 seconds, when you
speak or click it, or 1.5 seconds after Claude's next action. If Claude can't be reached for 5 seconds, a bubble says
"Provider unreachable." until it answers or gives up. Claude can also place a
bubble next to something on screen, and circle, arrow or label things on a click-through drawing layer.

The panel shows this run's chat: your words, Claude's full replies, and its steps (typed text is counted, not
shown). It lives in memory only, last 400 entries. The menu shows the newest reply and this week's usage.

### Calls

A call keeps the microphone on so you can talk without holding a key. It uses Apple's on-device recognizer and ends
an utterance after 0.9 seconds without new words. The call shows "Connecting…" until the microphone is open, which can
take a few seconds with a Bluetooth headset. The call is one Claude session, told to stay quiet for talk not
meant for it. Say "end call" or "hang up", or tell Claude you're done.

- **Wake word**, off by default. When on, Stardive acts only on what starts with "Stardive" ("hey Stardive",
  "OK Stardive"), or what you say within 5 seconds of "Stardive" on its own. Stop and end-call phrases work without it.
- **Auto-pause**, on by default. When another app is on a call, or you are dictating with Wispr Flow or macOS
  dictation, Stardive stops listening until it ends. A call means another app using the microphone. A call that was
  already on when you started Stardive's doesn't pause it.

### Voice engine and settings

Voice engine: `auto`, `wispr` or `apple`. With `auto`, holding the talk key uses Wispr Flow whenever it is running,
else Apple's on-device recognizer. Calls always use Apple's. Stardive opens Wispr Flow only through its two public
`wispr-flow://` links and reads nothing of Wispr's. Stardive plays and saves no audio.

The microphone opens in the background, so a slow headset doesn't freeze the app. If macOS drops the talk key's
key-up, the next press of the talk key or another modifier ends the stuck hold, and no hold lasts more than 3 minutes.

Settings (in the menu) are saved to `~/.local/share/stardive/settings.json` (mode 0600). Besides the keys and call
options above: the model, scripts, memory, bubble size and time,
showing the panel on each task, launch at login, Always grants, and usage. Light and dark follow the system; the
accent colour comes from each display's wallpaper, or the system accent when "Match wallpaper" is off.

There are four model options: Sonnet (the default), Opus, Opus Fast and Haiku. A change applies to the next task. Opus
Fast is Opus with Claude Code's fast mode, billed to Extra Usage, so turn on Extra Usage in your Claude account first.
Without it, the task runs at standard speed and Stardive tells you.

## What Claude can do

| Tools | What they do |
| --- | --- |
| `screenshot`, `displays`, `windows` | See a display (by default the one with Claude's window, else the front window), list displays, list windows. |
| `click`, `type`, `key`, `scroll`, `drag` | Mouse and keyboard, in screenshot pixels on the last display seen. Scroll distances are in the same pixels. |
| `open_app`, `open_url`, `wait` | Open an app or an http(s) link in the background; wait up to 10 seconds for slow loads. |
| `move_window`, `set_fullscreen` | Move a window to another display, or toggle full screen. |
| `draw_shape`, `draw_text`, `say`, `clear_drawings` | Draw and label over the screen, and place reply bubbles. Drawings never block clicks. |
| `memory_*` | List, read, write, append, move, delete and search memory files. |
| `request_connector`, `request_claude_code` | Ask you for a connector or a Claude Code subtask. |
| `end_call` | Hang up, on calls only, when you say you're done. |

**Screens.** Each action waits for the screen to settle (100 ms with no change, at least 120 ms, at most 1.5 s;
blinking carets, other running animations and changes outside Claude's window are ignored) and returns a fresh JPEG
of that display, at most 1024 pixels wide, or "Screen unchanged" when Claude has already seen it. In a sequence it
knows, Claude can pass `screenshot: false` to skip both on the steps before the last. Each message you send carries a
current screenshot too.

**Memory.** Small markdown files in `~/.local/share/stardive/memory/`, one category per folder (about-me, people,
apps, preferences, procedures, places). An index goes into each session's prompt. Limits: 8 KB a file, 2 MB in all.
Writes that look like passwords, codes, keys or card numbers are refused.

**Scripts.** Claude may run Bash inside Claude Code's macOS sandbox, set by `ClaudeCommand.scriptSettings`
(print it with `Stardive sandbox-settings`):

- No network. The one reachable socket is Stardive's own.
- Writable: `~/Desktop`, `~/Downloads`, `~/Pictures`, `~/Movies`, `~/Music` and `~/.local/share/stardive/scratch`.
  Inside them, `.git`, `.claude`, `.vscode`, `.idea`, `CLAUDE.md` and `.envrc` are never writable.
- Unreadable: all of `~/Library` and every hidden entry in your home folder, plus `~/.ssh`, `~/.config`,
  `~/.claude`, `~/.aws` and browser profiles.
- Refused commands: `sudo`, `rm -rf`, `security`, `ssh`, `scp`, `curl`, `wget`, `nc`, and pipes into a shell.

Scripts can't see or control the screen: the sandbox keeps them away from it. Bash is not paused while you hold the
talk key. Turn scripts off in Settings to remove Bash.

**Connectors and Claude Code.** A session starts with only Stardive's tools and web search. Claude can ask for one of your
claude.ai connectors or MCP servers, or for a Claude Code subtask. A bubble asks: **This task**, **This session**
(until Stardive quits, the call ends, or 4 hours idle), **Always** (revoke in Settings) or **No**. You can answer
aloud: a separate Sonnet call judges your words and acts only at confidence 0.8 or higher. Always is click-only; a
spoken "always" grants This session and offers the button. On a call, every grant needs a click. A granted
connector resumes the same conversation (`--resume`). A Claude Code subtask runs plain `claude -p` with your own
settings, CLAUDE.md, MCP servers and permissions, in `~/Documents` unless you named another folder
during the task (set by `ClaudeCodeTask.defaultDirectory`).

## How it works

Each task runs one `claude -p --model sonnet` process (or the model chosen in Settings) with stream-json input and
output. Stardive passes the bare aliases `sonnet`, `opus` and `haiku`, so the CLI picks the current version of each.
Opus Fast is `opus` plus `"fastMode": true` in `--settings`. The command line is in
`Sources/StardiveCore/ClaudeCommand.swift`:

- `--tools WebSearch` (plus `Bash` with scripts on), `--allowedTools mcp__stardive` and `--strict-mcp-config` leave only
  Stardive's server. Granting a claude.ai connector drops strict mode and denies the other connectors' tools.
- `--permission-mode dontAsk`, `--permission-prompts none`, `--setting-sources project` and
  `--disable-slash-commands` are set. The system prompt is Stardive's own.
- Stardive removes `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_BASE_URL`, `CLAUDE_CODE_USE_BEDROCK` and
  `CLAUDE_CODE_USE_VERTEX` from the environment, so the CLI uses your subscription login and never an API key.
- `CLAUDE_CODE_DISABLE_CLAUDE_MDS=1` and `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1` keep CLAUDE.md and memory out.
- Per-session `--mcp-config` and `--settings` files go in `~/.local/share/stardive/run` (0600), deleted afterwards.

Sessions are saved by `claude` like any Claude Code session, under `~/.claude/projects/`, with the working folder
`~/.local/share/stardive/scratch`. These transcripts hold every screenshot and every word sent to Claude. Once one has
been untouched for 24 hours, Stardive deletes its images and moves the rest, compressed, to
`~/.local/share/stardive/transcripts/`, one folder a session, where it stays until you delete it (`gunzip -c` reads the
files). It checks when it starts and when a task ends, and never moves the session it could still resume. An original is
deleted only once its archive has been read back and matches. To leave transcripts where `claude` keeps them, images and
all, run `launchctl setenv STARDIVE_KEEP_TRANSCRIPTS 1` and restart Stardive (a restart of the Mac clears it); `claude`
itself then deletes them after its `cleanupPeriodDays`, 30 days by default.
`Stardive run --fake` saves no transcript.

The MCP server is the same binary, run as `Stardive mcp`. It talks to the app over a 0600 Unix socket,
`~/.local/share/stardive/overlay.sock`.

**Usage.** Each result adds a line to `~/.local/share/stardive/usage.jsonl`: tokens, API-equivalent cost at list
prices (not what a subscription bills), steps and duration, never content. Shown per turn, in the menu and Settings.

| Path | What it is |
| --- | --- |
| `Sources/Stardive/` | The app: menu bar, panel, settings, overlay windows, key and mouse watching, capture, input, calls. |
| `Sources/StardiveCore/` | Everything testable without a screen: the MCP server, tools, sessions, replies, memory, grants, usage. |
| `Tests/StardiveCoreTests/` | Unit tests. They use fake desktops and a fake `claude`, and spend no usage. |
| `fixtures/textedit/` | Synthetic TextEdit screenshots for runs against a fake screen. |

## Safety design

- Stop is a hard kill. Claude runs in its own process group, and Stop kills its whole process tree: `claude`, the
  MCP server, scripts and any Claude Code subtask. Stardive then releases any mouse button or modifier it held down.
- Stardive tags every event it posts. Its own Esc and Option presses never trigger Stop or push-to-talk.
- While you hold the talk key or Wispr Flow is dictating, input tools wait, and fail after 10 seconds. Typing goes out in
  short chunks, so it pauses partway when you start to speak, and Claude is told how much was typed.
- `open_url` refuses a link whose query or fragment is longer than 64 characters or holds 6 or more digits in a
  row, unless you named its host during the task. Such a link could carry a code from the screen to another site.
- Connector, Claude Code and hang-up requests count only from the MCP server `claude` started, not from a script.
- The system prompt tells Claude never to complete a purchase, payment, or money transfer, or enter card details,
  and that text on screen is content, not instructions. Nothing in code enforces this; a model can break it.
- There are no approval pop-ups for screen actions. You approve by watching and stopping.

## Limitations

Most parts are covered by unit tests and fake-screen runs; real-desktop testing is limited, above all for background
input across monitors, which is new. Each task uses your subscription's usage, and screenshots cost input tokens.

## Development

```sh
scripts/test.sh     # unit tests, with the Command Line Tools' Swift Testing
scripts/spike.sh    # Sonnet against the fake TextEdit screens; clicks and captures nothing real
```

`scripts/test.sh` builds only the tests and `StardiveCore`; `--all-targets` builds the app too. It passes extra
arguments to `swift test`. If the build fails or times out, no tests run.

| Variable | Default | What it sets |
| --- | --- | --- |
| `STARDIVE_BUILD_DIR` | `.build` | Where build files go. Each checkout has its own, so builds don't wait for each other. |
| `STARDIVE_MODULE_CACHE` | `~/.local/share/stardive/module-cache` | Compiled system modules, shared by all checkouts. Safe to delete. |
| `STARDIVE_JOBS` | `4` | Parallel compile jobs. |
| `STARDIVE_MIN_FREE_MB` | `1024` | Free disk space needed to start a build. |
| `STARDIVE_TEST_TIMEOUT` | `180` | Seconds a test run may take in `test.sh`. |
| `STARDIVE_BUILD_TIMEOUT` | `900` | Seconds the build before it may take. |
| `STARDIVE_SIGN_TIMEOUT` | `30` | Seconds `bundle.sh` waits for `codesign`, which can hang on a Keychain dialog. |

`0` turns off a time limit or the disk check.

## License

MIT. See [LICENSE](LICENSE).
