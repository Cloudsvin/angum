#!/usr/bin/env python3
"""
Angum Multi-Node & User-Agent-Aware Subscription Builder (v4.8.8).
Builds per-client static subscription artifacts served by Nginx:
  - /s/<tok>              -> Auto-selected by User-Agent / ?format= (Karing, Shadowrocket, Throne, Incy, Browser Portal)
  - /s/<tok>/portal       -> Standalone HTML portal with cached SVG QR codes & copy buttons
  - /s/<tok>/throne       -> Sing-box JSON profile for Throne (Naive + AWG 3.1 + GitHub client-routing/throne/rules.json)
  - /s/<tok>/incy         -> Structured AWG 3.1 JSON profile for Incy (+ GitHub client-routing/incy/rules.json)
  - /s/<tok>/shadowrocket -> Base64 subscription with http2:// scheme for Shadowrocket
  - /s/<tok>/awg.conf     -> Raw AmneziaWG 3.1 .conf
  - /s/<tok>/awg.vpn      -> Raw vpn:// URI for AmneziaVPN
"""

import argparse
import base64
import configparser
import datetime
import hashlib
import html
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.parse

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
PY_ROOT = os.path.dirname(SCRIPT_DIR)
if PY_ROOT not in sys.path:
    sys.path.insert(0, PY_ROOT)

from angum.routing_rules import load_client_routing_rules


def fmt_b(b: float) -> str:
    b = float(b)
    if b < 1024:
        return f"{int(b)} B"
    if b < 1048576:
        return f"{b / 1024:.2f} KiB"
    if b < 1073741824:
        return f"{b / 1048576:.2f} MiB"
    return f"{b / 1073741824:.2f} GiB"


def parse_awg_conf(conf_text: str) -> dict:
    """Parse an AmneziaWG 3.1 client .conf into structured fields."""
    if not conf_text or not conf_text.strip():
        return {}
    cp = configparser.ConfigParser(inline_comment_prefixes=("#", ";"), strict=False)
    cp.optionxform = str
    try:
        cp.read_string(conf_text)
    except Exception:
        return {}
    iface = dict(cp["Interface"]) if "Interface" in cp else {}
    peer = dict(cp["Peer"]) if "Peer" in cp else {}
    endpoint = peer.get("Endpoint", "").strip()
    host, port = "", 51820
    if ":" in endpoint:
        h_p, p_p = endpoint.rsplit(":", 1)
        host = h_p.strip("[]")
        try:
            port = int(p_p)
        except Exception:
            port = 51820
    else:
        host = endpoint

    addrs = [a.strip() for a in iface.get("Address", "").split(",") if a.strip()]
    dns_list = [d.strip() for d in iface.get("DNS", "1.1.1.1, 1.0.0.1").split(",") if d.strip()]
    allowed = [a.strip() for a in peer.get("AllowedIPs", "0.0.0.0/0").split(",") if a.strip() and ":" not in a]
    if not allowed:
        allowed = ["0.0.0.0/0"]

    obf = {}
    for k in (
        "Jc", "Jmin", "Jmax", "S1", "S2", "S3", "S4", "H1", "H2", "H3", "H4",
        "I1", "I2", "I3", "I4", "I5",
        "HeaderProtectionKey", "ContentPaddingAddition",
        "RekeyAfterTime", "RekeyTimeout", "RejectAfterTime",
        "KeepaliveTimeout", "MaxHandshakeAttempts",
        "RandomTrailers", "DisableCookies",
    ):
        v = iface.get(k, "").strip()
        if v != "":
            obf[k] = v

    try:
        mtu = int(iface.get("MTU", "1280") or 1280)
    except Exception:
        mtu = 1280

    return {
        "address": addrs,
        "private_key": iface.get("PrivateKey", "").strip(),
        "mtu": mtu,
        "dns": dns_list,
        "server_public_key": peer.get("PublicKey", "").strip(),
        "preshared_key": peer.get("PresharedKey", "").strip(),
        "endpoint": host,
        "port": port,
        "allowed_ips": allowed,
        "persistent_keepalive": peer.get("PersistentKeepalive", "20-30").strip(),
        "obfuscation": obf,
    }


def make_xray_vless_uri(
    client_name: str,
    xray_uuid: str,
    domain: str,
    port: int,
    path: str,
    mode: str = "packet-up",
    xmux_on: bool = True,
    kind: str = "direct",
    node_label: str = "",
) -> str:
    """Build bulletproof VLESS + XHTTP URI (Direct or CDN) with packet-up & xmux extra."""
    if not (xray_uuid and domain and path):
        return ""
    p = path if path.startswith("/") else "/" + path
    use_mode = "packet-up" if kind == "cdn" else (mode if mode in ("packet-up", "auto", "stream-up", "stream-one") else "packet-up")
    alpn = "h2,http/1.1" if kind == "cdn" else "h2"

    extra = {
        "xPaddingBytes": "100-1000",
        "scMaxEachPostBytes": 1000000,
        "scMinPostsIntervalMs": 30,
        "scMaxBufferedPosts": 30,
    }
    if xmux_on:
        extra["xmux"] = {
            "maxConcurrency": "16-32",
            "maxConnections": 0,
            "cMaxReuseTimes": "64-128",
            "hMaxRequestTimes": "600-900",
            "hMaxReusableSecs": "1800-3000",
        }

    params = [
        ("encryption", "none"),
        ("security", "tls"),
        ("sni", domain),
        ("fp", "chrome"),
        ("alpn", alpn),
        ("type", "xhttp"),
        ("host", domain),
        ("path", p),
        ("mode", use_mode),
        ("extra", json.dumps(extra, separators=(",", ":"))),
    ]
    q = urllib.parse.urlencode(params, safe="")
    prefix = "XHTTP-CDN" if kind == "cdn" else "XHTTP"
    lbl = f"{prefix}-{node_label}-{client_name}" if node_label else f"{prefix}-{client_name}"
    frag = urllib.parse.quote(lbl, safe="-_.")
    return f"vless://{xray_uuid}@{domain}:{int(port or 443)}?{q}#{frag}"


