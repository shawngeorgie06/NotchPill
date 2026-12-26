---
name: verify
description: Build NotchPill and check that a change works in the real app. Use after changing Swift code, scripts or the Xcode project, before opening or updating a pull request, or when asked to run, test or screenshot NotchPill.
---

# Verify NotchPill

Do steps 1 to 3 for every code change. Do step 4 when the change affects what the pill shows or how it reacts.

## 1. Build the dev app

```bash
./Scripts/build-dev.sh --no-install
```

This makes `build-dev/stage/NotchPill Dev.app` without touching the installed NotchPill. It must be signed with `NotchPill Self-Signed`, which the script prints at the end. An ad-hoc signature makes macOS drop the Accessibility grant.

## 2. Run the self-checks

```bash
NOTCHPILL_DIAG=1 "build-dev/stage/NotchPill Dev.app/Contents/MacOS/NotchPill"
```

It prints its results and quits in about two seconds, without showing a pill. Read the `ASSERT` lines: the exit code is 0 even when one fails, and no output means the app did not run.

- The three `ASSERT window` lines and the `media burst` line must pass. On a Mac without a notch, a "no built-in notched display" message replaces the window lines.
- `appSwitch burst` and `no duplicate renders` fail on `main` as well. The check leaves its fake track playing, and `NotchState.resolve()` always puts media ahead of an app switch. Do not count these two as a regression.

## 3. Run the tests

Run these in order. The timing tests are separate so that load from the other tests cannot upset them.

```bash
./Scripts/setup-vendor.sh              # once per checkout
xcodebuild test -quiet -project NotchPill.xcodeproj -scheme NotchPill \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath /tmp/notchpill-tests \
  CODE_SIGNING_ALLOWED=NO -skip-testing:NotchPillTests/ProcessRunnerDescendantTests
xcodebuild test-without-building -quiet -project NotchPill.xcodeproj -scheme NotchPill \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath /tmp/notchpill-tests \
  CODE_SIGNING_ALLOWED=NO -only-testing:NotchPillTests/ProcessRunnerDescendantTests
```

Keep the build folder outside any path that contains "claude", such as a worktree under `.claude/`. `aRecycledPidIsNotTheAgent` fails there, because the app recognises Claude by looking for that word in a process's path. Use a different folder for each checkout you test at the same time.

To get pictures of the cards, put `TEST_RUNNER_NOTCHPILL_VISUAL_FIXTURE_DIR="$PWD/build/visual-fixtures"` before the first `xcodebuild`, then open the images in that folder and look at them.

## 4. Look at the running app

Two pills on one notch overlap, so ask before quitting the user's installed NotchPill, and reopen it when you finish.

```bash
./Scripts/build-dev.sh                 # stops the old dev app, installs and opens the new one
./Scripts/build-dev.sh --uninstall     # remove it when finished
```

Always relaunch through this script. A fix that seems to do nothing is often an old build still running.

To start with the card open or to see logs, quit the dev app and run its binary directly:

```bash
NOTCHPILL_FORCE_EXPAND=1 NOTCHPILL_LOG_STDOUT=1 \
  "/Applications/NotchPill Dev.app/Contents/MacOS/NotchPill"
```

The README lists the other flags. `NOTCHPILL_LOG_AGENTS` and `NOTCHPILL_LOG_PEEKS` record project names and message text, so do not paste those logs into an issue or pull request.

## Report

Say which steps you ran and what you saw, with a screenshot for visual changes. If you could not do step 4, say that the running app is unchecked.
