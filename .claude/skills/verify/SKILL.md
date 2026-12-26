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

- The three `ASSERT window` lines and the `media burst` line must pass. Without a usable notch, a "no built-in notched display" message replaces the window lines. An external display can stand in for the notch.
- `appSwitch burst` and `no duplicate renders` fail on `main` as well. The check leaves its fake track playing, and `NotchState.resolve()` always puts media ahead of an app switch. The known result is `BURST emissions sequence: ["media"]`, with media count 1, appSwitch count 0 and total 1. Any other sequence or count is a change to explain.
- Because of that, this check says nothing about app-switch hints. If you changed them, rely on `appSwitchBurst` in `NotchStateTests` and look at the hint in step 4.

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

Run the staged build from step 1 with a temporary home folder. Otherwise it would read, and use up, the real agent signals in `~/.notchpill`. The home folder does not cover preferences, so save those first:

```bash
NPHOME="$(mktemp -d /tmp/notchpill-home.XXXX)"; echo "$NPHOME"
defaults export com.local.notchpill.dev "$NPHOME/dev-prefs.plist"
pgrep -fl "NotchPill Dev"        # must print nothing; an old build still running hides your change
CFFIXED_USER_HOME="$NPHOME" NOTCHPILL_FORCE_EXPAND=1 NOTCHPILL_LOG_STDOUT=1 \
  "build-dev/stage/NotchPill Dev.app/Contents/MacOS/NotchPill"
```

`NOTCHPILL_FORCE_EXPAND` starts with the card open; leave it out to check opening and closing. In another shell, send a sample agent signal to the same folder:

```bash
HOME="$NPHOME" ./Scripts/notify-notchpill.sh "Sample finished" "Sample project" Terminal com.apple.Terminal
```

When finished, quit the app and put the settings back. The delete is needed because `import` alone keeps keys that the run added:

```bash
plutil -lint "$NPHOME/dev-prefs.plist" &&
  { defaults delete com.local.notchpill.dev 2>/dev/null
    defaults import com.local.notchpill.dev "$NPHOME/dev-prefs.plist"; }
```

Then delete the `$NPHOME` folder.

Install the dev app only if the change needs it, for example to test Accessibility. `./Scripts/build-dev.sh` replaces `/Applications/NotchPill Dev.app`, and `./Scripts/build-dev.sh --uninstall` deletes that app and its settings. If either exists already, ask first and back up both, using `ditto` for the app and `defaults export` for the settings.

The running pill still shows the real track, calendar and front app. This repository is public, so prefer the sample card pictures from step 3, and check any screenshot for private text before you attach it. The README lists the other flags. `NOTCHPILL_LOG_AGENTS` and `NOTCHPILL_LOG_PEEKS` record project names and message text, so do not paste those logs into an issue or pull request.

## Report

Say which steps you ran and what you saw, with a screenshot for visual changes. If you could not do step 4, say that the running app is unchecked.
