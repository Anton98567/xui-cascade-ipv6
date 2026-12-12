#!/usr/bin/env bash
# xui-cascade-v6-patch.sh — каскад IN->OUT по IPv6 для 3x-ui (VLESS xHTTP).
# На IN-ноде добавляет в xrayTemplateConfig:
#   1) outbound "cascade-vps2" (vless + xhttp + tls) -> [<IPv6 OUT>]:443
#   2) правило маршрутизации САМЫМ ВЕРХОМ: весь трафик -> cascade-vps2
# Правила WARP/РФ (aegis) и AI-патчи на этой ноде остаются ниже и не исполняются.
set -euo pipefail

TAG="cascade-vps2"
RULE_TAG="xui-cascade-v6"

DB="${XUI_DB:-/etc/x-ui/x-ui.db}"
SERVICE="${XUI_SERVICE:-x-ui}"
XRAY_BIN="${XRAY_BIN:-/usr/local/x-ui/bin/xray-linux-amd64}"
XRAY_CFG="${XRAY_CFG:-/usr/local/x-ui/bin/config.json}"
BACKUP_DIR="${XUI_AI_BACKUP_DIR:-/root/bak-3xui}"

CASCADE_UUID="${CASCADE_UUID:-}"
CASCADE_DIAL="${CASCADE_DIAL:-}"
CASCADE_ADDR="${CASCADE_ADDR:-}"
CASCADE_SNI="${CASCADE_SNI:-}"
CASCADE_PORT="${CASCADE_PORT:-443}"
CASCADE_PATH="${CASCADE_PATH:-/Stream-One-Path/}"
CASCADE_ENC="${CASCADE_ENC:-none}"
CASCADE_FLOW="${CASCADE_FLOW:-xtls-rprx-vision}"
CASCADE_FP="${CASCADE_FP:-firefox}"
EXPECT_V4="${CASCADE_EXPECT_V4:-}"
EXPECT_V6="${CASCADE_EXPECT_V6:-}"
E2E_TIMEOUT="${XUI_AI_E2E_TIMEOUT:-20}"

log()    { echo "[xui-cascade-v6] $*"; }
logerr() { echo "[xui-cascade-v6] $*" >&2; }
die()    { echo "[xui-cascade-v6] ERROR: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: xui-cascade-v6-patch.sh <apply|remove|status|test>

  apply   add cascade outbound (VLESS xHTTP over IPv6) + top routing rule
  remove  remove only the objects created by this script
  status  show whether the cascade is active (read-only)
  test    end-to-end test through the real generated config (read-only)

Environment (apply):
  CASCADE_UUID=<uuid>      uuid of the cascade client on the OUT node (required)
  CASCADE_DIAL=<domain>    PRIMARY_DOMAIN of the OUT node used as dial address (recommended;
                           forces AAAA via sockopt UseIPv6 — link stays IPv6)
  CASCADE_ADDR=<ipv6>      global IPv6 of the OUT node (DEPRECATED: IPv6 literal in the
                           outbound address breaks DOWNLINK data in newer Xray builds!)
  CASCADE_SNI=<domain>     PRIMARY_DOMAIN of the OUT node (required, TLS SNI)
  CASCADE_PORT=<port>      (default 443)
  CASCADE_PATH=<path>      (default /Stream-One-Path/)
  CASCADE_ENC=<string>     client-side ML-KEM encryption string (default "none")
  CASCADE_FLOW=<flow>      (default xtls-rprx-vision)
  CASCADE_EXPECT_V4=<ip>   expected exit IPv4 in test (optional)
  CASCADE_EXPECT_V6=<ip>   expected exit IPv6 in test (optional)

NOTE: apply/remove restart x-ui (brief interruption).
EOF
}

check_root() { [[ "$(id -u)" == "0" ]] || die "run as root"; }

