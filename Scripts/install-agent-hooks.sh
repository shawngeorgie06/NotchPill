#!/usr/bin/env bash
# Wire your coding agents up to NotchPill — or unwire them.
#
#   install-agent-hooks.sh                 # set up every agent found
#   install-agent-hooks.sh claude codex    # only these
#   install-agent-hooks.sh --uninstall     # remove NotchPill's hooks again
#   install-agent-hooks.sh --status        # report what is wired up
#
# Every config it touches is backed up next to the original first, and every
# edit is idempotent: running it twice leaves one set of hooks, not two.
#
# This lives next to the other scripts, in the repo or inside
# NotchPill.app/Contents/Resources/Scripts — it uses its own location, so the
# hooks it writes point wherever this copy actually is.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
MODE="install"
TARGETS=()

for arg in "$@"; do
  case "$arg" in
    --uninstall) MODE="uninstall" ;;
    --status)    MODE="status" ;;
    -h|--help)   sed -n '2,9p' "$0"; exit 0 ;;
    claude|codex|cursor) TARGETS+=("$arg") ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ ${#TARGETS[@]} -gt 0 ]] || TARGETS=(claude codex cursor)

ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
skip() { printf '  \033[90m–\033[0m %s\n' "$1"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$1"; }

# A name no earlier backup has, even one made in the same second.
backup_name() {
  local dest="$1.notchpill-backup-$(date +%Y%m%d%H%M%S)"
  while [[ -e "$dest" || -L "$dest" ]]; do dest="$dest-2"; done
  echo "$dest"
}

# Fails if the copy does, so that nothing is changed without a backup.
backup() {
  [[ -f "$1" ]] || return 0
  local dest; dest="$(backup_name "$1")"
  # Readable only by the owner: a config can hold keys.
  (umask 077; cp "$1" "$dest") || return 1
  echo "$dest"
}

# One agent's config that we can't edit must not stop the others.
FAILED=0
failed() { FAILED=1; warn "$1"; }

# Which hooks are ours. Other tools' hooks stay, even ones that mention NotchPill,
# so a command counts only when all it does is run one of our scripts. The names
# under Scripts/ are ordinary ones, so their folder has to be NotchPill's too.
export OUR_SCRIPTS_DIR="$SCRIPTS"
export OURS_PY='
import os, re, shlex
OUR_SCRIPT = re.compile(r"Scripts/(?:claude-code-notify|claude-code-permission|codex-notify)\.sh")
OUR_CURSOR_SCRIPT = re.compile(
    r"notchpill-(?:agent-question|agent-response-question|dev-ready-stop|dev-ready-subagent-stop)\.sh")
def is_our_folder(folder):
    if folder == os.environ.get("OUR_SCRIPTS_DIR"):
        return True
    if os.path.isdir(folder):
        return os.path.isfile(os.path.join(folder, "notify-notchpill.sh"))
    # A copy that has since been moved or deleted: only its name is left to go by.
    return any(part.lower() in ("notchpill", "notchpill.app", "notchpill dev.app") for part in folder.split("/"))
def is_our_script(path):
    path = re.sub(r"^(?:\$HOME|\$\{HOME\}|~)(?=/)", lambda _: os.path.expanduser("~"), path)
    folder, name = os.path.split(path)
    if OUR_CURSOR_SCRIPT.fullmatch(name):
        return folder in ("./hooks", os.path.expanduser("~/.cursor/hooks")) or (
            os.path.basename(folder) == "cursor-hooks" and is_our_folder(os.path.dirname(folder)))
    return OUR_SCRIPT.fullmatch(os.path.basename(folder) + "/" + name) is not None and is_our_folder(folder)
def is_ours(command):
    # The shell would run more than our script for any of these.
    if not isinstance(command, str) or re.search(r"[\n\r`]|\$\(", command):
        return False
    # Older installs wrote the path without quotes, even when it had spaces.
    plain = re.match(r"(/[^;|&<>\n\"$]*?)(?:\s+[A-Za-z]+)?\s*$", command)
    if plain and is_our_script(plain[1]) and not re.search(r"\s[-/~.]", plain[1]):
        # `/bin/echo NotchPill/Scripts/…` runs echo: a program, then an argument.
        starts = [plain[1][:m.start()] for m in re.finditer(r"\s", plain[1])]
        return not any(os.path.isfile(start) for start in starts)
    lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    try:
        words = list(lexer)
    except ValueError:
        return False
    if words and os.path.basename(words[0]) in ("bash", "sh", "zsh"):
        words = words[1:]
    return bool(words) and is_our_script(words[0]) and (
        len(words) == 1 or (len(words) == 2 and words[1].isalpha()))
# TOML strings and comments. Text inside a """ or \x27\x27\x27 string can look like a
# table or a hook, and is neither.
TOML_TOKEN = re.compile(r"""(?P<long>"{3}(?:[^\\]|\\.)*?(?:"{3,5}|\Z)|\x27{3}.*?(?:\x27{3,5}|\Z))"""
                        r"""|"(?:[^"\\\n]|\\[^\n])*"|\x27[^\x27\n]*\x27|#[^\n]*""", re.S)
def lines_inside_strings(text):
    """Numbers of the lines that start inside a multi-line string."""
    inside = set()
    for token in TOML_TOKEN.finditer(text):
        if token["long"]:
            first = text.count("\n", 0, token.start())
            inside.update(range(first + 1, first + 1 + token[0].count("\n")))
    return inside
TOML_ESCAPE = r"\\(?:U([0-9a-fA-F]{8})|u([0-9a-fA-F]{4})|x([0-9a-fA-F]{2})|(.))"
TOML_SHORT = dict(zip("btnfre\"\\", "\b\t\n\f\r\x1b\"\\"))
def unquote(quoted):
    """The value of a one-line string, or None when TOML does not allow it."""
    def value(escape):
        code = escape[1] or escape[2] or escape[3]
        return chr(int(code, 16)) if code else TOML_SHORT[escape[4]]
    text = quoted[1:-1]
    if re.search(r"[\x00-\x08\x0a-\x1f\x7f]", text):
        return None
    if quoted[0] != "\"":
        return text
    try:
        text = re.sub(TOML_ESCAPE, value, text)
        text.encode()  # Fails for half of a surrogate pair, which is not a character.
    except (KeyError, ValueError, OverflowError):
        return None
    return text
def mentions(name, text):
    """Whether a string in the file could hold this name, escaped or not."""
    def value(escape):
        code = int(escape[1] or escape[2] or escape[3] or "0", 16)
        return chr(code) if 0 < code < 0x110000 else escape[0]
    joined = re.sub(r"\\[ \t\r]*\n\s*", "", text)  # A long string can break a line this way.
    return name in text or name in re.sub(TOML_ESCAPE, value, joined)
'
# ── Claude Code ───────────────────────────────────────────────────────────────
# Hooks live in ~/.claude/settings.json. Stop/SubagentStop peek when a turn ends;
# Notification peeks when Claude is blocked asking for input. PreToolUse carries
# the change itself, so a permission request can be shown and answered from the
# notch — it is registered here but stays inert until you opt in with
# `touch ~/.notchpill/approvals-enabled`, because it makes the agent wait on you.
claude_apply() {
  local settings="$HOME/.claude/settings.json"
  if [[ ! -d "$HOME/.claude" ]]; then skip "Claude Code not found (~/.claude)"; return; fi
  local b; b="$(backup "$settings")" || { failed "Claude Code — $settings was left as it was: it could not be backed up"; return 0; }
  MODE="$MODE" HOOK="$SCRIPTS/claude-code-notify.sh" \
    PERMISSION_HOOK="$SCRIPTS/claude-code-permission.sh" SETTINGS="$settings" \
    /usr/bin/python3 -I - <<'PY' || { failed "Claude Code — $settings was left as it was"; return 0; }
import json, os, pathlib, shlex
exec(os.environ["OURS_PY"])
settings = pathlib.Path(os.environ["SETTINGS"])
hook, mode = os.environ["HOOK"], os.environ["MODE"]
permission_hook = os.environ["PERMISSION_HOOK"]
data = {}
if settings.exists():
    try: data = json.loads(settings.read_text() or "{}")
    except json.JSONDecodeError:
        raise SystemExit("settings.json is not valid JSON — not touching it")
hooks = data.setdefault("hooks", {})
changed = False
for event in ("Stop", "SubagentStop", "Notification", "PreToolUse"):
    groups = hooks.get(event, [])
    # Drop any previous NotchPill entry wherever it points, so re-running after
    # moving the app doesn't leave a stale hook behind next to the new one.
    cleaned = []
    for g in groups:
        kept = [h for h in g.get("hooks", []) if not is_ours(h.get("command"))]
        if kept != g.get("hooks", []):
            changed = True
        if kept:
            g = dict(g, hooks=kept); cleaned.append(g)
        elif not g.get("hooks"):
            cleaned.append(g)
    if mode == "install" and event == "PreToolUse":
        # Not async: this hook's whole job is to print a verdict Claude reads
        # back, and an async hook's stdout goes nowhere. The timeout must
        # outlast the script's own wait, or Claude kills it mid-question.
        cleaned.append({"matcher": "Edit|MultiEdit|Write|NotebookEdit|Bash|ExitPlanMode",
                        "hooks": [{"type": "command",
                                   "command": shlex.quote(permission_hook),
                                   "timeout": 60}]})
        changed = True
    elif mode == "install":
        cleaned.append({"hooks": [{"type": "command",
                                   "command": f"{shlex.quote(hook)} {event}",
                                   "timeout": 15, "async": True}]})
        changed = True
    hooks[event] = cleaned
    if not hooks[event]:
        hooks.pop(event)
if not hooks:
    data.pop("hooks", None)
settings.parent.mkdir(parents=True, exist_ok=True)
settings.write_text(json.dumps(data, indent=2) + "\n")
PY
  [[ -n "$b" ]] && ok "Claude Code — $settings (backup: $(basename "$b"))" \
                || ok "Claude Code — $settings"
  warn "Claude Code reads settings.json at session start — restart it or run /hooks"
}

# ── Codex ─────────────────────────────────────────────────────────────────────
# Hooks live in ~/.codex/config.toml and are *hash-trusted*: an untrusted hook
# registers, reports enabled, and silently never runs. So we install, then ask
# Codex for each hook's hash and record it as trusted.
codex_binary() {
  command -v codex 2>/dev/null && return 0
  for c in "/Applications/ChatGPT.app/Contents/Resources/codex" \
           "$HOME/.codex/bin/codex"; do
    [[ -x "$c" ]] && { echo "$c"; return 0; }
  done
  return 1
}

codex_apply() {
  local config="$HOME/.codex/config.toml"
  if [[ ! -d "$HOME/.codex" ]]; then skip "Codex not found (~/.codex)"; return; fi
  local b; b="$(backup_name "$config")"

  # Strip our previous hooks and their trust entries before re-adding, so this is
  # idempotent and `--uninstall` is just the strip.
  MODE="$MODE" HOOK="$SCRIPTS/codex-notify.sh" CONFIG="$config" BACKUP="$b" /usr/bin/python3 -I - <<'PY' || { failed "Codex — $config was left as it was"; return 0; }
import json, os, pathlib, re, shlex
exec(os.environ["OURS_PY"])
config = pathlib.Path(os.environ["CONFIG"])
hook, mode = os.environ["HOOK"], os.environ["MODE"]
def read_config():
    try:
        return config.read_bytes()
    except FileNotFoundError:
        return None
original = read_config()
text = (original or b"").decode()
if mode == "uninstall" and not mentions("codex-notify.sh", text):
    raise SystemExit(0)
# Reading as text would hide a lone carriage return, which TOML does not allow.
lone = re.search(r"\r(?!\n)", text)
if lone:
    raise SystemExit("config.toml has text that is not valid TOML — not touching it:\n  line %d"
                     % (text.count("\n", 0, lone.start()) + 1))
text = text.replace("\r\n", "\n")

OUR_COMMENTS = {"# >>> NotchPill hooks >>>", "# <<< NotchPill hooks <<<",
                "# Added by NotchPill's install-agent-hooks.sh. Edit via that script.",
                "# async=false is required: Codex refuses async hooks. codex-notify.sh",
                "# detaches the notify itself, so a sync hook never delays your turn."}

# One section per table header. "lead" is the comments and blank lines above it.
class Line(str):
    """A line that knows its number, so a message can name it without showing it."""
    def __new__(cls, line, number):
        self = super().__new__(cls, line)
        self.number = number
        return self
class StringLine(Line):
    """A line that starts inside a multi-line string: kept as it is, never read."""
sections, pending = [{"header": "", "lead": [], "body": []}], []
inside = lines_inside_strings(text)
for number, line in enumerate(text.split("\n")):
    if number in inside:
        sections[-1]["body"].append(StringLine(line, number + 1))
        continue
    line = Line(line, number + 1)
    if line.strip() in OUR_COMMENTS:
        continue
    if line.lstrip().startswith("["):
        sections.append({"header": line, "lead": pending, "body": []}); pending = []
    elif line.strip().startswith("#") or not line.strip():
        pending.append(line)
    else:
        sections[-1]["body"] += pending + [line]; pending = []

QUOTED = r"""("(?:[^"\\]|\\.)*"|'[^']*')"""

# TOML has other ways to write hooks, such as `hooks = {...}` or `[hooks.Stop]`.
# Adding ours next to one of those could break the file, or hide a hook of ours in
# it, so only the forms below are edited.
KNOWN_HEADER = re.compile(r"\s*(?:\[\s*hooks(?:\.state(?:\." + QUOTED + r")?)?\s*\]"
                          r"|\[\[\s*hooks\.\w+(?:\.hooks)?\s*\]\])\s*(?:#.*)?")
HOOKS_KEY = re.compile(r"""\s*["']?hooks["']?\s*[.=]""")
SCALAR = re.compile(r"\s*[\w-]+\s*=\s*(?:" + QUOTED + r"|[\w.+:-]+)\s*(?:#.*)?")
COMMAND_KEY = r"""\s*(?:command|"command"|'command')\s*=\s*"""
COMMAND = re.compile(COMMAND_KEY + QUOTED + r"\s*(?:#.*)?")
def odd_handler_line(line):
    """Lines that could hold a command `command_of` can't read."""
    command = COMMAND.fullmatch(line)
    return ('"""' in line or "'''" in line or re.match(r"""\s*"[^"]*\\""", line)
            or re.match(COMMAND_KEY, line) and (not command or unquote(command[1]) is None))
STATE = re.compile(r"\s*" + QUOTED + r"\s*=\s*\{.*\}\s*(?:#.*)?")
def plain_keys(line):
    """The line with each simple quoted name unescaped, so `"ho\\u006fks"` reads as "hooks"."""
    def value(token):
        name = unquote(token[0]) if token[0][0] == '"' and not token["long"] else None
        return f'"{name}"' if name and re.fullmatch(r"\w+", name) else token[0]
    return TOML_TOKEN.sub(value, line)
def unknown_line(section):
    header = section["header"]
    lines = [l for l in section["body"] if l.strip() and not l.strip().startswith("#")
             and not isinstance(l, StringLine)]
    if not header:
        return next((l for l in lines if HOOKS_KEY.match(plain_keys(l))), None)
    if not re.match(r"""\s*\[\[?\s*["']?hooks["']?\s*[.\]]""", plain_keys(header)):
        return None
    if not KNOWN_HEADER.fullmatch(header):
        return header
    if re.match(r"\s*\[\s*hooks\s*\]", header):
        return next((l for l in lines if not SCALAR.fullmatch(l)), None)
    if re.match(r"\s*\[\s*hooks\.state\s*\]", header):
        return next((l for l in lines if not STATE.fullmatch(l)), None)
    if re.match(r"\s*\[\[\s*hooks\.\w+\s*\]\]", header):
        return next((l for l in lines if HOOKS_KEY.match(plain_keys(l)) or odd_handler_line(l)), None)
    return next((l for l in lines if odd_handler_line(l)), None)
# Codex can't read a file with a string like this in it, so neither do we. Only a line's
# number is ever shown: the line itself could hold a key or a password.
def good_long_string(quoted):
    if not re.fullmatch(r'''"{3}(?:[^\\]|\\.)*?"{3,5}|\x27{3}.*?\x27{3,5}''', quoted, re.S):
        return False
    inner = quoted[3:-3]
    if quoted[0] == '"':
        # A backslash that ends a line joins it to the next. A space stands in for each line
        # break below, so an escape cut in half by one is not made whole.
        inner = re.sub(r"(?<!\\)((?:\\\\)*)\\[ \t]*\n", r"\1 ", inner)
        # Quotes are fine here, and unquote only looks at what lies between the outer two.
    return unquote(quoted[0] + inner.replace("\n", " ") + quoted[0]) is not None
def bad_string(text):
    """Where the first string TOML does not allow starts, or None."""
    end = 0
    for token in TOML_TOKEN.finditer(text):
        stray = re.search(r"""["']""", text[end:token.start()])
        if stray:
            return end + stray.start()
        long = token["long"]
        if (not good_long_string(long) if long
                else token[0][0] != "#" and unquote(token[0]) is None):
            return token.start()
        end = token.end()
    stray = re.search(r"""["']""", text[end:])
    return end + stray.start() if stray else None
invalid = bad_string(text)
def orphan_handler():
    """A handler with no group above it. Adding a group of ours would make the file invalid."""
    seen = set()
    for section in sections:
        m = re.match(r"\s*\[\[\s*hooks\.(\w+)(\.hooks)?\s*\]\]", section["header"])
        if m and not m[2]:
            seen.add(m[1])
        elif m and m[1] not in seen:
            return section["header"]
odd = next(filter(None, map(unknown_line, sections)), None) or orphan_handler()
if invalid is not None or odd:
    if invalid is not None:
        raise SystemExit("config.toml has text that is not valid TOML — not touching it:\n  line %d"
                         % (text.count("\n", 0, invalid) + 1))
    raise SystemExit("config.toml writes its hooks in a form this script can't edit — not touching it:\n  line %d"
                     % odd.number)

def command_of(section):
    for line in section["body"]:
        m = COMMAND.fullmatch(line)
        if m:
            return unquote(m[1])

# Codex knows a hook by its place: "<config>:<event>:<group>:<handler>". Removing
# ours moves later ones up, so their trust entries have to move with them.
events = {}
for section in sections:
    m = re.match(r"\s*\[\[\s*hooks\.(\w+)(\.hooks)?\s*\]\]", section["header"])
    if not m:
        continue
    name = re.sub(r"(?<!^)(?=[A-Z])", "_", m[1]).lower()
    groups = events.setdefault(name, [])
    if not m[2]:
        groups.append((section, []))
    elif groups:
        groups[-1][1].append(section)
moved, removed = {}, set()
for name, groups in events.items():
    place = 0
    for g, (group, handlers) in enumerate(groups):
        kept = 0
        for h, handler in enumerate(handlers):
            handler["drop"] = is_ours(command_of(handler))
            if handler["drop"]:
                removed.add((name, g, h))
            else:
                moved[(name, g, h)] = f"{name}:{place}:{kept}"
                kept += 1
        group["drop"] = bool(handlers) and not kept
        place += not group["drop"]

def place_of(key):
    """(event, group, handler) for a key of this config's, or None."""
    path, _, place = key.partition(".toml:")
    m = re.fullmatch(r"(\w+):(\d+):(\d+)", place)
    if m and os.path.realpath(path + ".toml") == os.path.realpath(config) and m[1] in events:
        return m[1], int(m[2]), int(m[3])

# The places that trust entries are about to move to.
arriving = set()
for section in sections:
    m = re.match(r"\s*\[\s*hooks\.state\." + QUOTED, section["header"])
    found = [m] if m else []
    if re.match(r"\s*\[\s*hooks\.state\s*\]", section["header"]):
        found = filter(None, (re.match(r"\s*" + QUOTED + r"\s*=", line) for line in section["body"]))
    arriving.update(moved.get(place_of(unquote(m[1]) or "")) for m in found)

def new_key(key):
    """The key this trust entry should have now, or None when its hook is gone."""
    at = place_of(key)
    if at in moved:
        return key[:key.index(".toml:")] + ".toml:" + moved[at]
    # No hook is there now, perhaps because it is commented out. Its entry is not ours to
    # remove, unless another one is moving to the same place: a key can only be there once.
    return None if at in removed or at and "%s:%d:%d" % at in arriving else key

def rekey(line, m):
    key = unquote(m[1])
    now = key and new_key(key)
    if key is None:
        return line
    if now is None or now == key:
        return now and line
    return line[:m.start(1)] + json.dumps(now, ensure_ascii=False) + line[m.end(1):]

for section in sections:
    header = section["header"]
    m = re.match(r"\s*\[\s*hooks\.state\." + QUOTED, header)
    if m:
        section["header"] = rekey(header, m) or header
        section["drop"] = rekey(header, m) is None
    elif re.match(r"\s*\[\s*hooks\.state\s*\]", header):
        entries = [(line, re.match(r"\s*" + QUOTED + r"\s*=", line)) for line in section["body"]]
        section["body"] = [rekey(line, m) if m else line for line, m in entries
                           if not m or rekey(line, m) is not None]
        section["drop"] = any(m for _, m in entries) and not any(l.strip() for l in section["body"])

out = []
for section in sections:
    if section.get("drop"):
        # Someone's own comment above a removed table stays.
        if any(line.strip() for line in section["lead"]): out += section["lead"]
        continue
    out += section["lead"] + ([section["header"]] if section["header"] else []) + section["body"]
out += pending
if mode == "install":
    while out and not out[-1].strip(): out.pop()
    out += ["", "# >>> NotchPill hooks >>>",
            "# Added by NotchPill's install-agent-hooks.sh. Edit via that script.",
            "# async=false is required: Codex refuses async hooks. codex-notify.sh",
            "# detaches the notify itself, so a sync hook never delays your turn."]
    for event in ("PermissionRequest", "Stop", "SubagentStop"):
        out += ["", f"[[hooks.{event}]]", f"[[hooks.{event}.hooks]]",
                'type = "command"', "async = false",
                "command = " + json.dumps(f"{shlex.quote(hook)} {event}", ensure_ascii=False)]
    out += ["# <<< NotchPill hooks <<<"]
new = "\n".join(out).rstrip("\n") + "\n"
# Our script's name was only in a comment, say: nothing to back up or change.
if mode == "uninstall" and new == text.rstrip("\n") + "\n":
    raise SystemExit(0)
if read_config() != original:
    raise SystemExit("config.toml changed while this ran — not touching it. Run this again.")
if original is not None:
    # Readable only by the owner, whatever the config allows: it can hold keys, and the
    # config may be a link to a file in a folder that keeps others out.
    backup = os.open(os.environ["BACKUP"], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with open(backup, "wb") as file:
        file.write(original)
config.write_text(new)
PY

  if [[ "$MODE" == "uninstall" ]]; then
    if [[ -f "$b" ]]; then ok "Codex — hooks removed from $config"
    else ok "Codex — no NotchPill hooks in $config"; fi
    return
  fi

  local codex; codex="$(codex_binary || true)"
  if [[ -z "$codex" ]]; then
    warn "Codex hooks written, but the codex binary wasn't found — cannot trust them"
    warn "  they will NOT run until trusted; see docs/CODEX-HOOK.md"
    return
  fi
  CODEX="$codex" CONFIG="$config" HOOK="$SCRIPTS/codex-notify.sh" /usr/bin/python3 -I - <<'PY' || { failed "Codex — hooks written, but trusting them failed, so they will not run"; return 0; }
import json, os, pathlib, re, shlex, subprocess, threading
exec(os.environ["OURS_PY"])
codex, config = os.environ["CODEX"], pathlib.Path(os.environ["CONFIG"])
home = str(config.parent)
env = dict(os.environ); env["CODEX_HOME"] = home
p = subprocess.Popen([codex, "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.DEVNULL, text=True, env=env, cwd=home)
def send(i, m, params=None):
    msg = {"jsonrpc": "2.0", "id": i, "method": m}
    if params is not None: msg["params"] = params
    p.stdin.write(json.dumps(msg) + "\n"); p.stdin.flush()
send(1, "initialize", {"clientInfo": {"name": "notchpill", "title": "NotchPill", "version": "1"}})
send(2, "hooks/list", {"cwds": [home]})
result = {}
def read():
    for line in p.stdout:
        try: m = json.loads(line)
        except Exception: continue
        if m.get("id") == 2:
            result.update(m); p.kill(); return
t = threading.Thread(target=read, daemon=True); t.start(); t.join(timeout=60)
p.kill()
entries = (result.get("result") or {}).get("data") or []
# Trust only the exact commands written above, never one that merely looks like ours.
written = {f"{shlex.quote(os.environ['HOOK'])} {event}" for event in ("PermissionRequest", "Stop", "SubagentStop")}
hooks = [h for e in entries for h in e.get("hooks", []) if h.get("command") in written]
if not hooks:
    print("WARN: Codex did not report any NotchPill hooks — check for warnings via hooks/list")
    raise SystemExit(0)
# Replace the entries for our keys, in either form Codex accepts, and leave the rest.
keys = {h["key"] for h in hooks}
QUOTED = r"""("(?:[^"\\]|\\.)*"|'[^']*')"""
lines, dropping, in_state = [], False, False
text = config.read_text()
inside = lines_inside_strings(text)
for number, line in enumerate(text.split("\n")):
    if number in inside:
        m = None
    elif line.lstrip().startswith("["):
        m = re.match(r"\s*\[\s*hooks\.state\." + QUOTED, line)
        dropping, in_state = False, bool(re.match(r"\s*\[\s*hooks\.state\s*\]", line))
    else:
        m = in_state and re.match(r"\s*" + QUOTED + r"\s*=", line)
    ours = bool(m) and unquote(m[1]) in keys
    if ours and not in_state:
        dropping = True
    # A comment under a dropped table may belong to the next one, so it stays.
    if not ours and not (dropping and line.strip() and not line.strip().startswith("#")):
        lines.append(line)
out = "\n".join(lines).rstrip("\n") + "\n"
for h in hooks:
    out += "\n[hooks.state.%s]\ntrusted_hash = %s\n" % (
        json.dumps(h["key"], ensure_ascii=False), json.dumps(h["currentHash"]))
config.write_text(out)
print("trusted %d hook(s)" % len(hooks))
PY
  [[ -f "$b" ]] && ok "Codex — $config (backup: $(basename "$b"))" || ok "Codex — $config"
  warn "Restart the Codex app so it re-reads config.toml"
}

# ── Cursor ────────────────────────────────────────────────────────────────────
# Cursor reads ~/.cursor/hooks.json, whose commands resolve relative to
# ~/.cursor — so it needs small wrappers there that exec our real scripts.
CURSOR_WRAPPERS=(notchpill-agent-question notchpill-agent-response-question
                 notchpill-dev-ready-stop notchpill-dev-ready-subagent-stop)
cursor_apply() {
  local dir="$HOME/.cursor" json="$HOME/.cursor/hooks.json"
  if [[ ! -d "$dir" ]]; then skip "Cursor not found (~/.cursor)"; return; fi

  if [[ "$MODE" == "uninstall" ]]; then
    if [[ -f "$json" ]]; then
      backup "$json" >/dev/null || { failed "Cursor — $json was left as it was: it could not be backed up"; return 0; }
      /usr/bin/python3 -I - "$json" <<'PY' || { failed "Cursor — $json was left as it was"; return 0; }
import json, os, pathlib, sys
exec(os.environ["OURS_PY"])
p = pathlib.Path(sys.argv[1])
try: d = json.loads(p.read_text() or "{}")
except json.JSONDecodeError: raise SystemExit("hooks.json is not valid JSON — not touching it")
for ev, entries in list(d.get("hooks", {}).items()):
    kept = [e for e in entries if not is_ours(e.get("command"))]
    if kept: d["hooks"][ev] = kept
    else: d["hooks"].pop(ev)
if not d.get("hooks"): d.pop("hooks", None)
p.write_text(json.dumps(d, indent=2) + "\n")
PY
    fi
    local name
    for name in "${CURSOR_WRAPPERS[@]}"; do rm -f "$dir/hooks/$name.sh"; done
    ok "Cursor — hooks removed"
    return
  fi

  local b; b="$(backup "$json")" || { failed "Cursor — $json was left as it was: it could not be backed up"; return 0; }
  /usr/bin/python3 -I - "$json" <<'PY' || { failed "Cursor — $json was left as it was"; return 0; }
import json, os, pathlib, sys
exec(os.environ["OURS_PY"])
p = pathlib.Path(sys.argv[1])
d = {}
if p.exists():
    try: d = json.loads(p.read_text() or "{}")
    except json.JSONDecodeError: raise SystemExit("hooks.json is not valid JSON — not touching it")
d["version"] = d.get("version", 1)
hooks = d.setdefault("hooks", {})
wanted = {
    "postToolUse": {"command": "./hooks/notchpill-agent-question.sh",
                    "matcher": "AskQuestion", "timeout": 10},
    "afterAgentResponse": {"command": "./hooks/notchpill-agent-response-question.sh", "timeout": 10},
    "stop": {"command": "./hooks/notchpill-dev-ready-stop.sh", "timeout": 10},
    "subagentStop": {"command": "./hooks/notchpill-dev-ready-subagent-stop.sh", "timeout": 10},
}
for event, entry in wanted.items():
    others = [e for e in hooks.get(event, []) if not is_ours(e.get("command"))]
    hooks[event] = others + [entry]
p.write_text(json.dumps(d, indent=2) + "\n")
PY
  mkdir -p "$dir/hooks"
  # Wrappers, because Cursor resolves hook commands relative to ~/.cursor.
  local name
  for name in "${CURSOR_WRAPPERS[@]}"; do
    printf '#!/usr/bin/env bash\n# Generated by NotchPill install-agent-hooks.sh\nexec %q "$@"\n' \
      "$SCRIPTS/cursor-hooks/$name.sh" > "$dir/hooks/$name.sh"
    chmod +x "$dir/hooks/$name.sh"
  done
  [[ -n "$b" ]] && ok "Cursor — $json (backup: $(basename "$b"))" || ok "Cursor — $json"
}

# ── status ────────────────────────────────────────────────────────────────────
# Reads the commands the way the installer does, so both agree on what is ours.
has_our_hooks() {
  [[ -f "$1" ]] && /usr/bin/python3 -I - "$1" <<'PY' 2>/dev/null
import json, os, pathlib, re, sys
exec(os.environ["OURS_PY"])
def commands(value):
    if isinstance(value, dict):
        yield value.get("command")
        value = list(value.values())
    for item in value if isinstance(value, list) else []:
        yield from commands(item)
text = pathlib.Path(sys.argv[1]).read_text()
if sys.argv[1].endswith(".json"):
    found = commands(json.loads(text))
else:
    text = TOML_TOKEN.sub(lambda token: '""' if token["long"] else token[0], text)
    found = [unquote(quoted) for quoted in re.findall(
        r"""(?m)^[^#\n]*?\bcommand["']?\s*=\s*("(?:[^"\\]|\\.)*"|'[^']*')""", text)]
sys.exit(not any(is_ours(command) for command in found))
PY
}

status_report() {
  local s="$HOME/.claude/settings.json"
  if has_our_hooks "$s"; then ok "Claude Code — wired up"
  elif [[ -d "$HOME/.claude" ]]; then warn "Claude Code — installed, no NotchPill hooks"
  else skip "Claude Code — not installed"; fi

  local c="$HOME/.codex/config.toml"
  if has_our_hooks "$c"; then
    grep -q "trusted_hash" "$c" && ok "Codex — wired up and trusted" \
                                || warn "Codex — hooks present but UNTRUSTED (they will not run)"
  elif [[ -d "$HOME/.codex" ]]; then warn "Codex — installed, no NotchPill hooks"
  else skip "Codex — not installed"; fi

  local j="$HOME/.cursor/hooks.json"
  if has_our_hooks "$j"; then
    local missing=0 name
    for name in "${CURSOR_WRAPPERS[@]}"; do
      [[ -x "$HOME/.cursor/hooks/$name.sh" ]] || missing=1
    done
    (( missing )) && warn "Cursor — hooks configured but a wrapper is not executable" \
                  || ok "Cursor — wired up"
  elif [[ -d "$HOME/.cursor" ]]; then warn "Cursor — installed, no NotchPill hooks"
  else skip "Cursor — not installed"; fi
}

case "$MODE" in
  status) echo "NotchPill agent hooks:"; status_report ;;
  *)
    echo "NotchPill agent hooks — ${MODE} (scripts: $SCRIPTS)"
    for t in "${TARGETS[@]}"; do
      case "$t" in
        claude) claude_apply ;;
        codex)  codex_apply ;;
        cursor) cursor_apply ;;
      esac
    done
    echo
    status_report
    [[ "$FAILED" == 0 ]] || exit 1
    ;;
esac
