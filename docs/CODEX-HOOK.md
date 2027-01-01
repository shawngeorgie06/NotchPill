# Codex → NotchPill peeks

Codex (the OpenAI desktop app and CLI) has a hooks system that lines up almost
exactly with Claude Code's, so you get the same notch experience: a peek when a
session finishes, and a **waiting peek** when it's blocked asking your approval.

| NotchPill needs | Claude Code | Codex |
| --- | --- | --- |
| blocked on a prompt | `Notification` | `PermissionRequest` |
| turn finished | `Stop` / `SubagentStop` | `Stop` / `SubagentStop` |
| session identity | `session_id` | `session_id` (same name) |
| project | `cwd` | `cwd` |

Because Codex's payload uses the same `session_id` field, the
one-waiting-peek-per-session rule works identically — several Codex sessions on
one repo each keep their own peek.

## The easy way

```bash
/Applications/NotchPill.app/Contents/Resources/Scripts/install-agent-hooks.sh codex
```

or the menu bar icon → **Set Up Agent Notifications…**. It writes the hooks *and*
does the hash-trust step, which is the part that silently costs you an afternoon
if you do it by hand — an untrusted hook registers, reports `enabled: true`, and
never runs. Restart the Codex app afterwards so it re-reads `config.toml`.

The rest of this page is what it does, and why each part is the way it is.

## Requirements

The `hooks` feature must be on. Check with:

```bash
codex features list | grep '^hooks'
```

It should say `stable  true`. (Inside the desktop app the binary lives at
`/Applications/ChatGPT.app/Contents/Resources/codex`.)

## Configure

Add to `~/.codex/config.toml`, using the **absolute** path to this repo:

```toml
[[hooks.PermissionRequest]]
[[hooks.PermissionRequest.hooks]]
type = "command"
async = false
command = "/path/to/NotchPill/Scripts/codex-notify.sh PermissionRequest"

[[hooks.Stop]]
[[hooks.Stop.hooks]]
type = "command"
async = false
command = "/path/to/NotchPill/Scripts/codex-notify.sh Stop"

[[hooks.SubagentStop]]
[[hooks.SubagentStop.hooks]]
type = "command"
async = false
command = "/path/to/NotchPill/Scripts/codex-notify.sh SubagentStop"
```

Two things about this shape are easy to get wrong, and both fail *silently*:

- **The handler goes in a nested `hooks` array.** `[[hooks.Stop]]` is a matcher
  group; the handler is `[[hooks.Stop.hooks]]`. Putting `type`/`command`
  directly under `[[hooks.Stop]]` parses fine and never runs.
- **`async = false` is required.** Codex refuses async hooks today — it logs
  *"async hooks are not supported yet"* and skips them. `async` is not optional;
  omitting it fails to deserialize.

A sync hook blocks the turn until it exits, so `codex-notify.sh` detaches the
notify and returns immediately. Never point Codex straight at
`notify-notchpill.sh` — it runs `swift -`, which compiles a script, and you'd
pay that on every turn.

## Trust the hooks

Codex hash-gates hooks: a newly added one is `untrusted` and **will not run**.
The app prompts you to trust it. To check status, or to trust from the CLI:

```bash
# list hooks with their trust status and current hash
codex app-server   # then send: {"jsonrpc":"2.0","id":1,"method":"hooks/list"}
```

Each entry has a `key` and a `currentHash`. Trust them by adding:

```toml
[hooks.state]
"/Users/you/.codex/config.toml:stop:0:0" = { trusted_hash = "sha256:…" }
```

**Editing a hook's command string changes its hash and flips it back to
`untrusted`**, at which point the peeks quietly stop. If pings vanish after you
touch the config, check trust status first.

## Verify

`hooks/list` is the diagnostic that matters — it reports `warnings` and
`errors` per config file, and `trustStatus` per hook. A hook that is registered,
`enabled: true`, and `trusted` will run.

Then, with NotchPill running and **Dev Ready Pings** on, ask Codex to do
something small. On finish the notch peeks with the project folder name, a
`codex` badge, the host app, and `finished · <branch>`.

## Codex's hidden sessions

Codex runs sessions you did not start. When an action needs escalated
permissions and **guardian approval** is enabled, Codex spawns a *reviewer*
session — model `codex-auto-review` — which judges the request and decides
allow/deny on your behalf. That reviewer runs a full turn, so it fires `Stop`
like anything else and would peek the notch for work you never asked for.

