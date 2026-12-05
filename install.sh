#!/usr/bin/env bash
# opencode-teleadmin installer
# OpenCode (root/admin) + Telegram bot, Hermes-style, one command.
#
#   sudo bash install.sh
#   sudo TELEGRAM_BOT_TOKEN=123:ABC TELEGRAM_ALLOWED_USER_ID=123456789 bash install.sh
#   curl -fsSL https://raw.githubusercontent.com/sajjad-mohammadi/opencode-teleadmin/main/install.sh | sudo bash
#
# Optional env vars:
#   OPENCODE_MODEL=opencode/mimo-v2.6-flash-free   default free model (provider/model)
#   OPENROUTER_API_KEY=...  GROQ_API_KEY=...  GOOGLE_GENERATIVE_AI_API_KEY=...
#   ADMIN_MODE=allow|ask    allow = agent runs everything without asking (default)
#                           ask   = you approve tool calls with Telegram buttons
#   WORKDIR=/root           agent home/project directory
#   TELEGRAM_PROXY_URL=socks5://...   if api.telegram.org is blocked on your server
set -euo pipefail

DESTDIR="${DESTDIR:-}"
SKIP_SYSTEM="${SKIP_SYSTEM:-0}"
WORKDIR="${WORKDIR:-/root}"
ADMIN_MODE="${ADMIN_MODE:-allow}"
OPENCODE_MODEL="${OPENCODE_MODEL:-opencode/mimo-v2.6-flash-free}"
MODEL_PROVIDER="${OPENCODE_MODEL%%/*}"
MODEL_ID="${OPENCODE_MODEL#*/}"

# All install paths (DESTDIR is only for testing the installer in a sandbox)
ETC_DIR="${DESTDIR}/etc/opencode-teleadmin"
ENV_FILE="${ETC_DIR}/env"
BIN_DIR="${DESTDIR}/usr/local/bin"
LIB_DIR="${DESTDIR}/usr/local/lib/opencode-teleadmin"
SYSTEMD_DIR="${DESTDIR}/etc/systemd/system"
ROOT_HOME="${DESTDIR}${WORKDIR}"
OC_CONFIG_DIR="${ROOT_HOME}/.config/opencode"
BOT_HOME="${ROOT_HOME}/.config/opencode-telegram-bot"
OC_STATE_DIR="${ROOT_HOME}/.local/state/opencode"
INBOX_DIR="${WORKDIR}/telegram-inbox"

say()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- checks
if [ -z "$DESTDIR" ] && [ "$(id -u)" -ne 0 ]; then
  die "Run as root:  sudo bash install.sh"
fi
case "$ADMIN_MODE" in allow|ask) ;; *) die "ADMIN_MODE must be 'allow' or 'ask'";; esac
[ "$MODEL_PROVIDER" != "$OPENCODE_MODEL" ] && [ -n "$MODEL_ID" ] \
  || die "OPENCODE_MODEL must look like provider/model, e.g. opencode/mimo-v2.6-flash-free"

# Read a value from the existing env file (for reinstalls / updates)
existing_env() {
  [ -f "$ENV_FILE" ] || return 0
  grep -E "^$1=" "$ENV_FILE" 2>/dev/null | tail -n1 | cut -d= -f2- || true
}

TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-$(existing_env TELEGRAM_BOT_TOKEN)}"
TELEGRAM_ALLOWED_USER_ID="${TELEGRAM_ALLOWED_USER_ID:-$(existing_env TELEGRAM_ALLOWED_USER_ID)}"
OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-$(existing_env OPENROUTER_API_KEY)}"
GROQ_API_KEY="${GROQ_API_KEY:-$(existing_env GROQ_API_KEY)}"
GOOGLE_GENERATIVE_AI_API_KEY="${GOOGLE_GENERATIVE_AI_API_KEY:-$(existing_env GOOGLE_GENERATIVE_AI_API_KEY)}"
TELEGRAM_PROXY_URL="${TELEGRAM_PROXY_URL:-$(existing_env TELEGRAM_PROXY_URL)}"
SERVER_PASSWORD="${OPENCODE_SERVER_PASSWORD:-$(existing_env OPENCODE_SERVER_PASSWORD)}"

prompt_tty() { # prompt_tty VAR "label" [secret]
  local var="$1" label="$2" secret="${3:-}" value=""
  [ -r /dev/tty ] || return 1
  if [ "$secret" = "secret" ]; then
    read -r -s -p "$label" value < /dev/tty; echo > /dev/tty
  else
    read -r -p "$label" value < /dev/tty
  fi
  printf -v "$var" '%s' "$value"
}

