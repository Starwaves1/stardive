#!/usr/bin/env python3
"""Tests scripts/agent-check.sh in throwaway repos with a stand-in `swift`, so nothing compiles. Takes about 15 seconds.
Usage: scripts/agent-check-test.py [part of a test's name]"""
import json, os, re, shutil, signal, subprocess, sys, tempfile, time, unittest
from concurrent.futures import ThreadPoolExecutor

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "agent-check.sh")
FAKE_SWIFT = """#!/bin/sh
echo "$*" >> "$FAKE_LOG"
case "$1" in build) eval "${FAKE_BUILD:-:}" ;; test) eval "${FAKE_TEST:-:}" ;; esac
"""
# Like SwiftPM's test helper: a process in a group of its own.
HANG = """python3 -c 'import os, signal, time
os.setpgid(0, 0)
open(os.environ["HUNG"], "w").write(str(os.getpid())); time.sleep(60)'"""


IGNORES_SIGTERM = HANG.replace("os.setpgid", "signal.signal(signal.SIGTERM, signal.SIG_IGN); os.setpgid")


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def wait_for(condition, seconds=15):
    deadline = time.monotonic() + seconds
    while not condition():
        if time.monotonic() > deadline:
            raise AssertionError("timed out waiting")
        time.sleep(0.05)


