#!/usr/bin/env bash
# Диагностика IPv6 через xray: socks из сгенерированного конфига + подробные curl.
set -u
XRAY_BIN=/usr/local/x-ui/bin/xray-linux-amd64
XRAY_CFG=/usr/local/x-ui/bin/config.json
PORT=${PORT:-18082}
TMP=/tmp/diag-socks.json

python3 - "$XRAY_CFG" "$TMP" "$PORT" <<'PY'
import json, sys
c = json.load(open(sys.argv[1], encoding="utf-8"))
c["inbounds"] = [{
    "tag": "diag", "port": int(sys.argv[3]), "listen": "127.0.0.1",
    "protocol": "socks", "settings": {"auth": "noauth", "udp": False},
    "sniffing": {"enabled": True, "destOverride": ["http", "tls"]},
}]
c.pop("api", None)
c.pop("metrics", None)
json.dump(c, open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False)
PY

"$XRAY_BIN" -c "$TMP" >/tmp/diag-socks.log 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true; rm -f "$TMP"' EXIT
sleep 3
PX="socks5h://127.0.0.1:$PORT"

echo "=== api.ipify.org (контроль) ==="
curl -s --max-time 15 -x $PX https://api.ipify.org; echo
echo "=== api6.ipify.org (ошибка подробно) ==="
curl -sv --max-time 15 -x $PX https://api6.ipify.org 2>&1 | grep -E "SOCKS|Connected|CONNECT|HTTP/|error|refused|timed|reset|Could not|Failed" | head -8
echo "=== ipv6.google.com ==="
curl -s -o /dev/null -w "code=%{http_code}\n" --max-time 15 -x $PX https://ipv6.google.com/
echo "=== 2ip.io (RU -> WARP?) ==="
curl -sL --max-time 20 -x $PX https://2ip.io | grep -oE "([0-9]{1,3}\.){3}[0-9]{1,3}" | head -3
echo "=== yandex.ru + mail.ru (для access-log) ==="
curl -s -o /dev/null -w "ya: %{http_code}\n" --max-time 15 -x $PX https://yandex.ru/
curl -s -o /dev/null -w "mail: %{http_code}\n" --max-time 15 -x $PX https://mail.ru/