if [ -z "$TELEGRAM_BOT_TOKEN" ]; then
  cat <<'EOF'

You need a Telegram bot token first (1 minute):
  1. In Telegram, message @BotFather -> /newbot -> copy the token
  2. Message @userinfobot -> copy your numeric user ID
  3. Open YOUR new bot and press Start (so it is allowed to message you)
EOF
  prompt_tty TELEGRAM_BOT_TOKEN "Paste bot token: " secret \
    || die "No terminal to prompt on. Re-run: sudo TELEGRAM_BOT_TOKEN=... TELEGRAM_ALLOWED_USER_ID=... bash install.sh"
fi
if [ -z "$TELEGRAM_ALLOWED_USER_ID" ]; then
  prompt_tty TELEGRAM_ALLOWED_USER_ID "Your numeric Telegram user ID (from @userinfobot): " \
    || die "No terminal to prompt on. Re-run with TELEGRAM_ALLOWED_USER_ID=... set."
fi
if [ -z "$OPENROUTER_API_KEY" ] && [ -r /dev/tty ] && [ -z "$DESTDIR" ]; then
  prompt_tty OPENROUTER_API_KEY "Optional OpenRouter API key for more free models (Enter to skip): " secret || true
fi

[[ "$TELEGRAM_BOT_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] \
  || die "Bot token format looks wrong (expected 123456789:ABC...). Get it from @BotFather."
[[ "$TELEGRAM_ALLOWED_USER_ID" =~ ^[0-9]+$ ]] \
  || die "Telegram user ID must be numbers only (from @userinfobot)."

if [ -z "$SERVER_PASSWORD" ]; then
  SERVER_PASSWORD="$(openssl rand -hex 24 2>/dev/null || head -c 48 /dev/urandom | od -An -tx1 | tr -d ' \n')"
fi

# ---------------------------------------------------------------- packages
OPENCODE_BIN="/usr/local/bin/opencode"
BOT_BIN="/usr/local/bin/opencode-telegram"

if [ "$SKIP_SYSTEM" != "1" ]; then
  command -v apt-get >/dev/null || die "This installer supports Debian/Ubuntu (apt-get not found)."
  export DEBIAN_FRONTEND=noninteractive

  # Low-RAM servers (e.g. 1 GB VPS with no swap) OOM-kill OpenCode mid-reply,
  # which looks like the bot froze. Add a 2 GB swapfile when RAM < 2 GB.
  total_ram_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
  swap_kb="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)"
  if [ "${total_ram_kb:-0}" -lt 2097152 ] && [ "${swap_kb:-0}" -lt 1048576 ]; then
    free_disk_kb="$(df -Pk / | awk 'NR==2{print $4}')"
    if [ "${free_disk_kb:-0}" -gt 3145728 ]; then
      say "Low RAM detected ($((total_ram_kb / 1024)) MB, no swap): adding 2 GB swapfile"
      if [ ! -f /swapfile ]; then
        fallocate -l 2G /swapfile 2>/dev/null \
          || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null
      fi
      swapon /swapfile 2>/dev/null || true
      grep -q '^/swapfile ' /etc/fstab 2>/dev/null \
        || echo '/swapfile none swap sw 0 0' >> /etc/fstab
      sysctl -qw vm.swappiness=10 2>/dev/null || true
      echo 'vm.swappiness=10' > /etc/sysctl.d/99-opencode-teleadmin.conf 2>/dev/null || true
    else
      warn "Low RAM and less than 3 GB free disk: cannot add swap. OpenCode may be OOM-killed; use a bigger server or free disk space."
    fi
  fi

  say "Installing base packages"
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates git python3 ripgrep unzip openssl >/dev/null

  node_ok=0
  if command -v node >/dev/null; then
    node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit(a>22||(a===22&&b>=14)?0:1)' \
      && node_ok=1 || true
  fi
  if [ "$node_ok" != "1" ]; then
    say "Installing Node.js 22 (the Telegram bot needs 22.14+)"
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null
    apt-get install -y -qq nodejs >/dev/null
  fi
  say "Node $(node --version)"

  say "Installing OpenCode + Telegram bot (npm, global)"
  npm install -g --no-fund --no-audit \
    "opencode-ai@${OPENCODE_VERSION:-latest}" \
    "@grinev/opencode-telegram-bot@${BOT_VERSION:-latest}" 2>&1 | tail -n 3
  OPENCODE_BIN="$(command -v opencode)" || die "opencode binary not found after npm install"
  BOT_BIN="$(command -v opencode-telegram)" || die "opencode-telegram binary not found after npm install"
  say "OpenCode $("$OPENCODE_BIN" --version)"

  # UX patch: upstream bot blocks messages/commands while an inline menu
  # (e.g. /projects) is open, replying "Choose an option using the inline
  # buttons or tap Cancel." Make any new input simply close the menu and be
  # processed normally. Question/permission prompts are untouched.
  BOT_GUARD="$(npm root -g)/@grinev/opencode-telegram-bot/dist/bot/middleware/interaction-guard-decision.js"
  if [ -f "$BOT_GUARD" ]; then
    if python3 - "$BOT_GUARD" <<'PYEOF'
import pathlib, sys

p = pathlib.Path(sys.argv[1])  # interaction-guard-decision.js
t = p.read_text()
if "teleadmin-patch-v2" in t:
    print("already patched v2")
    raise SystemExit(0)

v2 = '''    if (state.kind === "inline" && inputType !== "callback") {
        // teleadmin-patch-v2: any message/command/photo closes an open inline
        // menu and is processed normally, instead of being blocked with
        // "Choose an option using the inline buttons or tap Cancel."
        // Question/permission prompts (other kinds) are untouched.
        interactionManager.clear("superseded-by-input");
        return createAllowDecision(inputType, null, command);
    }
'''

v1 = '''    if (inputType === "command" && state.kind === "inline" && command &&
        (isKnownCommand(command.slice(1)) || localCommandRegistry?.has(command))) {
        // teleadmin-patch: a command closes an open inline menu instead of
        // being blocked with "not available while inline menu is active".
        interactionManager.clear("superseded-by-command");
        return createAllowDecision(inputType, null, command);
    }
'''
if v1 in t:
    p.write_text(t.replace(v1, v2, 1))
    print("upgraded guard patch v1 -> v2")
    raise SystemExit(0)

anchor = '''    if (inputType === "command") {
        if (command === "/start" || command === "/abort") {'''
if anchor not in t:
    print("anchor missing in interaction-guard-decision.js", file=sys.stderr)
    raise SystemExit(1)
p.write_text(t.replace(anchor, v2 + anchor, 1))
print("guard patch v2 applied")
PYEOF
    then
      say "Patched bot: new messages now auto-skip an open inline menu"
    else
      warn "Could not apply inline-menu patch (bot layout changed); menus will need Cancel first."
    fi
  fi
  # UX patch: add a "➕ New project" button to the /projects menu. Upstream
  # only lists known projects; this creates /root/<name> (git-init included),
  # registers it and selects it, all from Telegram.
  BOT_PKG="$(npm root -g)/@grinev/opencode-telegram-bot"
  if [ -d "$BOT_PKG/dist" ]; then
    if python3 - "$BOT_PKG" <<'PYEOF'
import pathlib, sys

root = pathlib.Path(sys.argv[1])  # .../@grinev/opencode-telegram-bot
menu = root / "dist/bot/menus/project-selection-menu.js"
handler = root / "dist/bot/callbacks/project-callback-handler.js"
if "teleadmin-new-project" in menu.read_text():
    print("already patched")
    raise SystemExit(0)

def rep(p, old, new):
    t = p.read_text()
    if old not in t:
        print(f"anchor missing in {p.name}: {old[:70]!r}", file=sys.stderr)
        raise SystemExit(1)
    p.write_text(t.replace(old, new, 1))

# --- menu: button ---
rep(menu,
    'export const PROJECT_SEARCH_CALLBACK = "projects:search";',
    'export const PROJECT_SEARCH_CALLBACK = "projects:search";\n'
    'export const PROJECT_NEW_CALLBACK = "projects:new"; // teleadmin-new-project')
rep(menu,
    'keyboard.text(t("projects.search.button"), PROJECT_SEARCH_CALLBACK).row();',
    'keyboard.text(t("projects.search.button"), PROJECT_SEARCH_CALLBACK)'
    '.text("➕ New project", PROJECT_NEW_CALLBACK).row();')

# --- handler: imports ---
rep(handler,
    'import { getListedProjects, getProjects } from "../../app/services/project-service.js";',
    'import { getListedProjects, getProjects } from "../../app/services/project-service.js";\n'
    'import { mkdir } from "node:fs/promises";\n'
    'import path from "node:path";\n'
    'import { execFile } from "node:child_process";\n'
    'import { upsertSessionDirectory } from "../../app/services/session-cache-service.js";\n'
    'import { getBrowserRoots } from "../../app/services/file-browser-service.js";')
rep(handler, "PROJECT_SEARCH_CANCEL, }", "PROJECT_SEARCH_CANCEL, PROJECT_NEW_CALLBACK, }")

# --- handler: recognise the new-project flow in the shared state helper ---
rep(handler,
    'state?.kind === "custom" && state.metadata.flow === "project-search"',
    'state?.kind === "custom" && (state.metadata.flow === "project-search" || state.metadata.flow === "project-new")')

# --- handler: start + create logic, inserted after startSearch ---
rep(handler,
    '''function isSameSearch(deps, state) {''',
    '''function newProjectBase() {
    const roots = getBrowserRoots();
    return roots.find((r) => r !== "/") || "/root";
}
function startNewProject(deps) {
    deps.interactionManager.start({
        kind: "custom",
        expectedInput: "text",
        allowedCommands: ["/abort"],
        metadata: { flow: "project-new", stage: "input", token: Symbol("project-new") },
    });
}
async function handleNewProjectName(ctx, deps, state, query) {
    const name = query.trim();
    if (!/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.test(name) || name.includes("..")) {
        await ctx.reply("⚠️ Invalid name. Use letters, numbers, - and _ only (no spaces or slashes). Try again, or send /abort to cancel.");
        return true;
    }
    const dir = path.join(newProjectBase(), name);
    try {
        await mkdir(dir, { recursive: true });
        await new Promise((resolve) => execFile("git", ["init", "-q", dir], () => resolve()));
        await upsertSessionDirectory(dir, Date.now());
        const projects = await getProjects();
        const proj = projects.find((p) => p.worktree === dir) || { id: "global", worktree: dir, name: dir };
        const keyboard = await switchToProject(ctx, { ...proj, name: dir }, "project_created", {
            ...deps,
            presentation: createProjectSwitchPresentation(deps),
        });
        await ctx.reply(`✅ Project created and selected: ${dir}\\nSend /new to start a session, or just send a task.`, {
            reply_markup: keyboard,
        });
    }
    catch (error) {
        logger.error("[Projects] Error creating project:", error);
        deps.interactionManager.clear("project_new_error");
        await ctx.reply("⚠️ Could not create the project. Check the server logs.");
    }
    return true;
}
function isSameSearch(deps, state) {''')

# --- handler: route the typed name ---
rep(handler,
    '''    const query = ctx.message.text;
    if (!query.trim())
        return true;''',
    '''    const query = ctx.message.text;
    if (!query.trim())
        return true;
    if (state.flow === "project-new") {
        return handleNewProjectName(ctx, deps, state, query);
    }''')

# --- handler: accept the button callback ---
rep(handler,
    'if (!data || (data !== PROJECT_SEARCH_CALLBACK && !data.startsWith("projects:search:")))',
    'if (!data || (data !== PROJECT_SEARCH_CALLBACK && data !== PROJECT_NEW_CALLBACK && !data.startsWith("projects:search:")))')
rep(handler,
    '''    if (data === PROJECT_SEARCH_CALLBACK) {''',
    '''    if (data === PROJECT_NEW_CALLBACK) {
        if (!(await ensureActiveInlineMenu(ctx, "project", deps)))
            return true;
        const initial = deps.interactionManager.getSnapshot();
        await ctx.answerCallbackQuery().catch(() => { });
        await ctx.deleteMessage().catch(() => { });
        const current = deps.interactionManager.getSnapshot();
        if (current?.kind !== "inline" || current.metadata.messageId !== initial?.metadata.messageId)
            return true;
        startNewProject(deps);
        await ctx.reply(`➕ Send a name for the new project (letters, numbers, - and _).\\nIt will be created as ${newProjectBase()}/<name> and selected.\\nSend /abort to cancel.`);
        return true;
    }
    if (data === PROJECT_SEARCH_CALLBACK) {''')

print("new-project patch applied")
PYEOF
    then
      say "Patched bot: /projects menu now has a New project button"
    else
      warn "Could not apply New project button patch (bot layout changed)."
    fi
  fi
fi

# ---------------------------------------------------------------- validate bot token
BOT_USERNAME=""
if [ "$SKIP_SYSTEM" != "1" ]; then
  say "Checking bot token with Telegram"
  if me="$(curl -fsS -m 20 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/getMe" 2>/dev/null)"; then
    BOT_USERNAME="$(printf '%s' "$me" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"].get("username",""))' 2>/dev/null || true)"
    [ -n "$BOT_USERNAME" ] && say "Bot is @${BOT_USERNAME}"
  else
    warn "Could not reach api.telegram.org to verify the token."
    warn "If Telegram is blocked on this server, re-run with TELEGRAM_PROXY_URL=socks5://host:port"
    if [ -r /dev/tty ]; then
      prompt_tty CONTINUE_ANYWAY "Continue anyway? [y/N] " || true
      case "${CONTINUE_ANYWAY:-}" in y|Y|yes) ;; *) die "Stopped. Fix network/proxy, then re-run.";; esac
    fi
  fi