def make_shadowrocket_naive_uri(user: str, password: str, domain: str, port: int, label: str) -> str:
    """Shadowrocket expects http2://<base64(user:pass)>@host:port?peer=host#<label>."""
    if not (user and password and domain):
        return ""
    creds = base64.b64encode(f"{user}:{password}".encode("utf-8")).decode("ascii")
    frag = urllib.parse.quote(label or f"Naive-{user}", safe="-_.")
    return f"http2://{creds}@{domain}:{port}?peer={domain}#{frag}"


def build_throne_profile(client_name: str, nodes: list, routing_rules: dict) -> dict:
    """
    Generate Sing-box JSON profile for Throne (supports NaiveProxy + AmneziaWG 3.1 + client routing).
    Works identically for 1 local node (standalone) and N remote nodes (multi-node cluster).
    """
    outbounds = []
    node_tags = []

    for idx, node in enumerate(nodes):
        n_id = node.get("id") or f"node{idx + 1}"
        n_lbl = node.get("label") or n_id
        tag_base = re.sub(r"[^a-zA-Z0-9_-]", "-", f"{n_id}").strip("-") or f"n{idx + 1}"

        # 1. NaiveProxy outbound (HTTP/2 TLS)
        if node.get("naive_domain") and node.get("naive_user") and node.get("naive_pass"):
            tag = f"naive-{tag_base}"
            outbounds.append({
                "type": "naive",
                "tag": tag,
                "server": node["naive_domain"],
                "server_port": int(node.get("naive_port", 443) or 443),
                "username": node["naive_user"],
                "password": node["naive_pass"],
                "tls": {
                    "enabled": True,
                    "server_name": node["naive_domain"],
                },
            })
            node_tags.append(tag)

        # 2. AmneziaWG 3.1 outbound (WireGuard + AWG 3.1 extensions)
        awg = node.get("awg_parsed") or {}
        if awg.get("endpoint") and awg.get("private_key") and awg.get("server_public_key"):
            tag = f"awg-{tag_base}"
            wg_ob = {
                "type": "wireguard",
                "tag": tag,
                "server": awg["endpoint"],
                "server_port": int(awg.get("port", 51820) or 51820),
                "local_address": awg.get("address") or ["10.90.0.2/32"],
                "private_key": awg["private_key"],
                "peer_public_key": awg["server_public_key"],
                "mtu": int(awg.get("mtu", 1280) or 1280),
            }
            if awg.get("preshared_key"):
                wg_ob["pre_shared_key"] = awg["preshared_key"]
            obf = awg.get("obfuscation") or {}
            if obf:
                amnezia_ext = {}
                for int_k, json_k in (
                    ("Jc", "jc"), ("Jmin", "jmin"), ("Jmax", "jmax"),
                    ("S1", "s1"), ("S2", "s2"), ("S3", "s3"), ("S4", "s4"),
                ):
                    if int_k in obf and str(obf[int_k]).isdigit():
                        amnezia_ext[json_k] = int(obf[int_k])
                for str_k, json_k in (
                    ("H1", "h1"), ("H2", "h2"), ("H3", "h3"), ("H4", "h4"),
                    ("I1", "i1"), ("I2", "i2"), ("I3", "i3"), ("I4", "i4"), ("I5", "i5"),
                    ("HeaderProtectionKey", "header_protection_key"),
                    ("ContentPaddingAddition", "content_padding_addition"),
                    ("RandomTrailers", "random_trailers"),
                    ("DisableCookies", "disable_cookies"),
                ):
                    if str_k in obf:
                        amnezia_ext[json_k] = obf[str_k]
                if amnezia_ext:
                    wg_ob["amnezia"] = amnezia_ext
            outbounds.append(wg_ob)
            node_tags.append(tag)

    sel_members = list(node_tags)
    groups = []
    if len(node_tags) >= 2:
        groups.append({
            "type": "urltest",
            "tag": "auto",
            "outbounds": list(node_tags),
            "url": "http://www.gstatic.com/generate_204",
            "interval": "3m",
            "tolerance": 50,
        })
        sel_members = ["auto"] + sel_members

    groups.insert(0, {
        "type": "selector",
        "tag": "proxy",
        "outbounds": sel_members or ["direct"],
        "default": sel_members[0] if sel_members else "direct",
    })

    all_outbounds = groups + outbounds + [
        {"type": "direct", "tag": "direct"},
        {"type": "block", "tag": "block"},
    ]

    route_rules = list(routing_rules.get("rules") or [{"ip_is_private": True, "outbound": "direct"}])
    route_block = {
        "rules": route_rules,
        "final": str(routing_rules.get("final") or "proxy"),
        "auto_detect_interface": True,
    }
    if routing_rules.get("rule_set"):
        route_block["rule_set"] = routing_rules["rule_set"]

    return {
        "log": {"level": "warn"},
        "dns": {
            "servers": [
                {"tag": "dns-remote", "address": "https://1.1.1.1/dns-query", "detour": "proxy"},
                {"tag": "dns-direct", "address": "1.1.1.1", "detour": "direct"},
            ],
            "final": "dns-remote",
        },
        "inbounds": [
            {
                "type": "tun",
                "tag": "tun-in",
                "inet4_address": "172.19.0.1/30",
                "mtu": 1280,
                "auto_route": True,
                "strict_route": True,
                "stack": "system",
                "sniff": True,
            }
        ],
        "outbounds": all_outbounds,
        "route": route_block,
    }


