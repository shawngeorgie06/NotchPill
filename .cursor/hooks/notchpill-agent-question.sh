#!/usr/bin/env bash
# Ping when the agent asks the user a question (AskQuestion tool).
set -euo pipefail

# What is written here can hold commands and prompts: keep it to this user.
umask 077

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
input="$(cat)"
tool_name="$(printf '%s' "$input" | jq -r '.tool_name // empty')"
[[ "$tool_name" == "AskQuestion" ]] || exit 0

prompt="$(printf '%s' "$input" | jq -r '
  .tool_input.questions[0].prompt //
  .tool_input.prompt //
  "Answer in Cursor"
')"

title="Question for you"
subtitle="$prompt"
if [[ ${#subtitle} -gt 140 ]]; then
  subtitle="${subtitle:0:137}..."
fi

conversation_id="$(printf '%s' "$input" | jq -r '.conversation_id // empty')"
generation_id="$(printf '%s' "$input" | jq -r '.generation_id // empty')"
tool_id="$(printf '%s' "$input" | jq -r '.tool_use_id // empty')"
[[ -z "$tool_id" ]] || export NOTCHPILL_EVENT_ID="question:$tool_id"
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