fi

# ---------------------------------------------------------------- files
say "Writing configuration"
mkdir -p "$ETC_DIR" "$BIN_DIR" "$LIB_DIR" "$SYSTEMD_DIR" \
         "$OC_CONFIG_DIR" "$BOT_HOME/local-commands" "$OC_STATE_DIR" \
         "${DESTDIR}${INBOX_DIR}" "${ROOT_HOME}/outbox"

umask 077
{
  echo "# opencode-teleadmin — keep private: this file is effectively root access"
  echo "TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN}"
  echo "TELEGRAM_ALLOWED_USER_ID=${TELEGRAM_ALLOWED_USER_ID}"
  echo "OPENCODE_SERVER_VERSION=v1"
  echo "OPENCODE_API_URL=http://127.0.0.1:4096"
  echo "OPENCODE_SERVER_USERNAME=opencode"
  echo "OPENCODE_SERVER_PASSWORD=${SERVER_PASSWORD}"
  echo "OPENCODE_BIN_PATH=${OPENCODE_BIN}"
  echo "OPENCODE_MODEL_PROVIDER=${MODEL_PROVIDER}"
  echo "OPENCODE_MODEL_ID=${MODEL_ID}"
  echo "OPENCODE_AUTO_RESTART_ENABLED=false"
  echo "OPEN_BROWSER_ROOTS=${WORKDIR},/"
  echo "FILE_INBOX_DIR=${INBOX_DIR}"
  echo "FILE_INBOX_RETENTION_DAYS=30"
  echo "OUTGOING_DOCUMENT_MAX_SIZE_MB=50"
  echo "MODELS_LIST_LIMIT=15"
  echo "BOT_LOCALE=${BOT_LOCALE:-en}"
  [ -n "$OPENROUTER_API_KEY" ] && echo "OPENROUTER_API_KEY=${OPENROUTER_API_KEY}"
  [ -n "$GROQ_API_KEY" ] && echo "GROQ_API_KEY=${GROQ_API_KEY}"
  [ -n "$GOOGLE_GENERATIVE_AI_API_KEY" ] && echo "GOOGLE_GENERATIVE_AI_API_KEY=${GOOGLE_GENERATIVE_AI_API_KEY}"
  [ -n "$TELEGRAM_PROXY_URL" ] && echo "TELEGRAM_PROXY_URL=${TELEGRAM_PROXY_URL}"
  true
} > "$ENV_FILE"
chmod 600 "$ENV_FILE"
umask 022

