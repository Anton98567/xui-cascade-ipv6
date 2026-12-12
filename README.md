# Каскад 3x-ui: IN → IPv6 → OUT

Полный гайд по развёртыванию каскада из двух VPS на базе стека
**3x-ui + Xray (VLESS xHTTP)**:

* **IN (фронт)** — на нём живут клиентские конфиги; клиенты подключаются по
  обычному HTTPS (VLESS xHTTP за nginx L4 Stream Router);
* **OUT (выход)** — весь клиентский трафик уходит на него по **IPv6-туннелю**
  и выходит в интернет уже с IP OUT-ноды.

```
Клиент ════ VLESS xHTTP (TCP/443) ════► IN ════ IPv6 ════► OUT ════► интернет
                                        (конфиги)   (туннель)  ├─ РФ-сервисы  → WARP
                                                               ├─ AI (GPT/…)  → IPv6 OUT
                                                               └─ остальное   → direct (IP OUT)
```

Зачем: разделение «вход ≠ выход» (фронт можно менять/переносить, выход — нет),
скрытие реального IP выхода, маршрутизация РФ-сервисов через Cloudflare WARP
(привычные IP для Яндекс/VK/маркетплейсов) и работа AI-сервисов через IPv6.

---

## Содержание

1. [Архитектура и логика маршрутизации](#1-архитектура-и-логика-маршрутизации)
2. [Требования](#2-требования)
3. [Шаг 0 — подготовка IPv6 на обеих нодах](#3-шаг-0--подготовка-ipv6-на-обеих-нодах)
4. [Шаг 1 — установка стека (цепочка)](#4-шаг-1--установка-стека-цепочка)
5. [Шаг 2 — AI-патчи на OUT](#5-шаг-2--ai-патчи-на-out)
6. [Шаг 3 — клиент каскада на OUT](#6-шаг-3--клиент-каскада-на-out)
7. [Шаг 4 — каскад на IN](#7-шаг-4--каскад-на-in)
8. [Проверка (E2E)](#8-проверка-e2e)
9. [Эксплуатация](#9-эксплуатация)
10. [Известные особенности и грабли](#10-известные-особенности-и-грабли)
11. [Troubleshooting](#11-troubleshooting)
12. [Файлы репозитория](#12-файлы-репозитория)

---

## 1. Архитектура и логика маршрутизации

Стек на обеих нодах — автоматический деплой «xHTTP + Hysteria2 + Split Routing»
на базе [Nginx-L4-Stream-Router-Mask-for-3x-ui](https://github.com/Itman75/Nginx-L4-Stream-Router-Mask-for-3x-ui)
(nginx L4 `ssl_preread` SNI-роутер + 3x-ui + Xray + AdGuard Home + WARP).
В нашем варианте **Hysteria2 отключается** (остаётся только VLESS xHTTP) —
UDP/QUIC заметен DPI, а один TCP/443-поток маскируется под обычный HTTPS/2.

Связка IN→OUT — обычный Xray-outbound: VLESS xHTTP клиентом на IN дозванивается
до `[IPv6_OUT]:443` с SNI = домен OUT. Для внешнего наблюдателя это обычный
HTTPS-трафик между серверами.

**Маршрутизация на OUT («мозг» схемы)** — порядок правил в
`xrayTemplateConfig`:

| № | Трафик | Выход |
|---|---|---|
| 1 | Gemini / OpenAI / Claude (AI-патчи) | `freedom` с `sendThrough` = IPv6 OUT |
| 2 | Yandex, VK, RU-сервисы (aegis-списки, `geosite:category-ru`, `geoip:ru`) | **warp** (SOCKS5 127.0.0.1:40000) |
| 3 | API/metrics, локальный DNS (служебные) | `api` / `direct` |
| 4 | Всё остальное | `direct` (IP OUT) |

На IN правило каскада стоит **сразу после служебных** (api/dns) и перехватывает
весь клиентский трафик; правила РФ ниже становятся неисполняемыми (резерв, если
каскад когда-нибудь снимут).

## 2. Требования

* **Оба сервера**: Ubuntu 22.04+ / Debian 12+, root, минимум 1 vCPU / 1 ГБ RAM.
* **IPv4 обязателен на обеих нодах** (на этапе установки): установочная цепочка
  качает компоненты с IPv4-only хостов, авто-деплой кодирует IPv4 в домены,
  выпуск сертификатов идёт по IPv4 A-записям.
* **IPv6**:
  * OUT — глобальный IPv6 обязателен (линк + AI-выход);
  * IN — любой глобальный IPv6 (широко/64 от провайдера — отлично).
* Домены: авто-деплой сам подбирает домены (закодированный IP в зонах DNS или
  wildcard nip.io/sslip.io как fallback). Свой домен с A-записью — можно
  использовать вместо fallback.
* Доступность портов: наружу — 80/tcp, 443/tcp (+SSH). Всё остальное — loopback.

## 3. Шаг 0 — подготовка IPv6 на обеих нодах

Если провайдер выдаёт /64 и link-local шлюз (типовой вариант), netplan-конфиг
выглядит так (пример для IN; на OUT обычно IPv6 уже настроен провайдером):

```yaml
# /etc/netplan/01-netcfg.yaml
network:
  version: 2
  renderer: networkd
  ethernets:
    ens3:
      addresses: [ "192.0.2.10/24", "2001:db8:1::2/64" ]
      nameservers:
          addresses: ["8.8.8.8", "1.1.1.1"]
      routes:
        - to: default
          via: 192.0.2.1
          on-link: true
        - to: "::/0"
          via: "fe80::1"        # link-local шлюз провайдера
```

```bash
netplan generate && netplan apply
# проверка
ip -6 addr show scope global        # адрес виден, не tentative
ip -6 route show default            # default via fe80::1
curl -6 -s https://api6.ipify.org   # должен вернуть ваш IPv6
```

Для провайдеров с cloud-init (конфиг перезаписывается) — не править netplan,
а закрепить адрес systemd-юнитом (`ip -6 addr replace …` + маршрут при старте).

## 4. Шаг 1 — установка стека (цепочка)

Ключевой файл — `auto_deploy.sh` (скачивается с вашего зеркала в `run-chain.sh`).
Его нужно **пропатчить под «только VLESS»** и запустить цепочку.

### 4.1. Патч auto_deploy (отключить Hysteria2 + свои домены)

```bash
curl -fsSL https://raw.githubusercontent.com/Anton98567/xui-cascade-ipv6/main/scripts/patch-auto-deploy-vless.sh -o patch-auto-deploy-vless.sh
curl -fsSL https://raw.githubusercontent.com/Anton98567/xui-cascade-ipv6/main/scripts/patch-auto-deploy-domains.sh -o patch-auto-deploy-domains.sh
curl -fsSL <URL_ВАШЕГО_ЗЕРКАЛА>/auto_deploy.sh -o auto_deploy.sh
bash patch-auto-deploy-vless.sh auto_deploy.sh auto_step1.sh
bash patch-auto-deploy-domains.sh auto_step1.sh auto_deploy_patched.sh
```

Что делают патчи:
* `vless`: `ENABLE_HY2=0` + условная привязка клиентов к hy2-инбаунду (без неё
  INSERT с NULL ломает создание клиентов);
* `domains`: принудительный выбор доменов через env при запуске авто-деплоя
  (`AUTO_PRIMARY_DOMAIN`, `AUTO_AGH_DOMAIN`) — вместо случайного из кандидатов.
  Домен ОБЯЗАН резолвиться в IP сервера (проверить `dig +short A <домен>`).

### 4.2. Запуск цепочки

`run-chain.sh` выполняет: системный тюнинг (journald, swapfile2, отключение
лишних сервисов) → ru-gov-blocklist → зеркала APT → auto_deploy → 3x-ui-no-ads →
warp-monitor → xui-export; при `RUN_AI=1` — ещё и AI-патчи (только для OUT!).

```bash
# на OUT (AI-патчи включены):
RUN_AI=1 AUTO_PRIMARY_DOMAIN=<домен_OUT> AUTO_DEPLOY=./auto_deploy_patched.sh bash run-chain.sh 2>&1 | tee install-chain.log

# на IN (AI-патчи НЕ нужны — AI идёт через OUT!):
RUN_AI=0 AUTO_PRIMARY_DOMAIN=<домен_IN> AUTO_DEPLOY=./auto_deploy_patched.sh bash run-chain.sh 2>&1 | tee install-chain.log
```

В конце выводятся учётные данные панели 3x-ui (они же в `/root/vpn_credentials.txt`).

> **Важно:** AI-патчи (`xui-{gemini,openai,claude}-v6-patch`) ставятся **только на
> OUT**. На IN они создают прямой выход AI в обход каскада — это ломает модель
> «всё через OUT».

## 5. Шаг 2 — AI-патчи на OUT

Выполняются автоматически при `RUN_AI=1` (см. выше). Вручную:

```bash
for p in gemini openai claude; do
  curl -fsSL "https://raw.githubusercontent.com/Anton98567/xui-ai-ipv6/main/xui-${p}-v6-patch.sh" \
    -o "/usr/local/sbin/xui-${p}-v6-patch.sh"
  chmod 700 "/usr/local/sbin/xui-${p}-v6-patch.sh"
  "/usr/local/sbin/xui-${p}-v6-patch.sh" apply
done
```

Каждый патч: проверяет исходящий IPv6, добавляет `freedom`-outbound с
`sendThrough` = IPv6 OUT и правила для доменов AI. Проверка:
`/usr/local/sbin/xui-gemini-v6-patch.sh status` → `state: ACTIVE`.

## 6. Шаг 3 — клиент каскада на OUT

```bash
python3 create_cascade_client.py --email cascade-vps1
# -> печатает CASCADE_UUID и CASCADE_ENC (ML-KEM клиентский ключ)
systemctl restart x-ui
```

Если нужно перечитать параметры позже:

```bash
python3 get_out_params.py    # ENC / PATH / MODE / HOST из сгенерированного config.json
```

Также понадобятся: **глобальный IPv6 OUT** и **основной домен OUT**
(оба — в `/root/vpn_credentials.txt` на OUT: «ДОМЕНЫ → Основной»).

## 7. Шаг 4 — каскад на IN

```bash
CASCADE_UUID=<uuid_из_шага_3> \
CASCADE_DIAL=<домен_OUT> \
CASCADE_SNI=<домен_OUT> \
CASCADE_ENC=<mlkem768x25519plus.native.0rtt.…> \
CASCADE_EXPECT_V4=<IPv4_OUT> \
CASCADE_EXPECT_V6=<IPv6_OUT> \
  bash xui-cascade-v6-patch.sh apply
```

> ⚠️ **Используйте `CASCADE_DIAL` (домен OUT), НЕ `CASCADE_ADDR` (IPv6-литерал)!**
> В новых сборках Xray IPv6-литерал в адресе outbound ломает ПРИЁМ данных
> (запросы уходят, ответы — нет). Домен + `sockopt.domainStrategy: UseIPv6`
> даёт тот же линк по IPv6 (форс AAAA), но работает корректно.
> `CASCADE_ADDR` оставлен для старых сборок и помечен deprecated.

Скрипт (в стиле `xui-*-v6-patch`): бэкап БД+шаблона в `/root/bak-3xui` →
остановка x-ui → в шаблон добавляются:

* outbound `cascade-vps2`: `vless` + `xhttp` (stream-one, padding
  `X-Amz-Meta-Trace 120-1120`, xmux) + `tls` (SNI = домен OUT, uTLS-fingerprint
  `firefox`, ALPN h2) → домен OUT:443 с `UseIPv6` (линк по IPv6);
* правило `xui-cascade-v6` — после служебных (`api`, `xui-dns-allow`) и **выше**
  всех трафиковых (aegis/warp): весь клиентский трафик → `cascade-vps2`;

далее restart, валидация сгенерированного конфига Xray'ем, авто-откат при
ошибке и E2E-тест.

Команды: `apply` / `remove` / `status` / `test`. Опции: `CASCADE_PORT` (443),
`CASCADE_PATH` (`/Stream-One-Path/`), `CASCADE_FLOW` (пусто или
`xtls-rprx-vision`), `CASCADE_FP` (`firefox`).

## 8. Проверка (E2E)

`diag_socks.sh` поднимает временный SOCKS из боевого конфига IN и прогоняет
запросы через весь каскад:

```bash
bash diag_socks.sh
```

| Тест | Ожидание |
|---|---|
| `api.ipify.org` | IPv4 **OUT** |
| `ifconfig.me` | IPv4 **OUT** |
| `yandex.ru` / `mail.ru` / `vk.com` | HTTP 3xx/2xx (идут через **warp**) |
| `gemini.google.com/generate_204` | 204 (AI через IPv6 OUT) |
| `api6.ipify.org`, `ipv6.google.com` | см. «Известные особенности» |

Доказательство маршрутизации РФ→WARP — по access-log OUT (включите лог временно
в `xrayTemplateConfig`, выполните запрос к yandex через каскад):

```
accepted tcp:yandex.ru:443 [in-xhttp-stream -> warp] email: cascade-vps1
```

## 9. Эксплуатация

* **Бэкапы**: скрипты кладут снапшоты БД+шаблона в `/root/bak-3xui/` перед любой
  правкой (ротация — вручную).
* **Клиентские конфиги**: `xui-export` выгружает ссылки в `/root/all.txt`;
  клиент `cascade-vps1` — служебный, в подписки не попадает.
* **Мониторинг WARP**: `warp-monitor` (часовой cron, автоподключение при сбое,
  лог `/var/log/warp-monitor/`). Проверка вручную: `warp-monitor.sh status`.
* **Перенос OUT на другой сервер**: пересоздать стек OUT → перевыпустить
  сертификат домена → `xui-cascade-v6-patch.sh remove` + `apply` на IN с новыми
  `CASCADE_ADDR`/`CASCADE_SNI`/`CASCADE_UUID`.
* **Смена домена IN**: домены зашиваются при установке — проще переустановить
  стек (Safe Migration сохранит клиентов).

## 10. Известные особенности и грабли

1. **⚠️ IPv6-литерал в адресе outbound ЛОМАЕТ приём данных** (прецедент 12.12.2026,
   новые сборки Xray): запросы через каскад уходят и выполняются на OUT (видно в
   логе OUT: `received request … connection opened`), но ответы до клиента не
   доходят (curl — пусто/таймаут). Лечение: адрес outbound — **домен OUT** +
   `sockopt.domainStrategy: "UseIPv6"` (форс AAAA — линк остаётся по IPv6).
   Диагноз ставится исключением: standalone-конфиг с доменом работает, с
   литералом — нет. `xui-cascade-v6-patch.sh` теперь использует `CASCADE_DIAL`.
2. **AAAA-only домены** (`api6.ipify.org` и т.п.): на старых сборках Xray через
   каскад могли не открываться («serial query mode» затирал AAAA пустым
   A-ответом). На сборках 12.2026 не воспроизводится (api6/ipv6.google работают).
   Если повстречается — статическая запись в `dns.hosts` или DNS-сервер с
   `queryStrategy: UseIPv6` для домена.
2. **WARP из РФ не регистрируется**: DPI-блок `api.cloudflareclient.com` /
   `engage.cloudflareclient.com` по IPv4 (по IPv6 API доступен, но warp-svc его
   не использует). Симптом: `warp-cli registration new` → «Failed to communicate
   with the WARP API». Лечится только с хоста вне РФ; на IN это и не нужно —
   РФ→WARP живёт на OUT. Если правила РФ указывают на `warp`, а outbound не
   создан — перенаправьте их на `direct` (иначе РФ-трафик падает).
3. **Порядок правил каскада**: правило `xui-cascade-v6` должно стоять после
   служебных (`api`, `xui-dns-allow`) и **выше** всех трафиковых (aegis/РФ).
   Иначе служебный API-трафик уезжает в туннель (панель теряет статистику),
   либо РФ-трафик уходит мимо каскада.
4. **AI-патчи только на OUT** — на IN они создают обход каскада.
5. **`auto_deploy` при неработающем WARP** добавляет правила `→ warp` без
   outbound — проверьте `jq '.routing.rules[].outboundTag'` и наличие `warp`
   в `outbounds` (см. п.2).
6. **Правило «не перезаписывать выполняющийся скрипт»**: не обновлять
   скрипты, пока идёт деплой (bash читает файлы лениво — получите
   `syntax error` посреди установки).

## 11. Troubleshooting

| Симптом | Причина / действие |
|---|---|
| `xui-cascade-v6-patch.sh apply` → «rule is not first» | Служебные правила переставлены; проверьте порядок через `xui-cascade-v6-patch.sh status` |
| Выход = IP IN, а не OUT | Правило каскада ниже aegis-правил (см. п.3) |
| РФ-сайты не открываются | На OUT нет `warp`-outbound или WARP не подключён: `warp-cli status`, `warp-monitor.sh check` |
| AI не работает | Проверить AI-патчи на OUT: `xui-gemini-v6-patch.sh status` (state: ACTIVE) |
| Панель 3x-ui не отдаёт статистику | Служебный api-трафик уходит в каскад — правило `api` должно быть выше `xui-cascade-v6` |
| `no such host` / таймауты на одних доменах | См. п.1 (AAAA-only) |
| Каскад умер после правок шаблона | `/root/bak-3xui/` → откат БД + `systemctl restart x-ui` |

## 12. Файлы репозитория

```
scripts/
├── xui-cascade-v6-patch.sh    — каскад на IN (apply/remove/status/test, авто-откат)
├── run-chain.sh               — цепочка установки стека (тюнинг + installers + опц. AI)
├── patch-auto-deploy-vless.sh — патч auto_deploy.sh под «только VLESS»
├── patch-auto-deploy-domains.sh — патч auto_deploy.sh: свои домены (AUTO_PRIMARY_DOMAIN)
├── create_cascade_client.py   — служебный клиент каскада на OUT (uuid + ML-KEM из БД)
├── get_out_params.py          — чтение параметров xHTTP (ENC/PATH/MODE/HOST)
└── diag_socks.sh              — E2E-диагностика через каскад
```

Лицензия: MIT.