backup() {
  mkdir -p "$BACKUP_DIR"
  local ts; ts="$(date +%Y%m%d-%H%M%S)"
  cp -a "$DB" "$BACKUP_DIR/x-ui.db.bak-$ts"
  python3 - "$DB" "$BACKUP_DIR/template-cascade-before-$ts.json" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1], timeout=30)
row = con.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'").fetchone()
if not row:
    raise SystemExit("xrayTemplateConfig not found in DB")
open(sys.argv[2], "w", encoding="utf-8").write(row[0])
PY
  log "backup: $BACKUP_DIR/x-ui.db.bak-$ts + template-cascade-before-$ts.json"
}

patch_template() {
  python3 - <<'PY'
import json, os, sqlite3

mode   = os.environ["CASCADE_MODE"]
db     = os.environ["CASCADE_DB"]
tag    = os.environ["CASCADE_TAG"]
rule   = os.environ["CASCADE_RULETAG"]

con = sqlite3.connect(db, timeout=30)
con.execute("PRAGMA busy_timeout=30000")
row = con.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'").fetchone()
if not row:
    raise SystemExit("xrayTemplateConfig not found in DB")
cfg = json.loads(row[0])

outbounds = cfg.setdefault("outbounds", [])
rules     = cfg.setdefault("routing", {}).setdefault("rules", [])

if mode == "add":
    dial = os.environ.get("CASCADE_DIAL", "") or os.environ.get("CASCADE_ADDR", "")
    sockopt = {"domainStrategy": "UseIPv6"} if os.environ.get("CASCADE_DIAL") else {}
    outbounds[:] = [o for o in outbounds if o.get("tag") != tag]
    outbounds.append({
        "tag": tag,
        "protocol": "vless",
        "settings": {
            "vnext": [{
                "address": dial,
                "port": int(os.environ["CASCADE_PORT"]),
                "users": [{
                    "id": os.environ["CASCADE_UUID"],
                    "encryption": os.environ["CASCADE_ENC"],
                    "flow": os.environ["CASCADE_FLOW"],
                }],
            }]
        },
        "streamSettings": {
            "network": "xhttp",
            "security": "tls",
            **({"sockopt": sockopt} if sockopt else {}),
            "tlsSettings": {
                "serverName": os.environ["CASCADE_SNI"],
                "fingerprint": os.environ["CASCADE_FP"],
                "alpn": ["h2"],
                "allowInsecure": False,
            },
            "xhttpSettings": {
                "path": os.environ["CASCADE_PATH"],
                "host": os.environ["CASCADE_SNI"],
                "mode": "stream-one",
                "noSSEHeader": True,
                "xPaddingBytes": "120-1120",
                "xPaddingObfsMode": True,
                "xPaddingPlacement": "header",
                "xPaddingHeader": "X-Amz-Meta-Trace",
                "xPaddingMethod": "tokenish",
                "xPaddingKey": "X-Amz-Meta-Trace",
                "xmux": {
                    "maxConcurrency": "0",
                    "maxConnections": "1-3",
                    "cMaxReuseTimes": "150-300",
                    "hMaxRequestTimes": "300-500",
                    "hMaxReusableSecs": "900-1800",
                    "hKeepAlivePeriod": 3000,
                },
                "enableXmux": True,
            },
        },
    })
    rules[:] = [r for r in rules if r.get("ruleTag") != rule]
    # правило каскада — после служебных (api/dns), но выше всех трафиковых
    pos = 0
    for i, r in enumerate(rules):
        if r.get("outboundTag") == "api" or r.get("ruleTag") == "xui-dns-allow":
            pos = i + 1
    rules.insert(pos, {
        "type": "field",
        "ruleTag": rule,
        "network": "tcp,udp",
        "outboundTag": tag,
    })
elif mode == "remove":
    outbounds[:] = [o for o in outbounds if o.get("tag") != tag]
    rules[:] = [r for r in rules if r.get("ruleTag") != rule]
else:
    raise SystemExit("bad mode")

con.execute("UPDATE settings SET value=? WHERE key='xrayTemplateConfig'",
            (json.dumps(cfg, ensure_ascii=False),))
con.commit()
con.close()
PY
}

