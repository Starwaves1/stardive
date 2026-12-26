#!/bin/sh
# Builds and tests Stardive without overloading the Mac: queued machine-wide, low priority, time-limited, in this
# checkout's own .build. Usage: scripts/agent-check.sh test|build|clean-builds [--help]
set -eu
cd "$(dirname "$0")/.."
exec python3 -I - "$@" <<'PY'
import argparse, contextlib, fcntl, hashlib, json, os, re, shutil, signal, subprocess, sys, time

ENVIRONMENT = """environment:
  STARDIVE_JOBS=4               compiler jobs per build
  STARDIVE_BUILD_TIMEOUT=900    seconds before a build is killed
  STARDIVE_TEST_TIMEOUT=180     seconds before a test run is killed
  STARDIVE_MIN_FREE_MB=4096     free disk space needed to start
  STARDIVE_SLOTS                runs allowed at once (default: 2, or 1 while the Mac is busy)
  STARDIVE_MAX_LOAD             load average that counts as busy (default: 1.2 per CPU)
  STARDIVE_MAX_SWAP_MB          swap in use that counts as busy (default: half of memory)
  STARDIVE_LOCK_DIR             default: ~/.cache/stardive-build-slots
  STARDIVE_MODULE_CACHE         default: ~/.local/share/stardive/module-cache"""

DEFAULTS = {"STARDIVE_JOBS": 4, "STARDIVE_BUILD_TIMEOUT": 900, "STARDIVE_TEST_TIMEOUT": 180, "STARDIVE_MIN_FREE_MB": 4096}
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
GRACE = 5  # seconds between SIGTERM and SIGKILL
MB = 1 << 20
TOP = os.path.realpath(os.getcwd())
SCRATCH = ".build"
STAMP = os.path.join(SCRATCH, "agent-check-built")  # when the last good test build started; missing after a failed build
LOCK_DIR = os.environ.get("STARDIVE_LOCK_DIR") or os.path.expanduser("~/.cache/stardive-build-slots")


class Failed(Exception):
    def __init__(self, message, code=1):
        super().__init__(message)
        self.code = code


def say(text):
    print(f"agent-check: {text}", flush=True)


def setting(name, default=None, minimum=1):
    text = os.environ.get(name) or str(DEFAULTS[name] if default is None else default)
    if not re.fullmatch(r"\d+", text) or int(text) < minimum:
        raise Failed(f"{name} must be a whole number, {minimum} or more, not {text!r}.", 2)
    return int(text)


# The Mac's state

def sysctl(name):
    return subprocess.run(["sysctl", "-n", name], capture_output=True, text=True).stdout


def swap_used_mb():
    found = re.search(r"used = ([\d.]+)M", sysctl("vm.swapusage"))
    return float(found.group(1)) if found else 0.0


