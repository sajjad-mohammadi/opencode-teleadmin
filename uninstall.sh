#!/usr/bin/env bash
# Remove opencode-teleadmin services.
#   sudo bash uninstall.sh           stop services, keep config/data/models
#   sudo bash uninstall.sh --purge   also delete config, env (token), npm packages
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Run as root: sudo bash uninstall.sh"; exit 1; }

systemctl disable --now opencode-teleadmin opencode 2>/dev/null || true
rm -f /etc/systemd/system/opencode.service /etc/systemd/system/opencode-teleadmin.service
systemctl daemon-reload
rm -f /usr/local/bin/tg-send
rm -rf /usr/local/lib/opencode-teleadmin
rm -f /root/.config/opencode-telegram-bot/local-commands/sysinfo.json \
      /root/.config/opencode-telegram-bot/local-commands/freemodels.json \
      /root/.config/opencode-telegram-bot/local-commands/services.json
echo "Services removed. Config kept in /etc/opencode-teleadmin and ~/.config/opencode."

if [ "${1:-}" = "--purge" ]; then
  rm -rf /etc/opencode-teleadmin
  npm uninstall -g opencode-ai @grinev/opencode-telegram-bot 2>/dev/null || true
  echo "Purged env/token and npm packages. OpenCode data in ~/.local/share/opencode kept."
  echo "Revoke the bot token in @BotFather if you will not use the bot again."
fi
