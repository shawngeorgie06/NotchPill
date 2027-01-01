#!/usr/bin/env bash
# Ping when the agent ends with a question in plain text (no AskQuestion tool).
set -euo pipefail

# What is written here can hold commands and prompts: keep it to this user.
umask 077

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
input="$(cat)"
text="$(printf '%s' "$input" | jq -r '.text // empty')"

[[ -n "$text" ]] || exit 0

last_line="$(printf '%s' "$text" | sed 's/```[^`]*```//g' | awk 'NF { line = $0 } END { print line }')"
[[ -n "$last_line" ]] || exit 0
[[ "$last_line" == *"?"* ]] || exit 0

# Skip obvious non-questions (URLs, code).
if [[ "$last_line" =~ ^(http|https):// ]]; then
  exit 0
fi

title="Question for you"
subtitle="$last_line"
if [[ ${#subtitle} -gt 140 ]]; then
  subtitle="${subtitle:0:137}..."
fi

conversation_id="$(printf '%s' "$input" | jq -r '.conversation_id // empty')"
generation_id="$(printf '%s' "$input" | jq -r '.generation_id // empty')"
[[ -z "$generation_id" ]] || export NOTCHPILL_EVENT_ID="question:$generation_id"
# Scope Stop suppression to this conversation and generation.
if [[ "$conversation_id" =~ ^[A-Za-z0-9_-]+$ && "$generation_id" =~ ^[A-Za-z0-9_-]+$ ]]; then
  pending_dir="${HOME}/.notchpill/pending"
  mkdir -p "$pending_dir"
  chmod 700 "${HOME}/.notchpill" 2>/dev/null || true
  marker="$(mktemp "$pending_dir/.question.XXXXXX")"
  printf '%s %s\n' "$(date +%s)" "$generation_id" > "$marker"
  mv -f "$marker" "$pending_dir/.recent-question-$conversation_id"
fi

"$ROOT/Scripts/notify-notchpill.sh" "$title" "$subtitle" Cursor com.todesktop.230313mzl4w4u92 cursor finished "" "$conversation_id"

printf '%s\n' '{}'
exit 0
