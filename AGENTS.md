# Working on Stardive

Stardive is a macOS menu-bar app, in Swift, that lets Claude work on your Mac by voice. This file covers how to build,
test and share the machine. `README.md` covers what the app does and its safety design.

## Build and test

Run everything through `scripts/agent-check.sh`. It builds in this checkout's own `.build`.

```sh
scripts/agent-check.sh test --filter KeyComboTests   # while you work: one suite or test
scripts/agent-check.sh test --skip-build --filter X  # rerun without compiling; refused if the build is stale
scripts/agent-check.sh test                          # full suite: once per commit or PR
scripts/agent-check.sh build                         # once before you finish: the Stardive app target
```

- **Never run bare `swift test`.** It fails with `no such module 'Testing'`, because the Command Line Tools need extra
  flags, and it uses every core. `scripts/test.sh` has the flags but no queue: use it only when no other agent is working.
- **Batch your edits, then compile.** Finish the whole change before you build. Each build costs far more than its tests.
- **Filter while you iterate.** Don't repeat the full suite unless the code changed since it last passed.
- **Check that your filter matched.** A filter that matches nothing still passes: look for `Test run with N tests`.
- **Some tests fail only because the Mac is busy.** They have real time limits, and can fail at a load average of 8 on 10
  CPUs. Rerun the failed suites with `--skip-build --no-parallel --filter` when the load drops. If one still fails, check
  whether it fails on `main` too, and report the load either way.
- **`test` doesn't compile the app target.** `build` does: it is `swift build --scratch-path .build -j 4`, with the same
  flags as the tests. Running that command by hand without the flags recompiles everything.

### What the script does

- **Queues machine-wide.** Two runs at once, or one while load or swap is high. While it waits, it prints who holds the
  slot: PID, age, worktree and command. Wait for it. Don't kill another agent's build or delete lock files; a dead
  holder's lock frees itself.
- **Checks the disk.** It refuses to start with less than 4096 MB free. Run `clean-builds` (below).
- **Limits each run.** A build gets 900 s and a test run 180 s, then every process it started is killed (exit 124).
  A test timeout is probably a deadlock: rerun that test alone with `--filter` before you raise the limit.
- **Never tests a stale binary.** A failed build stops the run, and `--skip-build` is refused until a build succeeds.
- **Ends with the split time.** Quote this line when you report how long something took:

  ```
  timing: queue=0.3s build=85.1s test=0.8s total=86.2s load=9.8
  ```

`scripts/agent-check.sh --help` lists the settings, such as `STARDIVE_JOBS` and `STARDIVE_TEST_TIMEOUT`.

If your shell tool has its own time limit, run the script in the background or allow at least 10 minutes. Otherwise the
tool kills the run while it queues.

## Several agents on one Mac

- **At most 2–3 agents that compile, per machine.** Agents that only read or research can fan out wider.
- **One worktree per agent that writes, each with its own `.build`.** Never point two worktrees at one `--scratch-path`:
  they block each other and test each other's code.
- **Delete `.build` when you finish with a worktree**, and before you remove it (`rm -rf .build`).
  `scripts/agent-check.sh clean-builds` lists what every worktree's `.build` takes; `--apply` deletes only those whose
  work is merged and where nothing is building.
- **Don't measure time on a busy Mac.** Never run real-time or timing tests, or benchmarks, during heavy builds. If you
  can't avoid it, report the load average with the result.
- **Prove red/green once, on the target test.** Three failing runs without the fix and three passing runs with it, using
  `--filter`. Reviewers read that result; they don't each repeat it on the full suite.
- **Never run an open-ended `grep -r` over `~/.claude/projects`.** It holds gigabytes of transcripts, and the grep keeps a
  core busy after its agent is gone. Use a Python script that picks files by date, reads the JSONL line by line and stops
  at a limit.

## Layout

| Path | What is there |
| --- | --- |
| `Sources/StardiveCore/` | Everything testable without a screen: MCP server, tools, sessions, settings. Unit-tested. |
| `Sources/Stardive/` | The AppKit and SwiftUI app: windows, permissions, microphone, real input. No unit tests. |
| `Tests/StardiveCoreTests/` | Swift Testing suites, with fake desktops and a fake `claude`. They spend no usage. |
| `fixtures/textedit/` | Synthetic screenshots for runs against a fake screen. |
| `scripts/` | Build, test, bundle and probe scripts. `agent-check-test.py` tests `agent-check.sh`; run it after changing it. |

## Conventions

- Put logic in `StardiveCore` with a test, and keep `Stardive` a thin layer over macOS.
- Use Swift Testing (`@Test`, `#expect`), not XCTest.
- In tests, wait for a condition or use a fake clock. A fixed sleep fails when the Mac is busy.
- `scripts/bundle.sh` replaces the installed app in `~/Applications`, and `scripts/spike.sh` spends Claude usage. Run them
  only when the task calls for it.
