#!/usr/bin/env bash
# Claude Code Stop / SubagentStop / Notification hook → NotchPill peek.
#
# Wire it up in ~/.claude/settings.json (see docs/CLAUDE-CODE-HOOK.md):
#   "Stop":         [ { "hooks": [ { "type": "command", "command": "…/Scripts/claude-code-notify.sh Stop" } ] } ]
#   "SubagentStop": [ { "hooks": [ { "type": "command", "command": "…/Scripts/claude-code-notify.sh SubagentStop" } ] } ]
#   "Notification": [ { "hooks": [ { "type": "command", "command": "…/Scripts/claude-code-notify.sh Notification" } ] } ]
#
# Stop/SubagentStop: the peek is labelled with the PROJECT folder name (plus
# git branch and the terminal app) so you can tell which of several running
# Claude Code sessions just finished. Tapping it focuses that terminal app.
#
# Notification: fires on a permission prompt or ~60s idle-waiting-for-input;
# sends a kind=waiting peek carrying the prompt's message text.
set -euo pipefail

EVENT="${1:-Stop}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=notchpill-dedup.sh
source "$ROOT/Scripts/notchpill-dedup.sh"
notchpill_find_agent claude

# Claude Code passes hook JSON on stdin (session_id, transcript_path, cwd, …).
INPUT="$(cat 2>/dev/null || true)"

json_field() {
  local key="$1"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$INPUT" | jq -r --arg k "$key" '.[$k] // empty' 2>/dev/null || true
  else
    printf '%s' "$INPUT" | /usr/bin/python3 -I -c "import json,sys
try: print(json.load(sys.stdin).get('$key','') or '')
except Exception: pass" 2>/dev/null || true
  fi
}

PAYLOAD_EVENT="$(json_field hook_event_name)"
[[ -n "$PAYLOAD_EVENT" ]] && EVENT="$PAYLOAD_EVENT"

# Working directory → project name. Fall back to the env/CWD the hook runs in.
CWD="$(json_field cwd)"
[[ -n "$CWD" ]] || CWD="${CLAUDE_PROJECT_DIR:-$PWD}"
PROJECT="$(basename "$CWD" 2>/dev/null || true)"
if [[ "$PROJECT" =~ ^t3-[0-9a-f]{6,}-[0-9a-f]{6,}$ ]]; then
  PARENT_PROJECT="$(basename "$(dirname "$CWD")" 2>/dev/null || true)"
  if [[ ${#PARENT_PROJECT} -ge 3 && "$PARENT_PROJECT" != "worktrees" && "$PARENT_PROJECT" != "tmp" && "$PARENT_PROJECT" != "work" ]]; then
    PROJECT="$PARENT_PROJECT"
  else
    PROJECT="Claude Code"
  fi
fi
[[ -n "$PROJECT" ]] || PROJECT="project"

# Git branch (distinguishes two terminals in the same repo / worktrees).
BRANCH="$(git -C "$CWD" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"

# Claude Code's own session id — the only thing that separates two sessions in
# the same project and the same terminal app. NotchPill keeps one waiting peek
# per session, so without it a second session's question replaces the first's
# and either one finishing retires both.
SESSION_ID="$(json_field session_id)"

# Terminal app → friendly name + bundle id (so tapping the peek focuses it).
case "${TERM_PROGRAM:-}" in
  iTerm.app)       TERM_NAME="iTerm";     TERM_BUNDLE="com.googlecode.iterm2" ;;
  Apple_Terminal)  TERM_NAME="Terminal";  TERM_BUNDLE="com.apple.Terminal" ;;
  ghostty)         TERM_NAME="Ghostty";   TERM_BUNDLE="com.mitchellh.ghostty" ;;
  WarpTerminal)    TERM_NAME="Warp";      TERM_BUNDLE="dev.warp.Warp-Stable" ;;
  vscode)          TERM_NAME="VS Code";   TERM_BUNDLE="com.microsoft.VSCode" ;;
  Hyper)           TERM_NAME="Hyper";     TERM_BUNDLE="co.zeit.hyper" ;;
  *)               TERM_NAME="${TERM_PROGRAM:-Terminal}"; TERM_BUNDLE="" ;;
esac

