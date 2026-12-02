#!/usr/bin/env python3
"""Показать параметры xHTTP-inbound из сгенерированного config.json (для каскада)."""
import json

CFG = "/usr/local/x-ui/bin/config.json"
cfg = json.load(open(CFG, encoding="utf-8"))
for ib in cfg.get("inbounds", []):
    if ib.get("protocol") == "vless":
        s = ib.get("settings", {})
        xh = ib.get("streamSettings", {}).get("xhttpSettings", {})
        print("ENC=" + str(s.get("encryption", "none")))
        print("PATH=" + str(xh.get("path")))
        print("MODE=" + str(xh.get("mode")))
        print("HOST=" + str(xh.get("host")))