def build_incy_profile(client_name: str, nodes: list, routing_rules: dict, userinfo_hdr: str) -> dict:
    """
    Generate structured AWG 3.1 + client routing subscription profile for Incy.
    Supports both 1 local node and multi-node deployments cleanly.
    """
    incy_nodes = []
    for idx, node in enumerate(nodes):
        awg = node.get("awg_parsed") or {}
        if not (awg.get("endpoint") and awg.get("private_key")):
            continue
        incy_nodes.append({
            "id": node.get("id") or f"node{idx + 1}",
            "name": node.get("label") or f"AWG - {client_name}",
            "protocol": "amneziawg-3.1",
            "endpoint": awg["endpoint"],
            "port": int(awg.get("port", 51820) or 51820),
            "address": awg.get("address") or [],
            "private_key": awg["private_key"],
            "server_public_key": awg.get("server_public_key", ""),
            "preshared_key": awg.get("preshared_key", ""),
            "mtu": int(awg.get("mtu", 1280) or 1280),
            "dns": awg.get("dns") or ["1.1.1.1", "1.0.0.1"],
            "allowed_ips": awg.get("allowed_ips") or ["0.0.0.0/0"],
            "persistent_keepalive": awg.get("persistent_keepalive", "20-30"),
            "obfuscation": awg.get("obfuscation") or {},
            "raw_conf": node.get("awg_conf_raw", ""),
            "vpn_uri": node.get("awg_vpn_uri", ""),
        })

    return {
        "schema": 1,
        "client": "incy",
        "profile_title": f"Angum - {client_name}",
        "subscription_userinfo": userinfo_hdr,
        "nodes": incy_nodes,
        "routing": {
            "mode": str(routing_rules.get("mode", "bypass_direct")),
            "direct_domains": list(routing_rules.get("direct_domains") or []),
            "proxy_domains": list(routing_rules.get("proxy_domains") or []),
            "block_domains": list(routing_rules.get("block_domains") or []),
            "direct_cidrs": list(routing_rules.get("direct_cidrs") or []),
            "proxy_cidrs": list(routing_rules.get("proxy_cidrs") or []),
            "rules": list(routing_rules.get("rules") or []),
        },
    }


def write_nginx_subs_map(map_path: str) -> bool:
    """Write http-level Nginx map for User-Agent & ?format= smart subscription routing."""
    if not map_path:
        return False
    parent = os.path.dirname(os.path.abspath(map_path))
    if not os.path.isdir(parent):
        return False
    map_conf = """# Auto-generated by Angum — Smart Subscription User-Agent Routing
map $http_user_agent $angum_ua_variant {
    default                                                     "sub.txt";
    ~*Shadowrocket                                              "shadowrocket.txt";
    ~*(Throne|NekoRay)                                          "throne.json";
    ~*Incy                                                      "incy.json";
    ~*(Karing|NekoBox|v2ray|Happ|sing-box|Clash|Mihomo|Exclave) "sub.txt";
    ~*Mozilla                                                   "portal.html";
}

map $arg_format $angum_sub_file {
    default         $angum_ua_variant;
    "raw"           "sub.txt";
    "karing"        "sub.txt";
    "shadowrocket"  "shadowrocket.txt";
    "throne"        "throne.json";
    "incy"          "incy.json";
    "portal"        "portal.html";
}
"""
    try:
        fd, tmp_p = tempfile.mkstemp(dir=parent, prefix=".angum-subs-map.tmp.")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(map_conf)
        os.chmod(tmp_p, 0o644)
        os.replace(tmp_p, map_path)
        return True
    except OSError:
        return False


class QRCache:
    """Caches generated SVG QR codes by sha256(payload) to avoid repeated qrencode forks."""

    def __init__(self, cache_path: str):
        self.cache_path = cache_path
        self.data = {}
        self.dirty = False
        if os.path.isfile(cache_path):
            try:
                with open(cache_path, "r", encoding="utf-8") as f:
                    loaded = json.load(f)
                if isinstance(loaded, dict):
                    self.data = loaded
            except Exception:
                self.data = {}
        self.used_keys = set()

    def get_svg(self, payload: str) -> str:
        if not payload or not shutil.which("qrencode"):
            return ""
        h = hashlib.sha256(payload.encode("utf-8")).hexdigest()[:24]
        self.used_keys.add(h)
        if h in self.data:
            return self.data[h]
        for args in (
            ["qrencode", "-8", "-l", "L", "-m", "2", "-t", "SVG", "--svg-path", "--inline", "-o", "-"],
            ["qrencode", "-8", "-l", "L", "-m", "2", "-t", "SVG", "-o", "-"],
        ):
            try:
                p = subprocess.run(args, input=payload.encode("utf-8"), capture_output=True, timeout=5)
                if p.returncode == 0 and p.stdout:
                    svg = p.stdout.decode("utf-8", errors="ignore")
                    idx = svg.find("<svg")
                    if idx >= 0:
                        res = svg[idx:].strip()
                        self.data[h] = res
                        self.dirty = True
                        return res
            except Exception:
                continue
        return ""

    def save(self) -> None:
        pruned = {k: v for k, v in self.data.items() if k in self.used_keys}
        if len(pruned) != len(self.data):
            self.data = pruned
            self.dirty = True
        if not self.dirty:
            return
        parent = os.path.dirname(os.path.abspath(self.cache_path))
        os.makedirs(parent, exist_ok=True)
        try:
            fd, tmp_p = tempfile.mkstemp(dir=parent, prefix=".qrcache.tmp.")
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(self.data, f, ensure_ascii=False)
            os.chmod(tmp_p, 0o600)
            os.replace(tmp_p, self.cache_path)
        except OSError:
            pass