# OpenCode config: free default model + admin permissions (merged, old file backed up)
python3 - "$OC_CONFIG_DIR/opencode.json" "$OPENCODE_MODEL" "$ADMIN_MODE" <<'PY'
import json, os, shutil, sys, time
path, model, mode = sys.argv[1], sys.argv[2], sys.argv[3]
cfg = {}
if os.path.exists(path):
    shutil.copy(path, f"{path}.bak-{int(time.time())}")
    try:
        cfg = json.load(open(path))
    except Exception:
        cfg = {}
cfg.update({
    "$schema": "https://opencode.ai/config.json",
    "model": model,
    "small_model": model,
    "permission": mode,          # "allow" = full admin, no approval prompts
    "share": "disabled",
    "autoupdate": True,
})
with open(path, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
print(f"opencode.json: model={model} permission={mode}")
PY

# Agent instructions (Hermes-style behaviour + how to send files back)
AGENTS_SECTION="$(cat <<'EOF'

<!-- opencode-teleadmin -->
## Telegram admin agent
You are running as root on the user's own server and the user talks to you
through a Telegram bot. You have full admin access: shell, files, packages,
services, network. Act directly instead of asking the user to run commands.

Sending things to the user on Telegram:
- To send a file:  `tg-send file /absolute/path/to/file "optional caption"`
- To send an image as a photo: `tg-send photo /absolute/path/to/image.png "caption"`
- To send a message: `tg-send text "your message"`
- Alternatively, put a project-relative Markdown link in your reply,
  e.g. [report](./outbox/report.pdf) or ![chart](./outbox/chart.png),
  and the bot will deliver it as an attachment/photo.
- Files the user sends you arrive as attachments or as paths under
  ~/telegram-inbox/. Inspect them with your tools.
- Telegram limits: bots can receive files up to 20 MB and send up to 50 MB.

Memory:
- If ~/AGENT_MEMORY.md exists, read it at the start of a new session.
- When the user says "remember ..." or shares a durable preference/fact,
  append it to ~/AGENT_MEMORY.md with the date. Never store passwords,
  tokens, or API keys there.

Safety:
- Before destructive or irreversible actions (deleting data, formatting,
  firewall/SSH changes that could lock the user out), say what you will do
  and wait for confirmation, unless the user explicitly told you to just do it.
- Never print the Telegram bot token or the contents of
  /etc/opencode-teleadmin/env.
<!-- /opencode-teleadmin -->
EOF
)"
for agents_file in "$OC_CONFIG_DIR/AGENTS.md" "$ROOT_HOME/AGENTS.md"; do
  if [ -f "$agents_file" ] && grep -q "opencode-teleadmin" "$agents_file"; then
    : # already installed
  else
    printf '%s\n' "$AGENTS_SECTION" >> "$agents_file"
  fi