restart_panel() {
  systemctl restart "$SERVICE"
  local i
  for i in $(seq 1 20); do
    systemctl is-active --quiet "$SERVICE" && break
    sleep 1
  done
  systemctl is-active --quiet "$SERVICE" || die "$SERVICE failed to start"
  sleep 2
}

check_generated() {
  python3 - "$XRAY_CFG" "$TAG" "$RULE_TAG" <<'PY'
import json, sys
c = json.load(open(sys.argv[1], encoding="utf-8"))
tag, rule = sys.argv[2], sys.argv[3]
assert any(o.get("tag") == tag for o in c.get("outbounds", [])), "outbound missing"
assert any(r.get("ruleTag") == rule for r in c.get("routing", {}).get("rules", [])), "rule missing"
order = [x.get("ruleTag") or x.get("outboundTag") for x in c.get("routing", {}).get("rules", [])]
idx = [i for i, x in enumerate(c.get("routing", {}).get("rules", [])) if x.get("ruleTag") == rule][0]
warp_idx = [i for i, x in enumerate(c.get("routing", {}).get("rules", [])) if x.get("outboundTag") == "warp"]
assert all(i > idx for i in warp_idx), "cascade rule must precede warp/aegis rules"
print("cascade rule precedes warp rules — OK; order:", order)
PY
}

validate_generated() {
  local tmp="/tmp/xui-cascade-validate.$$.json" logf="/tmp/xui-cascade-validate.$$.log"
  python3 - "$XRAY_CFG" "$tmp" <<'PY'
import json, sys
c = json.load(open(sys.argv[1], encoding="utf-8"))
c["inbounds"] = []
c.pop("api", None)
c.pop("metrics", None)
json.dump(c, open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False)
PY
  timeout 8 "$XRAY_BIN" -c "$tmp" test >"$logf" 2>&1 || true
  if grep -qE 'Failed|\[Error\]' "$logf"; then
    cat "$logf" >&2
    rm -f "$tmp" "$logf"
    log "ERROR: generated Xray config is invalid"
    return 1
  fi
  grep -q 'started' "$logf" || { cat "$logf" >&2; rm -f "$tmp" "$logf"; log "ERROR: Xray did not start on test config"; return 1; }
  rm -f "$tmp" "$logf"
  log "generated config validated by Xray"
}

rollback() {
  log "rolling back from the latest DB backup"
  local last; last="$(ls -1t "$BACKUP_DIR"/x-ui.db.bak-* 2>/dev/null | head -1)"
  [[ -n "$last" ]] || die "no backup found for rollback"
  systemctl stop "$SERVICE" || true
  cp -a "$last" "$DB"
  restart_panel || true
}

cmd_status() {
  python3 - "$DB" "$TAG" "$RULE_TAG" <<'PY'
import json, sqlite3, sys
db, tag, rule = sys.argv[1:4]
con = sqlite3.connect(db, timeout=30)
row = con.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'").fetchone()
if not row:
    raise SystemExit("xrayTemplateConfig not found")
c = json.loads(row[0])
o = [x for x in c.get("outbounds", []) if x.get("tag") == tag]
r = [x for x in c.get("routing", {}).get("rules", []) if x.get("ruleTag") == rule]
if o:
    v = o[0]["settings"]["vnext"][0]
    print("outbound :", v["address"], "port", v["port"], "flow", v["users"][0].get("flow", ""))
    print("tls/sni  :", o[0]["streamSettings"]["tlsSettings"]["serverName"])
    print("xhttp    :", o[0]["streamSettings"]["xhttpSettings"]["path"])
else:
    print("outbound : MISSING")
print("rule     :", (r[0]["outboundTag"] + " (network " + r[0].get("network", "") + ")") if r else "MISSING")
first = c.get("routing", {}).get("rules", [{}])[0]
print("first    :", first.get("ruleTag", first.get("outboundTag", "?")))
print("state    :", "ACTIVE" if (o and r) else "NOT APPLIED")
PY
}

