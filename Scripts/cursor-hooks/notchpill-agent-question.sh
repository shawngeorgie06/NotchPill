#!/usr/bin/env bash
# Ping when the agent asks the user a question (AskQuestion tool).
set -euo pipefail

# What is written here can hold commands and prompts: keep it to this user.
umask 077

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../notchpill-dedup.sh
source "$ROOT/Scripts/notchpill-dedup.sh"

input="$(cat)"
tool_name="$(printf '%s' "$input" | jq -r '.tool_name // empty')"
[[ "$tool_name" == "AskQuestion" ]] || exit 0

prompt="$(printf '%s' "$input" | jq -r '
  .tool_input.questions[0].prompt //
  .tool_input.prompt //
  "Answer in Cursor"
')"
model="$(printf '%s' "$input" | jq -r '.model // "Composer"')"

title="Question for you"
subtitle="$prompt"
if [[ ${#subtitle} -gt 140 ]]; then
  subtitle="${subtitle:0:137}..."
fi

if notchpill_should_skip_notify "$title" "$subtitle"; then
  exit 0
fi

"$ROOT/Scripts/notify-notchpill.sh" "$title" "$subtitle" Cursor com.todesktop.230313mzl4w4u92 cursor

# Tell the stop hook a peek already went out for this turn, so it does not
# add a second, generic one on top of this specific question.
mkdir -p "${HOME}/.notchpill/pending" 2>/dev/null || true
chmod 700 "${HOME}/.notchpill" 2>/dev/null || true
chmod 600 "${HOME}/.notchpill/pending/.recent-question" 2>/dev/null || true
date +%s > "${HOME}/.notchpill/pending/.recent-question" 2>/dev/null || true

printf '%s\n' '{}'
exit 0