def slots_open():
    """How many runs may go at once, and why."""
    if os.environ.get("STARDIVE_SLOTS"):
        return setting("STARDIVE_SLOTS", 2), "STARDIVE_SLOTS"
    load, max_load = os.getloadavg()[0], setting("STARDIVE_MAX_LOAD", int(os.cpu_count() * 1.2), 0)
    if load > max_load:
        return 1, f"load {load:.1f} is over {max_load}"
    swap, max_swap = swap_used_mb(), setting("STARDIVE_MAX_SWAP_MB", int(sysctl("hw.memsize") or 0) // MB // 2, 0)
    if swap > max_swap:
        return 1, f"swap {swap:.0f} MB is over {max_swap}"
    return 2, "the Mac is quiet"


def preflight():
    free, needed = shutil.disk_usage(TOP).free // MB, setting("STARDIVE_MIN_FREE_MB")
    say(f"load {os.getloadavg()[0]:.1f} on {os.cpu_count()} CPUs, swap used {swap_used_mb():.0f} MB, disk free {free} MB")
    if free < needed:
        raise Failed(f"only {free} MB of disk is free and {needed} MB is needed (STARDIVE_MIN_FREE_MB). "
                     "See what old builds use: scripts/agent-check.sh clean-builds")


# Locks. The kernel's flock is the lock, so it ends with its holder. The file's text only says who that is.

def try_lock(name):
    file = open(os.path.join(LOCK_DIR, name), "a+")
    try:
        fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return file
    except BlockingIOError:
        file.close()
        return None


def holder(name):
    try:
        with open(os.path.join(LOCK_DIR, name)) as file:
            return json.load(file)
    except (OSError, ValueError):
        return None  # just taken, or just released


def sign(file):
    file.seek(0)
    with contextlib.suppress(ValueError, KeyError):
        say(f"cleared a stale lock: PID {json.load(file)['pid']} is gone")
    file.truncate(0)
    json.dump({"pid": os.getpid(), "worktree": TOP, "command": " ".join(sys.argv[1:]), "since": time.time()}, file)
    file.flush()


def release(file):
    file.truncate(0)
    file.close()


def tree_lock(path):
    return f"worktree-{hashlib.sha256(path.encode()).hexdigest()[:12]}.lock"


def take_worktree():
    name = tree_lock(TOP)
    return try_lock(name), [name], "another run in this worktree"


def take_slot():
    """Takes a free slot when fewer runs are going than the Mac has room for. The gate makes count-then-take one step."""
    allowed, why = slots_open()
    with open(os.path.join(LOCK_DIR, "gate.lock"), "a") as gate:
        fcntl.flock(gate, fcntl.LOCK_EX)
        names = {f"slot-{n}.lock" for n in range(1, allowed + 1)}
        names |= {name for name in os.listdir(LOCK_DIR) if name.startswith("slot-")}
        files = {name: try_lock(name) for name in sorted(names)}
        busy = [name for name, file in files.items() if not file]
        free = [file for file in files.values() if file]
        taken = free.pop(0) if len(busy) < allowed else None
        for file in free:
            file.close()
    return taken, busy, f"a build slot ({allowed} allowed: {why})"


@contextlib.contextmanager
def held(take):
    shown, shown_at = None, 0
    while True:
        file, busy, what = take()
        if file:
            break
        holders = [holder(name) for name in busy]
        pids = [h and h["pid"] for h in holders]
        if pids != shown or time.monotonic() - shown_at > 30:
            shown, shown_at = pids, time.monotonic()
            say(f"waiting for {what}")
            for h in filter(None, holders):
                say(f"  held by PID {h['pid']} for {time.time() - h['since']:.0f}s in {h['worktree']}: {h['command']}")
        time.sleep(1)
    try:
        sign(file)
        yield
    finally:
        release(file)


# Running swift

def interrupted(signum, _frame):
    raise Failed(f"stopped by {signal.Signals(signum).name}", 128 + signum)


def groups(session):
    """Process groups in a session. SwiftPM gives its test helper a group of its own, so killing swift's group isn't enough."""
    found = set()
    for pid in map(int, subprocess.run(["ps", "-axo", "pid="], capture_output=True, text=True).stdout.split()):
        with contextlib.suppress(OSError):  # exited since ps ran
            if os.getsid(pid) == session:
                found.add(os.getpgid(pid))
    return found


def end(process):
    """Ends everything the command started, even after it exits: a leftover would run on without a slot or a limit."""
    signal.pthread_sigmask(signal.SIG_BLOCK, SIGNALS)
    try:
        for sig in (signal.SIGTERM, signal.SIGKILL):
            deadline = time.monotonic() + GRACE
            while True:
                process.poll()  # reaps it, so it stops counting as alive
                alive = groups(process.pid)
                if not alive:
                    return
                if time.monotonic() > deadline:
                    break
                for group in alive:
                    with contextlib.suppress(ProcessLookupError, PermissionError):
                        os.killpg(group, sig)
                time.sleep(0.1)
    finally:
        signal.pthread_sigmask(signal.SIG_UNBLOCK, SIGNALS)


def step(name, command, times):
    variable = f"STARDIVE_{name.upper()}_TIMEOUT"
    limit = setting(variable)
    start = time.monotonic()
    process = subprocess.Popen(["nice", "-n", "10", *command], stdin=subprocess.DEVNULL, start_new_session=True)
    try:
        code = process.wait(timeout=limit)
    except subprocess.TimeoutExpired:
        raise Failed(f"{name} timed out after {limit}s and was killed ({variable})", 124) from None
    finally:
        end(process)
        times[name] = time.monotonic() - start
    if code:
        raise Failed(f"{name} failed (exit {code})", code if code > 0 else 128 - code)


def swift_flags(release):
    cache = os.environ.get("STARDIVE_MODULE_CACHE") or os.path.expanduser("~/.local/share/stardive/module-cache")
    flags = ["--scratch-path", SCRATCH, "-j", str(setting("STARDIVE_JOBS")), "-Xswiftc", "-module-cache-path", "-Xswiftc", cache]
    if release:
        return ["-c", "release", *flags]
    # Swift Testing from the Command Line Tools. App builds use these flags too: a different set recompiles everything.
    frameworks = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
    for flag in (f"-F{frameworks}", "-Xfrontend", "-disable-cross-import-overlays"):
        flags += ["-Xswiftc", flag]
    for flag in (f"-F{frameworks}", "-rpath", frameworks):
        flags += ["-Xlinker", flag]
    return flags


def read_stamp():
    try:
        with open(STAMP) as file:
            return float(file.read())
    except (OSError, ValueError):
        return None


def write_stamp(built):
    if built is not None:
        os.makedirs(SCRATCH, exist_ok=True)
        with open(STAMP, "w") as file:
            file.write(repr(built))


def require_fresh_build():
    built = read_stamp()
    if built is None:
        raise Failed("--skip-build refused: the last build here failed, timed out or never ran. Run without --skip-build.")
    for source in ("Package.swift", "Sources", "Tests"):
        for path in [source, *(os.path.join(d, f) for d, dirs, files in os.walk(source) for f in dirs + files)]:
            if os.lstat(path).st_mtime > built:  # a folder's time covers files removed or renamed
                raise Failed(f"--skip-build refused: {path} changed since the last build. Run without --skip-build.")


def build(targets, args, times):
    if args.command == "build" and args.release:
        return step("build", ["swift", "build", *targets, *swift_flags(True)], times)
    # Only a test build makes the test binary fresh. An app build that succeeds leaves it as fresh as it was.
    built = time.time() if args.command == "test" else read_stamp()
    with contextlib.suppress(FileNotFoundError):
        os.remove(STAMP)
    step("build", ["swift", "build", *targets, *swift_flags(False)], times)
    write_stamp(built)


def check(args, times):
    for name in DEFAULTS:
        setting(name)  # a bad value fails now, not after the build
    preflight()
    os.makedirs(LOCK_DIR, exist_ok=True)
    start = time.monotonic()
    try:
        with held(take_worktree), held(take_slot):
            times["queue"] = time.monotonic() - start
            if times["queue"] > 5:
                preflight()  # the disk may have filled while this run waited
            if args.command == "build":
                return build([], args, times)
            if args.skip_build:
                require_fresh_build()
            else:
                build(["--build-tests"] if args.all_targets else ["--product", "StardivePackageTests"], args, times)
            step("test", ["swift", "test", "--skip-build", *swift_flags(False), *args.passed], times)
    finally:
        times.setdefault("queue", time.monotonic() - start)


# clean-builds

def git(*args, cwd=TOP, text=None, ok=(0,)):
    done = subprocess.run(["git", *args], cwd=cwd, input=text, capture_output=True, text=True, errors="replace")
    if done.returncode not in ok:
        raise Failed(f"git {args[0]} failed in {cwd}: {done.stderr.strip()}")
    return done.stdout.strip()


def patch_ids(diff):
    return {line.split()[0] for line in git("patch-id", "--stable", text=diff).splitlines()}


def why_keep(tree, main):
    """Why this worktree's build should stay, or None when its work is merged and nothing is using it."""
    if tree == TOP:
        return "current worktree"
    head, tip = git("rev-parse", "HEAD", cwd=tree), git("rev-parse", main)
    if head == tip or git("branch", "--show-current", cwd=tree) == "main":
        return "no work of its own yet"
    if git("status", "--porcelain", cwd=tree):
        return "uncommitted changes"
    base = git("merge-base", head, tip, ok=(0, 1))
    if base == head:
        return None
    # A squash merge leaves no ancestry, so look for one commit on main with the branch's whole diff.
    commits = git("rev-list", f"{base}..{tip}") if base else ""
    squashed = commits and patch_ids(git("diff-tree", "--stdin", "-r", "-p", text=commits + "\n") + "\n")
    if squashed and patch_ids(git("diff-tree", "-r", "-p", base, head) + "\n") & squashed:
        return None
    return "not merged"


def swiftpm_running(scratch):
    """Catches builds started without this script. SwiftPM leaves its PID in .lock, and doesn't clear it when it exits."""
    try:
        with open(os.path.join(scratch, ".lock")) as file:
            pid = int(file.read())
    except (FileNotFoundError, ValueError):
        return False
    command = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return os.path.basename(command).startswith("swift")


def clean_builds(apply):
    os.makedirs(LOCK_DIR, exist_ok=True)
    main = "origin/main" if git("branch", "--remotes", "--list", "origin/main") else "main"
    trees = [line[9:] for line in git("worktree", "list", "--porcelain").splitlines() if line.startswith("worktree ")]
    total = reclaimed = 0
    for tree in map(os.path.realpath, trees):
        scratch = os.path.join(tree, SCRATCH)
        if os.path.islink(scratch) or not os.path.isdir(scratch):
            continue
        size = int(subprocess.run(["du", "-sk", scratch], capture_output=True, text=True).stdout.split()[0]) // 1024
        total += size
        lock = try_lock(tree_lock(tree))  # held while deleting, so no run can start in the folder
        try:
            keep = "build running" if not lock or swiftpm_running(scratch) else why_keep(tree, main)
            if not keep:
                reclaimed += size
                if apply:
                    shutil.rmtree(scratch)
        finally:
            if lock:
                lock.close()
        action = f"kept, {keep}" if keep else "removed" if apply else "would remove"
        print(f"{size:>7} MB  {tree}  ({action})")
    print(f"{total:>7} MB  in all, {reclaimed} MB {'removed' if apply else 'removable with --apply'} (merged into {main}, no build running)")


def parse():
    parser = argparse.ArgumentParser(prog="scripts/agent-check.sh", allow_abbrev=False, epilog=ENVIRONMENT,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    test = commands.add_parser("test", allow_abbrev=False, help="build the tests, then run them")
    test.add_argument("--filter", action="append", default=[], metavar="REGEX", help="run only matching tests")
    test.add_argument("--skip", action="append", default=[], metavar="REGEX", help="leave out matching tests")
    test.add_argument("--no-parallel", action="store_true", help="run one test at a time")
    which = test.add_mutually_exclusive_group()
    which.add_argument("--all-targets", action="store_true", help="build the app too, not just the tests and StardiveCore")
    which.add_argument("--skip-build", action="store_true", help="rerun the last build; refused if it failed or sources changed")
    app = commands.add_parser("build", allow_abbrev=False, help="build the app")
    app.add_argument("--release", action="store_true")
    clean = commands.add_parser("clean-builds", allow_abbrev=False, help="list worktrees' .build folders")
    clean.add_argument("--apply", action="store_true", help="delete those of merged worktrees that nothing is building in")
    args = parser.parse_args()
    if args.command == "test":
        args.passed = [part for name in ("filter", "skip") for value in getattr(args, name) for part in (f"--{name}", value)]
        args.passed += ["--no-parallel"] if args.no_parallel else []
    return args


def main():
    args = parse()
    times, start = {}, time.monotonic()
    try:
        if args.command == "clean-builds":
            return clean_builds(args.apply)
        for s in SIGNALS:
            signal.signal(s, interrupted)
        check(args, times)
    except Failed as failure:
        print(f"agent-check: {failure}", file=sys.stderr, flush=True)
        return failure.code
    finally:
        if args.command != "clean-builds":
            seconds = {name: times.get(name, 0) for name in ("queue", "build", "test")}
            parts = [f"{name}={value:.1f}s" for name, value in {**seconds, "total": time.monotonic() - start}.items()]
            print(f"timing: {' '.join(parts)} load={os.getloadavg()[0]:.1f}", flush=True)


sys.exit(main())
PY