E2E_PID=""
E2E_TMP=""
e2e_cleanup() {
  [[ -n "$E2E_PID" ]] && kill "$E2E_PID" 2>/dev/null || true
  [[ -n "$E2E_TMP" ]] && rm -f "$E2E_TMP" "${E2E_TMP%.json}.log"
  E2E_PID=""; E2E_TMP=""
}
trap e2e_cleanup EXIT

e2e_test() {
  if [[ ! -x "$XRAY_BIN" || ! -f "$XRAY_CFG" ]]; then
    log "E2E SKIP: Xray binary or generated config unavailable"
    return 0
  fi
  if ! python3 - "$XRAY_CFG" "$RULE_TAG" <<'PY'
import json, sys
c = json.load(open(sys.argv[1], encoding="utf-8"))
raise SystemExit(0 if any(r.get("ruleTag") == sys.argv[2]
                          for r in c.get("routing", {}).get("rules", [])) else 1)
PY
  then
    log "E2E SKIP: cascade rule is not active in the generated config"
    return 0
  fi

  local port tmp logf px code v4 v6 rc=0 i
  port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"
  tmp="/tmp/xui-cascade-e2e.$$.json"
  logf="${tmp%.json}.log"
  E2E_TMP="$tmp"
  python3 - "$XRAY_CFG" "$tmp" "$port" <<'PY'
import json, sys
c = json.load(open(sys.argv[1], encoding="utf-8"))
c["inbounds"] = [{
    "tag": "xui-cascade-e2e", "port": int(sys.argv[3]), "listen": "127.0.0.1",
    "protocol": "socks", "settings": {"auth": "noauth", "udp": False},
    "sniffing": {"enabled": True, "destOverride": ["http", "tls"]},
}]
c.pop("api", None)
c.pop("metrics", None)
json.dump(c, open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False)
PY
  "$XRAY_BIN" -c "$tmp" >"$logf" 2>&1 &
  E2E_PID=$!
  for i in 1 2 3 4 5; do
    kill -0 "$E2E_PID" 2>/dev/null || break
    if python3 -c 'import socket,sys;s=socket.socket();s.settimeout(0.3);s.connect(("127.0.0.1",int(sys.argv[1])));s.close()' "$port" 2>/dev/null; then
      break
    fi
    sleep 1
  done
  if ! kill -0 "$E2E_PID" 2>/dev/null; then
    cat "$logf" >&2
    log "E2E ERROR: temporary Xray instance failed to start"
    e2e_cleanup
    return 1
  fi

  px="socks5h://127.0.0.1:$port"
  echo "=== E2E через каскад (выход должен быть с OUT-ноды) ==="
  v4="$(curl -s --max-time "$E2E_TIMEOUT" -x "$px" https://api.ipify.org 2>/dev/null || true)"
  if [[ -n "$v4" && "$v4" != *:* ]]; then
    if [[ -n "$EXPECT_V4" && "$v4" != "$EXPECT_V4" ]]; then
      log "E2E WARN: exit IPv4 = $v4 (ожидался $EXPECT_V4)"
    else
      log "E2E OK: exit IPv4 = $v4"
    fi
  else
    log "E2E FAIL: exit IPv4 = ${v4:-пусто}"
    rc=1
  fi
  v6="$(curl -s --max-time "$E2E_TIMEOUT" -x "$px" https://api6.ipify.org 2>/dev/null || true)"
  if [[ "$v6" == *:* ]]; then
    if [[ -n "$EXPECT_V6" && "$v6" != "$EXPECT_V6" ]]; then
      log "E2E WARN: exit IPv6 = $v6 (ожидался $EXPECT_V6)"
    else
      log "E2E OK: exit IPv6 = $v6"
    fi
  else
    log "E2E WARN: exit IPv6 = ${v6:-пусто}"
  fi
  code="$(curl -s -L --max-time "$E2E_TIMEOUT" -x "$px" -o /dev/null -w '%{http_code}' https://ya.ru/ 2>/dev/null || true)"
  [[ "$code" =~ ^[23] ]] && log "E2E OK: ya.ru через каскад -> HTTP $code" || { log "E2E WARN: ya.ru -> HTTP ${code:-000}"; rc=1; }
  code="$(curl -s -L --max-time "$E2E_TIMEOUT" -x "$px" -o /dev/null -w '%{http_code}' https://gemini.google.com/generate_204 2>/dev/null || true)"
  [[ "$code" == "204" ]] && log "E2E OK: gemini.google.com -> 204" || log "E2E WARN: gemini.google.com -> HTTP ${code:-000}"

  e2e_cleanup
  return "$rc"
}

