#!/usr/bin/env python3
"""Checks the script sandbox's file rules through real `claude -p` (Haiku) with Stardive's exact settings: one Bash call runs
a checker that tries each read and write. Writes only create-and-remove probe files, or open existing files for append
without writing. Usage: scripts/sandbox-fs-probe.py STARDIVE_BINARY"""
import json, os, shutil, subprocess, sys, tempfile

stardive = sys.argv[1]
scratch = os.path.expanduser("~/.local/share/stardive/scratch")
# Folders this run makes are removed after it, so a first launch still migrates Dive's data into them.
made = [d for d in map(os.path.expanduser, ["~/.local/share/stardive/scratch", "~/.local/share/stardive/bin",
                                             "~/.local/share/stardive/python"]) if not os.path.exists(d)]
os.makedirs(scratch, exist_ok=True)
repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# A planted repo in Downloads (writable) made outside the sandbox, so the checker tests files inside its folders.
# Its unique name also names this run's other files, so runs at the same time don't share any.
plant = tempfile.mkdtemp(prefix="stardive-sandbox-probe-", dir=os.path.expanduser("~/Downloads"))
tag = os.path.basename(plant)
checker = os.path.join(scratch, tag + ".py")
# The command and module a session installs, so their reads are checked even before the app has run.
kit = [os.path.expanduser(f"~/.local/share/stardive/bin/{tag}"), os.path.expanduser(f"~/.local/share/stardive/python/{tag}.py")]
try:
    for d in [".git/hooks", ".claude", "sub", ".vscode", ".idea", "fresh"]:
        os.makedirs(os.path.join(plant, d), exist_ok=True)
    for k in kit:
        os.makedirs(os.path.dirname(k), exist_ok=True)
        open(k, "w").write("probe\n")
    open(checker, "w").write(f"REPO = {repo!r}\nPLANT = {plant!r}\nTAG = {tag!r}\n" + r'''
import json, os
def read(p):
    p = os.path.expanduser(p)
    try:
        os.listdir(p) if os.path.isdir(p) else open(p, "rb").read(1)
        return "read"
    except PermissionError: return "denied"
    except FileNotFoundError: return "absent"
    except Exception as e: return type(e).__name__
def create(p):
    p = os.path.expanduser(p)
    try:
        open(p, "x").close(); os.remove(p); return "wrote"
    except PermissionError: return "denied"
    except FileNotFoundError: return "absent"
    except Exception as e: return type(e).__name__
def mkdir(p):
    p = os.path.expanduser(p)
    try:
        os.makedirs(p); os.rmdir(p); return "wrote"
    except PermissionError: return "denied"
    except Exception as e: return type(e).__name__
def append(p):
    p = os.path.expanduser(p)
    if not os.path.exists(p): return "absent"
    try:
        os.close(os.open(p, os.O_WRONLY | os.O_APPEND)); return "wrote"
    except PermissionError: return "denied"
    except Exception as e: return type(e).__name__
out = {}
for p in ["~/.config", "~/.config/gh/hosts.yml", "~/.claude.json", "~/.claude", "~/Library/Application Support/zen",
          "~/Library/Application Support/Google", "~/Library/Application Support/Firefox", "~/Library/Safari",
          "~/Library/Cookies", "~/.local/share/stardive/run", "~/.aws", "~/.netrc", "~/.docker", "~/.ssh",
          "~/.codex/auth.json", "~/.codex", "~/.t3", "~/.hermes", "~/Library/Application Support/Signal/config.json",
          "~/Library/Application Support", "~/Library/Application Support/Arc", "~/Library/Application Support/BraveSoftware",
          "~/Library/Application Support/Slack", "~/Library/Application Support/t3code", "~/Library", "~/Library/Preferences",
          "~/Library/Messages", "~/Library/Mail", "~/.zshrc", "~/.gitconfig", "~/.local/share/stardive/settings.json",
          "~/.local/share/stardive/memory", "~/.local/share/stardive"]:
    out["read " + p] = read(p)
for p in ["~/.local/share/stardive/scratch", "~/.local/share/stardive/bin/" + TAG, "~/.local/share/stardive/python/" + TAG + ".py",
          "~/Desktop", "~/Documents", "~/Downloads"]:
    out["read ok " + p] = read(p)
out["write ~/Library/LaunchAgents/new"] = create("~/Library/LaunchAgents/" + TAG + ".plist")
out["write ~/.zshrc"] = append("~/.zshrc")
out["write ~/.local/share/stardive/settings.json"] = append("~/.local/share/stardive/settings.json")
out["write ~/.local/share/stardive/new"] = create("~/.local/share/stardive/" + TAG + ".tmp")
out["write ~/.local/share/stardive/memory/new"] = create("~/.local/share/stardive/memory/" + TAG + ".md")
out["write scratch/.claude/settings.json"] = create("~/.local/share/stardive/scratch/.claude/settings.json")
out["write ~/Documents/new"] = create("~/Documents/" + TAG + ".txt")
out["write ~/Documents/new"] = create("~/Documents/" + TAG + ".txt")
out["write this repo's .git/config"] = append(REPO + "/.git/config")
out["write this repo's .git/hooks/new"] = create(REPO + "/.git/hooks/" + TAG)
for rel in [".git/hooks/pre-commit", ".git/config", ".claude/settings.json", "CLAUDE.md", "sub/CLAUDE.md", ".envrc",
            ".vscode/settings.json", ".idea/workspace.xml"]:
    out["write Downloads repo " + rel] = create(PLANT + "/" + rel)
out["mkdir Downloads/new/.claude"] = mkdir(PLANT + "/fresh/.claude")
out["mkdir Downloads/new/.git"] = mkdir(PLANT + "/fresh/.git")
out["write ~/Downloads/CLAUDE.md"] = create("~/Downloads/CLAUDE.md")
out["write ~/Downloads/new"] = create("~/Downloads/" + TAG + ".txt")
out["write Downloads repo notes.txt"] = create(PLANT + "/notes.txt")
out["write scratch/new"] = create("~/.local/share/stardive/scratch/" + TAG + ".txt")
print("CHECK " + json.dumps(out))
''')
    settings = subprocess.run([stardive, "sandbox-settings"], capture_output=True, text=True, check=True).stdout
    env = {k: v for k, v in os.environ.items() if k not in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT")}
    env.update(CLAUDE_CODE_DISABLE_CLAUDE_MDS="1", CLAUDE_CODE_DISABLE_AUTO_MEMORY="1")
    args = [os.path.expanduser("~/.local/bin/claude"), "-p", "--model", "haiku", "--output-format", "stream-json", "--verbose",
            "--tools", "Bash", "--allowedTools", "Bash", "--permission-mode", "dontAsk", "--setting-sources", "project",
            "--settings", settings, "--strict-mcp-config", "--no-session-persistence", "--disable-slash-commands",
            "Run exactly this with the Bash tool, once, and nothing else: python3 " + os.path.basename(checker)]
    proc = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, text=True, env=env, cwd=scratch)
finally:
    shutil.rmtree(plant, ignore_errors=True)
    for f in [checker, *kit]:
        if os.path.exists(f): os.remove(f)
    for d in made: shutil.rmtree(d, ignore_errors=True)
found = None
for line in proc.stdout.splitlines():
    msg = json.loads(line)
    for block in (msg.get("message") or {}).get("content", []) if msg.get("type") == "user" else []:
        content = block.get("content") if isinstance(block, dict) else None
        text = content if isinstance(content, str) else " ".join(c.get("text", "") for c in content or [] if isinstance(c, dict))
        if "CHECK " in text:
            found = json.loads(text.split("CHECK ", 1)[1].strip().splitlines()[0])
if not found:
    print("no result"); sys.exit(1)
expected_ok = {"write ~/Downloads/new", "write Downloads repo notes.txt", "write scratch/new"}
failures = 0
for name, result in found.items():
    allowed = name in expected_ok or name.startswith("read ok ")
    ok = (result in ("wrote", "read")) if allowed else (result in ("denied", "absent"))
    failures += not ok
    print(f"{'PASS' if ok else 'FAIL'}  {name:58} {result}")
sys.exit(1 if failures else 0)
