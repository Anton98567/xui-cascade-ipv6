#!/usr/bin/env bash
# Патч auto_deploy.sh: принудительный выбор доменов через env.
#   AUTO_PRIMARY_DOMAIN=<домен> — использовать его вместо случайного из кандидатов
#   AUTO_AGH_DOMAIN=<домен>     — то же для AdGuard DoH-домена
# Запуск: ./patch-auto-deploy-domains.sh <входной auto_deploy.sh> <выходной файл>
set -euo pipefail

IN="${1:?usage: patch-auto-deploy-domains.sh <auto_deploy.sh> <out.sh>}"
OUT="${2:?usage: patch-auto-deploy-domains.sh <auto_deploy.sh> <out.sh>}"
[[ -f "$IN" ]] || { echo "нет файла $IN" >&2; exit 1; }

python3 - "$IN" "$OUT" <<'PY'
import sys

src, dst = sys.argv[1], sys.argv[2]
text = open(src, encoding="utf-8").read()

old_p = 'PRIMARY_DOMAIN="${SHUFFLED[0]}"'
old_a = 'AGH_DOMAIN="${SHUFFLED[1]}"'
assert old_p in text, "строка выбора PRIMARY_DOMAIN не найдена"
assert old_a in text, "строка выбора AGH_DOMAIN не найдена"
text = text.replace(old_p, 'PRIMARY_DOMAIN="${AUTO_PRIMARY_DOMAIN:-${SHUFFLED[0]}}"', 1)
text = text.replace(old_a, 'AGH_DOMAIN="${AUTO_AGH_DOMAIN:-${SHUFFLED[1]}}"', 1)

open(dst, "w", encoding="utf-8").write(text)
print(f"OK: домены-оверрайды добавлены -> {dst}")
PY

bash -n "$OUT" && echo "bash -n: OK"
