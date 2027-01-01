#!/usr/bin/env python3
"""
Angum Automated Simulation & Release Gate Runner (scripts/angum-sim.py)
=======================================================================
Реализует уровень L1 (детерминированная симуляция без root) по ТЗ docs/SIMULATION_SPEC.md:
  Контур 1 — Матрица маршрутизации (6 топологий x 13 потоков), DNS-изоляция, Caddy/Xray/MSS контракты
  Контур 2 — Control-Plane: статический + живой RBAC/ACL в tg_bot.py, мини-чат, подписки и API
  Контур 3 — Безопасность: фуззинг angum_api_dispatch, TAR/ZIP симлинки и бомбы, лимит download_file, секреты
  Контур 4 — Память и стресс: traffic_flush (200 кл. + 25 МБ лог), subs.py (100 кл.), tg_bot (1000 спам-сообщений + TTL),
             GOMEMLIMIT, RAM-адаптивный sysctl, lock-free naive_stats.go

Использование:
  python3 scripts/angum-sim.py --level l1
  python3 scripts/angum-sim.py --level l1 --report md --report-file sim-report.md
  python3 scripts/angum-sim.py --level l1 --report json --save-baseline prev.json
  python3 scripts/angum-sim.py --level l1 --baseline prev.json
"""

from __future__ import annotations

import argparse
import base64
import datetime
import glob
import http.server
import importlib.util
import ipaddress
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import tracemalloc
import urllib.parse
import zipfile
import zlib
from dataclasses import dataclass, field


SIM_VERSION = "1.0.1"

# Release Gate Thresholds (SIMULATION_SPEC.md Section 4)
GATE_TF_MAX_SEC = 1.5
GATE_TF_MAX_RAM_MB = 15.0
GATE_SUBS_MAX_SEC = 2.0
GATE_BOT_SPAM_MAX_RAM_MB = 5.0


@dataclass
class CheckResult:
    contour: str
    name: str
    passed: bool
    duration_ms: int
    detail: str = ""
    repro: str = ""
    metrics: dict = field(default_factory=dict)


class SingboxSim:
    """Discrete router & DNS simulator mirroring sing-box route/dns evaluation rules."""

    def __init__(self, cfg: dict):
        self.cfg = cfg
        self.endpoints = {e["tag"]: e for e in cfg.get("endpoints", [])}
        self.outbounds = {o["tag"]: o for o in cfg.get("outbounds", [])}

    def resolve_outbound(self, tag: str, seen: set[str] | None = None) -> str:
        if seen is None:
            seen = set()
        if tag in seen:
            return f"LOOP({tag})"
        seen.add(tag)
        if tag in self.endpoints:
            return tag
        ob = self.outbounds.get(tag)
        if not ob:
            return f"MISSING({tag})"
        otype = ob.get("type")
        if otype == "selector":
            return self.resolve_outbound(ob.get("default", ""), seen)
        if otype == "urltest":
            members = ob.get("outbounds") or []
            return self.resolve_outbound(members[0] if members else "", seen)
        return tag

    def outbound_supports_udp(self, leaf_tag: str) -> bool:
        if leaf_tag in self.endpoints:
            return True
        ob = self.outbounds.get(leaf_tag, {})
        otype = ob.get("type")
        if otype == "direct":
            return True
        if otype == "http":
            return False
        if otype == "socks":
            return leaf_tag not in ("psiphon-out", "opera-out")
        return False

    def match_rule(self, rule: dict, flow: dict) -> bool:
        if rule.get("type") == "logical":
            subs = [self.match_rule(r, flow) for r in rule.get("rules", [])]
            return all(subs) if rule.get("mode", "and") == "and" else any(subs)

        def _inv(val: bool) -> bool:
            return (not val) if rule.get("invert") else val

        if "inbound" in rule and flow.get("inbound") not in rule["inbound"]:
            return _inv(False)
        if "network" in rule and flow.get("network") not in rule["network"]:
            return _inv(False)
        if "protocol" in rule:
            ps = rule["protocol"] if isinstance(rule["protocol"], list) else [rule["protocol"]]
            if flow.get("protocol") not in ps:
                return _inv(False)
        if "port" in rule and flow.get("dst_port") not in rule["port"]:
            return _inv(False)
        if "port_range" in rule:
            dp = int(flow.get("dst_port", 0) or 0)
            if not any(int(a) <= dp <= int(b) for pr in rule["port_range"] for a, b in [pr.split(":")]):
                return _inv(False)
        if "ip_version" in rule and flow.get("ip_version", 4) != rule["ip_version"]:
            return _inv(False)
        if rule.get("ip_is_private"):
            dip = flow.get("dst_ip", "")
            if not dip:
                return _inv(False)
            addr = ipaddress.ip_address(dip)
            # Match Go/sing-box netip semantics: RFC1918/loopback/link-local/multicast, NOT 198.18/15 or 100.64/10
            is_priv = addr.is_private or addr.is_loopback or addr.is_link_local or addr.is_multicast
            if addr.version == 4 and (
                addr in ipaddress.ip_network("198.18.0.0/15")
                or addr in ipaddress.ip_network("100.64.0.0/10")
            ):
                is_priv = False
            if not is_priv:
                return _inv(False)
        if "ip_cidr" in rule:
            dip = flow.get("dst_ip", "")
            if not dip:
                return _inv(False)
            addr = ipaddress.ip_address(dip)
            if not any(addr in ipaddress.ip_network(c) for c in rule["ip_cidr"]):
                return _inv(False)
        if "source_ip_cidr" in rule:
            sip = flow.get("src_ip", "")
            if not sip:
                return _inv(False)
            addr = ipaddress.ip_address(sip)
            if not any(addr in ipaddress.ip_network(c) for c in rule["source_ip_cidr"]):
                return _inv(False)
        if "domain" in rule and (flow.get("domain") or "").lower() not in rule["domain"]:
            return _inv(False)
        if "domain_suffix" in rule:
            dom = (flow.get("domain") or "").lower()
            if not dom or not any(
                dom == s.lstrip(".") or dom.endswith("." + s.lstrip("."))
                for s in rule["domain_suffix"]
            ):
                return _inv(False)
        if "domain_regex" in rule:
            dom = (flow.get("domain") or "").lower()
            if not dom or not any(re.search(rx, dom) for rx in rule["domain_regex"]):
                return _inv(False)
        if "rule_set" in rule:
            dom = (flow.get("domain") or "").lower()
            rs_hit = any(
                (rs == "geosite-youtube" and ("youtube.com" in dom or "googlevideo.com" in dom))
                or (rs == "geosite-google" and ("google.com" in dom or "gstatic.com" in dom))
                or (rs == "geosite-openai" and ("openai.com" in dom or "chatgpt.com" in dom))
                or (rs == "geosite-telegram" and ("telegram.org" in dom))
                for rs in rule["rule_set"]
            )
            if not rs_hit:
                return _inv(False)
        return _inv(True)

    def route(self, flow: dict) -> tuple[str, str | None]:
        for r in self.cfg.get("route", {}).get("rules", []):
            if r.get("action") == "sniff":
                continue
            if self.match_rule(r, flow):
                if "action" in r:
                    return str(r["action"]), None
                return f"outbound:{r['outbound']}", self.resolve_outbound(r["outbound"])
        fin = self.cfg.get("route", {}).get("final", "")
        return f"final:{fin}", self.resolve_outbound(fin)

    def resolve_dns(self, domain: str, inbound: str = "local-mixed-in", src_ip: str = "127.0.0.1") -> tuple[str, str]:
        f = {"domain": domain, "inbound": inbound, "src_ip": src_ip, "network": "udp", "dst_port": 53}
        servers = {s["tag"]: s for s in self.cfg.get("dns", {}).get("servers", [])}
        for dr in self.cfg.get("dns", {}).get("rules", []):
            if self.match_rule(dr, f):
                srv = servers[dr["server"]]
                return dr["server"], self.resolve_outbound(srv.get("detour", "direct-out"))
        fin = self.cfg.get("dns", {}).get("final", "")
        srv = servers[fin]
        return fin, self.resolve_outbound(srv.get("detour", "direct-out"))


