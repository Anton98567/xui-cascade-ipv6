#!/usr/bin/env python3
"""Создать служебного клиента каскада в xHTTP-инбаунде OUT-ноды (3x-ui).

Запускать на OUT-ноде:
  python3 create_cascade_client.py [--email cascade-vps1] [--flow xtls-rprx-vision]

Скрипт:
  1) находит инбаунд vless (xHTTP) в /etc/x-ui/x-ui.db;
  2) создаёт клиента (uuid генерируется) и привязывает к инбаунду;
  3) печатает UUID и клиентский ML-KEM-ключ (encryption) из сгенерированного
     /usr/local/x-ui/bin/config.json — их нужно передать в xui-cascade-v6-patch.sh
     на IN-ноде (CASCADE_UUID / CASCADE_ENC).

После запуска: systemctl restart x-ui
"""
import argparse
import json
import secrets
import sqlite3
import time
import uuid

DB = "/etc/x-ui/x-ui.db"
GEN_CFG = "/usr/local/x-ui/bin/config.json"


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--email", default="cascade-vps1")
    ap.add_argument("--flow", default="xtls-rprx-vision",
                    help="пустая строка, если flow не нужен")
    ap.add_argument("--comment", default="cascade")
    args = ap.parse_args()

    con = sqlite3.connect(DB, timeout=30)
    con.execute("PRAGMA journal_mode=WAL")
    con.execute("PRAGMA busy_timeout=30000")
    cur = con.cursor()

    row = cur.execute("SELECT id FROM inbounds WHERE protocol=?", ("vless",)).fetchone()
    if not row:
        raise SystemExit("xHTTP (vless) инбаунд не найден в БД")
    inbound_id = row[0]

    client_uuid = str(uuid.uuid4())
    sub_id = secrets.token_hex(8)
    pw = secrets.token_hex(8)
    now_ms = int(time.time() * 1000)

    cur.execute(
        """INSERT INTO clients (email, sub_id, uuid, password, auth, flow, security, reverse,
        client_host_rule_ids, wg_private_key, wg_public_key, wg_allowed_ips,
        wg_pre_shared_key, wg_keep_alive, wg_keep_alive_range, wg_forwarded_ports,
        secret, ad_tag, limit_ip, limit_hwid, total_gb, expiry_time, enable, tg_id,
        group_name, comment, reset, reset_day, reset_weekday, reset_max,
        traffic_reset, traffic_reset_day, created_at, updated_at, sync_orphaned_at, "group")
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
        (args.email, sub_id, client_uuid, pw, pw, args.flow, "auto", "",
         "", "", "", "", "", 0, "", "", "", "", 0, 0, 0, 0, 1, 0, "", args.comment,
         0, 0, 0, 0, "never", 1, now_ms, now_ms, 0, ""),
    )
    client_id = cur.lastrowid
    cur.execute(
        "INSERT INTO client_inbounds (client_id, inbound_id, flow_override, created_at) "
        "VALUES (?,?,?,?)",
        (client_id, inbound_id, args.flow, now_ms),
    )
    con.commit()

    enc = "none"
    try:
        # клиентский ML-KEM-ключ хранится в БД (inbounds.settings.encryption);
        # в сгенерированном config.json там может быть "none"
        row = cur.execute("SELECT settings FROM inbounds WHERE protocol=?", ("vless",)).fetchone()
        if row:
            enc = json.loads(row[0]).get("encryption", "none")
        if enc == "none":
            cfg = json.load(open(GEN_CFG, encoding="utf-8"))
            for ib in cfg.get("inbounds", []):
                if ib.get("protocol") == "vless":
                    enc = ib.get("settings", {}).get("encryption", "none")
    except Exception as exc:  # noqa: BLE001
        print(f"WARN: не удалось получить ENC: {exc}")
    con.close()

    print("Клиент создан. Параметры для IN-ноды:")
    print(f"  CASCADE_UUID={client_uuid}")
    print(f"  CASCADE_ENC={enc}")
    print("Выполните на OUT-ноде: systemctl restart x-ui")


if __name__ == "__main__":
    main()