done
touch "$ROOT_HOME/AGENT_MEMORY.md"

# tg-send: lets the agent (or you, or cron) push text/files/photos to Telegram
cat > "$BIN_DIR/tg-send" <<'PYEOF'
#!/usr/bin/env python3
"""Send a message/file/photo to the owner on Telegram.

Usage:
  tg-send text "hello"
  tg-send file  /path/to/report.pdf "optional caption"
  tg-send photo /path/to/image.png  "optional caption"
  tg-send audio|video /path/to/media "optional caption"
Reads TELEGRAM_BOT_TOKEN / TELEGRAM_ALLOWED_USER_ID from the environment or
/etc/opencode-teleadmin/env (override path with TG_SEND_ENV_FILE).
"""
import json, mimetypes, os, sys, urllib.request, urllib.error, uuid

ENV_FILE = os.environ.get("TG_SEND_ENV_FILE", "/etc/opencode-teleadmin/env")
API_BASE = os.environ.get("TG_API_BASE", "https://api.telegram.org").rstrip("/")

def load_env():
    vals = {}
    try:
        for line in open(ENV_FILE):
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                vals[k.strip()] = v.strip().strip('"').strip("'")
    except OSError:
        pass
    for k in ("TELEGRAM_BOT_TOKEN", "TELEGRAM_ALLOWED_USER_ID"):
        if os.environ.get(k):
            vals[k] = os.environ[k]
    return vals