cmd_test() {
  cmd_status || true
  validate_generated || true
  e2e_test || true
}

cmd_apply() {
  check_root
  [[ -f "$DB" ]] || die "DB not found: $DB (override XUI_DB)"
  [[ -x "$XRAY_BIN" ]] || die "Xray not found: $XRAY_BIN"
  [[ -n "$CASCADE_UUID" && -n "$CASCADE_SNI" ]] \
    || die "нужны CASCADE_UUID, CASCADE_SNI (см. usage)"
  [[ -n "$CASCADE_DIAL" || -n "$CASCADE_ADDR" ]] \
    || die "нужен CASCADE_DIAL (домен OUT, рекомендуется) или CASCADE_ADDR (см. usage)"
  if [[ -z "$CASCADE_DIAL" && -n "$CASCADE_ADDR" ]]; then
    log "WARN: используется IPv6-литерал — в новых сборках Xray это ломает приём данных;"
    log "WARN: рекомендуется CASCADE_DIAL=<домен OUT> (линк останется по IPv6, UseIPv6)"
  fi
  export CASCADE_UUID CASCADE_DIAL CASCADE_ADDR CASCADE_SNI CASCADE_PORT CASCADE_PATH CASCADE_ENC CASCADE_FLOW CASCADE_FP
  backup
  systemctl stop "$SERVICE"
  export CASCADE_MODE=add CASCADE_DB="$DB" CASCADE_TAG="$TAG" CASCADE_RULETAG="$RULE_TAG"
  if ! patch_template; then
    systemctl start "$SERVICE" || true
    die "failed to patch template"
  fi
  restart_panel
  if ! check_generated; then
    log "ERROR: generated config did not pick up the patch"
    rollback
    die "rolled back"
  fi
  if ! validate_generated; then
    rollback
    die "rolled back: invalid generated config"
  fi
  log "done: весь трафик -> $TAG -> ${CASCADE_DIAL:-[$CASCADE_ADDR]}:$CASCADE_PORT (SNI $CASCADE_SNI)"
  if [[ "${XUI_AI_SKIP_TEST:-0}" != "1" ]]; then cmd_test || true; fi
}

cmd_remove() {
  check_root
  [[ -f "$DB" ]] || die "DB not found: $DB"
  backup
  systemctl stop "$SERVICE"
  export CASCADE_MODE=remove CASCADE_DB="$DB" CASCADE_TAG="$TAG" CASCADE_RULETAG="$RULE_TAG"
  patch_template || { systemctl start "$SERVICE" || true; die "failed to remove patch"; }
  restart_panel
  log "removed $TAG / $RULE_TAG"
}

case "${1:-}" in
  apply)  cmd_apply ;;
  remove) cmd_remove ;;
  status) cmd_status ;;
  test)   cmd_test ;;
  *)      usage; exit 1 ;;
esac
