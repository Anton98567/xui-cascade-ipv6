#!/usr/bin/env bash
# Патч auto_deploy.sh под вариант «только VLESS» (без Hysteria2):
#   1) ENABLE_HY2=1 -> 0 (инбаунд Hy2 не создаётся);
#   2) привязка клиентов к hysteria-инбаунду делается условной
#      (иначе INSERT с NULL inbound_id ломает создание клиентов).
# Запуск: ./patch-auto-deploy-vless.sh <входной auto_deploy.sh> <выходной файл>
set -euo pipefail

IN="${1:?usage: patch-auto-deploy-vless.sh <auto_deploy.sh> <out.sh>}"
OUT="${2:?usage: patch-auto-deploy-vless.sh <auto_deploy.sh> <out.sh>}"
[[ -f "$IN" ]] || { echo "нет файла $IN" >&2; exit 1; }

python3 - "$IN" "$OUT" <<'PY'
import sys

src, dst = sys.argv[1], sys.argv[2]
text = open(src, encoding="utf-8").read()

# 1) отключить Hy2
assert "ENABLE_HY2=1" in text, "ENABLE_HY2=1 не найден — формат auto_deploy.sh изменился"
text = text.replace("ENABLE_HY2=1", "ENABLE_HY2=0", 1)

# 2) условная привязка к hy2-инбаунду
old = (
    '    cur.execute("INSERT INTO client_inbounds (client_id, inbound_id, '
    'flow_override, created_at) VALUES (?, ?, ?, ?)",\n'
    '                (client_id, hy2_id, "", now_ms))'
)
new = (
    '    if hy2_id:\n'
    '        cur.execute("INSERT INTO client_inbounds (client_id, inbound_id, '
    'flow_override, created_at) VALUES (?, ?, ?, ?)",\n'
    '                    (client_id, hy2_id, "", now_ms))'
)
assert old in text, "блок привязки hy2-инбаунда не найден — формат auto_deploy.sh изменился"
text = text.replace(old, new, 1)

open(dst, "w", encoding="utf-8").write(text)
print(f"OK: патч применён -> {dst}")
PY

bash -n "$OUT" && echo "bash -n: OK"