def call(token, method, data=None, files=None):
    url = f"{API_BASE}/bot{token}/{method}"
    if files:
        boundary = "----tg" + uuid.uuid4().hex
        body = b""
        for k, v in (data or {}).items():
            body += f"--{boundary}\r\nContent-Disposition: form-data; name=\"{k}\"\r\n\r\n{v}\r\n".encode()
        for field, path in files.items():
            name = os.path.basename(path)
            ctype = mimetypes.guess_type(name)[0] or "application/octet-stream"
            body += (f"--{boundary}\r\nContent-Disposition: form-data; name=\"{field}\"; "
                     f"filename=\"{name}\"\r\nContent-Type: {ctype}\r\n\r\n").encode()
            with open(path, "rb") as fh:
                body += fh.read()
            body += b"\r\n"
        body += f"--{boundary}--\r\n".encode()
        req = urllib.request.Request(url, data=body, headers={
            "Content-Type": f"multipart/form-data; boundary={boundary}"})
    else:
        req = urllib.request.Request(url, data=json.dumps(data or {}).encode(),
                                     headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            return json.load(resp)
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace").replace(token, "***")
        raise SystemExit(f"Telegram API error {e.code}: {detail}")
    except urllib.error.URLError as e:
        raise SystemExit(f"Network error talking to Telegram: {e.reason}")

def main(argv):
    if len(argv) < 3 or argv[1] in ("-h", "--help"):
        print(__doc__.strip()); return 0 if len(argv) > 1 else 2
    kind, target = argv[1], argv[2]
    caption = " ".join(argv[3:])[:1024]
    env = load_env()
    token, chat = env.get("TELEGRAM_BOT_TOKEN"), env.get("TELEGRAM_ALLOWED_USER_ID")
    if not token or not chat:
        raise SystemExit(f"Missing TELEGRAM_BOT_TOKEN / TELEGRAM_ALLOWED_USER_ID (looked in {ENV_FILE})")
    if kind == "text":
        text = " ".join(argv[2:])
        for i in range(0, len(text), 4000):
            call(token, "sendMessage", {"chat_id": chat, "text": text[i:i+4000]})
    elif kind in ("file", "photo", "audio", "video"):
        if not os.path.isfile(target):
            raise SystemExit(f"No such file: {target}")
        size = os.path.getsize(target)
        limit = 10 * 1024 * 1024 if kind == "photo" else 50 * 1024 * 1024
        if size > limit:
            raise SystemExit(f"File is {size/1048576:.1f} MB; Telegram bot limit for {kind} is {limit//1048576} MB")
        method, field = {"file": ("sendDocument", "document"), "photo": ("sendPhoto", "photo"),
                         "audio": ("sendAudio", "audio"), "video": ("sendVideo", "video")}[kind]
        data = {"chat_id": chat}
        if caption:
            data["caption"] = caption
        call(token, method, data, {field: target})
    else:
        raise SystemExit(f"Unknown type '{kind}' (use text|file|photo|audio|video)")
    print("sent")
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv))
PYEOF
chmod +x "$BIN_DIR/tg-send"