class AngumSimulatorL1:
    def __init__(self, root_dir: str, skip_preflight: bool = False):
        self.root = os.path.abspath(root_dir)
        self.skip_preflight = skip_preflight
        self.results: list[CheckResult] = []
        self.metrics: dict[str, float | int | str] = {}
        self.version = self._read_version()

    def _read_version(self) -> str:
        vp = os.path.join(self.root, "VERSION")
        if os.path.isfile(vp):
            return "v" + open(vp, encoding="utf-8").read().strip()
        return "unknown"

    def _run_check(self, contour: str, name: str, fn) -> None:
        t0 = time.perf_counter()
        try:
            detail, m = fn()
            ms = int((time.perf_counter() - t0) * 1000)
            self.results.append(CheckResult(contour, name, True, ms, detail=detail, metrics=m or {}))
            if m:
                self.metrics.update(m)
        except AssertionError as exc:
            ms = int((time.perf_counter() - t0) * 1000)
            msg = str(exc) or "assertion failed"
            repro = ""
            if " || REPRO: " in msg:
                msg, repro = msg.split(" || REPRO: ", 1)
            self.results.append(CheckResult(contour, name, False, ms, detail=msg, repro=repro))
        except Exception as exc:
            ms = int((time.perf_counter() - t0) * 1000)
            self.results.append(CheckResult(contour, name, False, ms, detail=f"{type(exc).__name__}: {exc}"))

    # -----------------------------------------------------------------
    # Helper: generate real configs for a topology in a temp sandbox
    # -----------------------------------------------------------------
    def _generate_topology(self, td: str, name: str, settings_dict: dict, tunnels_state: dict) -> dict:
        tdir = os.path.join(td, name)
        os.makedirs(tdir, exist_ok=True)
        mock_bin = os.path.join(tdir, "mock_bin")
        os.makedirs(mock_bin, exist_ok=True)

        if not shutil.which("gawk") and shutil.which("awk"):
            os.symlink(shutil.which("awk"), os.path.join(mock_bin, "gawk"))

        with open(os.path.join(mock_bin, "systemctl"), "w", encoding="utf-8") as f:
            f.write("#!/bin/bash\nif [ \"$1\" = \"is-active\" ]; then\n  svc=\"${@: -1}\"\n")
            for s in tunnels_state.get("active_svcs", []):
                f.write(f'  [ "$svc" = "{s}" ] && exit 0\n')
            f.write("  exit 3\nfi\nexit 0\n")
        os.chmod(os.path.join(mock_bin, "systemctl"), 0o755)

        with open(os.path.join(mock_bin, "ip"), "w", encoding="utf-8") as f:
            f.write("#!/bin/bash\nif [ \"$1\" = \"link\" ] && [ \"$2\" = \"show\" ]; then\n  iface=\"${@: -1}\"\n")
            for iface in tunnels_state.get("up_ifaces", []):
                f.write(f'  [ "$iface" = "{iface}" ] && exit 0\n')
            f.write("  exit 1\nfi\nexit 0\n")
        os.chmod(os.path.join(mock_bin, "ip"), 0o755)

        with open(os.path.join(mock_bin, "angum-naive"), "w", encoding="utf-8") as f:
            f.write("#!/bin/bash\nif [ \"$1\" = \"list-modules\" ]; then echo \"http.handlers.forward_proxy\"; echo \"http.handlers.naive_stats\"; fi\nexit 0\n")
        os.chmod(os.path.join(mock_bin, "angum-naive"), 0o755)

        work = os.path.join(tdir, "work")
        for sub in ("naive", "xray", "opera", "psiphon", "openflux/clients", "rulesets", "clients", "tmp"):
            os.makedirs(os.path.join(work, sub), exist_ok=True)
        for srs in (
            "geosite-google.srs", "geosite-youtube.srs", "geosite-openai.srs",
            "geosite-anthropic.srs", "geosite-telegram.srs", "geoip-telegram.srs", "geosite-ru-geoblock.srs",
        ):
            with open(os.path.join(work, "rulesets", srs), "wb") as f:
                f.write(b"SRS_MOCK" * 16)

        if tunnels_state.get("has_warp"):
            with open(os.path.join(work, "warp.json"), "w", encoding="utf-8") as f:
                json.dump({
                    "private_key": "PRIV", "peer_public_key": "PUB",
                    "address_v4": "172.16.0.2/32", "endpoint_ip": "188.114.97.253",
                    "endpoint_port": 1701, "reserved": [1, 2, 3],
                }, f)

        if tunnels_state.get("opera_mode"):
            with open(os.path.join(work, "opera", "opera.conf"), "w", encoding="utf-8") as f:
                f.write(f'OPERA_MODE="{tunnels_state["opera_mode"]}"\n')

        if tunnels_state.get("openflux_clients"):
            with open(os.path.join(work, "openflux.conf"), "w", encoding="utf-8") as f:
                f.write('OPENFLUX_ENABLED="on"\n')
            for cn, tr, url in tunnels_state["openflux_clients"]:
                cd = os.path.join(work, "openflux/clients", cn)
                os.makedirs(cd, exist_ok=True)
                with open(os.path.join(cd, "client.conf"), "w", encoding="utf-8") as f:
                    f.write(f'OPENFLUX_TRANSPORT="{tr}"\nOPENFLUX_URL="{url}"\nOPENFLUX_PAUSED="0"\n')

        with open(os.path.join(work, "settings.conf"), "w", encoding="utf-8") as f:
            for k, v in settings_dict.items():
                f.write(f'{k}="{v}"\n')
        with open(os.path.join(work, "naive", "users.conf"), "w", encoding="utf-8") as f:
            f.write("alice:Pass123456\n#PAUSED#bob:Pass654321\n")
        with open(os.path.join(work, "client_meta.json"), "w", encoding="utf-8") as f:
            json.dump({
                "schema": 1,
                "clients": {
                    "alice": {"sub_token": "a" * 32, "xray_uuid": "11111111-1111-1111-1111-111111111111"},
                    "bob": {"sub_token": "b" * 32, "xray_uuid": "22222222-2222-2222-2222-222222222222"},
                },
            }, f)

        bash_cmd = f"""
set -euo pipefail
export PATH="{mock_bin}:$PATH"
export ANGUM_TESTING=1
source "{self.root}/angum.sh"

WORKDIR="{work}"
SETTINGS_CONF="$WORKDIR/settings.conf"
TRAFFIC_LOCK="$WORKDIR/angum-traffic.lock"
LOCK_FILE="$WORKDIR/angum-installer.lock"
EXIT_IP_CACHE="$WORKDIR/exit-ip.cache"
LOG_FILE="$WORKDIR/angum.log"
BACKUP_DIR="$WORKDIR/backups"
CLIENT_ROUTING_DIR="$WORKDIR/client-routing"
export ANGUM_HEALTH_CACHE="$WORKDIR/health.cache.json"
export ANGUM_BOT_EPHEMERAL="$WORKDIR/bot-ephemeral.json"
SINGBOX_CONF="$WORKDIR/singbox.json"
SB_DOM_SITES="$WORKDIR/sb_domains_sites.txt"
SB_RULESETS_DIR="$WORKDIR/rulesets"
WARP_CONF="$WORKDIR/warp.json"
OPERA_CONF="$WORKDIR/opera/opera.conf"
OPENFLUX_CONF="$WORKDIR/openflux.conf"
OPENFLUX_CLIENTS_DIR="$WORKDIR/openflux/clients"
NAIVE_DIR="$WORKDIR/naive"
NAIVE_USERS="$NAIVE_DIR/users.conf"
NAIVE_CADDY_DIR="{tdir}/caddy"
NAIVE_CADDYFILE="$NAIVE_CADDY_DIR/Caddyfile"
NAIVE_CERT_STORE="{tdir}/certs"
NAIVE_BIN="{mock_bin}/angum-naive"
XRAY_DIR="$WORKDIR/xray"
XRAY_CONF="$XRAY_DIR/config.json"
CLIENT_META="$WORKDIR/client_meta.json"
WG_CONF="{tdir}/wg0.conf"
SESSION_TMP="$WORKDIR/tmp"

generate_singbox_config "$SINGBOX_CONF"
[ -n "${{XRAY_DOMAIN:-}}" ] && rebuild_xray_config
[ -n "${{NAIVE_DOMAIN:-}}" ] && rebuild_naive_caddyfile
ensure_wg_render_helper >/dev/null 2>&1 || true
printf "[Interface]\nPrivateKey = AAAA\nAddress = 10.2.0.2/32\n[Peer]\nPublicKey = BBBB\nEndpoint = 1.2.3.4:51820\nAllowedIPs = 0.0.0.0/0\n" > "{tdir}/src_wg.conf"
"$WORKDIR/render_wg.sh" "{tdir}/src_wg.conf" "{tdir}/out_wg.conf" 112 995 996 angum_extwg1_nat
"""
        r = subprocess.run(["bash", "-c", bash_cmd], capture_output=True, text=True)
        assert r.returncode == 0, f"Topology {name} generation failed: {r.stderr.strip()}"
        res = {"singbox": json.load(open(os.path.join(work, "singbox.json"), encoding="utf-8"))}
        if os.path.isfile(os.path.join(work, "xray/config.json")):
            res["xray"] = json.load(open(os.path.join(work, "xray/config.json"), encoding="utf-8"))
        if os.path.isfile(os.path.join(tdir, "caddy/Caddyfile")):
            res["caddyfile"] = open(os.path.join(tdir, "caddy/Caddyfile"), encoding="utf-8").read()
        if os.path.isfile(os.path.join(tdir, "out_wg.conf")):
            res["extwg_conf"] = open(os.path.join(tdir, "out_wg.conf"), encoding="utf-8").read()
        return res

    # =================================================================
    # CONTOUR 1: ROUTING MATRIX, DNS ISOLATION & TRANSPORT CONTRACTS
    # =================================================================
    def run_contour_1(self, td: str) -> None:
        topos = {
            "T1_full_split": (
                {
                    "NAIVE_DOMAIN": "angum.top", "NAIVE_PORT": "443",
                    "XRAY_DOMAIN": "a.angum.top", "XRAY_PATH": "/api/v2/x1",
                    "XRAY_CDN_DOMAIN": "cdn.angum.top", "XRAY_CDN_PATH": "/api/v2/c1", "XRAY_ORIGIN_KEY": "Key123",
                    "WARP_ENABLED": "on", "SB_MAIN_POOL": "wg1,warp", "SB_SITES_POOL": "wg2",
                    "SB_SITES_PRESETS": "youtube,ai,telegram", "CLIENT_DNS": "1.1.1.1",
                    "TORRENT_BLOCK": "on", "OPENFLUX_ENABLED": "on", "OPENFLUX_ROUTE_MODE": "skuid",
                    "OPENFLUX_TRANSPORT": "yandex", "VPN_SUBNET": "10.90",
                },
                {
                    "active_svcs": ["angum-psiphon.service", "angum-opera.service"],
                    "up_ifaces": ["extwg1", "extwg2"], "has_warp": True, "opera_mode": "http",
                    "openflux_clients": [("alice", "yandex", "https://telemost.yandex.ru/j/12345")],
                },
            ),
            "T2_mixed_tcp_udp": (
                {
                    "NAIVE_DOMAIN": "angum.top", "NAIVE_PORT": "443", "WARP_ENABLED": "on",
                    "SB_MAIN_POOL": "psiphon,warp", "SB_SITES_POOL": "opera,wg1",
                    "SB_SITES_PRESETS": "youtube,google", "CLIENT_DNS": "1.1.1.1", "TORRENT_BLOCK": "on",
                },
                {"active_svcs": ["angum-psiphon.service", "angum-opera.service"], "up_ifaces": ["extwg1"], "has_warp": True, "opera_mode": "http"},
            ),
            "T3_main_tcponly_sites_wg": (
                {
                    "NAIVE_DOMAIN": "angum.top", "NAIVE_PORT": "443", "WARP_ENABLED": "off",
                    "SB_MAIN_POOL": "psiphon,opera", "SB_SITES_POOL": "wg1",
                    "SB_SITES_PRESETS": "youtube", "CLIENT_DNS": "1.1.1.1", "TORRENT_BLOCK": "on",
                },
                {"active_svcs": ["angum-psiphon.service", "angum-opera.service"], "up_ifaces": ["extwg1"], "has_warp": False, "opera_mode": "http"},
            ),
            "T4_fail_closed": (
                {
                    "NAIVE_DOMAIN": "angum.top", "NAIVE_PORT": "443", "WARP_ENABLED": "off",
                    "SB_MAIN_POOL": "", "SB_SITES_POOL": "", "CLIENT_DNS": "1.1.1.1",
                },
                {"active_svcs": [], "up_ifaces": [], "has_warp": False},
            ),
            "T5_main_wg_sites_tcponly": (
                {
                    "NAIVE_DOMAIN": "angum.top", "NAIVE_PORT": "443", "WARP_ENABLED": "off",
                    "SB_MAIN_POOL": "wg1", "SB_SITES_POOL": "opera",
                    "SB_SITES_PRESETS": "youtube", "CLIENT_DNS": "1.1.1.1", "TORRENT_BLOCK": "on",
                },
                {"active_svcs": ["angum-opera.service"], "up_ifaces": ["extwg1"], "has_warp": False, "opera_mode": "http"},
            ),
            "T6_opera_only_single": (
                {
                    "NAIVE_DOMAIN": "angum.top", "NAIVE_PORT": "443", "WARP_ENABLED": "off",
                    "SB_MAIN_POOL": "opera", "SB_SITES_POOL": "",
                    "SB_SITES_PRESETS": "youtube", "CLIENT_DNS": "1.1.1.1", "TORRENT_BLOCK": "on",
                },
                {"active_svcs": ["angum-opera.service"], "up_ifaces": [], "has_warp": False, "opera_mode": "http"},
            ),
        }

        flows = [
            ("AWG TCP HTTPS generic",        {"inbound": "redirect-in",    "network": "tcp", "dst_ip": "93.184.216.34", "dst_port": 443, "domain": "example.com", "src_ip": "10.90.0.2"}),
            ("AWG TCP HTTPS YouTube",        {"inbound": "redirect-in",    "network": "tcp", "dst_ip": "142.250.74.46", "dst_port": 443, "domain": "youtube.com", "src_ip": "10.90.0.2"}),
            ("AWG UDP QUIC:443 generic",     {"inbound": "tun-in",         "network": "udp", "dst_ip": "104.16.132.229","dst_port": 443, "domain": "speed.cloudflare.com", "src_ip": "10.90.0.2"}),
            ("AWG UDP QUIC:443 YouTube",     {"inbound": "tun-in",         "network": "udp", "dst_ip": "142.250.74.46", "dst_port": 443, "domain": "youtube.com", "src_ip": "10.90.0.2"}),
            ("AWG UDP WebRTC:50000",         {"inbound": "tun-in",         "network": "udp", "dst_ip": "162.159.193.1", "dst_port": 50000, "domain": "", "src_ip": "10.90.0.2"}),
            ("AWG UDP DNS:53",               {"inbound": "tun-in",         "network": "udp", "dst_ip": "1.1.1.1",       "dst_port": 53,  "protocol": "dns", "src_ip": "10.90.0.2"}),
            ("Naive TCP FakeIP 198.18.0.40", {"inbound": "local-mixed-in", "network": "tcp", "dst_ip": "198.18.0.40",   "dst_port": 443, "domain": "youtube.com", "src_ip": "127.0.0.1"}),
            ("Naive TCP Clash SSRF :9090",   {"inbound": "local-mixed-in", "network": "tcp", "dst_ip": "127.0.0.1",     "dst_port": 9090,"domain": "", "src_ip": "127.0.0.1"}),
            ("Naive TCP RFC1918 10.0.0.5",   {"inbound": "local-mixed-in", "network": "tcp", "dst_ip": "10.0.0.5",      "dst_port": 80,  "domain": "", "src_ip": "127.0.0.1"}),
            ("Naive TCP CGNAT 100.64.0.1",   {"inbound": "local-mixed-in", "network": "tcp", "dst_ip": "100.64.0.1",    "dst_port": 80,  "domain": "", "src_ip": "127.0.0.1"}),
            ("Xray TCP IPv6 literal",        {"inbound": "local-mixed-in", "network": "tcp", "dst_ip": "2606:4700:4700::1111", "dst_port": 443, "ip_version": 6, "src_ip": "127.0.0.1"}),
            ("Xray UDP QUIC:443 generic",    {"inbound": "local-mixed-in", "network": "udp", "dst_ip": "",              "dst_port": 443, "domain": "speed.cloudflare.com", "src_ip": "127.0.0.1"}),
            ("Xray TCP BitTorrent :6881",    {"inbound": "local-mixed-in", "network": "tcp", "dst_ip": "80.1.2.3",      "dst_port": 6881,"protocol": "bittorrent", "src_ip": "127.0.0.1"}),
        ]

        generated: dict[str, dict] = {}

        def _check_matrix():
            total_flows = 0
            for tname, (sdict, tstate) in topos.items():
                gen = self._generate_topology(td, tname, sdict, tstate)
                generated[tname] = gen
                sim = SingboxSim(gen["singbox"])

                if tstate.get("has_warp"):
                    srv_w, leaf_w = sim.resolve_dns("www.gstatic.com", inbound="warp-probe-in")
                    assert (srv_w, leaf_w) == ("dns-warp", "warp-out"), (
                        f"{tname}: warp-probe-in DNS leaked to {(srv_w, leaf_w)} || REPRO: topology={tname}, inbound=warp-probe-in"
                    )

                if tname == "T1_full_split":
                    assert sim.resolve_dns("telemost.yandex.ru", inbound="tun-in", src_ip="198.18.0.1") == ("dns-direct", "direct-out"), (
                        "OpenFlux skuid DNS did not route to dns-direct || REPRO: T1_full_split, src=198.18.0.1"
                    )
                    assert sim.resolve_dns("telemost.yandex.ru", inbound="tun-in", src_ip="10.90.0.2")[1] != "direct-out", (
                        "AWG client DNS leaked to direct-out via OpenFlux rule || REPRO: T1_full_split, src=10.90.0.2"
                    )
                    act_of, leaf_of = sim.route({"inbound": "tun-in", "network": "tcp", "dst_ip": "77.88.55.242", "dst_port": 443, "domain": "telemost.yandex.ru", "src_ip": "198.18.0.1"})
                    assert leaf_of == "direct-out", f"OpenFlux transport did not bypass to direct-out: {(act_of, leaf_of)}"
                    act_awg_ya, leaf_awg_ya = sim.route({"inbound": "tun-in", "network": "tcp", "dst_ip": "77.88.55.242", "dst_port": 443, "domain": "telemost.yandex.ru", "src_ip": "10.90.0.2"})
                    assert leaf_awg_ya != "direct-out", f"AWG client leaked to direct-out on yandex.ru: {(act_awg_ya, leaf_awg_ya)}"

                for fname, flow in flows:
                    total_flows += 1
                    act, leaf = sim.route(flow)
                    if flow["network"] == "udp" and leaf:
                        assert sim.outbound_supports_udp(leaf), (
                            f"{tname} :: {fname} routed UDP to TCP-only {leaf} || REPRO: topology={tname}, flow={flow}"
                        )
                    if any(k in fname for k in ("IPv6", "CGNAT", "FakeIP", "SSRF", "RFC1918")) or tname == "T4_fail_closed":
                        assert act == "reject", f"{tname} :: {fname} -> {act} (expected reject) || REPRO: topology={tname}, flow={flow}"
                    if "BitTorrent" in fname and sdict.get("TORRENT_BLOCK") == "on":
                        assert act == "reject", f"{tname} :: BitTorrent not blocked ({act})"
                    if fname == "AWG UDP DNS:53" and tname != "T4_fail_closed":
                        assert act == "hijack-dns", f"{tname} :: DNS:53 -> {act} (expected hijack-dns)"

            return f"{len(topos)} топологий × {len(flows)} потоков ({total_flows}/{total_flows} PASS), DNS-изоляция и OpenFlux OK", {
                "routing_flows_passed": total_flows,
            }

        def _check_transport_contracts():
            assert "T1_full_split" in generated, "T1_full_split не сгенерирован (см. ошибку выше)"
            t1 = generated["T1_full_split"]
            cf = t1["caddyfile"]
            assert not re.search(r"handle\s+@xray_direct\s*\{\s*request_body", cf, re.S), (
                "Caddyfile @xray_direct contains request_body max_size (breaks stream-up/auto >2MB)"
            )
            assert cf.count("max_size 2MB") == 2, f"Expected 2 CDN max_size 2MB blocks, got {cf.count('max_size 2MB')}"
            assert "@naive_connect" in cf and "method CONNECT" in cf, "Missing @naive_connect in XRAY_DOMAIN:443"

            xc = t1["xray"]
            inbs = {i["tag"]: i for i in xc["inbounds"]}
            assert inbs["vless-xhttp-direct"]["streamSettings"]["sockopt"]["trustedXForwardedFor"] == ["X-Real-IP"]
            assert inbs["vless-xhttp-cdn"]["streamSettings"]["sockopt"]["trustedXForwardedFor"] == ["CF-Connecting-IP", "X-Real-IP"]
            p0 = xc["policy"]["levels"]["0"]
            assert p0.get("connIdle") == 180 and p0.get("bufferSize") == 4 and p0.get("handshake") == 4, f"Unexpected Xray policy: {p0}"

            ewg = t1["extwg_conf"]
            assert "mangle_postrouting { type filter hook postrouting priority mangle; policy accept; }" in ewg
            assert "mangle_postrouting oifname %i tcp flags syn / syn,rst tcp option maxseg size set rt mtu" in ewg
            assert "postrouting { type nat hook postrouting priority 100; policy accept; }" in ewg
            return "Caddyfile (Direct без 2MB cap, CDN 2MB, @naive_connect), Xray (CF-Connecting-IP + policy), MSS mangle OK", {}

        self._run_check("C1:Routing", "Матрица 6 топологий × 13 потоков + DNS + OpenFlux", _check_matrix)
        self._run_check("C1:Routing", "Контракты Caddyfile, Xray CDN/Policy и MSS clamping", _check_transport_contracts)

    # =================================================================
    # CONTOUR 2: CONTROL-PLANE (RBAC/ACL, MINI-CHAT, SUBS, API, TUI)
    # =================================================================
    def run_contour_2(self, td: str) -> None:
        def _check_bot_rbac_and_chat():
            bot_py = os.path.join(self.root, "py/tg_bot.py")
            bot_src = open(bot_py, encoding="utf-8").read()
            cb_adm_sec = bot_src[bot_src.index("if not self.is_admin(uid):"):bot_src.index("def _apply_routing_draft")]
            m_oop = re.search(r"owner_only_prefixes\s*=\s*\(([^)]+)\)", cb_adm_sec)
            assert m_oop, "owner_only_prefixes not found in py/tg_bot.py"
            oop = set(re.findall(r'"([^"]+)"', m_oop.group(1)))
            handled_p = set(re.findall(r'data\.startswith\("([a-z0-9_]+:)"\)', cb_adm_sec))
            allowed_non_owner = {"c:", "cl:", "new:", "rst:"}
            leaked = (handled_p - oop) - allowed_non_owner
            assert not leaked, f"Owner-only callback prefixes missing from ACL: {sorted(leaked)} || REPRO: owner_only_prefixes"

            spec = importlib.util.spec_from_file_location("tg_bot_sim_c2", bot_py)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)

            c2_dir = os.path.join(td, "c2_bot")
            os.makedirs(c2_dir, exist_ok=True)
            os.environ["ANGUM_AUDIT_LOG"] = os.path.join(c2_dir, "audit.jsonl")
            cfg_p = os.path.join(c2_dir, "bot.json")
            json.dump({
                "token": "123:TEST", "owner_id": 111, "admins": [111, 222],
                "admin_meta": {"111": {"role": "owner", "name": "Boss"}, "222": {"role": "admin", "name": "Mod"}},
                "invites": {},
            }, open(cfg_p, "w", encoding="utf-8"))

            bot = mod.AngumBot(cfg_p, angum_bin="/bin/true")
            sent, photos, alerts, api_hits = [], [], [], []

            def _send(cid, txt, reply_markup=None, parse_mode="HTML"):
                mid = 100 + len(sent) + len(photos)
                sent.append((cid, txt, reply_markup, mid))
                return {"ok": True, "result": {"message_id": mid}}

            def _photo(cid, fid, caption="", reply_markup=None):
                mid = 100 + len(sent) + len(photos)
                photos.append((cid, fid, caption, reply_markup, mid))
                return {"ok": True, "result": {"message_id": mid}}

            bot.tg.send_message = _send
            bot.tg.send_photo_id = _photo
            bot.tg.edit_message = lambda *a, **kw: {"ok": True}
            bot.tg.delete_message = lambda *a, **kw: {"ok": True}
            bot.tg.answer_callback = lambda cid, t="", show_alert=False: (alerts.append((t, show_alert)), {"ok": True})[1]

            def _fake_api(cmd, *args, timeout=60):
                api_hits.append((cmd, args))
                if cmd == "clients":
                    return {"ok": True, "clients": [
                        {"name": "alice", "tg_id": "777", "online": True, "paused": False},
                        {"name": "bob", "tg_id": "888", "online": False, "paused": False},
                    ]}
                if cmd == "client-info":
                    return {"ok": True, "client": {
                        "name": args[0], "tg_id": "777", "online": True, "paused": False,
                        "limit_gb": 100, "expire_date": "2027-06-01",
                        "traffic": {"total_bytes": 1073741824}, "protocols": {"awg": True, "naive": True},
                    }}
                return {"ok": True}

            bot.angum.api = _fake_api

            for forbidden in ("wd:set:off", "mnt:menu", "rt:show", "awg:menu", "nv:menu", "xr:menu", "bkp:menu", "adm:menu", "chat:reply:777:alice", "log:menu", "aud:view:20"):
                api_hits.clear()
                alerts.clear()
                bot.handle_callback({"id": "cb", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 1}, "data": forbidden})
                assert not api_hits, f"ACL bypass: Admin executed {api_hits} via {forbidden} || REPRO: uid=222, data={forbidden}"
                assert alerts and alerts[-1][1] is True, f"No alert on forbidden {forbidden}"

            alerts.clear()
            bot.handle_callback({"id": "cb2", "from": {"id": 777}, "message": {"chat": {"id": 777}, "message_id": 2}, "data": "me:v:bob"})
            assert alerts and alerts[-1][1] is True, "Client cross-profile access was not blocked!"

            bot.handle_callback({"id": "c_m", "from": {"id": 777}, "message": {"chat": {"id": 777}, "message_id": 3}, "data": "me:msg:alice"})
            bot.handle_message({
                "message_id": 4, "chat": {"type": "private", "id": 777},
                "from": {"id": 777, "username": "alice_u", "first_name": "Alice"},
                "photo": [{"file_id": "pic_hi"}], "caption": "Тест скриншота",
            })
            assert len(photos) == 1 and photos[0][0] == 111 and "alice" in photos[0][2] and "100 GiB" in photos[0][2]
            owner_mid = photos[0][4]
            sent.clear()
            bot.handle_message({
                "message_id": 5, "chat": {"type": "private", "id": 111}, "from": {"id": 111},
                "reply_to_message": {"message_id": owner_mid}, "text": "Ответ админа",
            })
            assert any(x[0] == 777 and "Ответ админа" in x[1] for x in sent), "Owner swipe-reply not delivered to client"

            ok2, wait2 = bot._send_support_to_owner(777, {"first_name": "Alice"}, "alice", "spam")
            assert ok2 is False and wait2 > 0, "Client chat antispam cooldown failed"

            return f"RBAC ({len(oop)} Owner-only префиксов, 11/11 атак Admin отбиты), изоляция клиентов, чат+скриншот+свайп OK", {}

        def _check_subs_and_api_contract():
            c2s = os.path.join(td, "c2_subs")
            os.makedirs(c2s, exist_ok=True)
            bash_s = f"""
set -euo pipefail
export ANGUM_TESTING=1
source "{self.root}/angum.sh"
WORKDIR="{c2s}/work"
CLIENTS_DIR="$WORKDIR/clients"
TRAFFIC_LOCK="$WORKDIR/angum-traffic.lock"
LOCK_FILE="$WORKDIR/angum-installer.lock"
EXIT_IP_CACHE="$WORKDIR/exit-ip.cache"
LOG_FILE="$WORKDIR/angum.log"
BACKUP_DIR="$WORKDIR/backups"
CLIENT_ROUTING_DIR="$WORKDIR/client-routing"
export ANGUM_HEALTH_CACHE="$WORKDIR/health.cache.json"
export ANGUM_BOT_EPHEMERAL="$WORKDIR/bot-ephemeral.json"
CONF_DIR="{c2s}/awg"
WG_CONF="$CONF_DIR/wg0.conf"
NAIVE_DIR="$WORKDIR/naive"
NAIVE_USERS="$NAIVE_DIR/users.conf"
NGINX_DECOY_CONF="{c2s}/nginx.conf"
NGINX_SUBS_INC="{c2s}/subs.inc"
NGINX_SUBS_MAP="{c2s}/subs.map"
SUBS_DIR="{c2s}/subs"
CLIENT_META="$WORKDIR/client_meta.json"
BOT_CONF="$WORKDIR/bot.json"
XRAY_DIR="$WORKDIR/xray"
XRAY_CONF="$XRAY_DIR/config.json"
OPENFLUX_CLIENTS_DIR="$WORKDIR/openflux/clients"
SETTINGS_CONF="$WORKDIR/settings.conf"
SESSION_TMP="{c2s}/tmp"
mkdir -p "$WORKDIR" "$CLIENTS_DIR" "$CONF_DIR" "$NAIVE_DIR" "$SUBS_DIR" "$XRAY_DIR" "$OPENFLUX_CLIENTS_DIR" "$SESSION_TMP" "$CLIENT_ROUTING_DIR" "$BACKUP_DIR"

cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="angum.top"
NAIVE_PORT="443"
XRAY_DOMAIN="a.angum.top"
XRAY_PATH="/api/v2/x1"
XRAY_FP="firefox"
SERVER_COUNTRY="Latvia"
SERVER_COUNTRY_CODE="LV"
SET
touch "$NGINX_DECOY_CONF"
printf '{{"bot_username":"angum_test_bot"}}\n' > "$BOT_CONF"
printf "alice:Pass123456\n" > "$NAIVE_USERS"
printf "# Client: alice\n[Peer]\nPublicKey = AAA\nAllowedIPs = 10.90.0.2/32\n" > "$WG_CONF"
printf "[Interface]\nPrivateKey = AAAA\nAddress = 10.90.0.2/32\nMTU = 1280\n[Peer]\nPublicKey = BBBB\nEndpoint = 217.60.2.5:21316\nAllowedIPs = 0.0.0.0/0\n" > "$CLIENTS_DIR/alice.conf"
printf '{{"schema":1,"clients":{{"alice":{{"sub_token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","xray_uuid":"11111111-1111-1111-1111-111111111111"}}}}}}\n' > "$CLIENT_META"
rebuild_xray_config
rebuild_client_subscriptions
angum_api_dispatch client-info "alice" > "{c2s}/api_alice.json"
"""
            r = subprocess.run(["bash", "-c", bash_s], capture_output=True, text=True)
            assert r.returncode == 0, f"subs/api contract run failed: {r.stderr.strip()}"

            a_dir = os.path.join(c2s, "subs", "a" * 32)
            sub_lines = base64.b64decode(open(os.path.join(a_dir, "sub.txt")).read().strip()).decode().splitlines()
            frags = [urllib.parse.unquote(u.split("#", 1)[1]) for u in sub_lines if "#" in u]
            assert "Naive - Latvia - angum.top" in frags, f"Missing Naive tag: {frags}"
            assert "XHTTP - Latvia - a.angum.top" in frags, f"Missing XHTTP tag: {frags}"
            assert any("fp=firefox" in u for u in sub_lines if u.startswith("vless://")), "XRAY_FP=firefox missing in sub.txt"

            vpn_u = [u for u in sub_lines if u.startswith("vpn://")][0]
            awg_j = json.loads(zlib.decompress(base64.urlsafe_b64decode(vpn_u[6:] + "===")[4:]).decode("utf-8"))
            assert awg_j["description"] == "AWG - Latvia - angum.top", f"Bad AWG vpn:// desc: {awg_j['description']}"

            sys.path.insert(0, os.path.join(self.root, "py"))
            from angum.subs import build_incy_sub_lines
            raw_c = "[Interface]\nPrivateKey = AAAA\n[Peer]\nPublicKey = BBBB\nEndpoint = 9.9.9.9:51820\n"
            dups = build_incy_sub_lines("alice", [
                {"country_label": "", "naive_domain": "", "xray_domain": "", "awg_conf_raw": raw_c, "awg_parsed": {"endpoint": "9.9.9.9"}},
                {"country_label": "", "naive_domain": "", "xray_domain": "", "awg_conf_raw": raw_c, "awg_parsed": {"endpoint": "9.9.9.9"}},
            ])
            dup_frags = [urllib.parse.unquote(u.split("#", 1)[1]) for u in dups]
            assert dup_frags == ["AWG - 9.9.9.9", "AWG - 9.9.9.9 - 2"], f"Bad dup tags: {dup_frags}"

            inc = open(os.path.join(c2s, "subs.inc"), encoding="utf-8").read()
            exp_ann = base64.b64encode("Профиль: alice".encode("utf-8")).decode("ascii")
            for hdr in (
                "Profile-Title", "Subscription-Userinfo",
                f'Announce "base64:{exp_ann}"', 'Announce-Url "https://angum.top/s/',
                'isp-name "Angum%20-%20alice"', 'isp-url "https://angum.top/s/',
                'isp-faq "https://t.me/angum_test_bot"', "routing ", "limit_req zone=angum_subs",
            ):
                assert hdr in inc, f"Missing Nginx header {hdr}"

            aj = json.load(open(os.path.join(c2s, "api_alice.json"), encoding="utf-8"))
            assert aj["ok"] and "fp=firefox" in aj["client"]["xray_direct_uri"]
            assert urllib.parse.unquote(aj["client"]["naive_uri"].split("#", 1)[1]) == "Naive - Latvia - angum.top"
            return "Теги Proto-Страна-домен, AWG vpn://, автонумерация дублей, XRAY_FP, Announce + isp-* + limit_req OK", {}

        def _check_preflight():
            if self.skip_preflight:
                return "Пропущено (--skip-preflight, выполнено внешним шагом)", {}
            pf_sh = os.path.join(self.root, "scripts/preflight-check.sh")
            assert os.path.isfile(pf_sh), "scripts/preflight-check.sh missing"
            r = subprocess.run(["bash", pf_sh, self.root], capture_output=True, text=True)
            assert r.returncode == 0, f"preflight-check.sh failed: {(r.stderr or r.stdout)[-300:]}"
            return "scripts/preflight-check.sh 6/6 этапов PASS", {}

        self._run_check("C2:Control", "RBAC/ACL бота + изоляция профилей + мини-чат", _check_bot_rbac_and_chat)
        self._run_check("C2:Control", "Контракт подписок, AWG vpn://, заголовков и API", _check_subs_and_api_contract)
        self._run_check("C2:Control", "TUI/синтаксис/инварианты (preflight-check.sh)", _check_preflight)

    # =================================================================
    # CONTOUR 3: SECURITY, FUZZING, ARCHIVE ATTACKS & STREAM LIMITS
    # =================================================================
    def run_contour_3(self, td: str) -> None:
        def _check_api_fuzz_and_archives():
            c3 = os.path.join(td, "c3_sec")
            os.makedirs(c3, exist_ok=True)
            pwn_marker = os.path.join(c3, "pwned_marker")

            tsym = os.path.join(c3, "tsym")
            os.makedirs(tsym)
            os.symlink("/etc/passwd", os.path.join(tsym, "index.html"))
            with tarfile.open(os.path.join(c3, "evil_sym.tar.gz"), "w:gz") as tf:
                tf.add(os.path.join(tsym, "index.html"), arcname="index.html")

            open(os.path.join(c3, "x.txt"), "w").write("x")
            with tarfile.open(os.path.join(c3, "evil_trav.tar.gz"), "w:gz") as tf:
                tf.add(os.path.join(c3, "x.txt"), arcname="../escape.txt")

            tbkp = os.path.join(c3, "tbkp/etc/wireguard")
            os.makedirs(tbkp)
            os.symlink("/etc/amnezia/amneziawg/extwg1.conf", os.path.join(tbkp, "extwg1.conf"))
            with tarfile.open(os.path.join(c3, "valid_bkp.tar.gz"), "w:gz") as tf:
                tf.add(os.path.join(tbkp, "extwg1.conf"), arcname="etc/wireguard/extwg1.conf")

            with zipfile.ZipFile(os.path.join(c3, "sym.zip"), "w") as z:
                zi = zipfile.ZipInfo("index.html")
                zi.create_system = 3
                zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(zi, "/etc/passwd")
            with zipfile.ZipFile(os.path.join(c3, "bomb.zip"), "w", compression=zipfile.ZIP_DEFLATED) as z:
                z.writestr("index.html", b"0" * (120 * 1024 * 1024))

            sec_sh = f"""
set -euo pipefail
export ANGUM_TESTING=1
source "{self.root}/angum.sh"
WORKDIR="{c3}/work"
SETTINGS_CONF="$WORKDIR/settings.conf"
TRAFFIC_LOCK="$WORKDIR/angum-traffic.lock"
LOCK_FILE="$WORKDIR/angum-installer.lock"
EXIT_IP_CACHE="$WORKDIR/exit-ip.cache"
LOG_FILE="$WORKDIR/angum.log"
BACKUP_DIR="$WORKDIR/backups"
CLIENT_ROUTING_DIR="$WORKDIR/client-routing"
export ANGUM_HEALTH_CACHE="$WORKDIR/health.cache.json"
export ANGUM_BOT_EPHEMERAL="$WORKDIR/bot-ephemeral.json"
CLIENTS_DIR="$WORKDIR/clients"
CONF_DIR="$WORKDIR/awg"
WG_CONF="$CONF_DIR/wg0.conf"
NAIVE_DIR="$WORKDIR/naive"
NAIVE_USERS="$NAIVE_DIR/users.conf"
NAIVE_CADDYFILE="$WORKDIR/Caddyfile"
CLIENT_META="$WORKDIR/client_meta.json"
SB_DOM_SITES="$WORKDIR/sb_domains_sites.txt"
OPENFLUX_CLIENTS_DIR="$WORKDIR/openflux/clients"
SESSION_TMP="$WORKDIR/tmp"
mkdir -p "$WORKDIR" "$CLIENTS_DIR" "$CONF_DIR" "$NAIVE_DIR" "$OPENFLUX_CLIENTS_DIR" "$SESSION_TMP"
touch "$SETTINGS_CONF" "$WG_CONF" "$NAIVE_USERS" "$SB_DOM_SITES" "$NAIVE_CADDYFILE"
printf '{{"schema":1,"clients":{{}}}}\n' > "$CLIENT_META"

! _is_safe_tar_archive "{c3}/evil_sym.tar.gz" "strict"
! _is_safe_tar_archive "{c3}/evil_sym.tar.gz"
! _is_safe_tar_archive "{c3}/evil_trav.tar.gz"
_is_safe_tar_archive "{c3}/valid_bkp.tar.gz"
! _is_safe_tar_archive "{c3}/valid_bkp.tar.gz" "strict"

! angum_api_dispatch naive-decoy-archive "{c3}/sym.zip" >/dev/null 2>&1
! angum_api_dispatch naive-decoy-archive "{c3}/bomb.zip" >/dev/null 2>&1
! angum_api_dispatch naive-decoy-archive "/etc/passwd" "--uploaded-only" >/dev/null 2>&1

for bad_c in "../../etc/passwd" "alice;id" '$(touch {pwn_marker})' "a b" "alice|cat" ""; do
    ! angum_api_dispatch client-info "$bad_c" >/dev/null 2>&1
done
for bad_d in "evil.com;rm -rf /" "bad domain.com" "../../etc/shadow" ""; do
    ! angum_api_dispatch sites-domain-add "$bad_d" >/dev/null 2>&1
done
! angum_api_dispatch xray-fp "chrome;id" >/dev/null 2>&1
! angum_api_dispatch watchdog-set interval "5;id" >/dev/null 2>&1
! angum_api_dispatch awg-dns "1.1.1.1|sed_inject" >/dev/null 2>&1
! angum_api_dispatch client-quota "nonexistent;id" "50" >/dev/null 2>&1
"""
            r = subprocess.run(["bash", "-c", sec_sh], capture_output=True, text=True)
            assert r.returncode == 0, f"Security/archive/fuzz check failed: {r.stderr.strip()}"
            assert not os.path.exists(pwn_marker), "Command injection executed!"

            for fp in sorted(glob.glob(os.path.join(self.root, "lib/*.sh"))):
                txt = open(fp, encoding="utf-8").read()
                assert "-pass pass:" not in txt, f"Secret passed via argv (-pass pass:) in {os.path.basename(fp)}"

            return "TAR/ZIP симлинки, path traversal, 120 МБ ZIP-бомба и 15 фуззинг-векторов API отбиты; секретов в argv нет", {}

        def _check_bot_stream_download_limit():
            class HugeStreamHandler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    self.send_response(200)
                    self.end_headers()
                    for _ in range(32):
                        try:
                            self.wfile.write(b"A" * 65536)
                        except (BrokenPipeError, ConnectionResetError, OSError):
                            break

                def log_message(self, *a):
                    pass

            srv = http.server.HTTPServer(("127.0.0.1", 0), HugeStreamHandler)
            port = srv.server_address[1]
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            try:
                spec = importlib.util.spec_from_file_location("tg_bot_sim_c3", os.path.join(self.root, "py/tg_bot.py"))
                bmod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(bmod)
                tapi = bmod.TelegramAPI("TOK", api_base=f"http://127.0.0.1:{port}")
                tapi.call = lambda m, p=None, timeout=15: {"ok": True, "result": {"file_path": "huge.zip", "file_size": 0}}
                dst = os.path.join(td, "stream_over.zip")
                ok = tapi.download_file("f1", dst, max_bytes=512 * 1024)
                assert ok is False and not os.path.exists(dst), "download_file did not abort or clean up oversized stream!"
            finally:
                srv.shutdown()
                srv.server_close()
            return "Потоковый download_file оборвал 2 МБ стрим на лимите 512 KiB и удалил временный файл", {}

        self._run_check("C3:Security", "Фуззинг API, защита архивов (симлинки/бомбы) и секреты", _check_api_fuzz_and_archives)
        self._run_check("C3:Security", "Потоковый лимит памяти TelegramAPI.download_file()", _check_bot_stream_download_limit)

    # =================================================================
    # CONTOUR 4: STRESS TESTS, MEMORY GATES & HIGH-THROUGHPUT INVARIANTS
    # =================================================================
    def run_contour_4(self, td: str) -> None:
        c4 = os.path.join(td, "c4_stress")
        os.makedirs(c4, exist_ok=True)
        wg_p = os.path.join(c4, "wg0.conf")
        nv_p = os.path.join(c4, "users.conf")
        nv_st = os.path.join(c4, "naive-stats.json")
        of_d = os.path.join(c4, "of_clients")
        db_p = os.path.join(c4, "client_traffic.json")
        st_p = os.path.join(c4, "traffic_state.conf")
        meta_p = os.path.join(c4, "client_meta.json")
        act_p = os.path.join(c4, "actions.txt")
        subs_d = os.path.join(c4, "subs")
        xr_log = os.path.join(c4, "xr_access.log")
        os.makedirs(of_d)
        os.makedirs(subs_d)

        def _stress_traffic_flush():
            cl_txt = open(os.path.join(self.root, "lib/clients.sh"), encoding="utf-8").read()
            m_tf = re.search(r"<< 'PY_EOF'\n(.*?)\nPY_EOF", cl_txt[cl_txt.index("setup_traffic_accounting()"):], re.DOTALL)
            assert m_tf, "traffic_flush PY_EOF not found"

            now_ts = int(time.time())
            mc, nvs = {}, {}
            with open(wg_p, "w", encoding="utf-8") as fw, open(nv_p, "w", encoding="utf-8") as fn:
                for i in range(200):
                    cn, tok = f"client_{i:03d}", f"{i:032x}"
                    os.makedirs(os.path.join(subs_d, tok), exist_ok=True)
                    fw.write(f"# Client: {cn}\n[Peer]\nPublicKey = PUB{i:040d}=\nAllowedIPs = 10.90.{i // 250}.{(i % 250) + 2}/32\n")
                    fn.write(f"{cn}:Pass{i:010d}\n")
                    mc[cn] = {"sub_token": tok, "limit_gb": 100, "expire_date": "2027-12-31"}
                    nvs[cn] = {"dl": 50 * 1048576, "ul": 10 * 1048576, "active": 2, "last_seen": now_ts, "ips": [f"91.78.{i // 250}.{i % 250}"]}
            json.dump({"schema": 1, "clients": mc}, open(meta_p, "w", encoding="utf-8"))
            json.dump({"pid": os.getpid(), "start_ts": now_ts - 100, "updated_at": now_ts, "users": nvs}, open(nv_st, "w", encoding="utf-8"))

            now_s = datetime.datetime.now().strftime("%Y/%m/%d %H:%M:%S")
            with open(xr_log, "w", encoding="utf-8") as fx:
                fx.write(f"{now_s}.123456 from [::ffff:91.78.10.25]:0 accepted tcp:googlevideo.com:443 [vless-xhttp-direct -> singbox-out] email: client_001\n" * 199999)
                fx.write(f"{now_s}.234567 from [::ffff:127.0.0.1]:0 accepted tcp:googlevideo.com:443 [vless-xhttp-direct -> singbox-out] email: client_001\n")
            ino_before = os.stat(xr_log).st_ino
            sz_before_mb = os.path.getsize(xr_log) / 1048576.0

            tf_p = os.path.join(c4, "tf.py")
            with open(tf_p, "w", encoding="utf-8") as ft:
                ft.write(
                    m_tf.group(1)
                    .replace('"/run/angum-xray-access.log"', f'"{xr_log}"')
                    .replace('"/var/lib/angum-subs"', f'"{subs_d}"')
                    .replace('"/opt/angum/client_meta.json"', f'"{meta_p}"')
                    .replace('"/run/angum-traffic-actions.txt"', f'"{act_p}"')
                )

            bench_code = f"""
import json, sys, time, tracemalloc
sys.argv = {repr(['tf', wg_p, nv_p, nv_st, of_d, db_p, st_p])}
tracemalloc.start()
t0 = time.perf_counter()
exec(compile(open({repr(tf_p)}, encoding='utf-8').read(), 'tf.py', 'exec'), {{'__name__': '__main__'}})
dt = time.perf_counter() - t0
_, pk = tracemalloc.get_traced_memory()
tracemalloc.stop()
print(json.dumps({{"sec": round(dt, 4), "peak_mb": round(pk / 1048576.0, 2)}}))
"""
            r = subprocess.run([sys.executable, "-c", bench_code], capture_output=True, text=True)
            assert r.returncode == 0, f"traffic_flush failed: {r.stderr.strip()}"
            res = json.loads(r.stdout.strip())
            assert res["sec"] <= GATE_TF_MAX_SEC, f"traffic_flush too slow: {res['sec']}s > {GATE_TF_MAX_SEC}s"
            assert res["peak_mb"] <= GATE_TF_MAX_RAM_MB, f"traffic_flush RAM too high: {res['peak_mb']} MiB > {GATE_TF_MAX_RAM_MB} MiB"

            st_after = os.stat(xr_log)
            assert st_after.st_ino == ino_before and st_after.st_size < 300000, "Xray log truncation did not preserve inode or shrink file"
            tr_db = json.load(open(db_p, encoding="utf-8"))
            c1_ips = set((tr_db["clients"]["client_001"].get("recent_ips") or {}).keys())
            assert "91.78.10.25" in c1_ips and "127.0.0.1" not in c1_ips, f"IPv4-mapped normalization failed: {c1_ips}"
            st_cnt = sum(1 for d in os.listdir(subs_d) if os.path.isfile(os.path.join(subs_d, d, "status.json")))
            assert st_cnt == 200, f"Expected 200 status.json files, got {st_cnt}"

            return f"200 клиентов + {sz_before_mb:.1f} МБ лог за {res['sec']:.3f} с (пик RAM {res['peak_mb']:.2f} МБ), inode сохранён", {
                "tf_200_sec": res["sec"],
                "tf_200_peak_mb": res["peak_mb"],
            }

        def _stress_subs_100():
            cl_dir = os.path.join(c4, "cl_conf")
            os.makedirs(cl_dir, exist_ok=True)
            for i in range(100):
                with open(os.path.join(cl_dir, f"client_{i:03d}.conf"), "w", encoding="utf-8") as f:
                    f.write(
                        f"[Interface]\nPrivateKey = AAAA\nAddress = 10.90.0.{i + 2}/32\nMTU = 1280\n"
                        f"[Peer]\nPublicKey = BBBB\nEndpoint = 217.60.2.5:21316\nAllowedIPs = 0.0.0.0/0\n"
                    )
            nv_100, wg_100, meta_100 = os.path.join(c4, "u100.conf"), os.path.join(c4, "w100.conf"), os.path.join(c4, "m100.json")
            open(nv_100, "w", encoding="utf-8").writelines(open(nv_p, encoding="utf-8").readlines()[:100])
            open(wg_100, "w", encoding="utf-8").writelines(open(wg_p, encoding="utf-8").readlines()[:400])
            json.dump(
                {"schema": 1, "clients": {f"client_{i:03d}": {"sub_token": f"{i:032x}", "xray_uuid": f"11111111-1111-1111-1111-{i:012d}"} for i in range(100)}},
                open(meta_100, "w", encoding="utf-8"),
            )
            sub_out = os.path.join(c4, "sub_out")
            os.makedirs(sub_out, exist_ok=True)
            inc_p = os.path.join(c4, "subs.inc")
            t0 = time.perf_counter()
            r = subprocess.run([
                sys.executable, os.path.join(self.root, "py/angum/subs.py"),
                "--workdir", os.path.join(self.root, "py"),
                "--wg-conf", wg_100, "--clients-dir", cl_dir, "--naive-users", nv_100,
                "--of-dir", of_d, "--meta", meta_100, "--traffic", db_p,
                "--subs-dir", sub_out, "--nginx-inc", inc_p,
                "--nginx-map", os.path.join(c4, "subs.map"), "--domain", "angum.top", "--port", "443",
                "--xray-conf", meta_100, "--xray-domain", "a.angum.top", "--xray-path", "/api/v2/x1",
                "--server-country", "Latvia", "--bot-username", "angum_bot",
            ], capture_output=True, text=True)
            dt = round(time.perf_counter() - t0, 4)
            assert r.returncode == 0, f"subs.py failed: {r.stderr.strip()}"
            assert dt <= GATE_SUBS_MAX_SEC, f"subs.py 100 clients too slow: {dt}s > {GATE_SUBS_MAX_SEC}s"
            inc_kb = round(os.path.getsize(inc_p) / 1024.0, 1)
            return f"100 клиентов за {dt:.3f} с (subs.inc={inc_kb} KiB)", {
                "subs_100_sec": dt,
                "subs_100_inc_kb": inc_kb,
            }

        def _stress_bot_memory_and_ttl():
            spec = importlib.util.spec_from_file_location("tg_bot_sim_c4", os.path.join(self.root, "py/tg_bot.py"))
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            bcfg = os.path.join(c4, "bot.json")
            json.dump({"token": "123:T", "owner_id": 111, "admins": [111], "admin_meta": {"111": {"role": "owner"}}, "invites": {}}, open(bcfg, "w"))
            bot = mod.AngumBot(bcfg, angum_bin="/bin/true")
            bot.tg.send_message = lambda *a, **kw: {"ok": True, "result": {"message_id": 1}}
            bot.angum.api = lambda *a, **kw: {"ok": True, "clients": []}

            tracemalloc.start()
            for u in range(10000, 11000):
                bot.handle_message({"message_id": u, "chat": {"type": "private", "id": u}, "from": {"id": u}, "text": "/start"})
            _, pk = tracemalloc.get_traced_memory()
            tracemalloc.stop()
            pk_mb = round(pk / 1048576.0, 2)
            assert pk_mb <= GATE_BOT_SPAM_MAX_RAM_MB, f"Bot spam RAM {pk_mb} MiB > {GATE_BOT_SPAM_MAX_RAM_MB} MiB"
            assert len(bot.states) == 0 and len(bot.bottom_kb_sent) == 0

            now_i = int(time.time())
            for i in range(600):
                bot.chat_cooldowns[i] = now_i - (90000 if i < 200 else 10)
                bot.states[i] = {"step": "x"}
            for i in range(1200):
                bot.bottom_kb_sent.add((i, False))
            bot._prune_runtime_caches(now_i)
            assert len(bot.chat_cooldowns) == 400 and len(bot.states) == 200 and len(bot.bottom_kb_sent) == 0
            return f"1000 спам-/start (пик RAM {pk_mb:.2f} МБ) + TTL-очистка кэшей OK", {
                "bot_spam_peak_mb": pk_mb,
            }

        def _check_go_mem_and_lockfree():
            for fn, kw in (
                ("lib/singbox.sh", "GOMEMLIMIT=$(_angum_go_memlimit singbox)"),
                ("lib/naive.sh", "GOMEMLIMIT=$(_angum_go_memlimit naive)"),
                ("lib/xray.sh", "GOMEMLIMIT=$(_angum_go_memlimit xray)"),
            ):
                assert kw in open(os.path.join(self.root, fn), encoding="utf-8").read(), f"Missing {kw} in {fn}"

            ram_sh = f"""
set -euo pipefail
export ANGUM_TESTING=1
source "{self.root}/angum.sh"
[ "$(ANGUM_MOCK_RAM_MB=1024 _angum_go_memlimit singbox)" = "256MiB" ]
[ "$(ANGUM_MOCK_RAM_MB=1024 _angum_go_memlimit naive)" = "128MiB" ]
[ "$(ANGUM_MOCK_RAM_MB=2048 _angum_go_memlimit singbox)" = "384MiB" ]
[ "$(ANGUM_MOCK_RAM_MB=4096 _angum_go_memlimit singbox)" = "512MiB" ]
"""
            r = subprocess.run(["bash", "-c", ram_sh], capture_output=True, text=True)
            assert r.returncode == 0, f"RAM-adaptive GOMEMLIMIT check failed: {r.stderr.strip()}"

            core_txt = open(os.path.join(self.root, "lib/core.sh"), encoding="utf-8").read()
            assert "4194304" in core_txt and "8388608" in core_txt and "16777216" in core_txt, "Missing RAM-adaptive sysctl tiers"

            nv_txt = open(os.path.join(self.root, "lib/naive.sh"), encoding="utf-8").read()
            go_src = nv_txt[nv_txt.index("package naivestats"):nv_txt.index("GO_EOF", nv_txt.index("package naivestats"))]
            sw_write = go_src[go_src.index("func (sw *statsResponseWriter) Write("):go_src.index("func (sw *statsResponseWriter) Flush()")]
            sc_rw = go_src[go_src.index("func (sc *statsConn) Read("):go_src.index("func (sc *statsConn) Close()")]
            assert "time.Now()" not in sw_write and "touchIP" not in sw_write and "maybeTouch" in sw_write
            assert "time.Now()" not in sc_rw and "touchIP" not in sc_rw and "maybeTouch" in sc_rw
            assert "var cachedNow atomic.Int64" in go_src and "len(us.ips) >= 64" in go_src
            return "GOMEMLIMIT (3/3 Go-службы), RAM-адаптивный sysctl (4/8/16 МБ) и lock-free naive_stats.go OK", {}

        self._run_check("C4:Stress", "traffic_flush (200 клиентов + 25 МБ Xray лог)", _stress_traffic_flush)
        self._run_check("C4:Stress", "subs.py (100 клиентов полная пересборка)", _stress_subs_100)
        self._run_check("C4:Stress", "tg_bot.py (1000 спам-/start + TTL-очистка кэшей)", _stress_bot_memory_and_ttl)
        self._run_check("C4:Stress", "GOMEMLIMIT, RAM-адаптивный sysctl и lock-free naive_stats", _check_go_mem_and_lockfree)

    def run_all(self) -> int:
        with tempfile.TemporaryDirectory(prefix="angum-sim-l1-") as td:
            self.run_contour_1(td)
            self.run_contour_2(td)
            self.run_contour_3(td)
            self.run_contour_4(td)
        return 0 if all(r.passed for r in self.results) else 1

    def build_payload(self, baseline_path: str = "") -> dict:
        passed_cnt = sum(1 for r in self.results if r.passed)
        failed_cnt = len(self.results) - passed_cnt
        diff = {}
        if baseline_path and os.path.isfile(baseline_path):
            try:
                prev = json.load(open(baseline_path, encoding="utf-8")).get("metrics", {})
                for k, v in self.metrics.items():
                    if isinstance(v, (int, float)) and isinstance(prev.get(k), (int, float)):
                        diff[k] = round(v - prev[k], 4)
            except Exception:
                pass
        return {
            "sim_version": SIM_VERSION,
            "level": "l1",
            "angum_version": self.version,
            "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "ok": failed_cnt == 0,
            "summary": {"total": len(self.results), "passed": passed_cnt, "failed": failed_cnt},
            "metrics": self.metrics,
            "regression_diff": diff,
            "checks": [
                {
                    "contour": r.contour,
                    "name": r.name,
                    "status": "PASS" if r.passed else "FAIL",
                    "duration_ms": r.duration_ms,
                    "detail": r.detail,
                    "repro": r.repro,
                }
                for r in self.results
            ],
        }

    def format_text(self, payload: dict) -> str:
        s = payload["summary"]
        lines = [
            f"=== Angum Simulation L1 (v{SIM_VERSION}) | Target: {payload['angum_version']} ===",
        ]
        for c in payload["checks"]:
            tag = "[PASS]" if c["status"] == "PASS" else "[FAIL]"
            lines.append(f"  {tag} [{c['contour']:<10}] {c['name']} ({c['duration_ms']}ms) — {c['detail']}")
            if c["repro"]:
                lines.append(f"         REPRO: {c['repro']}")
        if payload["regression_diff"]:
            d_str = ", ".join(f"{k}={v:+}" for k, v in payload["regression_diff"].items())
            lines.append(f"  [DIFF] vs baseline: {d_str}")
        verdict = "PASS" if payload["ok"] else "FAIL"
        lines.append(f"=== RESULT: {verdict} ({s['passed']}/{s['total']} checks passed) ===")
        return "\n".join(lines)

    def format_md(self, payload: dict) -> str:
        s = payload["summary"]
        verdict = "PASS" if payload["ok"] else "FAIL"
        lines = [
            f"# Angum Simulation Report (L1) — {payload['angum_version']} [{verdict}]",
            "",
            f"- **Timestamp:** `{payload['timestamp']}`",
            f"- **Passed:** `{s['passed']}/{s['total']}`",
            "",
            "| Контур | Проверка | Статус | Время | Детали |",
            "| :--- | :--- | :---: | ---: | :--- |",
        ]
        for c in payload["checks"]:
            lines.append(f"| `{c['contour']}` | {c['name']} | **{c['status']}** | {c['duration_ms']} ms | {c['detail']} |")
        if payload["metrics"]:
            lines.extend(["", "## Метрики", ""])
            for k, v in payload["metrics"].items():
                d_s = f" (`{payload['regression_diff'][k]:+}` vs baseline)" if k in payload["regression_diff"] else ""
                lines.append(f"- `{k}`: **{v}**{d_s}")
        return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    default_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    parser = argparse.ArgumentParser(description="Angum Automated Simulation & Release Gate Runner")
    parser.add_argument("--root", default=default_root, help="Path to Angum repository root")
    parser.add_argument("--level", choices=["l1", "l2"], default="l1", help="Simulation level (default: l1)")
    parser.add_argument("--report", choices=["text", "json", "md"], default="text", help="Output format")
    parser.add_argument("--report-file", default="", help="Optional path to write report")
    parser.add_argument("--baseline", default="", help="Optional previous JSON report for regression diff")
    parser.add_argument("--save-baseline", default="", help="Save JSON report as baseline")
    parser.add_argument("--skip-preflight", action="store_true", help="Skip running preflight-check.sh inside L1")
    args = parser.parse_args(argv)

    if args.level == "l2":
        sys.stderr.write(
            "[INFO] Уровень L2 требует Linux KVM VM / netns с правами root и реальными бинарниками "
            "(sing-box, angum-naive, xray, nginx). Используйте --level l1 для предрелизной проверки.\n"
        )
        return 2

    if not os.path.isfile(os.path.join(args.root, "angum.sh")):
        sys.stderr.write(f"[ERROR] Не найден angum.sh в --root={args.root}\n")
        return 2

    sim = AngumSimulatorL1(args.root, skip_preflight=args.skip_preflight)
    rc = sim.run_all()
    payload = sim.build_payload(baseline_path=args.baseline)

    if args.report == "json":
        out = json.dumps(payload, indent=2, ensure_ascii=False)
    elif args.report == "md":
        out = sim.format_md(payload)
    else:
        out = sim.format_text(payload)

    print(out)
    if args.report_file:
        with open(args.report_file, "w", encoding="utf-8", newline="\n") as f:
            f.write(out + "\n")
    if args.save_baseline:
        with open(args.save_baseline, "w", encoding="utf-8", newline="\n") as f:
            json.dump(payload, f, indent=2, ensure_ascii=False)
    return rc


if __name__ == "__main__":
    sys.exit(main())
