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
| Another account on this Mac reads or writes signals | The app makes `~/.notchpill` `0700` and its diagnostic log `0600` through `PrivateStore`, where it can. The updater's log, `~/Library/Logs/NotchPill/update.log`, and everything the hook scripts write are `0600` too |
| A malformed or hostile signal file | Treat every field as untrusted. Request ids become file names, so path characters are removed |
| A secret appears in agent text | `SecretRedactor` runs on agent messages before display. It matches known shapes, so it is a safety net, not a guarantee. Answer button labels are not redacted |
| An approval nobody gave | Approvals are off by default. A timeout or unreadable answer becomes `ask`, never `allow` |
| A reply typed into the wrong window | The hook records which process the agent is. In cmux, Terminal, iTerm and tmux, find that process's own tab or pane first, and send nothing if the process has ended or its tab can't be found. In any other app the agent must still be running, and without that record nothing is sent. The one exception is an alert from the Cursor or Codex app's own agent, where there may be no process to check. An alert from a Cursor sub-agent, or from an agent NotchPill doesn't know, gets no exception. Paste or type only after the target app comes to the front. Check again before pressing Return, and stop if focus has moved. Some apps can't name their tabs: see the known gaps |
| A project folder holding files that look like Python's own, such as `json.py` | Hooks run in the agent's project folder, so every script starts Python with `-I`, which never loads code from there |
| A tampered update | Trusted GitHub addresses at every redirect, the expected app id and version, a valid signature, and the same root-certificate hash in the new app's signing requirement as in the installed app's. The signing certificate itself is not compared. Ad-hoc signed installs prove no identity, so they do not update themselves |

## Known gaps

- **Apps that can't name their tabs.** In Warp, Ghostty, kitty, Alacritty, WezTerm, Hyper, Rio, VS Code, Cursor and the Codex app, NotchPill can check that the app is in front but not which tab or window is active. It also checks that the agent is still running, except for the Cursor and Codex apps' own agents when the hook could not record a process. A reply can reach a different session there. In the Cursor and Codex apps, the reply is pasted wherever the text cursor is, which can be an open file instead of the chat. NotchPill never presses Return there, so you check the text and send it yourself.
- **A new conversation in the same agent.** The check is on the agent's process. After `/clear` or a resume inside it, a reply to an older peek still goes to that tab.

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