# Extra Telegram commands (local JSON commands of the bot): /sysinfo /freemodels /services
cat > "$LIB_DIR/sysinfo.sh" <<'EOF'
#!/usr/bin/env bash
echo "Host: $(hostname)  ($(uname -srm))"
echo "Uptime:$(uptime -p 2>/dev/null | sed 's/^up//')"
free -h | awk 'NR==2{print "RAM: "$3" used / "$2" total"}'
df -h / | awk 'NR==2{print "Disk /: "$3" used / "$2" ("$5")"}'
echo "OpenCode: $(opencode --version 2>/dev/null || echo '?')"
systemctl is-active opencode opencode-teleadmin 2>/dev/null | paste -sd' ' - \
  | awk '{print "Services opencode/bot: "$1" / "$2}'
EOF
cat > "$LIB_DIR/freemodels.sh" <<'EOF'
#!/usr/bin/env bash
echo "Free OpenCode models (switch with the model button under the chat):"
opencode models opencode 2>/dev/null | sed 's/^/  /'
if [ -n "${OPENROUTER_API_KEY:-}" ]; then
  echo ""
  echo "Free OpenRouter models:"
  opencode models openrouter 2>/dev/null | grep ':free$' | head -n 25 | sed 's/^/  /'
fi
EOF
cat > "$LIB_DIR/services.sh" <<'EOF'
#!/usr/bin/env bash
systemctl --no-pager --lines=0 status opencode opencode-teleadmin 2>&1 | head -n 20
EOF
chmod +x "$LIB_DIR"/*.sh
printf '{"description":"Server info (RAM, disk, uptime)","exec":"%s/sysinfo.sh","allowWhenBusy":true}\n' \
  "/usr/local/lib/opencode-teleadmin" > "$BOT_HOME/local-commands/sysinfo.json"
printf '{"description":"List free models","exec":"%s/freemodels.sh","allowWhenBusy":true}\n' \
  "/usr/local/lib/opencode-teleadmin" > "$BOT_HOME/local-commands/freemodels.json"
printf '{"description":"Service status","exec":"%s/services.sh","allowWhenBusy":true}\n' \
  "/usr/local/lib/opencode-teleadmin" > "$BOT_HOME/local-commands/services.json"

# Seed the model picker's favorites with every current free model,
# so switching models in Telegram is one tap (bottom model button).
if [ "$SKIP_SYSTEM" != "1" ]; then
  say "Collecting current free models for the model picker"
  FREE_MODELS="$(HOME="$WORKDIR" timeout 60 "$OPENCODE_BIN" models opencode 2>/dev/null || true)"
  if [ -n "$OPENROUTER_API_KEY" ]; then
    FREE_MODELS="${FREE_MODELS}
$(HOME="$WORKDIR" OPENROUTER_API_KEY="$OPENROUTER_API_KEY" timeout 60 "$OPENCODE_BIN" models openrouter 2>/dev/null | grep ':free$' | head -n 25 || true)"
  fi
  [ -n "$FREE_MODELS" ] || FREE_MODELS="$OPENCODE_MODEL
opencode/big-pickle
opencode/deepseek-v4.1-flash-free
opencode/nemotron-3.5-super-vl-free"
  FREE_MODELS="$FREE_MODELS" python3 - "$OC_STATE_DIR/model.json" <<'PY'
import json, os, sys
path = sys.argv[1]
state = {}
if os.path.exists(path):
    try: state = json.load(open(path))
    except Exception: state = {}
fav = {(m.get("providerID"), m.get("modelID")) for m in state.get("favorite", []) if isinstance(m, dict)}
for line in os.environ.get("FREE_MODELS", "").splitlines():
    line = line.strip()
    if "/" in line:
        p, m = line.split("/", 1)
        fav.add((p, m))
state["favorite"] = [{"providerID": p, "modelID": m} for p, m in sorted(fav)]
state.setdefault("recent", [])
with open(path, "w") as f:
    json.dump(state, f, indent=2)
print(f"model picker favorites: {len(state['favorite'])} free models")
PY
fi

# ---------------------------------------------------------------- systemd
cat > "$SYSTEMD_DIR/opencode.service" <<EOF
[Unit]
Description=OpenCode server (admin agent, loopback only)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${WORKDIR}
Environment=HOME=${WORKDIR}
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EnvironmentFile=/etc/opencode-teleadmin/env
ExecStart=${OPENCODE_BIN} serve --hostname 127.0.0.1 --port 4096
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

cat > "$SYSTEMD_DIR/opencode-teleadmin.service" <<EOF
[Unit]
Description=OpenCode Telegram bot
After=network-online.target opencode.service
Wants=network-online.target
Requires=opencode.service

[Service]
Type=simple
User=root
WorkingDirectory=${WORKDIR}
Environment=HOME=${WORKDIR}
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EnvironmentFile=/etc/opencode-teleadmin/env
ExecStart=${BOT_BIN} start
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

if [ "$SKIP_SYSTEM" = "1" ]; then
  say "SKIP_SYSTEM=1: files written under ${DESTDIR:-/}, services not started."
  exit 0
fi

say "Starting services"
systemctl daemon-reload
systemctl enable opencode opencode-teleadmin >/dev/null 2>&1 || true
systemctl restart opencode
for i in $(seq 1 30); do
  if curl -fsS -m 3 -u "opencode:${SERVER_PASSWORD}" http://127.0.0.1:4096/global/health >/dev/null 2>&1; then
    break
  fi
  [ "$i" = "30" ] && { journalctl -u opencode -n 30 --no-pager; die "OpenCode server did not become healthy"; }
  sleep 1
done
say "OpenCode server healthy on 127.0.0.1:4096 (not exposed to the internet)"
systemctl restart opencode-teleadmin
sleep 3
if ! systemctl is-active --quiet opencode-teleadmin; then
  journalctl -u opencode-teleadmin -n 30 --no-pager
  die "Telegram bot service failed to start (log above)"
fi

# Welcome message (also proves the agent can push to you). Fails if you have
# not pressed Start in the bot yet — that is fine, /start fixes it.
if TG_SEND_ENV_FILE="$ENV_FILE" "$BIN_DIR/tg-send" text \
"✅ OpenCode admin agent is online on $(hostname).
Model: ${OPENCODE_MODEL} (free). Tap the model button under the chat to switch free models, or send /freemodels.
Send me a task, a photo, or a file. I can run anything on this server and send files back.
Commands: /status /new /ls /task /sysinfo /help" >/dev/null 2>&1; then
  say "Welcome message sent to you on Telegram"
else
  warn "Could not message you yet — open your bot in Telegram and press Start, then send /start"
fi

cat <<EOF

============================================================
Done. ${BOT_USERNAME:+Your bot: https://t.me/${BOT_USERNAME}}
  Default model : ${OPENCODE_MODEL} (free, no API key)
  Switch models : model button under the Telegram chat, or /freemodels
  Send files    : just attach a photo/file in Telegram (max 20 MB)
  Agent sends   : ask "send me /etc/hosts" — it uses tg-send / attachments
  Admin access  : agent runs as root, permission=${ADMIN_MODE}
  Logs          : journalctl -u opencode-teleadmin -f
  Restart       : systemctl restart opencode opencode-teleadmin
  Update        : re-run this installer (settings are kept)

SECURITY: only your Telegram user ID (${TELEGRAM_ALLOWED_USER_ID}) can use the
bot, but whoever controls that account controls this server as root.
Keep the bot token secret; revoke it in @BotFather if it ever leaks.
Free models may use prompts for training — do not send secrets to them.
============================================================
EOF
