#!/usr/bin/env bash
# Shared dedup helpers for NotchPill notify scripts.
NOTCHPILL_STATE_DIR="${HOME}/.notchpill"
# Window in which an identical fingerprint is treated as a duplicate. Kept
# short so it only swallows a true double-fire of the SAME completion (e.g.
# Cursor's stop + afterAgentResponse firing together) without suppressing two
# genuinely separate completions a few seconds apart.
NOTCHPILL_DEDUP_SECONDS="${NOTCHPILL_DEDUP_SECONDS:-4}"

# title|subtitle|session-id. The session id is what keeps two agent sessions on
# the same project and branch apart — their title and subtitle are identical, so
# without it one session finishing swallows the other's ping entirely, and a
# swallowed ping never reaches NotchPill to retire that session's waiting peek.
# Callers with no session id pass two arguments and keep the old key.
notchpill_fingerprint() {
  printf '%s|%s|%s' "${1:-}" "${2:-}" "${3:-}"
}

notchpill_record_notify() {
  local fp
  fp="$(notchpill_fingerprint "$1" "$2" "${3:-}")"
  mkdir -p "${NOTCHPILL_STATE_DIR}"
  # An older version may have left these readable by others.
  chmod 600 "${NOTCHPILL_STATE_DIR}/.last-notify" "${NOTCHPILL_STATE_DIR}/.last-notify-fp" 2>/dev/null || true
  date +%s > "${NOTCHPILL_STATE_DIR}/.last-notify"
  printf '%s' "$fp" > "${NOTCHPILL_STATE_DIR}/.last-notify-fp"
}

notchpill_should_skip_notify() {
  local fp stamp now last age stored
  fp="$(notchpill_fingerprint "$1" "$2" "${3:-}")"
  stamp="${NOTCHPILL_STATE_DIR}/.last-notify"
  [[ -f "$stamp" ]] || return 1
  last="$(cat "$stamp")"
  now="$(date +%s)"
  age=$((now - last))
  if [[ "$age" -ge "$NOTCHPILL_DEDUP_SECONDS" ]]; then
    return 1
  fi
  stored="$(cat "${NOTCHPILL_STATE_DIR}/.last-notify-fp" 2>/dev/null || true)"
  [[ "$stored" == "$fp" ]]
}

# Finds the agent process this hook runs under, by program name, and exports its
# id as NOTCHPILL_AGENT_PID. NotchPill sends a reply to that process or nowhere,
# so call this before anything detaches the hook from its agent.
notchpill_find_agent() {
  local want="$1" pid="$PPID" comm first second _
  unset NOTCHPILL_AGENT_PID
  for _ in 1 2 3 4 5 6 7 8; do
    [[ "$pid" =~ ^[0-9]+$ && "$pid" -gt 1 ]] || return 0
    comm="$(ps -o comm= -p "$pid" 2>/dev/null || true)"
    read -r first second _ <<< "$(ps -o args= -p "$pid" 2>/dev/null || true)" || true
    # An agent installed through npm can run as `node /path/to/claude`, or as the
    # script inside its package.
    case "${first##*/}" in node|bun)
      first="$second"
      case "$want:$second" in
        claude:*/@anthropic-ai/claude-code/*|codex:*/@openai/codex/*) first="$want" ;;
      esac ;;
    esac
    if [[ "${comm##*/}" == "$want" || "${first##*/}" == "$want" ]]; then
      export NOTCHPILL_AGENT_PID="$pid"
      return 0
    fi
    pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
  done
}
