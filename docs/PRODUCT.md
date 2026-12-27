# Product principles

NotchPill puts what you would otherwise switch windows to check around the MacBook notch: what is playing, which agent needs you, and whether a build passed.

It is for someone running several coding agents and commands on one Mac. It needs macOS 14 or later on Apple Silicon.

## Principles

1. **Quiet until useful.** By default the collapsed pill shows only the agent strip, and only while an agent is working or waiting. A row of chips below it is opt-in. The pill should not take focus or interrupt typing.
2. **What needs you comes first.** An agent waiting for an answer sorts above agents that are working.
3. **Never guess an agent's state.** Show "waiting" only when a hook or another real signal says so. Without a hook, less detail is correct.
4. **Setup is optional and reversible.** Every onboarding step can be skipped and undone. Hook installers back up the config, can run twice safely, and should leave other tools' hooks alone. Known gap: they recognise NotchPill's hooks by name, so they also remove another hook whose command contains `notchpill`.
5. **Ask only when needed.** Request a macOS permission when the user turns on the feature that needs it, and keep the rest working if they say no.
6. **Free to install.** Releases are self-signed and go out through Homebrew and GitHub. Do not add a step that needs a paid Apple account.

## Not goals

- Running, scheduling or managing agents. NotchPill shows them and can pass back an answer.
- A NotchPill account, server or analytics.

## Speed targets

| What | Target | How to check |
| --- | --- | --- |
| Pull request checks | 90% of passing runs under 5 minutes | GitHub Actions run times; report waiting for a Mac separately, because the repository cannot shorten it |

There is no measured target yet for opening the card or for idle CPU. Measure before setting one.