`codex-notify.sh` drops any event whose `model` looks like an auto-review model.

This has a second consequence worth knowing: **when guardian approval decides
for you, `PermissionRequest` never fires** and no waiting peek appears — because
you were never actually asked. If you want the notch to surface approvals, the
approval has to reach *you*, not the reviewer.

## Known gaps

- **The `PermissionRequest` payload shape is not yet confirmed.** It does not
  fire under `codex exec` (non-interactive runs have no human to ask), so it has
  only been exercised with a synthetic payload. `codex-notify.sh` tries
  `message`, `permission_request`, `reason`, `tool_name`, `command`, and
  `description` in order, falling back to a generic line.

  It closes this gap by itself: when none of those match, it writes the raw
  payload once to `~/.notchpill/codex-permission-payload.json`. So just use
  Codex normally —

  - no such file after a Codex approval ⇒ a guess matched, nothing to do;
  - file present ⇒ it holds the real payload. Add the field that carries the
    request text to the loop in `codex-notify.sh`, then delete the file.

  It is written once and never overwritten, so its presence means "still
  unidentified". Until then the peek still names the blocked session and still
  focuses it on tap; only the question text is generic.
- **Tap-to-answer is off for Codex**, declared by the hook as `delivery=none`.
  Codex has its own approval keymap (`approval.approve_for_session`,
  `approval.deny`, …), so `Yes`/`No`/`1`/`2`/`3` would be the wrong keys — and in
  the desktop app there is no TUI to type into at all. The peek still names the
  blocked session, shows the question, and focuses it on tap.

  If you work out which keys Codex's prompt accepts in your setup, you can turn
  answering on without touching NotchPill — see **Answering other agents** below.

## Answering other agents

The answer buttons are no longer Claude Code's. Any signal can declare its own
set and how it should be delivered, as the last two arguments to
`notify-notchpill.sh`:

```bash
notify-notchpill.sh "myproject" "waiting · main" MyTool com.example.term mytool \
    waiting "Deploy to production?" "$SESSION_ID" \
    'Approve:a|Deny:d|Later:l' keystrokes
```

- **answers** — `Label:keystroke` items separated by `|`; a bare `Label` means
  the label is also the key (handy for `1|2|3`). `|` and `:` are the separators
  so a label can contain spaces and commas (`Allow for session:a`). A trailing
  `!` on the keystroke suppresses the Return that is otherwise appended —
  use it for a TUI that self-confirms on keypress, where a stray Return would
  confirm whatever prompt came next.
- **delivery** — `keystrokes` (default), `paste`, or `none`. Keystrokes are right
  for a TUI prompt, which selects on keypress; a clipboard paste arrives as a
  *bracketed paste* and gets routed to the text field instead. Use `none` for an
  agent that can't be answered this way at all.

Omit both and you get Claude Code's set over keystrokes, which is what every
hook written before this sent implicitly. A declared set also overrides
NotchPill's per-agent guesswork — the signal knows better than the heuristic.

For an agent in any terminal, including one inside VS Code or Cursor, also set `NOTCHPILL_AGENT_PID` to the agent's process
id when you call the script. NotchPill sends nothing to a terminal without it. In
Terminal, iTerm and cmux the reply goes only to the tab that process is running in. An agent inside tmux needs
it too, or NotchPill can't tell which pane to use.


## Approval prompts

`PermissionRequest` cannot be captured non-interactively: `codex exec` forces
`approval: never`, so the hook never fires there. It only runs from the desktop
app or the TUI, where a human is present to answer.

Rather than wait on that payload, the hook stopped depending on knowing its
shape. It looks for `message`, `reason`, `tool_name`, `command`, `description`,
`explanation` or `call` **at any depth** — Codex nests its records under
`payload`, so a top-level-only lookup would have read an approval prompt as
"no message". A `command` array is joined into a readable line, since
`["bash","-lc","rm -rf build"]` is the most useful thing such a prompt can say.

If none of that matches, the peek still fires with "Codex is waiting for your
approval" — correct and actionable, just less specific — and the raw payload is
written once to `~/.notchpill/codex-permission-payload.json`. That file existing
means the shape is still unidentified and is worth sending upstream.