class AgentCheckTests(unittest.TestCase):
    def setUp(self):
        self.root = os.path.realpath(tempfile.mkdtemp(prefix="agent-check-test-"))
        self.addCleanup(shutil.rmtree, self.root)
        self.locks, self.log, self.hung = (os.path.join(self.root, name) for name in ("locks", "swift.log", "hung"))
        os.mkdir(self.locks)
        os.mkdir(os.path.join(self.root, "bin"))
        self.write(os.path.join(self.root, "bin/swift"), FAKE_SWIFT, 0o755)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("STARDIVE_", "GIT_"))}
        self.env = {**env, "PATH": f"{self.root}/bin:{env['PATH']}", "STARDIVE_LOCK_DIR": self.locks, "STARDIVE_SLOTS": "1",
                    "STARDIVE_MIN_FREE_MB": "1", "FAKE_LOG": self.log, "HUNG": self.hung, "GIT_CONFIG_GLOBAL": "/dev/null",
                    **{f"GIT_{who}_{what}": "test@example.com" for who in ("AUTHOR", "COMMITTER") for what in ("NAME", "EMAIL")}}
        self.repo = os.path.join(self.root, "repo")
        os.mkdir(self.repo)
        self.git("init", "-q", "-b", "main")
        self.write(f"{self.repo}/Package.swift", "// package\n")
        self.write(f"{self.repo}/Sources/a.swift", "// a\n")
        self.write(f"{self.repo}/Tests/t.swift", "// t\n")
        self.write(f"{self.repo}/.gitignore", ".build/\n")
        os.mkdir(f"{self.repo}/scripts")
        shutil.copy(SCRIPT, f"{self.repo}/scripts/agent-check.sh")
        self.commit(self.repo)

    def write(self, path, text, mode=0o644):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as file:
            file.write(text)
        os.chmod(path, mode)

    def git(self, *args, cwd=None):
        subprocess.run(["git", *args], cwd=cwd or self.repo, env=self.env, check=True, capture_output=True)

    def commit(self, tree):
        self.git("add", "-A", cwd=tree)
        self.git("commit", "-qm", "change", cwd=tree)

    def worktree(self, name):
        path = os.path.join(self.root, name)
        self.git("worktree", "add", "-q", "-b", name, path)
        return path

    def start(self, *args, tree=None, **env):
        process = subprocess.Popen([f"{tree or self.repo}/scripts/agent-check.sh", *args], env={**self.env, **env},
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait)
        self.addCleanup(process.terminate)
        return process

    def run_check(self, *args, **options):
        process = self.start(*args, **options)
        output = process.communicate(timeout=60)[0]
        return process.returncode, output

    def swift_calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log) as file:
            return [line.split()[0] for line in file]

    def timing(self, output):
        """The split timing, which must be the last line of every run."""
        found = re.fullmatch(r"timing: queue=([\d.]+)s build=([\d.]+)s test=([\d.]+)s total=([\d.]+)s load=[\d.]+", output.splitlines()[-1])
        self.assertTrue(found, output)
        return dict(zip(("queue", "build", "test", "total"), map(float, found.groups())))

    def hold(self, tree, **env):
        """A run that holds its locks until terminated."""
        process = self.start("test", tree=tree, FAKE_TEST=HANG, **env)
        wait_for(lambda: os.path.exists(self.hung) and os.path.getsize(self.hung))
        return process

    # Steps and timing

    def test_builds_then_tests_with_filter_and_splits_the_time(self):
        code, output = self.run_check("test", "--filter", "KeyCombo", FAKE_BUILD="sleep 1", FAKE_TEST="sleep 2", STARDIVE_JOBS="3")
        self.assertEqual(code, 0, output)
        with open(self.log) as file:
            build, test = file.read().splitlines()
        self.assertIn("build --product StardivePackageTests --scratch-path .build -j 3 ", build)
        self.assertNotIn("KeyCombo", build)
        self.assertRegex(test, r"^test --skip-build .*-j 3 .*--filter KeyCombo$")
        timing = self.timing(output)
        self.assertTrue(1 <= timing["build"] and 2 <= timing["test"], timing)
        self.assertLessEqual(timing["queue"] + timing["build"] + timing["test"], timing["total"] + 0.2)
        self.assertRegex(output, r"load [\d.]+ on \d+ CPUs, swap used \d+ MB, disk free \d+ MB")

    def test_runs_at_low_priority(self):
        nice = "ps -o nice= -p $$"
        code, output = self.run_check("test", FAKE_BUILD=nice, FAKE_TEST=nice)
        low = str(min(os.nice(0) + 10, 20))
        self.assertEqual((code, re.findall(r"^ *(\d+)$", output, re.M)), (0, [low, low]), output)

    def test_failed_build_never_tests(self):
        code, output = self.run_check("test", FAKE_BUILD="exit 3")
        self.assertEqual((code, self.swift_calls()), (3, ["build"]), output)
        self.timing(output)

    def test_failed_tests_fail_the_run(self):
        self.assertEqual(self.run_check("test", FAKE_TEST="exit 1")[0], 1)

    # --skip-build

    def test_skip_build_needs_a_good_build_of_these_sources(self):
        def skip():
            return self.run_check("test", "--skip-build")
        self.assertIn("--skip-build refused", skip()[1])
        self.assertEqual(self.swift_calls(), [])

        self.assertEqual(self.run_check("test")[0], 0)
        self.assertEqual(skip()[0], 0)
        self.assertEqual(self.run_check("build")[0], 0)
        self.assertEqual(skip()[0], 0, "a good app build leaves the test build usable")

        self.write(f"{self.repo}/Sources/a.swift", "// edited\n")
        code, output = skip()
        self.assertEqual(code, 1)
        self.assertIn("Sources/a.swift changed", output)
        self.assertEqual(self.run_check("build")[0], 0)
        self.assertEqual(skip()[0], 1, "an app build doesn't refresh the test binary")

        self.assertEqual(self.run_check("test")[0], 0)
        os.remove(f"{self.repo}/Sources/a.swift")
        self.assertEqual(skip()[0], 1, "a removed file is a change")

    def test_skip_build_refused_after_failed_or_timed_out_build(self):
        for broken in ({"FAKE_BUILD": "exit 1"}, {"FAKE_BUILD": "sleep 30", "STARDIVE_BUILD_TIMEOUT": "1"}):
            self.assertEqual(self.run_check("test")[0], 0)
            self.assertNotEqual(self.run_check("test", **broken)[0], 0)
            before = self.swift_calls()
            code, output = self.run_check("test", "--skip-build")
            self.assertEqual((code, self.swift_calls()), (1, before), output)
            self.assertIn("--skip-build refused", output)

    # Limits

    def test_timeout_kills_the_whole_tree_and_frees_the_slot(self):
        code, output = self.run_check("test", FAKE_TEST=IGNORES_SIGTERM, STARDIVE_TEST_TIMEOUT="2")
        self.assertEqual(code, 124, output)
        self.assertIn("test timed out after 2s", output)
        with open(self.hung) as file:
            self.assertFalse(alive(int(file.read())))
        self.assertGreaterEqual(self.timing(output)["test"], 2)
        code, output = self.run_check("test")
        self.assertEqual(code, 0)
        self.assertNotIn("waiting", output)

    def test_terminating_the_run_kills_the_tree(self):
        process = self.hold(self.repo)
        with open(self.hung) as file:
            pid = int(file.read())
        process.send_signal(signal.SIGTERM)
        output = process.communicate(timeout=30)[0]
        self.assertEqual(process.returncode, 128 + signal.SIGTERM, output)
        self.assertFalse(alive(pid))
        self.timing(output)

    def test_low_disk_fails_before_building(self):
        code, output = self.run_check("test", STARDIVE_MIN_FREE_MB="999999999")
        self.assertEqual((code, self.swift_calls()), (1, []))
        self.assertIn("999999999 MB is needed", output)
        self.timing(output)

    def test_bad_setting_fails_before_building(self):
        code, output = self.run_check("test", STARDIVE_TEST_TIMEOUT="0")
        self.assertEqual((code, self.swift_calls()), (2, []), output)

    # Locks

    def test_waits_for_a_slot_and_shows_the_holder(self):
        other = self.worktree("other")
        first = self.hold(other)
        second = self.start("test", "--filter", "Mine")
        lines = [second.stdout.readline() for _ in range(3)]
        self.assertIn("waiting for a build slot (1 allowed", lines[1])
        self.assertRegex(lines[2], rf"held by PID {first.pid} for \d+s in {re.escape(other)}: test$")
        first.terminate()
        output = second.communicate(timeout=30)[0]
        self.assertEqual(second.returncode, 0, output)
        self.assertGreater(self.timing(output)["queue"], 0.5)

    def test_same_worktree_waits_even_with_a_free_slot(self):
        first = self.hold(self.repo, STARDIVE_SLOTS="2")
        second = self.start("test", STARDIVE_SLOTS="2")
        self.assertIn("waiting for another run in this worktree", [second.stdout.readline() for _ in range(2)][1])
        first.terminate()
        self.assertEqual(second.wait(timeout=30), 0)

    def test_second_slot_only_while_quiet(self):
        self.hold(self.worktree("other"), STARDIVE_SLOTS="2")
        quiet = {"STARDIVE_SLOTS": "", "STARDIVE_MAX_LOAD": "99999", "STARDIVE_MAX_SWAP_MB": "99999999"}
        code, output = self.run_check("test", **quiet)
        self.assertEqual(code, 0, output)
        self.assertNotIn("waiting", output)
        busy = self.start("test", **{**quiet, "STARDIVE_MAX_LOAD": "0"})
        self.assertRegex([busy.stdout.readline() for _ in range(2)][1], r"waiting for a build slot \(1 allowed: load [\d.]+ is over 0\)")

    def test_recovers_the_lock_of_a_dead_holder(self):
        first = self.start("test", FAKE_BUILD="exec sleep 3")
        wait_for(self.swift_calls)
        first.kill()  # no chance to clean up
        first.wait()
        with open(f"{self.locks}/slot-1.lock") as file:
            self.assertEqual(json.load(file)["pid"], first.pid)
        code, output = self.run_check("test")
        self.assertEqual(code, 0, output)
        self.assertIn(f"cleared a stale lock: PID {first.pid} is gone", output)
        self.assertNotIn("waiting", output)

    # clean-builds

    def test_clean_builds_removes_only_merged_idle_builds(self):
        trees = {name: self.worktree(name) for name in ("squashed", "merged", "unmerged", "dirty", "building", "swiftpm")}
        for name, tree in trees.items():
            for part in (1, 2):
                self.write(f"{tree}/Sources/{name}{part}.swift", f"// {name}\n")
                self.commit(tree)
        for name in ("squashed", "dirty", "building", "swiftpm"):
            self.git("merge", "--squash", name)
            self.commit(self.repo)
        self.git("merge", "-q", "--no-ff", "-m", "merge", "merged")
        trees["fresh"] = self.worktree("fresh")
        self.write(f"{trees['dirty']}/Sources/a.swift", "// not saved yet\n")
        for tree in (self.repo, *trees.values()):
            self.write(f"{tree}/.build/debug/output", "x" * 4096)
        self.hold(trees["building"])
        # SwiftPM writes its PID to .build/.lock and leaves it there. In the merged worktree that PID is now another program's.
        os.symlink("/bin/sleep", f"{self.root}/bin/swift-build")
        swiftpm = subprocess.Popen([f"{self.root}/bin/swift-build", "60"])
        self.addCleanup(swiftpm.wait)
        self.addCleanup(swiftpm.kill)
        self.write(f"{trees['swiftpm']}/.build/.lock", str(swiftpm.pid))
        self.write(f"{trees['merged']}/.build/.lock", str(os.getpid()))

        def built():
            return {name for name, tree in {"current": self.repo, **trees}.items() if os.path.exists(f"{tree}/.build")}
        code, output = self.run_check("clean-builds")
        self.assertEqual((code, built()), (0, {"current", *trees}), output)
        self.assertEqual(set(re.findall(r"(\w+)  \(would remove\)", output)), {"squashed", "merged"}, output)
        for name, why in (("repo", "current worktree"), ("unmerged", "not merged"), ("dirty", "uncommitted changes"),
                          ("fresh", "no work of its own yet"), ("building", "build running"), ("swiftpm", "build running")):
            self.assertIn(f"/{name}  (kept, {why})", output)

        code, output = self.run_check("clean-builds", "--apply")
        self.assertEqual((code, built()), (0, {"current", *trees} - {"squashed", "merged"}), output)
        self.assertTrue(os.path.exists(f"{trees['merged']}/Sources/merged1.swift"))


def run(test):
    result = unittest.TestResult()
    test.run(result)
    return test, result


def main():
    wanted = sys.argv[1] if len(sys.argv) > 1 else ""
    tests = [t for t in unittest.defaultTestLoader.loadTestsFromTestCase(AgentCheckTests) if wanted in t.id()]
    # Each test has its own repo and locks, and mostly waits, so they run side by side.
    with ThreadPoolExecutor(5) as pool:
        results = list(pool.map(run, tests))
    for test, result in results:
        print(f"{'ok  ' if result.wasSuccessful() else 'FAIL'} {test._testMethodName}")
        for _, trace in result.failures + result.errors:
            print(trace)
    sys.exit(0 if tests and all(result.wasSuccessful() for _, result in results) else 1)


main()
