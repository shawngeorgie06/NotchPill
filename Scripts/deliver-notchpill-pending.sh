#!/usr/bin/env bash
# Deliver a queued NotchPill dev-ready ping (main LLM or subagent scope).
# Called by Cursor stop / subagentStop hooks. Reads hook JSON on stdin.
#
# Usage:
#   deliver-notchpill-pending.sh main   # main agent stop hook
#   deliver-notchpill-pending.sh subagent

set -euo pipefail

# What is written here can hold commands and prompts: keep it to this user.
umask 077

SCOPE="${1:-main}"
input="$(cat)"

status="$(printf '%s' "$input" | jq -r '.status // empty')"
if [[ "$status" != "completed" ]]; then
  printf '%s\n' '{}'
  exit 0
fi

pending_dir="${HOME}/.notchpill/pending"
mkdir -p "${pending_dir}"
chmod 700 "${HOME}/.notchpill" 2>/dev/null || true

conversation_id="$(printf '%s' "$input" | jq -r '.conversation_id // empty')"
generation_id="$(printf '%s' "$input" | jq -r '.generation_id // empty')"
if [[ ! "$conversation_id" =~ ^[A-Za-z0-9_-]+$ ]]; then conversation_id=""; fi
if [[ ! "$generation_id" =~ ^[A-Za-z0-9_-]+$ ]]; then generation_id=""; fi
if [[ "$SCOPE" == "subagent" ]]; then
  export NOTCHPILL_SUBAGENT_ID="$(printf '%s' "$input" | jq -r '.subagent_id // .agent_id // empty')"
fi
export NOTCHPILL_EVENT_ID="$generation_id"

payload_file=""
if [[ "$SCOPE" == "main" ]]; then
  candidates=()
  if [[ -n "$conversation_id" ]]; then
    candidates+=("${pending_dir}/${conversation_id}.json")
  fi
  candidates+=("${pending_dir}/latest.json")
  for file in "${candidates[@]}"; do
    [[ -f "$file" ]] || continue
    claimed="$(mktemp "$pending_dir/.claimed.XXXXXX")"
    if mv -f "$file" "$claimed" 2>/dev/null; then
      payload_file="$claimed"
      if [[ "$file" != "${pending_dir}/latest.json" && -f "${pending_dir}/latest.json" && ! "${pending_dir}/latest.json" -nt "$claimed" ]]; then
        rm -f "${pending_dir}/latest.json"
      fi
      break
    fi
    rm -f "$claimed"
  done
else
  subagent_type="$(printf '%s' "$input" | jq -r '.subagent_type // empty')"
  candidates=()
  if [[ "$subagent_type" =~ ^[A-Za-z0-9_-]+$ ]]; then
    candidates+=("${pending_dir}/subagent-${subagent_type}.json")
  fi
  candidates+=("${pending_dir}/subagent.json")
  for file in "${candidates[@]}"; do
    [[ -f "$file" ]] || continue
    claimed="$(mktemp "$pending_dir/.claimed.XXXXXX")"
    if mv -f "$file" "$claimed" 2>/dev/null; then
      payload_file="$claimed"
      break
    fi
    rm -f "$claimed"
  done
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
notify="$ROOT/Scripts/notify-notchpill.sh"
if [[ ! -x "$notify" ]]; then
  notify="$(command -v notchpill-notify || true)"
fi

send_notify() {
  local title="$1"
  local subtitle="$2"
  local source="$3"
  local bundle_id="$4"
  local agent="$5"
  if [[ "$SCOPE" == "subagent" ]]; then
    subtitle="subagent finished${subtitle:+ · $subtitle}"
  fi
  if [[ -n "$notify" && -x "$notify" ]]; then
    "$notify" "$title" "$subtitle" "$source" "$bundle_id" "$agent" "finished" "" "$conversation_id" || true
  fi
}

if [[ -n "$payload_file" ]]; then
  queued_at="$(jq -r '.queuedAt // 0' "$payload_file" 2>/dev/null || echo 0)"
  now="$(date +%s)"
  if [[ "$queued_at" != "0" && $((now - ${queued_at%.*})) -gt 600 ]]; then
    rm -f "$payload_file"
    payload_file=""
  fi
fi

if [[ -n "$payload_file" ]]; then
  title="$(jq -r '.title // "Ready"' "$payload_file")"
  subtitle="$(jq -r '.subtitle // empty' "$payload_file")"
  source="$(jq -r '.source // "Cursor"' "$payload_file")"
  bundle_id="$(jq -r '.bundleId // "com.todesktop.230313mzl4w4u92"' "$payload_file")"
  agent="$(jq -r '.agent // "Cursor"' "$payload_file")"
  send_notify "$title" "$subtitle" "$source" "$bundle_id" "$agent"
  rm -f "$payload_file"
  printf '%s\n' '{}'
  exit 0
fi

# Subagent fallback: ping from hook payload when nothing was queued explicitly.
if [[ "$SCOPE" == "subagent" ]]; then
  description="$(printf '%s' "$input" | jq -r '.description // empty')"
  task="$(printf '%s' "$input" | jq -r '.task // empty')"
  summary="$(printf '%s' "$input" | jq -r '.summary // empty' | tr '\n' ' ')"
  subagent_type="$(printf '%s' "$input" | jq -r '.subagent_type // "subagent"')"

  if [[ -n "$task" || -n "$summary" ]]; then
    title="${description:-${task:-$subagent_type}}"
    subtitle="${summary:-$task}"
    if [[ ${#subtitle} -gt 140 ]]; then
      subtitle="${subtitle:0:137}..."
    fi
    send_notify "$title" "$subtitle" "Cursor" "com.todesktop.230313mzl4w4u92" "cursor"
  fi
elif [[ "$SCOPE" == "main" ]]; then
  # A question hook already peeked for this turn — the specific question beats a
  # generic "reply ready", and two peeks for one turn reads as two agents.
  recent="${pending_dir}/.recent-question-${conversation_id}"
  if [[ -n "$conversation_id" && -n "$generation_id" && -f "$recent" ]]; then
    read -r marked generation < "$recent" || true
    marked="${marked:-0}"
    generation="${generation:-}"
    if [[ "$generation" == "$generation_id" && "$marked" =~ ^[0-9]+$ ]] && (( $(date +%s) - marked < 30 )); then
      printf '%s\n' '{}'
      exit 0
    fi
  fi

  # Main LLM fallback when the model forgot to queue — still ping on every completed turn.
  model="$(printf '%s' "$input" | jq -r '.model // "Composer"')"
  workspace="$(printf '%s' "$input" | jq -r '.workspace_roots[0] // empty')"
  project="Cursor"
  if [[ -n "$workspace" ]]; then
    project="$(basename "$workspace")"
  fi
  # Title is the project and the agent is `cursor`, matching the Claude Code and
  # Codex hooks. Using the model for both made a Cursor turn on a Claude model
  # announce itself as a Claude session that was never running.
  send_notify "$project" "finished${model:+ · $model}" "Cursor" \
              "com.todesktop.230313mzl4w4u92" "cursor"
fi

printf '%s\n' '{}'
exit 0
