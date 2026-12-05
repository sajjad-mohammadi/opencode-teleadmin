# opencode-teleadmin

**OpenCode on your server, with full admin (root) access, controlled from
Telegram — Hermes-style.** Send it tasks, photos and files from your phone;
it works on the server and sends results, images and files back. Switch
between free models with one tap. No open ports, no public IP needed.

It is a one-command installer that wires together two existing open-source
projects and adds the server/admin/free-model layer they don't ship:

- [OpenCode](https://opencode.ai) (`opencode-ai`) — the agent. Runs as root
  via `opencode serve` on `127.0.0.1:4096` only, password-protected.
- [grinev/opencode-telegram-bot](https://github.com/grinev/opencode-telegram-bot)
  (MIT) — the Telegram client: sessions, live progress, model picker,
  file/photo attachments both ways, scheduled tasks, permission buttons,
  strict user-ID whitelist.
- This repo adds: systemd services, root/admin permissions, free-model
  defaults + favorites seeding, a `tg-send` tool so the agent can push
  files/photos/messages to you at any time, `/sysinfo`, `/freemodels`,
  `/services` commands, agent memory instructions, and this installer.

> Want the original Hermes instead? [NousResearch/hermes-agent](https://github.com/nousresearch/hermes-agent)
> also installs with one command and has a Telegram gateway. This project is
> for people who specifically want **OpenCode** as the agent.

## Install (one command)

Requirements: a Debian/Ubuntu server (VPS is fine; 2 GB RAM recommended,
1 GB works — the installer automatically adds a 2 GB swapfile on low-RAM
servers, because without swap OpenCode gets OOM-killed mid-reply),
root/sudo, outbound internet. No domain, no public IP, no open ports —
the bot uses Telegram long-polling.

First, in Telegram (1 minute):

1. Message **@BotFather** → `/newbot` → copy the bot token.
2. Message **@userinfobot** → copy your numeric user ID.
3. Open your new bot and press **Start**.

Then on the server:

```bash
sudo bash install.sh
```

It asks for the token, your user ID, and an optional OpenRouter key, then
installs Node 22 (if needed), OpenCode, the bot, writes config, creates
systemd services, starts everything, health-checks it, and sends you a
welcome message on Telegram.

Non-interactive / scripted:

```bash
sudo TELEGRAM_BOT_TOKEN=123456789:ABC... TELEGRAM_ALLOWED_USER_ID=123456789 bash install.sh
```

Or the true one-liner, straight from GitHub:

```bash
curl -fsSL https://raw.githubusercontent.com/sajjad-mohammadi/opencode-teleadmin/main/install.sh | sudo bash
```

Optional environment variables:

| Variable | Meaning |
| --- | --- |
| `OPENCODE_MODEL=opencode/big-pickle` | default model (`provider/model`) |
| `OPENROUTER_API_KEY=...` | unlock OpenRouter `:free` models too (free account, no card) |
| `GROQ_API_KEY=...` / `GOOGLE_GENERATIVE_AI_API_KEY=...` | more free-tier providers |
| `ADMIN_MODE=ask` | agent asks you (Telegram buttons) before tool calls, instead of running everything |
| `TELEGRAM_PROXY_URL=socks5://host:port` | if `api.telegram.org` is blocked on your server |
| `WORKDIR=/root` | agent home/project directory |

Re-running the installer updates OpenCode + bot and keeps your settings.

## Use it

- **Just talk**: `check disk usage and clean old docker images`,
  `install nginx and make a status page`, `why is this service failing?`
- **Send photos/files**: attach them in Telegram (albums work). Images go
  to the model; other files are saved to `~/telegram-inbox/` and the agent
  gets the path. Bot API limit: 20 MB receiving.
- **Get files back**: ask `send me the report as PDF` or
  `screenshot the site and send it`. The agent uses `tg-send`
  (`tg-send file|photo|text ...`, also usable from cron/scripts) or a
  Markdown link in its reply, which the bot delivers as an attachment.
  Sending limit: 50 MB.
- **Switch free models**: tap the **model button** under the chat. The
  installer seeds the favorites with every current free OpenCode model
  (default: `opencode/mimo-v2.6-flash-free`, which reads images).
  `/freemodels` lists them; the picker's **Providers** button browses all.
- **Browse/download server files**: `/ls`, `/open`, `/projects`.
- **Scheduled tasks** (Hermes-style cron): `/task` — e.g. daily server
  report sent to you on Telegram.
- **Memory**: say `remember my domain is example.com` — the agent keeps
  `~/AGENT_MEMORY.md` and reads it in new sessions.
- Other commands: `/status` `/new` `/sessions` `/abort` `/settings`
  `/commands` `/skills` `/sysinfo` `/services` `/help`.

## Free models — the honest version

OpenCode ships a set of **free models that need no API key at all**
(provider `opencode`, e.g. `big-pickle`, `mimo-v2.6-flash-free`,
`deepseek-v4.1-flash-free`, `nemotron-3.5-super-vl-free`). The list rotates
over time; the installer reads the live list at install time. Adding a free
[OpenRouter](https://openrouter.ai/settings/keys) key (no card) adds its
`:free` models as well. Limits apply, quality varies, and free tiers may
use your prompts for training — **don't send secrets to free models**.

## Security — read this

- The agent runs as **root** with `permission: "allow"` by default. That is
  what "admin access" means here: your Telegram account is effectively a
  root shell. Only your numeric user ID is whitelisted; everyone else is
  silently ignored. Use `ADMIN_MODE=ask` if you want approval buttons.
- The bot token lives in `/etc/opencode-teleadmin/env` (mode 600). Anyone
  with the token + your account access owns the server. If it leaks,
  revoke it in @BotFather (`/revoke`) and re-run the installer.
- OpenCode's API binds to `127.0.0.1` with a random password. Nothing
  listens on a public port.
- A prompt-injected web page/file could try to make the agent act against
  you. Be careful what you ask it to fetch/execute from untrusted sources.

## Manage

```bash
journalctl -u opencode-teleadmin -f        # bot logs
journalctl -u opencode -f                 # agent logs
systemctl restart opencode opencode-teleadmin
curl -u opencode:PASSWORD http://127.0.0.1:4096/global/health
sudo bash uninstall.sh                    # remove services, keep data
sudo bash uninstall.sh --purge            # also delete token/env + packages
```

Troubleshooting:

- **Bot seems frozen / replies stop halfway** — on 1 GB servers this is
  usually the OOM killer: check `journalctl -u opencode | grep -i oom`.
  Re-running the installer adds a 2 GB swapfile if the server has none.
- **Bot doesn't reply** — check `TELEGRAM_ALLOWED_USER_ID` is *your* ID and
  you pressed Start; check `journalctl -u opencode-teleadmin -n 50`.
- **Model hangs / very slow** — free models get rate-limited; switch model
  with the model button, or add an OpenRouter key and pick a `:free` model.
- **Telegram unreachable** — re-run installer with `TELEGRAM_PROXY_URL=...`.

## License

MIT. OpenCode and the Telegram bot are separate MIT projects by their
respective authors; this installer just configures them.
