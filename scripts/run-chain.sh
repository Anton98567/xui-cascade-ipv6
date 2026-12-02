#!/usr/bin/env bash
# Цепочка установки 3x-ui-стека (эквивалент 3x-ui-ticket_ssh.sh БЕЗ отправки в тикет).
# RUN_AI=1 — добавить AI-патчи gemini/openai/claude через IPv6 (для OUT-ноды).
# AUTO_DEPLOY — путь к патченному auto_deploy.sh (default /root/auto_deploy_patched.sh)
set -Eeuo pipefail
export LC_ALL=C

log() { echo -e "\n=== [$(date +%H:%M:%S)] $* ==="; }

log "СИСТЕМНЫЙ ТЮНИНГ (из цепочки)"
mkdir -p /etc/systemd/journald.conf.d
touch /etc/systemd/journald.conf.d/limit.conf
for u in multipathd udisks2 ModemManager unattended-upgrades.service getty@tty1.service snapd.service apparmor.service apport.service multipathd.socket snapd.socket; do
  systemctl disable --now "$u" >/dev/null 2>&1 || true
done
grep -q '/swapfile2' /etc/fstab || echo '/swapfile2 none swap sw 0 0' >> /etc/fstab
grep -q '^SystemMaxUse=30M$' /etc/systemd/journald.conf.d/limit.conf || echo 'SystemMaxUse=30M' >> /etc/systemd/journald.conf.d/limit.conf
journalctl --vacuum-size=30M >/dev/null 2>&1 || true
systemctl restart systemd-journald
# /swapfile2: цепочка добавляет только fstab-строку — сам файл создаём
# (иначе после ребута будет битая запись fstab)
if [[ ! -f /swapfile2 ]]; then
  fallocate -l 1G /swapfile2 || dd if=/dev/zero of=/swapfile2 bs=1M count=1024
  chmod 600 /swapfile2 && mkswap /swapfile2 >/dev/null && swapon /swapfile2
fi
echo '=== ПРОВЕРКА ==='; free -h; swapon --show; journalctl --disk-usage
echo '=== СЕРВИСЫ ==='; systemctl is-active multipathd snapd udisks2 ModemManager 2>&1 || true

run_installer() {
  local name=$1 url=$2
  local installer="/tmp/chain-$name.sh"
  log "Установка или настройка: $name"
  curl --fail --silent --show-error --location \
    --proto '=https' --proto-redir '=https' \
    --connect-timeout 15 --max-time 300 \
    --output "$installer" "$url"
  bash "$installer"
}

run_installer ru-gov-blocklist \
  'https://raw.githubusercontent.com/Anton98567/ru-gov-blocklist/main/install.sh'

log "Настройка зеркал APT"
for source_file in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources; do
  [[ -f $source_file ]] || continue
  sed -i 's/de\.archive\.ubuntu\.com/nl.archive.ubuntu.com/g' "$source_file"
done
if [[ -f /etc/apt/sources.list.d/ubuntu.sources ]]; then
  sed -i 's|http://security\.ubuntu\.com/ubuntu/|http://nl.archive.ubuntu.com/ubuntu/|g' \
    /etc/apt/sources.list.d/ubuntu.sources
fi

if systemctl cat fwupd.service >/dev/null 2>&1; then
  log "Отключение fwupd"
  systemctl stop fwupd.service
  systemctl mask fwupd.service
fi

AUTO_DEPLOY="${AUTO_DEPLOY:-/root/auto_deploy_patched.sh}"
log "Установка или настройка: auto-deploy ($AUTO_DEPLOY)"
bash "$AUTO_DEPLOY"

run_installer 3x-ui-no-ads \
  'https://raw.githubusercontent.com/Anton98567/3x-ui-no-ads/main/3x-ui-no-ads.sh'
run_installer warp-monitor \
  'https://raw.githubusercontent.com/Anton98567/warp-monitor/main/install.sh'
run_installer xui-export \
  'https://raw.githubusercontent.com/Anton98567/xui-export-configs/main/xui-export.sh'

if [[ "${RUN_AI:-0}" == "1" ]]; then
  log "AI-патчи: gemini/openai/claude через IPv6"
  for p in gemini openai claude; do
    curl -fsSL "https://raw.githubusercontent.com/Anton98567/xui-ai-ipv6/main/xui-${p}-v6-patch.sh" \
      -o "/usr/local/sbin/xui-${p}-v6-patch.sh"
    chmod 700 "/usr/local/sbin/xui-${p}-v6-patch.sh"
    "/usr/local/sbin/xui-${p}-v6-patch.sh" apply
  done
fi

log "ЦЕПОЧКА ЗАВЕРШЕНА"
echo '=== vpn_credentials.txt ==='
cat /root/vpn_credentials.txt 2>/dev/null || echo "(нет файла)"
