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
| Another account on this Mac reads or writes signals | The app makes `~/.notchpill` `0700` and its diagnostic log `0600` through `PrivateStore`, where it can. The updater's log, `~/Library/Logs/NotchPill/update.log`, is written by a script with default permissions. See the known gaps |
| A malformed or hostile signal file | Treat every field as untrusted. Request ids become file names, so path characters are removed |
| A secret appears in agent text | `SecretRedactor` runs on agent messages before display. It matches known shapes, so it is a safety net, not a guarantee. Answer button labels are not redacted |
| An approval nobody gave | Approvals are off by default. A timeout or unreadable answer becomes `ask`, never `allow` |
| A reply typed into the wrong window | Deliver straight to the terminal where it supports that. Otherwise paste or type only after the target app comes to the front, and stop if it does not. That checks the app, not the tab: see the known gaps |
| A tampered update | Trusted GitHub addresses at every redirect, the expected app id and version, a valid signature, and the same root-certificate hash in the new app's signing requirement as in the installed app's. The signing certificate itself is not compared. Ad-hoc signed installs prove no identity, so they do not update themselves |

## Known gaps

- **Hook files.** The hook scripts and the decision writer create files with the system's default permissions. If a hook runs before the app has tightened `~/.notchpill`, another account may be able to read them.
- **Decision ids.** Ids are cleaned and cut to 64 characters, so two unusual ids could share a file, and the hook does not compare the id inside. The bundled hook makes random ids, which avoids this.
- **The wrong tab.** When NotchPill cannot deliver straight to a terminal session, it pastes or types into whichever window and tab is active in that app. A reply can reach a different session.
- **The final Return.** Between a pasted or typed reply and the Return that sends it, the app does not check again that the target is still in front.

Do not widen these. Fixing one is welcome; remove it from this list when you do.

## Accepted risks

- **Code already running as the same user.** It can read the same files and tools NotchPill can. Do not add complexity to stop it.
- **No App Sandbox.** The app has to read agent files and control other apps.
- **Not notarized.** Install instructions say so.

## Rules

- The Claude usage card asks Claude's own command-line tool. Do not go back to reading Claude's Keychain item without asking the owner.
- Send a tool's token only to that tool's own service. Never log one.
- The command wrapper stores the program name, never its arguments.
- **Copy Diagnostics** can include a session's title or the first words of its task, because clicking an agent row logs its name. Read the text before sharing it, and do not add more. The `NOTCHPILL_LOG_*` flags can record agent text and project names, so do not share those logs.
- Ask the owner before adding an entitlement, a permission, a network destination, or anything that approves on the user's behalf.