def build_subscriptions_for_local_server(
    workdir: str,
    wg_conf: str,
    clients_dir: str,
    naive_users: str,
    of_dir: str,
    meta_path: str,
    traffic_path: str,
    subs_dir: str,
    nginx_inc: str,
    nginx_map: str,
    domain: str,
    nport: str,
    node_label: str = "",
    client_routing_dir: str = "",
    bundled_routing_dir: str = "",
    xray_conf: str = "",
    xray_domain: str = "",
    xray_cdn_domain: str = "",
    xray_path: str = "",
    xray_cdn_path: str = "",
    xray_mode: str = "packet-up",
    xray_xmux: str = "on",
) -> None:
    if workdir not in sys.path:
        sys.path.insert(0, workdir)
    try:
        from vpn_gen import parse_and_generate_link
    except Exception:
        parse_and_generate_link = None

    meta = {}
    if os.path.exists(meta_path):
        try:
            with open(meta_path, "r", encoding="utf-8") as f:
                meta = json.load(f).get("clients", {})
        except Exception:
            pass

    tr_db = {}
    if os.path.exists(traffic_path):
        try:
            with open(traffic_path, "r", encoding="utf-8") as f:
                tr_db = json.load(f).get("clients", {})
        except Exception:
            pass

    awg_paused, awg_present = set(), set()
    if os.path.exists(wg_conf):
        with open(wg_conf, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
                s = ln.strip()
                if s.startswith("# Client:"):
                    raw = s.split(":", 1)[1].strip()
                    if raw.endswith("[PAUSED]"):
                        c = raw[:-8].strip()
                        awg_present.add(c)
                        awg_paused.add(c)
                    else:
                        awg_present.add(raw)

    naive_pass, naive_paused = {}, set()
    if os.path.exists(naive_users):
        with open(naive_users, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
                s = ln.strip()
                if not s or ":" not in s:
                    continue
                u, p = s.split(":", 1)
                if u.startswith("#PAUSED#"):
                    u = u[8:]
                    naive_paused.add(u)
                if u and not u.startswith("#"):
                    naive_pass[u] = p.strip()

    of_links, of_paused = {}, set()
    if os.path.isdir(of_dir):
        for entry in os.listdir(of_dir):
            cf = os.path.join(of_dir, entry, "client.conf")
            if not os.path.isfile(cf):
                continue
            with open(cf, "r", encoding="utf-8", errors="ignore") as f:
                for ln in f:
                    if ln.strip().startswith("OPENFLUX_PAUSED=") and "1" in ln:
                        of_paused.add(entry)
            sl = os.path.join(of_dir, entry, "share.link")
            if os.path.isfile(sl):
                lnk = open(sl, "r", encoding="utf-8", errors="ignore").read().strip()
                if lnk:
                    of_links[entry] = lnk

    throne_rules = load_client_routing_rules("throne", client_routing_dir, bundled_routing_dir)
    incy_rules = load_client_routing_rules("incy", client_routing_dir, bundled_routing_dir)
    use_ua_map = write_nginx_subs_map(nginx_map)

    os.makedirs(subs_dir, exist_ok=True)
    qr_cache = QRCache(os.path.join(subs_dir, ".qr_cache.json"))

    valid_tokens = set()
    nginx_blocks = []

    all_clients = sorted(set(awg_present) | set(naive_pass.keys()) | set(of_links.keys()))
    for c in all_clients:
        m = meta.get(c, {})
        tok = str(m.get("sub_token", "") or "").strip()
        if not re.match(r"^[a-fA-F0-9]{16,64}$", tok):
            continue
        if c in awg_paused or c in naive_paused or c in of_paused:
            continue

        valid_tokens.add(tok)
        c_dir = os.path.join(subs_dir, tok)
        os.makedirs(c_dir, exist_ok=True)
        os.chmod(c_dir, 0o750)

        tr = tr_db.get(c, {})
        dl_b = int(tr.get("awg_month_dl", 0) or 0) + int(tr.get("naive_month_dl", 0) or 0) + int(tr.get("xray_month_dl", 0) or 0) + int(tr.get("of_month_dl", 0) or 0)
        ul_b = int(tr.get("awg_month_ul", 0) or 0) + int(tr.get("naive_month_ul", 0) or 0) + int(tr.get("xray_month_ul", 0) or 0) + int(tr.get("of_month_ul", 0) or 0)
        limit_gb = float(m.get("limit_gb", 0) or 0)
        total_b = int(limit_gb * 1073741824) if limit_gb > 0 else 0
        exp_date = str(m.get("expire_date", "") or "").strip()
        exp_unix = 0
        if re.match(r"^\d{4}-\d{2}-\d{2}$", exp_date):
            try:
                dt = datetime.datetime.strptime(exp_date + " 23:59:59", "%Y-%m-%d %H:%M:%S")
                exp_unix = int(dt.timestamp())
            except Exception:
                exp_unix = 0

        title_b64 = base64.b64encode(f"Angum - {c}".encode("utf-8")).decode("ascii")
        userinfo_parts = [f"upload={ul_b}", f"download={dl_b}"]
        if total_b > 0:
            userinfo_parts.append(f"total={total_b}")
        if exp_unix > 0:
            userinfo_parts.append(f"expire={exp_unix}")
        userinfo_hdr = "; ".join(userinfo_parts)

        sub_url = f"https://{domain}/s/{tok}"
        throne_url = f"https://{domain}/s/{tok}/throne"
        incy_url = f"https://{domain}/s/{tok}/incy"
        sr_url = f"https://{domain}/s/{tok}/shadowrocket"
        awg_dl_url = f"https://{domain}/s/{tok}/awg.conf"

        n_pass = naive_pass.get(c, "")
        naive_label = f"Naive-{node_label}-{c}" if node_label else f"Naive-{c}"
        naive_uri = f"naive+https://{c}:{n_pass}@{domain}:{nport}?padding=true#{urllib.parse.quote(naive_label, safe='-_')}" if n_pass else ""
        sr_naive_uri = make_shadowrocket_naive_uri(c, n_pass, domain, int(nport or 443), naive_label) if n_pass else ""

        xr_active = bool(xray_conf and os.path.isfile(xray_conf) and xray_domain and xray_path)
        xr_uuid = str(m.get("xray_uuid", "") or "").strip() if xr_active else ""
        xmux_bool = str(xray_xmux or "on").lower() not in ("off", "0", "false", "no")
        xray_direct_uri = make_xray_vless_uri(
            c, xr_uuid, xray_domain, int(nport or 443), xray_path,
            mode=xray_mode, xmux_on=xmux_bool, kind="direct", node_label=node_label,
        ) if xr_uuid else ""
        xray_cdn_uri = make_xray_vless_uri(
            c, xr_uuid, xray_cdn_domain, 443, xray_cdn_path,
            mode="packet-up", xmux_on=xmux_bool, kind="cdn", node_label=node_label,
        ) if (xr_uuid and xray_cdn_domain and xray_cdn_path) else ""

        awg_conf_path = os.path.join(clients_dir, f"{c}.conf")
        awg_uri = ""
        raw_awg = ""
        awg_parsed = {}
        has_awg_conf = False
        if os.path.isfile(awg_conf_path):
            has_awg_conf = True
            with open(awg_conf_path, "r", encoding="utf-8", errors="ignore") as f:
                raw_awg = f.read()
            awg_parsed = parse_awg_conf(raw_awg)
            with open(os.path.join(c_dir, "awg.conf"), "w", encoding="utf-8") as f:
                f.write(raw_awg)
            os.chmod(os.path.join(c_dir, "awg.conf"), 0o640)
            if parse_and_generate_link:
                try:
                    awg_uri = parse_and_generate_link(raw_awg, c) or ""
                except Exception:
                    awg_uri = ""

        of_uri = of_links.get(c, "")

        if awg_uri:
            with open(os.path.join(c_dir, "awg.vpn"), "w", encoding="utf-8") as f:
                f.write(awg_uri + "\n")
            os.chmod(os.path.join(c_dir, "awg.vpn"), 0o640)

        # Clean legacy singbox.json if left from older versions
        old_sb_file = os.path.join(c_dir, "singbox.json")
        if os.path.exists(old_sb_file):
            try:
                os.remove(old_sb_file)
            except OSError:
                pass

        # Normalized multi-node list (1 local node in standalone; N nodes in Stage 2 Master)
        nodes_list = [{
            "id": "local",
            "label": node_label or domain,
            "naive_domain": domain if n_pass else "",
            "naive_port": int(nport or 443),
            "naive_user": c if n_pass else "",
            "naive_pass": n_pass,
            "naive_uri": naive_uri,
            "awg_conf_raw": raw_awg,
            "awg_parsed": awg_parsed,
            "awg_vpn_uri": awg_uri,
            "xray_direct_uri": xray_direct_uri,
            "xray_cdn_uri": xray_cdn_uri,
        }]

        # 1. Universal Base64 sub.txt (Karing / v2rayN / Happ / v2rayNG / NekoBox)
        sub_lines = [u for u in (naive_uri, xray_direct_uri, xray_cdn_uri, awg_uri) if u]
        sub_b64 = base64.b64encode(("\n".join(sub_lines) + ("\n" if sub_lines else "")).encode("utf-8")).decode("ascii")
        with open(os.path.join(c_dir, "sub.txt"), "w", encoding="utf-8") as f:
            f.write(sub_b64)
        os.chmod(os.path.join(c_dir, "sub.txt"), 0o640)

        # 2. Shadowrocket Base64 shadowrocket.txt (http2:// + VLESS XHTTP)
        sr_lines = [u for u in (sr_naive_uri, xray_direct_uri, xray_cdn_uri) if u]
        sr_b64 = base64.b64encode(("\n".join(sr_lines) + ("\n" if sr_lines else "")).encode("utf-8")).decode("ascii")
        with open(os.path.join(c_dir, "shadowrocket.txt"), "w", encoding="utf-8") as f:
            f.write(sr_b64)
        os.chmod(os.path.join(c_dir, "shadowrocket.txt"), 0o640)

        # 3. Throne Sing-box JSON (Naive + AWG 3.1 + client-routing/throne/rules.json)
        throne_obj = build_throne_profile(c, nodes_list, throne_rules)
        with open(os.path.join(c_dir, "throne.json"), "w", encoding="utf-8") as f:
            json.dump(throne_obj, f, indent=2, ensure_ascii=False)
            f.write("\n")
        os.chmod(os.path.join(c_dir, "throne.json"), 0o640)

        # 4. Incy AWG 3.1 + routing JSON (client-routing/incy/rules.json)
        incy_obj = build_incy_profile(c, nodes_list, incy_rules, userinfo_hdr)
        with open(os.path.join(c_dir, "incy.json"), "w", encoding="utf-8") as f:
            json.dump(incy_obj, f, indent=2, ensure_ascii=False)
            f.write("\n")
        os.chmod(os.path.join(c_dir, "incy.json"), 0o640)

        # 5. Web Portal HTML
        def qr_block(qid: str, svg_str: str, caption: str, open_by_default: bool = False) -> str:
            if not svg_str:
                return ""
            cls = "qr-box open" if open_by_default else "qr-box"
            return (
                f'<div id="{qid}" class="{cls}">'
                f'<div class="qr-inner">{svg_str}</div>'
                f'<div class="qr-cap">{html.escape(caption)}</div>'
                f'</div>'
            )

        karing_deep = "karing://install-config?url=" + urllib.parse.quote(sub_url, safe="")
        lim_txt = f"{fmt_b(dl_b + ul_b)} / {limit_gb:g} GiB" if limit_gb > 0 else f"{fmt_b(dl_b + ul_b)} / Unlimited"
        exp_txt = exp_date if exp_date else "No expiration"

        cards = []
        if sub_lines:
            sub_qr = qr_cache.get_svg(sub_url)
            sub_qr_btn = '<button class="btn" onclick="tqr(\'qr-sub\')">QR Code</button>' if sub_qr else ""
            cards.append(f"""<div class="card">
              <h3>Unified Subscription (Karing / Throne / Incy / Shadowrocket)</h3>
              <p class="muted">Auto-detects client app by User-Agent (or use dedicated format links below).</p>
              <div class="row">
                <a class="btn primary" href="{html.escape(karing_deep)}">Open in Karing</a>
                <button class="btn" data-copy="{html.escape(sub_url, quote=True)}" data-msg="Subscription URL copied" onclick="cpBtn(this)">Copy Subscription URL</button>
                {sub_qr_btn}
              </div>
              <div class="row">
                <button class="btn" data-copy="{html.escape(throne_url, quote=True)}" data-msg="Throne URL copied" onclick="cpBtn(this)">Throne (JSON)</button>
                <button class="btn" data-copy="{html.escape(incy_url, quote=True)}" data-msg="Incy URL copied" onclick="cpBtn(this)">Incy (AWG + Rules)</button>
                <button class="btn" data-copy="{html.escape(sr_url, quote=True)}" data-msg="Shadowrocket URL copied" onclick="cpBtn(this)">Shadowrocket</button>
              </div>
              <code class="box">{html.escape(sub_url)}</code>
              {qr_block("qr-sub", sub_qr, "Scan in Karing / Throne / Incy / Shadowrocket", open_by_default=True)}
            </div>""")
        if naive_uri:
            naive_qr = qr_cache.get_svg(naive_uri)
            naive_qr_btn = '<button class="btn" onclick="tqr(\'qr-naive\')">QR Code</button>' if naive_qr else ""
            cards.append(f"""<div class="card">
              <h3>NaiveProxy Direct Link (HTTP/2 TCP 443)</h3>
              <div class="row">
                <button class="btn" data-copy="{html.escape(naive_uri, quote=True)}" data-msg="NaiveProxy link copied" onclick="cpBtn(this)">Copy naive+https://</button>
                {naive_qr_btn}
              </div>
              <code class="box">{html.escape(naive_uri)}</code>
              {qr_block("qr-naive", naive_qr, "NaiveProxy (naive+https://)")}
            </div>""")
        if awg_uri or has_awg_conf:
            awg_btns = []
            awg_qrs = []
            if awg_uri:
                awg_btns.append(f"""<button class="btn primary" data-copy="{html.escape(awg_uri, quote=True)}" data-msg="AmneziaVPN link copied" onclick="cpBtn(this)">Copy vpn:// (AmneziaVPN)</button>""")
                awg_vpn_qr = qr_cache.get_svg(awg_uri)
                if awg_vpn_qr:
                    awg_btns.append('<button class="btn" onclick="tqr(\'qr-awg-vpn\')">QR (vpn://)</button>')
                    awg_qrs.append(qr_block("qr-awg-vpn", awg_vpn_qr, "AmneziaVPN / NekoBox (vpn://)"))
            if has_awg_conf:
                awg_btns.append(f"""<a class="btn" href="{html.escape(awg_dl_url)}" download="{html.escape(c)}.conf">Download .conf (AmneziaWG)</a>""")
                awg_conf_qr = qr_cache.get_svg(raw_awg)
                if awg_conf_qr:
                    awg_btns.append('<button class="btn" onclick="tqr(\'qr-awg-conf\')">QR (.conf)</button>')
                    awg_qrs.append(qr_block("qr-awg-conf", awg_conf_qr, "AmneziaWG App (.conf)"))
            awg_box = f'<code class="box">{html.escape(awg_uri)}</code>' if awg_uri else ""
            cards.append(f"""<div class="card">
              <h3>AmneziaWG 3.1 (UDP Obfuscated)</h3>
              <p class="muted">Use AmneziaVPN (vpn://) or AmneziaWG (.conf).</p>
              <div class="row">{''.join(awg_btns)}</div>
              {awg_box}
              {''.join(awg_qrs)}
            </div>""")
        if xray_direct_uri or xray_cdn_uri:
            xr_btns = []
            xr_boxes = []
            xr_qrs = []
            if xray_direct_uri:
                xr_btns.append(f"""<button class="btn primary" data-copy="{html.escape(xray_direct_uri, quote=True)}" data-msg="VLESS XHTTP Direct copied" onclick="cpBtn(this)">Copy XHTTP Direct</button>""")
                xr_d_qr = qr_cache.get_svg(xray_direct_uri)
                if xr_d_qr:
                    xr_btns.append('<button class="btn" onclick="tqr(\'qr-xray-d\')">QR (Direct)</button>')
                    xr_qrs.append(qr_block("qr-xray-d", xr_d_qr, "VLESS XHTTP Direct (Happ / v2rayNG / Karing / Throne)"))
                xr_boxes.append(f'<code class="box">{html.escape(xray_direct_uri)}</code>')
            if xray_cdn_uri:
                xr_btns.append(f"""<button class="btn" data-copy="{html.escape(xray_cdn_uri, quote=True)}" data-msg="VLESS XHTTP CDN copied" onclick="cpBtn(this)">Copy XHTTP CDN</button>""")
                xr_c_qr = qr_cache.get_svg(xray_cdn_uri)
                if xr_c_qr:
                    xr_btns.append('<button class="btn" onclick="tqr(\'qr-xray-c\')">QR (CDN)</button>')
                    xr_qrs.append(qr_block("qr-xray-c", xr_c_qr, "VLESS XHTTP via CDN"))
                xr_boxes.append(f'<code class="box">{html.escape(xray_cdn_uri)}</code>')
            cards.append(f"""<div class="card">
              <h3>Xray VLESS + XHTTP (Happ / v2rayNG / Karing / Throne)</h3>
              <p class="muted">packet-up + xmux over TLS :443.</p>
              <div class="row">{''.join(xr_btns)}</div>
              {''.join(xr_boxes)}
              {''.join(xr_qrs)}
            </div>""")
        if of_uri:
            of_qr = qr_cache.get_svg(of_uri)
            of_qr_btn = '<button class="btn" onclick="tqr(\'qr-of\')">QR Code</button>' if of_qr else ""
            cards.append(f"""<div class="card">
              <h3>OpenFlux (Whitelist Reserve)</h3>
              <div class="row">
                <button class="btn" data-copy="{html.escape(of_uri, quote=True)}" data-msg="OpenFlux link copied" onclick="cpBtn(this)">Copy openflux://</button>
                {of_qr_btn}
              </div>
              <code class="box">{html.escape(of_uri)}</code>
              {qr_block("qr-of", of_qr, "OpenFlux (openflux://)")}
            </div>""")

        portal_tpl = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">
<title>Profile — __CLIENT__</title>
<style>
:root{--bg:#0b0f19;--card:#121826;--bd:rgba(148,163,184,.18);--tx:#f1f5f9;--mt:#94a3b8;--ac:#38bdf8;}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--tx);font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;padding:24px 16px}
.wrap{max-width:680px;margin:0 auto;display:flex;flex-direction:column;gap:14px}
.card{background:var(--card);border:1px solid var(--bd);border-radius:16px;padding:18px}
h1{margin:0 0 6px;font-size:1.35rem}h3{margin:0 0 8px;font-size:1rem}.muted{color:var(--mt);font-size:.85rem;margin:0 0 12px}
.meta{display:flex;flex-wrap:wrap;gap:10px;font-size:.84rem;color:var(--mt)}.pill{padding:4px 10px;border-radius:999px;background:rgba(56,189,248,.12);color:var(--ac);font-weight:600}
.row{display:flex;flex-wrap:wrap;gap:8px;margin-top:8px}
.btn{display:inline-flex;align-items:center;padding:9px 14px;border-radius:10px;border:1px solid var(--bd);background:#1e293b;color:var(--tx);font-size:.85rem;font-weight:600;text-decoration:none;cursor:pointer}
.btn.primary{background:var(--ac);color:#0b0f19;border-color:var(--ac)}
.box{display:block;margin-top:10px;padding:10px;border-radius:10px;background:#090d16;border:1px solid var(--bd);font-family:ui-monospace,monospace;font-size:.76rem;word-break:break-all;color:#cbd5e1}
.qr-box{display:none;margin-top:12px;text-align:center}
.qr-box.open{display:block}
.qr-inner{display:inline-block;background:#fff;padding:12px;border-radius:12px;line-height:0;max-width:100%}
.qr-inner svg{display:block;width:220px;height:220px;max-width:100%;height:auto}
.qr-cap{margin-top:6px;font-size:.78rem;color:var(--mt)}
#t{position:fixed;bottom:18px;right:18px;background:#0f172a;border:1px solid var(--ac);color:#e0f2fe;padding:10px 14px;border-radius:10px;font-size:.85rem;display:none}
</style>
</head>
<body>
<div class="wrap">
  <div class="card">
    <h1>Profile: __CLIENT__</h1>
    <div class="meta">
      <span class="pill">Traffic: __LIM__</span>
      <span class="pill">Expires: __EXP__</span>
    </div>
  </div>
  __CARDS__
</div>
<div id="t"></div>
<script>
function cp(s,m){if(navigator.clipboard&&navigator.clipboard.writeText){navigator.clipboard.writeText(s).then(()=>ok(m)).catch(()=>fbCp(s,m));}else{fbCp(s,m);}}
function fbCp(s,m){var ta=document.createElement('textarea');ta.value=s;ta.style.position='fixed';ta.style.opacity='0';document.body.appendChild(ta);ta.select();try{document.execCommand('copy');}catch(e){}document.body.removeChild(ta);ok(m);}
function cpBtn(el){cp(el.getAttribute('data-copy')||'',el.getAttribute('data-msg')||'Copied');}
function ok(m){var e=document.getElementById('t');e.textContent=m;e.style.display='block';clearTimeout(window._tt);window._tt=setTimeout(()=>e.style.display='none',2600);}
function tqr(id){var el=document.getElementById(id);if(el)el.classList.toggle('open');}
</script>
</body></html>
"""
        portal_html = (
            portal_tpl
            .replace("__CLIENT__", html.escape(c))
            .replace("__LIM__", html.escape(lim_txt))
            .replace("__EXP__", html.escape(exp_txt))
            .replace("__CARDS__", "".join(cards))
        )
        with open(os.path.join(c_dir, "portal.html"), "w", encoding="utf-8") as f:
            f.write(portal_html)
        os.chmod(os.path.join(c_dir, "portal.html"), 0o640)

        common_hdrs = (
            f"    add_header Profile-Title \"base64:{title_b64}\" always;\n"
            f"    add_header Profile-Update-Interval \"12\" always;\n"
            f"    add_header Subscription-Userinfo \"{userinfo_hdr}\" always;\n"
            f"    add_header Cache-Control \"no-store\" always;\n"
        )
        if use_ua_map:
            main_loc = (
                f"location = /s/{tok} {{\n"
                f"    root {c_dir};\n"
                f"    types {{ text/plain txt; application/json json; text/html html; }}\n"
                f"    default_type text/plain;\n"
                f"    charset utf-8;\n"
                f"{common_hdrs}"
                f"    try_files /$angum_sub_file /sub.txt =404;\n"
                f"}}"
            )
        else:
            main_loc = (
                f"location = /s/{tok} {{\n"
                f"    default_type text/plain;\n"
                f"    add_header Content-Type \"text/plain; charset=utf-8\" always;\n"
                f"{common_hdrs}"
                f"    alias {c_dir}/sub.txt;\n"
                f"}}"
            )

        nginx_blocks.append(
            f"{main_loc}\n"
            f"location = /s/{tok}/portal {{\n"
            f"    default_type text/html;\n"
            f"    add_header Cache-Control \"no-store\" always;\n"
            f"    alias {c_dir}/portal.html;\n"
            f"}}\n"
            f"location = /s/{tok}/throne {{\n"
            f"    default_type application/json;\n"
            f"    add_header Content-Type \"application/json; charset=utf-8\" always;\n"
            f"{common_hdrs}"
            f"    alias {c_dir}/throne.json;\n"
            f"}}\n"
            f"location = /s/{tok}/incy {{\n"
            f"    default_type application/json;\n"
            f"    add_header Content-Type \"application/json; charset=utf-8\" always;\n"
            f"{common_hdrs}"
            f"    alias {c_dir}/incy.json;\n"
            f"}}\n"
            f"location = /s/{tok}/shadowrocket {{\n"
            f"    default_type text/plain;\n"
            f"    add_header Content-Type \"text/plain; charset=utf-8\" always;\n"
            f"{common_hdrs}"
            f"    alias {c_dir}/shadowrocket.txt;\n"
            f"}}"
        )
        if has_awg_conf:
            nginx_blocks.append(
                f"location = /s/{tok}/awg.conf {{\n"
                f"    default_type application/octet-stream;\n"
                f"    add_header Content-Disposition 'attachment; filename=\"{c}.conf\"' always;\n"
                f"    add_header Cache-Control \"no-store\" always;\n"
                f"    alias {c_dir}/awg.conf;\n"
                f"}}"
            )
        if awg_uri:
            nginx_blocks.append(
                f"location = /s/{tok}/awg.vpn {{\n"
                f"    default_type text/plain;\n"
                f"    add_header Content-Type \"text/plain; charset=utf-8\" always;\n"
                f"    add_header Cache-Control \"no-store\" always;\n"
                f"    alias {c_dir}/awg.vpn;\n"
                f"}}"
            )

    if os.path.isdir(subs_dir):
        for existing in os.listdir(subs_dir):
            if existing == ".qr_cache.json":
                continue
            if existing not in valid_tokens:
                shutil.rmtree(os.path.join(subs_dir, existing), ignore_errors=True)

    qr_cache.save()

    tmp_inc = f"{nginx_inc}.tmp.{os.getpid()}"
    with open(tmp_inc, "w", encoding="utf-8") as f:
        f.write("# Auto-generated by Angum — Unified Subscriptions\n")
        f.write("\n".join(nginx_blocks) + ("\n" if nginx_blocks else ""))
    os.chmod(tmp_inc, 0o640)
    os.replace(tmp_inc, nginx_inc)


def main() -> int:
    parser = argparse.ArgumentParser(description="Angum Subscription Builder")
    parser.add_argument("--workdir", required=True)
    parser.add_argument("--wg-conf", required=True)
    parser.add_argument("--clients-dir", required=True)
    parser.add_argument("--naive-users", required=True)
    parser.add_argument("--of-dir", required=True)
    parser.add_argument("--meta", required=True)
    parser.add_argument("--traffic", required=True)
    parser.add_argument("--subs-dir", required=True)
    parser.add_argument("--nginx-inc", required=True)
    parser.add_argument("--nginx-map", default="")
    parser.add_argument("--domain", required=True)
    parser.add_argument("--port", default="443")
    parser.add_argument("--node-label", default="")
    parser.add_argument("--client-routing-dir", default="")
    parser.add_argument("--bundled-routing-dir", default="")
    parser.add_argument("--xray-conf", default="")
    parser.add_argument("--xray-domain", default="")
    parser.add_argument("--xray-cdn-domain", default="")
    parser.add_argument("--xray-path", default="")
    parser.add_argument("--xray-cdn-path", default="")
    parser.add_argument("--xray-mode", default="packet-up")
    parser.add_argument("--xray-xmux", default="on")
    args = parser.parse_args()

    build_subscriptions_for_local_server(
        workdir=args.workdir,
        wg_conf=args.wg_conf,
        clients_dir=args.clients_dir,
        naive_users=args.naive_users,
        of_dir=args.of_dir,
        meta_path=args.meta,
        traffic_path=args.traffic,
        subs_dir=args.subs_dir,
        nginx_inc=args.nginx_inc,
        nginx_map=args.nginx_map,
        domain=args.domain,
        nport=args.port,
        node_label=args.node_label,
        client_routing_dir=args.client_routing_dir,
        bundled_routing_dir=args.bundled_routing_dir,
        xray_conf=args.xray_conf,
        xray_domain=args.xray_domain,
        xray_cdn_domain=args.xray_cdn_domain,
        xray_path=args.xray_path,
        xray_cdn_path=args.xray_cdn_path,
        xray_mode=args.xray_mode,
        xray_xmux=args.xray_xmux,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