# `TERM_PROGRAM` names the terminal *engine*, which is not always the app you
# need to focus. Wrappers that embed another terminal report the engine: cmux
# embeds Ghostty and sets TERM_PROGRAM=ghostty, so the table above resolves to
# com.mitchellh.ghostty — an app that may not even be installed, leaving the
# answer keystroke with nowhere to go. macOS sets __CFBundleIdentifier to the
# bundle id of the app that actually launched this process, so prefer it.
if [[ -n "${__CFBundleIdentifier:-}" && "${__CFBundleIdentifier}" != "$TERM_BUNDLE" ]]; then
  TERM_BUNDLE="${__CFBundleIdentifier}"
  # Name the host app rather than the engine, so the peek says "cmux", not
  # "Ghostty". Cosmetic — never let the lookup fail the notify.
  HOST_APP="$(mdfind -literal "kMDItemCFBundleIdentifier == '${__CFBundleIdentifier}'" 2>/dev/null | head -1 || true)"
  if [[ -n "$HOST_APP" ]]; then
    HOST_NAME="$(basename "$HOST_APP" .app)"
    [[ -n "$HOST_NAME" ]] && TERM_NAME="$HOST_NAME"
  fi
fi

# Notification (permission prompt / idle-waiting-for-input) → a "waiting" peek
# carrying the question text, bypassing the finished title/subtitle logic below.
if [[ "$EVENT" == "Notification" ]]; then
  MESSAGE="$(json_field message)"
  [[ -n "$MESSAGE" ]] || MESSAGE="Waiting for your input"
  # Subtitle mirrors the "finished · <branch>" shape so the row says *why* it's
  # peeking even when agentReplyEnabled is off and there are no answer buttons.
  exec "$ROOT/Scripts/notify-notchpill.sh" "$PROJECT" "waiting${BRANCH:+ · $BRANCH}" "$TERM_NAME" "$TERM_BUNDLE" "claude-code" "waiting" "$MESSAGE" "$SESSION_ID"
fi

TRANSCRIPT="$(json_field transcript_path)"
TITLE="$PROJECT"
if [[ "$EVENT" == "SubagentStop" ]]; then
  TRANSCRIPT="$(json_field agent_transcript_path)"
  export NOTCHPILL_SUBAGENT_ID="$(json_field agent_id)"
  TITLE="$(json_field agent_type)"
  TITLE="${TITLE:-Claude subagent}"
  SUBTITLE="subagent finished${BRANCH:+ · $BRANCH}"
else
  SUBTITLE="finished${BRANCH:+ · $BRANCH}"
fi

# The child dispatch and last assistant id must come from the child file.
if [[ -r "$TRANSCRIPT" ]]; then
  META="$(/usr/bin/python3 -I - "$TRANSCRIPT" "$EVENT" <<'PY'
import json, sys

def records(data):
    for line in data.splitlines():
        try:
            value = json.loads(line)
            if isinstance(value, dict):
                yield value
        except ValueError:
            continue

with open(sys.argv[1], "rb") as transcript:
    head = transcript.read(262144) if sys.argv[2] == "SubagentStop" else b""
    transcript.seek(0, 2)
    transcript.seek(max(0, transcript.tell() - 262144))
    tail = transcript.read()
def is_real_user_prompt(record):
    if record.get("type") != "user" or record.get("isMeta"):
        return False
    content = (record.get("message") or {}).get("content")
    if isinstance(content, str):
        return bool(content.strip())
    if isinstance(content, list):
        blocks = [block for block in content if isinstance(block, dict)]
        if not blocks:
            return False
        return any(block.get("type") != "tool_result" for block in blocks)
    return False

tail_records = list(reversed(list(records(tail))))
current_turn = []
for record in tail_records:
    if is_real_user_prompt(record):
        break
    current_turn.append(record)

final_uuid = next(
    (record.get("uuid") or "" for record in current_turn
     if record.get("type") == "assistant"
     and ((record.get("message") or {}).get("stop_reason") or "").lower() != "tool_use"),
    ""
)
print(final_uuid)
for record in records(head):
    if record.get("type") != "user":
        continue
    content = (record.get("message") or {}).get("content")
    if isinstance(content, list):
        content = " ".join(block.get("text", "") for block in content if block.get("type") == "text")
    if isinstance(content, str) and content.strip():
        print(" ".join(content.split())[:140])
        break
PY
)" || META=""
  export NOTCHPILL_EVENT_ID="$(printf '%s\n' "$META" | sed -n '1p')"
  TASK="$(printf '%s\n' "$META" | sed -n '2p')"
  [[ -z "$TASK" ]] || TITLE="$TASK"
fi

exec "$ROOT/Scripts/notify-notchpill.sh" "$TITLE" "$SUBTITLE" "$TERM_NAME" "$TERM_BUNDLE" "claude-code" "finished" "" "$SESSION_ID"
