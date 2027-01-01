#!/usr/bin/env bash
# Notify NotchPill that a dev task finished (terminal, Cursor, CI hook, etc.).
#
# Usage:
#   notify-notchpill.sh "Title" ["Subtitle"] ["Source"] ["bundle.id"] ["Agent"] ["kind"] ["Message"] ["session-id"] ["answers"] ["delivery"]
#
#   kind       - "finished" (default) or "waiting".
#   Message    - free-text body (e.g. the question an agent is asking).
#   session-id - the agent's own session identifier. NotchPill keeps one waiting
#                peek per session; without this it falls back to bundle id +
#                title, which cannot separate two sessions in one project.
#   answers    - how this agent wants to be answered: `Label:keystroke` items
#                separated by `|`, or a bare `Label` when the label is the key.
#                A trailing `!` means "don't append Return". Default is Claude
#                Code's prompt: `Yes:y|No:n|1|2|3`.
#                  e.g.  'Approve:a|Deny:d|Always:!'
#   delivery   - how the answer reaches the agent: `keystrokes` (default),
#                `paste`, or `none` for agents that can't be answered this way
#                (a GUI app, or a prompt whose keys we don't know).
#
# Environment:
#   NOTCHPILL_AGENT_PID - process id of the agent. A reply goes to that process's
#                own terminal; in Terminal, iTerm and cmux there is no reply
#                without it.

set -euo pipefail

# What is written here can hold commands and prompts: keep it to this user.
umask 077

TITLE="${1:-Ready}"
SUBTITLE="${2:-}"
SOURCE="${3:-}"
BUNDLE_ID="${4:-}"
AGENT="${5:-}"
KIND="${6:-finished}"
MESSAGE="${7:-}"
SESSION_ID="${8:-}"
ANSWERS="${9:-}"
DELIVERY="${10:-}"
# Set by the PreToolUse hook, not passed positionally — the argument list is
# already ten deep, and these two are specific to one caller.
REQUEST_ID="${NOTCHPILL_REQUEST_ID:-}"
PERMISSION_JSON="${NOTCHPILL_PERMISSION_JSON:-}"

# A generated Codex workspace frequently has the deliberately short name `w`.
# That label is useful to a filesystem, but not to a person glancing at the
# notch. Keep this final guard here as well as in codex-notify.sh: hooks can be
# updated independently, and a stale hook must not be able to resurrect the
# one-letter title.
AGENT_LOWER="$(printf '%s' "$AGENT" | tr '[:upper:]' '[:lower:]')"
case "$AGENT_LOWER:$TITLE" in
  codex:w|codex:W|openai-codex:w|openai-codex:W)
    if [ "$KIND" = "waiting" ]; then
      TITLE="Codex needs your approval"
    else
      TITLE="Codex finished"
    fi
    ;;
esac

ALERT_ID="$(/usr/bin/python3 -I - <<'PY'
import uuid
print(uuid.uuid4())
PY
)"

SIGNAL_DIR="${HOME}/.notchpill/signals"
mkdir -p "${SIGNAL_DIR}"
chmod 700 "${HOME}/.notchpill" 2>/dev/null || true
# No longer written, but an older version may have left these readable by others.
chmod 600 "${HOME}/.notchpill/.last-notify" "${HOME}/.notchpill/.last-notify-fp" \
  "${HOME}/.notchpill/pending/.recent-question" 2>/dev/null || true

# With its start time, because process ids are reused.
AGENT_PID="${NOTCHPILL_AGENT_PID:-}"
AGENT_STARTED=""
if [[ "$AGENT_PID" =~ ^[0-9]+$ ]]; then
  AGENT_STARTED="$(LC_ALL=C TZ=UTC ps -o lstart= -p "$AGENT_PID" 2>/dev/null || true)"
fi

FILE="${SIGNAL_DIR}/dev-ready-${ALERT_ID}.json"
/usr/bin/python3 -I - "${TITLE}" "${SUBTITLE}" "${SOURCE}" "${BUNDLE_ID}" "${AGENT}" "${ALERT_ID}" "${FILE}" "${KIND}" "${MESSAGE}" "${SESSION_ID}" "${ANSWERS}" "${DELIVERY}" "${REQUEST_ID}" "${PERMISSION_JSON}" "${AGENT_PID}" "${AGENT_STARTED}" <<'PY'
import json, os, pathlib, sys, time

(title, subtitle, source, bundle_id, agent, alert_id, path, kind, message,
 session_id, answers, delivery, request_id, permission,
 agent_pid, agent_started) = sys.argv[1:17]
payload = {"id": alert_id, "title": title}
if subtitle:
    payload["subtitle"] = subtitle
if source:
    payload["source"] = source
if bundle_id:
    payload["bundleId"] = bundle_id
if agent:
    payload["agent"] = agent
if kind and kind != "finished":
    payload["kind"] = kind
if message:
    payload["message"] = message
payload["createdAt"] = time.time()
for key, variable in (("eventId", "NOTCHPILL_EVENT_ID"), ("subagentId", "NOTCHPILL_SUBAGENT_ID"),
                      ("toolName", "NOTCHPILL_TOOL_NAME"), ("turnId", "NOTCHPILL_TURN_ID")):
    if value := os.environ.get(variable):
        payload[key] = value
if session_id:
    payload["sessionId"] = session_id
if answers:
    payload["answers"] = answers
if delivery:
    payload["delivery"] = delivery
if request_id:
    payload["requestId"] = request_id
if permission:
    payload["permission"] = permission
if agent_started.strip():
    origin = {"pid": int(agent_pid), "started": " ".join(agent_started.split())}
    socket = os.environ.get("TMUX", "").rsplit(",", 2)[0]
    if socket.startswith("/") and os.environ.get("TMUX_PANE"):
        origin.update(tmuxSocket=socket, tmuxPane=os.environ["TMUX_PANE"])
    if os.environ.get("CMUX_SURFACE_ID"):
        origin["cmuxSurface"] = os.environ["CMUX_SURFACE_ID"]
    payload["origin"] = origin
target = pathlib.Path(path)
staging = target.with_name("." + target.name + ".tmp")
staging.write_text(json.dumps(payload), encoding="utf-8")
staging.replace(target)
PY
