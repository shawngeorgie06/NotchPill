---
name: verify
description: Build NotchPill and check that a change works in the real app. Use after changing Swift code, scripts or the Xcode project, before opening or updating a pull request, or when asked to run, test or screenshot NotchPill.
---

# Verify NotchPill

Do steps 1 to 3 for every code change. Do step 4 when the change affects what the pill shows or how it reacts.

The installed app keeps its settings and notification history under `com.local.notchpill`, and the dev app under `com.local.notchpill.dev`. Everything below runs under its own ids instead, so it cannot change either one.

## 1. Build a copy to check

```bash
./Scripts/build-dev.sh --no-install &&
  rm -rf build-dev/verify && mkdir -p build-dev/verify &&
  ditto "build-dev/stage/NotchPill Dev.app" "build-dev/verify/NotchPill Verify.app" &&
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.local.notchpill.verify" \
    -c "Set :CFBundleName NotchPill Verify" -c "Set :CFBundleDisplayName NotchPill Verify" \
    "build-dev/verify/NotchPill Verify.app/Contents/Info.plist" &&
  codesign --force --deep --options runtime --entitlements NotchPill/NotchPill.entitlements \
    --sign "NotchPill Self-Signed" "build-dev/verify/NotchPill Verify.app" &&
  codesign -dv "build-dev/verify/NotchPill Verify.app" 2>&1 | grep ^Identifier   # com.local.notchpill.verify
```

Do not go on unless the last line prints that id. If it prints nothing, a step failed and any copy already there is an old one. Do not run `build-dev.sh` without `--no-install`: that replaces `/Applications/NotchPill Dev.app` and opens it on the real agent signals in `~/.notchpill`.

## 2. Run the self-checks

```bash
defaults delete com.local.notchpill.verify 2>/dev/null      # left over from an interrupted run
defaults write com.local.notchpill.verify showCalendar -bool false            # on by default
defaults write com.local.notchpill.verify showExpandedCalendar -bool false
NPHOME="$(mktemp -d /tmp/notchpill-home.XXXX)"; echo "$NPHOME"
CFFIXED_USER_HOME="$NPHOME" NOTCHPILL_DIAG=1 \
  "build-dev/verify/NotchPill Verify.app/Contents/MacOS/NotchPill"
```

It prints its results and quits in about two seconds, without showing a pill. Read the `ASSERT` lines: the exit code is 0 even when one fails, and no output means the app did not run.

- The three `ASSERT window` lines and the `media burst` line must pass. Without a usable notch, a "no built-in notched display" message replaces the window lines. An external display can stand in for the notch.
- `appSwitch burst` and `no duplicate renders` fail on `main` as well. The check leaves its fake track playing, and `NotchState.resolve()` always puts media ahead of an app switch. The known result is `BURST emissions sequence: ["media"]`, with media count 1, appSwitch count 0 and total 1. Any other sequence or count is a change to explain.
- Because of that, this check says nothing about app-switch hints. If you changed them, rely on `appSwitchBurst` in `NotchStateTests` and look at the hint in step 4.

## 3. Run the tests

Run these in order. The timing tests are separate so that load from the other tests cannot upset them.

```bash
./Scripts/setup-vendor.sh              # once per checkout
NPTESTS="$(mktemp -d /tmp/notchpill-tests.XXXX)"; echo "$NPTESTS"     # new each time, so no old build is tested
xcodebuild test -quiet -project NotchPill.xcodeproj -scheme NotchPill \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$NPTESTS" \
  CODE_SIGNING_ALLOWED=NO PRODUCT_BUNDLE_IDENTIFIER=com.local.notchpill.verify-tests \
  -skip-testing:NotchPillTests/ProcessRunnerDescendantTests
xcodebuild test-without-building -quiet -project NotchPill.xcodeproj -scheme NotchPill \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$NPTESTS" \
  CODE_SIGNING_ALLOWED=NO -only-testing:NotchPillTests/ProcessRunnerDescendantTests
```

Keep the `PRODUCT_BUNDLE_IDENTIFIER` setting. The tests run inside the app, and some save sample notifications. Without it, those go into the installed app's history.

Keep the build folder outside any path that contains "claude", such as a worktree under `.claude/`. `aRecycledPidIsNotTheAgent` fails there, because the app recognises Claude by looking for that word in a process's path.

To get pictures of the cards, put `TEST_RUNNER_NOTCHPILL_VISUAL_FIXTURE_DIR="$PWD/build/visual-fixtures"` before the first `xcodebuild`, then open the images in that folder and look at them.

## 4. Look at the running app

Two pills on one notch overlap, so ask before quitting the user's installed NotchPill, and reopen it when you finish. If they say no, use the card pictures from step 3 and report the running app as unchecked.

Run the copy from step 1 with the temporary home folder from step 2. In a new shell, set `NPHOME` to the printed folder first. Otherwise it would read, and use up, the real agent signals in `~/.notchpill`.

```bash
pgrep -fl "NotchPill Verify"     # must print nothing; an old build still running hides your change
defaults write com.local.notchpill.verify didCompleteFirstLaunch -bool true    # skips the welcome guide
defaults write com.local.notchpill.verify showCollapsedMedia -bool false
defaults write com.local.notchpill.verify showExpandedMedia -bool false
CFFIXED_USER_HOME="$NPHOME" NOTCHPILL_FORCE_EXPAND=1 NOTCHPILL_LOG_STDOUT=1 \
  "build-dev/verify/NotchPill Verify.app/Contents/MacOS/NotchPill"
```

`NOTCHPILL_FORCE_EXPAND` starts with the card open; leave it out to check opening and closing. In another shell, set `NPHOME` to the printed folder and send a sample agent signal to it:

```bash
HOME="${NPHOME:?}" ./Scripts/notify-notchpill.sh "Sample finished" "Sample project" Terminal com.apple.Terminal
```

This copy has default settings, except that step 2 turned the calendar off. Leave it off, because it reads the user's real events. Grant it Accessibility only if the change needs that, and ask first.

The media cards are off because their buttons control whatever the user is really playing. Check media changes with the tests and card pictures. The pill still shows the real front app. This repository is public, so prefer the sample card pictures from step 3, and check any screenshot for private text before you attach it. The README lists the other flags. `NOTCHPILL_LOG_AGENTS` and `NOTCHPILL_LOG_PEEKS` record project names and message text, so do not paste those logs into an issue or pull request.

## Clean up

Quit the copy, then remove its settings and permissions:

```bash
defaults delete com.local.notchpill.verify
defaults delete com.local.notchpill.verify-tests
tccutil reset All com.local.notchpill.verify
```

`defaults` reports an error for an id that was never used, which is fine. If `tccutil` says there is no such bundle identifier, macOS never registered the copy; if you granted it a permission anyway, remove it by hand in System Settings.

Then delete the `$NPHOME` and `$NPTESTS` folders.

## Report

Say which steps you ran and what you saw, with a screenshot for visual changes. If you could not do step 4, say that the running app is unchecked.
