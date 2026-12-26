# Threat model

NotchPill is a personal app on one user's Mac. Judge a risk by what an attacker in this setup could really do.

## What we protect

- Text from agents, project names and calendar events
- Tokens the usage cards read from other tools
- The decision to approve an agent's request, and text typed into a terminal
- The installed app itself, through updates

## Who we defend against

| Threat | Defence that must stay |
| --- | --- |
| Another account on this Mac reads or writes signals | `~/.notchpill` is `0700` and its files `0600`, through `PrivateStore` |
| A malformed or hostile signal file | Treat every field as untrusted. Request ids become file names, so reject path characters |
| A secret appears in agent text | `SecretRedactor` runs before display. It matches known shapes, so it is a safety net, not a guarantee |
| An approval nobody gave | Approvals are off by default. A timeout or unreadable answer becomes `ask`, never `allow` |
| A reply typed into the wrong window | Stop if the target app does not come to the front |
| A tampered update | Trusted GitHub addresses at every redirect, a valid signature, and the same signing certificate as the installed app. Ad-hoc signed installs prove no identity, so they do not update themselves |

## Accepted risks

- **Code already running as the same user.** It can read the same files and tools NotchPill can. Do not add complexity to stop it.
- **No App Sandbox.** The app has to read agent files and control other apps.
- **Not notarized.** Install instructions say so.

## Rules

- Reading Claude's Keychain item stays off until the user asks for it.
- Send a tool's token only to that tool's own service. Never log one.
- The command wrapper stores the program name, never its arguments.
- **Copy Diagnostics** contains no prompt text. The `NOTCHPILL_LOG_*` flags can record agent text and project names, so do not share those logs.
- Ask the owner before adding an entitlement, a permission, a network destination, or anything that approves on the user's behalf.
