#!/usr/bin/env python3
"""
Angum Multi-Node & User-Agent-Aware Subscription Builder (v4.10.5).
Builds per-client static subscription artifacts served by Nginx:
  - /s/<tok>              -> Auto-selected by User-Agent / ?format= (Karing, Throne, Incy, Browser Portal)
  - /s/<tok>/portal       -> Standalone HTML portal styled to match decoy palette with cached SVG QR codes
  - /s/<tok>/throne       -> Base64 URI subscription for Throne (Naive + Xray XHTTP + AWG 3.1 + `routing` header)
  - /s/<tok>/incy         -> Base64 URI subscription for Incy (VLESS XHTTP + AmneziaWG 3.1 amneziawg://)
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
try:
    from decoy_personalize import generate_palette as _decoy_generate_palette
except Exception:
    _decoy_generate_palette = None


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


def format_node_tag(
    proto: str,
    country: str = "",
    domain: str = "",
    fallback_host: str = "",
    dup_index: int = 0,
) -> str:
    """
    Format server tag in subscriptions:
      - With domain & country:  "Naive - Latvia - angum.top"
      - With domain only:       "Naive - angum.top"
      - Without domain (AWG):   "AWG - Latvia" or "AWG - 9.9.9.9"
      - Duplicate / multi-node: appends " - 2" (when dup_index >= 2)
    """
    c_s = (country or "").strip()
    d_s = (domain or "").strip()
    h_s = (fallback_host or "").strip()
    parts = [proto]
    if c_s and d_s and c_s.lower() != d_s.lower():
        parts.extend([c_s, d_s])
    elif c_s:
        parts.append(c_s)
    elif d_s:
        parts.append(d_s)
    elif h_s:
        parts.append(h_s)
    if dup_index and int(dup_index) >= 2:
        parts.append(str(int(dup_index)))
    return " - ".join(parts)


def assign_node_dup_indices(nodes: list) -> list:
    """For multi-node lists where servers share identical (country, domain/host), assign 1-based dup indices (0 if unique, >=1 if duplicated)."""
    from collections import Counter
    keys = []
    for n in nodes:
        c_s = (n.get("country_label") or "").strip().lower()
        d_s = (n.get("naive_domain") or n.get("xray_domain") or "").strip().lower()
        h_s = ((n.get("awg_parsed") or {}).get("endpoint") or "").strip().lower()
        keys.append((c_s, d_s or h_s))
    cnts = Counter(keys)
    seen = Counter()
    out = []
    for k in keys:
        if cnts[k] > 1:
            seen[k] += 1
            out.append(seen[k])
        else:
            out.append(0)
    return out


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
    fp: str = "chrome",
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
        ("fp", fp if fp in ("chrome", "firefox", "safari", "ios", "edge", "randomized") else "chrome"),
        ("alpn", alpn),
        ("type", "xhttp"),
        ("host", domain),
        ("path", p),
        ("mode", use_mode),
        ("extra", json.dumps(extra, separators=(",", ":"))),
    ]
    q = urllib.parse.urlencode(params, safe="")
    prefix = "XHTTP CDN" if kind == "cdn" else "XHTTP"
    lbl = format_node_tag(prefix, country=node_label, domain=domain)
    frag = urllib.parse.quote(lbl, safe="-_.")
    return f"vless://{xray_uuid}@{domain}:{int(port or 443)}?{q}#{frag}"


def make_incy_awg_uri(raw_awg_conf: str, label: str) -> str:
    """Build amneziawg://<url-safe-base64(.conf)>#<label> URI for Incy subscription import."""
    raw = (raw_awg_conf or "").strip()
    if not raw:
        return ""
    b64 = base64.urlsafe_b64encode((raw + "\n").encode("utf-8")).decode("ascii").rstrip("=")
    frag = urllib.parse.quote(label or "AWG", safe="-_.")
    return f"amneziawg://{b64}#{frag}"


def build_incy_sub_lines(client_name: str, nodes: list) -> list:
    """Build URI lines supported by Incy (VLESS XHTTP Direct/CDN + AmneziaWG 3.1)."""
    lines = []
    dup_idxs = assign_node_dup_indices(nodes)
    for idx, node in enumerate(nodes):
        if node.get("xray_direct_uri"):
            lines.append(node["xray_direct_uri"])
        if node.get("xray_cdn_uri"):
            lines.append(node["xray_cdn_uri"])
        raw_awg = node.get("awg_conf_raw", "")
        if raw_awg:
            awg_ep = ((node.get("awg_parsed") or {}).get("endpoint") or "").strip()
            c_lbl = (node.get("country_label") or "").strip()
            n_dom = (node.get("naive_domain") or node.get("xray_domain") or "").strip()
            d_idx = dup_idxs[idx] if dup_idxs[idx] >= 2 else 0
            lbl = format_node_tag("AWG", country=c_lbl, domain=n_dom, fallback_host=awg_ep or f"node{idx + 1}", dup_index=d_idx)
            awg_u = make_incy_awg_uri(raw_awg, lbl)
            if awg_u:
                lines.append(awg_u)
    return lines


def build_throne_routing_header(routing_rules: dict) -> str:
    """
    Build official `routing` HTTP response header (`happ://routing/onadd/<base64>`)
    supported natively by Throne & Happ so client-side routing rules are synced on subscription update
    without forcing Throne into sing-box-only JSON mode (which rejects Xray XHTTP).
    """
    direct_sites = []
    direct_ips = []
    proxy_sites = []
    proxy_ips = []
    block_sites = []
    block_ips = []

    def _add_unique(dst_list: list, items) -> None:
        if isinstance(items, str):
            items = [items]
        for it in (items or []):
            s = str(it or "").strip()
            if s and s not in dst_list:
                dst_list.append(s)

    for rule in (routing_rules or {}).get("rules") or []:
        if not isinstance(rule, dict):
            continue
        ob = str(rule.get("outbound") or "").strip().lower()
        if ob == "direct":
            s_tgt, ip_tgt = direct_sites, direct_ips
        elif ob == "proxy":
            s_tgt, ip_tgt = proxy_sites, proxy_ips
        elif ob == "block":
            s_tgt, ip_tgt = block_sites, block_ips
        else:
            continue

        if rule.get("ip_is_private"):
            _add_unique(ip_tgt, ["geoip:private", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"])
        _add_unique(ip_tgt, rule.get("ip_cidr"))
        _add_unique(s_tgt, rule.get("domain"))
        for d in (rule.get("domain_suffix") or []):
            ds = str(d or "").strip().lstrip(".")
            if ds:
                _add_unique(s_tgt, f"domain:{ds}" if ":" not in ds else ds)
        for rs in (rule.get("rule_set") or []):
            r_str = str(rs or "").strip()
            if r_str.startswith("geosite-"):
                _add_unique(s_tgt, "geosite:" + r_str[8:])
            elif r_str.startswith("geoip-"):
                _add_unique(ip_tgt, "geoip:" + r_str[6:])

    if not direct_ips:
        direct_ips = ["geoip:private", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]

    final_ob = str((routing_rules or {}).get("final") or "proxy").strip().lower()
    payload = {
        "Name": "Angum",
        "GlobalProxy": "true" if final_ob != "direct" else "false",
        "RemoteDNSType": "DoH",
        "RemoteDNSDomain": "https://1.1.1.1/dns-query",
        "RemoteDNSIP": "1.1.1.1",
        "DomesticDNSType": "UDP",
        "DomesticDNSDomain": "1.1.1.1",
        "DomesticDNSIP": "1.1.1.1",
        "DirectSites": direct_sites,
        "DirectIp": direct_ips,
        "ProxySites": proxy_sites,
        "ProxyIp": proxy_ips,
        "BlockSites": block_sites,
        "BlockIp": block_ips,
        "DomainStrategy": "IPIfNonMatch",
    }
    raw_b64 = base64.b64encode(json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")).decode("ascii")
    return f"happ://routing/onadd/{raw_b64}"


def _render_app_redirect_html(app_name: str, deep_url: str, portal_url: str, pal: dict) -> str:
    """Generate a lightweight HTTPS redirect page so Telegram inline URL buttons launch VPN apps directly."""
    bg = pal.get("bg_950", "#090706")
    card = pal.get("bg_800", "#1a1512")
    ac = pal.get("a500", "#f59e0b")
    btn_fg = pal.get("btn_fg", "#090b0f")
    esc_app = html.escape(app_name)
    esc_deep = html.escape(deep_url, quote=True)
    esc_portal = html.escape(portal_url, quote=True)
    js_deep = json.dumps(deep_url)
    return (
        f'<!DOCTYPE html><html lang="ru"><head><meta charset="UTF-8">'
        f'<meta name="viewport" content="width=device-width,initial-scale=1">'
        f'<meta name="robots" content="noindex,nofollow">'
        f'<meta http-equiv="refresh" content="0;url={esc_deep}">'
        f'<title>Open in {esc_app}</title>'
        f'<style>body{{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:{bg};color:#f5f5f4;font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;padding:20px}}'
        f'.c{{max-width:420px;width:100%;background:{card};border:1px solid rgba(255,255,255,.12);border-radius:16px;padding:22px;text-align:center}}'
        f'.b{{display:inline-block;margin-top:14px;padding:11px 18px;border-radius:10px;background:{ac};color:{btn_fg};font-weight:700;text-decoration:none}}'
        f'.s{{display:block;margin-top:12px;color:#a8a29e;font-size:.86rem;text-decoration:none}}</style>'
        f'</head><body><div class="c">'
        f'<h2>Открытие {esc_app}...</h2>'
        f'<p style="color:#a8a29e;font-size:.9rem">Если приложение не открылось автоматически, нажмите кнопку ниже:</p>'
        f'<a class="b" href="{esc_deep}">Открыть в {esc_app}</a>'
        f'<a class="s" href="{esc_portal}">Перейти к веб-карточке профиля</a>'
        f'</div><script>try{{window.location.replace({js_deep});}}catch(e){{window.location.href={js_deep};}}</script>'
        f'</body></html>\n'
    )


def write_nginx_subs_map(map_path: str) -> bool:
    """Write http-level Nginx map for User-Agent & ?format= smart subscription routing."""
    if not map_path:
        return False
    parent = os.path.dirname(os.path.abspath(map_path))
    if not os.path.isdir(parent):
        return False
    map_conf = """# Auto-generated by Angum — Smart Subscription User-Agent Routing & Rate-Limit
limit_req_zone $binary_remote_addr zone=angum_subs:10m rate=15r/m;

map $http_user_agent $angum_ua_variant {
    default                                                                    "sub.txt";
    ~*Incy                                                                     "incy.txt";
    ~*(Throne|NekoRay|Karing|NekoBox|v2ray|Happ|sing-box|Clash|Mihomo|Exclave) "sub.txt";
    ~*Mozilla                                                                  "portal.html";
}

map $arg_format $angum_sub_file {
    default         $angum_ua_variant;
    "raw"           "sub.txt";
    "karing"        "sub.txt";
    "throne"        "sub.txt";
    "incy"          "incy.txt";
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
    xray_fp: str = "chrome",
    xray_xmux: str = "on",
    server_country: str = "",
    bot_username: str = "",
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

    xray_present = set()
    if xray_conf and os.path.isfile(xray_conf):
        try:
            xcfg = json.load(open(xray_conf, "r", encoding="utf-8"))
            for inb in xcfg.get("inbounds", []):
                for xcl in (inb.get("settings") or {}).get("clients", []) or []:
                    em = str(xcl.get("email", "") or "").strip()
                    if em:
                        xray_present.add(em)
        except Exception:
            pass

    throne_rules = load_client_routing_rules("throne", client_routing_dir, bundled_routing_dir)
    routing_hdr = build_throne_routing_header(throne_rules)
    use_ua_map = write_nginx_subs_map(nginx_map)

    os.makedirs(subs_dir, exist_ok=True)
    qr_cache = QRCache(os.path.join(subs_dir, ".qr_cache.json"))

    valid_tokens = set()
    nginx_blocks = []

    import time as _time
    now_ts = int(_time.time())
    eff_country = (node_label or "").strip() or (server_country or "").strip()

    def _portal_pause_ru(rsn: str, resume_at: int) -> str:
        r = str(rsn or "").strip()
        if r == "sharing" or r.startswith("sharing:"):
            rem = int(resume_at or 0) - now_ts
            if rem > 60:
                return f"лимит устройств (авто-снятие через ~{max(1, (rem + 59) // 60)} мин)"
            return "лимит устройств"
        if r == "quota":
            return "исчерпана месячная квота"
        if r == "expired":
            return "истёк срок действия"
        return r

    all_clients = sorted(set(awg_present) | set(naive_pass.keys()) | set(of_links.keys()) | xray_present)
    for c in all_clients:
        m = meta.get(c, {})
        tok = str(m.get("sub_token", "") or "").strip()
        if not re.match(r"^[a-fA-F0-9]{16,64}$", tok):
            continue
        is_paused = (c in awg_paused or c in naive_paused or c in of_paused)

        valid_tokens.add(tok)
        c_dir = os.path.join(subs_dir, tok)
        os.makedirs(c_dir, exist_ok=True)
        os.chmod(c_dir, 0o750)

        tr = tr_db.get(c, {})
        dl_b = int(tr.get("awg_month_dl", 0) or 0) + int(tr.get("naive_month_dl", 0) or 0) + int(tr.get("xray_month_dl", 0) or 0) + int(tr.get("of_month_dl", 0) or 0)
        ul_b = int(tr.get("awg_month_ul", 0) or 0) + int(tr.get("naive_month_ul", 0) or 0) + int(tr.get("xray_month_ul", 0) or 0) + int(tr.get("of_month_ul", 0) or 0)
        tot_b = dl_b + ul_b
        last_seen = int(tr.get("last_seen", 0) or 0)
        is_online = (not is_paused) and last_seen > 0 and (now_ts - last_seen) <= 180
        limit_gb = float(m.get("limit_gb", 0) or 0)
        total_b = int(limit_gb * 1073741824) if limit_gb > 0 else 0
        exp_date = str(m.get("expire_date", "") or "").strip()
        auto_reason = str(m.get("auto_paused_reason", "") or "").strip()
        auto_resume_at = int(m.get("auto_resume_at", 0) or 0)
        exp_unix = 0
        if re.match(r"^\d{4}-\d{2}-\d{2}$", exp_date):
            try:
                dt = datetime.datetime.strptime(exp_date + " 23:59:59", "%Y-%m-%d %H:%M:%S")
                exp_unix = int(dt.timestamp())
            except Exception:
                exp_unix = 0

        # Always write live status.json (0644 inside 0750 root:www-data dir -> readable by Nginx without reload)
        st_payload = {
            "client": c,
            "status": "paused" if is_paused else ("online" if is_online else "active"),
            "paused": is_paused,
            "pause_reason": _portal_pause_ru(auto_reason, auto_resume_at) if is_paused else "",
            "auto_resume_at": auto_resume_at if is_paused else 0,
            "online": is_online,
            "last_seen": last_seen,
            "dl_bytes": dl_b,
            "ul_bytes": ul_b,
            "total_bytes": tot_b,
            "limit_gb": limit_gb,
            "expire_date": exp_date,
            "server_country": eff_country,
            "updated_at": now_ts,
        }
        st_p = os.path.join(c_dir, "status.json")
        with open(st_p, "w", encoding="utf-8") as sf:
            json.dump(st_payload, sf, ensure_ascii=False, separators=(",", ":"))
        os.chmod(st_p, 0o644)

        pal = (
            _decoy_generate_palette(domain)
            if (_decoy_generate_palette and domain)
            else {
                "bg_950": "#090706", "bg_900": "#120f0d", "bg_800": "#1a1512",
                "a300": "#fcd34d", "a400": "#fbbf24", "a500": "#f59e0b",
                "rgb1": "245, 158, 11", "btn_fg": "#090b0f",
            }
        )
        rl_dir = "    limit_req zone=angum_subs burst=20 nodelay;\n" if use_ua_map else ""

        sub_lines = []
        incy_lines = []
        naive_uri = ""
        xray_direct_uri = ""
        xray_cdn_uri = ""
        awg_uri = ""
        raw_awg = ""
        has_awg_conf = False
        of_uri = ""

        sub_url = f"https://{domain}/s/{tok}"
        throne_url = f"https://{domain}/s/{tok}/throne"
        incy_url = f"https://{domain}/s/{tok}/incy"
        awg_dl_url = f"https://{domain}/s/{tok}/awg.conf"

        if is_paused:
            for fn_rm in ("sub.txt", "incy.txt", "awg.conf", "awg.vpn", "open-karing.html", "open-throne.html", "open-incy.html"):
                fp_rm = os.path.join(c_dir, fn_rm)
                if os.path.exists(fp_rm):
                    try:
                        os.remove(fp_rm)
                    except OSError:
                        pass
        else:
            title_b64 = base64.b64encode(f"Angum - {c}".encode("utf-8")).decode("ascii")
            userinfo_parts = [f"upload={ul_b}", f"download={dl_b}"]
            if total_b > 0:
                userinfo_parts.append(f"total={total_b}")
            if exp_unix > 0:
                userinfo_parts.append(f"expire={exp_unix}")
            userinfo_hdr = "; ".join(userinfo_parts)

            n_pass = naive_pass.get(c, "")
            naive_label = format_node_tag("Naive", country=eff_country, domain=domain)
            naive_uri = f"naive+https://{c}:{n_pass}@{domain}:{nport}?padding=true#{urllib.parse.quote(naive_label, safe='-_.')}" if n_pass else ""

            xr_active = bool(xray_conf and os.path.isfile(xray_conf) and xray_domain and xray_path)
            xr_uuid = str(m.get("xray_uuid", "") or "").strip() if xr_active else ""
            xmux_bool = str(xray_xmux or "on").lower() not in ("off", "0", "false", "no")
            xray_direct_uri = make_xray_vless_uri(
                c, xr_uuid, xray_domain, int(nport or 443), xray_path,
                mode=xray_mode, xmux_on=xmux_bool, kind="direct", node_label=eff_country, fp=xray_fp,
            ) if xr_uuid else ""
            xray_cdn_uri = make_xray_vless_uri(
                c, xr_uuid, xray_cdn_domain, 443, xray_cdn_path,
                mode="packet-up", xmux_on=xmux_bool, kind="cdn", node_label=eff_country, fp=xray_fp,
            ) if (xr_uuid and xray_cdn_domain and xray_cdn_path) else ""

            awg_conf_path = os.path.join(clients_dir, f"{c}.conf")
            awg_parsed = {}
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
                        awg_ep_h = (awg_parsed.get("endpoint") or "").strip()
                        awg_tag = format_node_tag("AWG", country=eff_country, domain=domain, fallback_host=awg_ep_h)
                        awg_uri = parse_and_generate_link(raw_awg, client_name="Client", label=awg_tag) or ""
                    except Exception:
                        awg_uri = ""

            of_uri = of_links.get(c, "")

            if awg_uri:
                with open(os.path.join(c_dir, "awg.vpn"), "w", encoding="utf-8") as f:
                    f.write(awg_uri + "\n")
                os.chmod(os.path.join(c_dir, "awg.vpn"), 0o640)

            for legacy_fn in ("singbox.json", "shadowrocket.txt", "incy.json", "throne.json"):
                old_f = os.path.join(c_dir, legacy_fn)
                if os.path.exists(old_f):
                    try:
                        os.remove(old_f)
                    except OSError:
                        pass

            nodes_list = [{
                "id": "local",
                "label": eff_country or domain,
                "country_label": eff_country,
                "naive_domain": domain if n_pass else "",
                "naive_port": int(nport or 443),
                "naive_user": c if n_pass else "",
                "naive_pass": n_pass,
                "naive_uri": naive_uri,
                "awg_conf_raw": raw_awg,
                "awg_parsed": awg_parsed,
                "awg_vpn_uri": awg_uri,
                "xray_uuid": xr_uuid,
                "xray_domain": xray_domain if xr_active else "",
                "xray_port": int(nport or 443),
                "xray_path": xray_path if xr_active else "",
                "xray_mode": xray_mode,
                "xray_xmux": xmux_bool,
                "xray_cdn_domain": xray_cdn_domain if xr_active else "",
                "xray_cdn_path": xray_cdn_path if xr_active else "",
                "xray_direct_uri": xray_direct_uri,
                "xray_cdn_uri": xray_cdn_uri,
            }]

            sub_lines = [u for u in (naive_uri, xray_direct_uri, xray_cdn_uri, awg_uri) if u]
            sub_b64 = base64.b64encode(("\n".join(sub_lines) + ("\n" if sub_lines else "")).encode("utf-8")).decode("ascii")
            with open(os.path.join(c_dir, "sub.txt"), "w", encoding="utf-8") as f:
                f.write(sub_b64)
            os.chmod(os.path.join(c_dir, "sub.txt"), 0o640)

            incy_lines = build_incy_sub_lines(c, nodes_list)
            incy_b64 = base64.b64encode(("\n".join(incy_lines) + ("\n" if incy_lines else "")).encode("utf-8")).decode("ascii")
            with open(os.path.join(c_dir, "incy.txt"), "w", encoding="utf-8") as f:
                f.write(incy_b64)
            os.chmod(os.path.join(c_dir, "incy.txt"), 0o640)

        # Web Portal HTML (with live status badge, quota bar & Telegram bot button)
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
        throne_b64 = base64.b64encode(f"{sub_url}#Angum - {c}".encode("utf-8")).decode("ascii")
        throne_deep = f"throne://addsub/{throne_b64}"
        incy_deep = f"incy://import/{incy_url}"
        lim_txt = f"{fmt_b(tot_b)} / {limit_gb:g} GiB" if limit_gb > 0 else f"{fmt_b(tot_b)} / Unlimited"
        exp_txt = exp_date if exp_date else "No expiration"
        pct_used = min(100, int((tot_b * 100) // total_b)) if total_b > 0 else 0
        bar_html = (
            f'<div class="bar-wrap" id="qbar-wrap">'
            f'<div class="bar"><div class="bar-fill" id="qbar-fill" style="width:{pct_used}%"></div></div>'
            f'<div class="bar-meta" id="qbar-meta">↓ {fmt_b(dl_b)} · ↑ {fmt_b(ul_b)} · {pct_used}% of {limit_gb:g} GiB</div>'
            f'</div>'
            if total_b > 0
            else f'<div class="bar-wrap" id="qbar-wrap"><div class="bar-meta" id="qbar-meta">↓ {fmt_b(dl_b)} · ↑ {fmt_b(ul_b)} · Unlimited</div></div>'
        )
        if is_paused:
            st_cls = "st-paused"
            st_txt = "⏸ Paused" + (f" ({st_payload['pause_reason']})" if st_payload["pause_reason"] else "")
        elif is_online:
            st_cls = "st-online"
            st_txt = "🟢 Online"
        else:
            st_cls = "st-active"
            st_txt = "✅ Active"

        bot_btn_html = ""
        clean_bot_u = (bot_username or "").strip().lstrip("@")
        if clean_bot_u:
            bot_btn_html = f'<div class="row" style="margin-top:12px"><a class="btn primary" href="https://t.me/{html.escape(clean_bot_u, quote=True)}" target="_blank" rel="noopener">🤖 Open Telegram Bot (@{html.escape(clean_bot_u)})</a></div>'

        cards = []
        if is_paused:
            p_desc = html.escape(st_payload["pause_reason"] or "disabled by administrator")
            cards.append(f"""<div class="card">
              <h3>⏸ Access Paused</h3>
              <p class="muted">Your VPN profile is currently paused: <b>{p_desc}</b>. Connection links will reappear automatically once resumed.</p>
            </div>""")
        else:
            if sub_lines or incy_lines:
                sub_qr = qr_cache.get_svg(sub_url)
                sub_qr_btn = '<button class="btn" onclick="tqr(\'qr-sub\')">QR Code</button>' if sub_qr else ""
                incy_btn_html = f'<a class="btn primary" href="{html.escape(incy_deep)}">Open in Incy</a>' if incy_lines else ""
                cards.append(f"""<div class="card">
                  <h3>Subscription</h3>
                  <div class="row">
                    <a class="btn primary" href="{html.escape(karing_deep)}">Open in Karing</a>
                    <a class="btn primary" href="{html.escape(throne_deep)}">Open in Throne</a>
                    {incy_btn_html}
                  </div>
                  <div class="row">
                    <button class="btn" data-copy="{html.escape(sub_url, quote=True)}" data-msg="Subscription URL copied" onclick="cpBtn(this)">Copy Subscription URL</button>
                    <button class="btn" data-copy="{html.escape(throne_url, quote=True)}" data-msg="Throne URL copied" onclick="cpBtn(this)">Throne (Base64)</button>
                    <button class="btn" data-copy="{html.escape(incy_url, quote=True)}" data-msg="Incy URL copied" onclick="cpBtn(this)">Incy (Base64)</button>
                    {sub_qr_btn}
                  </div>
                  <code class="box">{html.escape(sub_url)}</code>
                  {qr_block("qr-sub", sub_qr, "Scan in Karing / Throne / Incy", open_by_default=True)}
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
:root{--bg:__BG950__; --card:__BG800__; --surface:__BG900__; --bd:rgba(__RGB1__,.22); --bd-soft:rgba(255,255,255,.10); --tx:#f5f5f4; --mt:#a8a29e; --ac:__A500__; --ac-soft:__A300__; --ac-hi:__A400__; --btn-fg:__BTN_FG__;}
*{box-sizing:border-box}body{margin:0;background:radial-gradient(ellipse 80% 50% at 50% -10%, rgba(__RGB1__,.15), transparent 65%), var(--bg);color:var(--tx);font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;padding:24px 16px;min-height:100vh}
.wrap{max-width:680px;margin:0 auto;display:flex;flex-direction:column;gap:14px}
.card{background:var(--card);border:1px solid var(--bd-soft);border-radius:16px;padding:18px;box-shadow:0 6px 24px rgba(0,0,0,.35)}
.hdr{display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:8px;margin-bottom:8px}
h1{margin:0;font-size:1.35rem}h3{margin:0 0 8px;font-size:1rem;color:var(--ac-soft)}.muted{color:var(--mt);font-size:.85rem;margin:0 0 12px}
.meta{display:flex;flex-wrap:wrap;gap:10px;font-size:.84rem;color:var(--mt)}.pill{padding:4px 10px;border-radius:999px;background:rgba(__RGB1__,.14);border:1px solid rgba(__RGB1__,.28);color:var(--ac-hi);font-weight:600}
.st-badge{padding:4px 11px;border-radius:999px;font-size:.82rem;font-weight:700;border:1px solid var(--bd-soft)}
.st-online{background:rgba(34,197,94,.16);border-color:rgba(34,197,94,.4);color:#86efac}
.st-active{background:rgba(59,130,246,.16);border-color:rgba(59,130,246,.4);color:#93c5fd}
.st-paused{background:rgba(245,158,11,.18);border-color:rgba(245,158,11,.45);color:#fcd34d}
.bar-wrap{margin-top:12px}.bar{height:8px;background:var(--surface);border-radius:999px;overflow:hidden;border:1px solid var(--bd-soft)}
.bar-fill{height:100%;background:var(--ac);border-radius:999px;transition:width .35s ease}
.bar-meta{margin-top:6px;font-size:.8rem;color:var(--mt)}
.row{display:flex;flex-wrap:wrap;gap:8px;margin-top:8px}
.btn{display:inline-flex;align-items:center;padding:9px 14px;border-radius:10px;border:1px solid var(--bd-soft);background:var(--surface);color:var(--tx);font-size:.85rem;font-weight:600;text-decoration:none;cursor:pointer;transition:border-color .15s,opacity .15s}
.btn:hover{border-color:var(--ac)}
.btn.primary{background:var(--ac);color:var(--btn-fg);border-color:var(--ac)}
.btn.primary:hover{opacity:.92}
.box{display:block;margin-top:10px;padding:10px;border-radius:10px;background:var(--surface);border:1px solid var(--bd-soft);font-family:ui-monospace,monospace;font-size:.76rem;word-break:break-all;color:#d6d3d1}
.qr-box{display:none;margin-top:12px;text-align:center}
.qr-box.open{display:block}
.qr-inner{display:inline-block;background:#fff;padding:12px;border-radius:12px;line-height:0;max-width:100%}
.qr-inner svg{display:block;width:220px;height:220px;max-width:100%;height:auto}
.qr-cap{margin-top:6px;font-size:.78rem;color:var(--mt)}
#t{position:fixed;bottom:18px;right:18px;background:var(--surface);border:1px solid var(--ac);color:var(--ac-soft);padding:10px 14px;border-radius:10px;font-size:.85rem;display:none}
</style>
</head>
<body>
<div class="wrap">
  <div class="card">
    <div class="hdr">
      <h1>Profile: __CLIENT__</h1>
      <span id="live-st" class="st-badge __ST_CLS__">__ST_TXT__</span>
    </div>
    <div class="meta">
      <span class="pill" id="live-lim">Traffic: __LIM__</span>
      <span class="pill" id="live-exp">Expires: __EXP__</span>
    </div>
    __BAR__
    __BOT_BTN__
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
function fmtB(b){b=Number(b||0);if(b<1024)return Math.floor(b)+' B';if(b<1048576)return (b/1024).toFixed(2)+' KiB';if(b<1073741824)return (b/1048576).toFixed(2)+' MiB';return (b/1073741824).toFixed(2)+' GiB';}
function pollStatus(){
  fetch('__STATUS_URL__',{cache:'no-store'}).then(function(r){return r.ok?r.json():null;}).then(function(d){
    if(!d)return;
    var st=document.getElementById('live-st');
    if(st){
      st.className='st-badge '+(d.paused?'st-paused':(d.online?'st-online':'st-active'));
      st.textContent=d.paused?('⏸ Paused'+(d.pause_reason?' ('+d.pause_reason+')':'')):(d.online?'🟢 Online':'✅ Active');
    }
    var tot=Number(d.total_bytes||0),lim=Number(d.limit_gb||0);
    var le=document.getElementById('live-lim');
    if(le)le.textContent='Traffic: '+fmtB(tot)+' / '+(lim>0?(lim+' GiB'):'Unlimited');
    var ee=document.getElementById('live-exp');
    if(ee)ee.textContent='Expires: '+(d.expire_date||'No expiration');
    var bm=document.getElementById('qbar-meta');
    var bf=document.getElementById('qbar-fill');
    if(lim>0){
      var pct=Math.min(100,Math.floor((tot*100)/(lim*1073741824)));
      if(bf)bf.style.width=pct+'%';
      if(bm)bm.textContent='↓ '+fmtB(d.dl_bytes)+' · ↑ '+fmtB(d.ul_bytes)+' · '+pct+'% of '+lim+' GiB';
    }else if(bm){
      bm.textContent='↓ '+fmtB(d.dl_bytes)+' · ↑ '+fmtB(d.ul_bytes)+' · Unlimited';
    }
  }).catch(function(){});
}
pollStatus();
setInterval(pollStatus,30000);
</script>
</body></html>
"""
        portal_html = (
            portal_tpl
            .replace("__BG950__", pal.get("bg_950", "#090706"))
            .replace("__BG900__", pal.get("bg_900", "#120f0d"))
            .replace("__BG800__", pal.get("bg_800", "#1a1512"))
            .replace("__A300__", pal.get("a300", "#fcd34d"))
            .replace("__A400__", pal.get("a400", "#fbbf24"))
            .replace("__A500__", pal.get("a500", "#f59e0b"))
            .replace("__RGB1__", pal.get("rgb1", "245, 158, 11"))
            .replace("__BTN_FG__", pal.get("btn_fg", "#090b0f"))
            .replace("__CLIENT__", html.escape(c))
            .replace("__ST_CLS__", st_cls)
            .replace("__ST_TXT__", html.escape(st_txt))
            .replace("__LIM__", html.escape(lim_txt))
            .replace("__EXP__", html.escape(exp_txt))
            .replace("__BAR__", bar_html)
            .replace("__BOT_BTN__", bot_btn_html)
            .replace("__STATUS_URL__", f"/s/{tok}/status.json")
            .replace("__CARDS__", "".join(cards))
        )
        with open(os.path.join(c_dir, "portal.html"), "w", encoding="utf-8") as f:
            f.write(portal_html)
        os.chmod(os.path.join(c_dir, "portal.html"), 0o640)

        nginx_blocks.append(
            f"location = /s/{tok}/portal {{\n"
            f"    default_type text/html;\n"
            f"{rl_dir}"
            f"    add_header Cache-Control \"no-store\" always;\n"
            f"    alias {c_dir}/portal.html;\n"
            f"}}\n"
            f"location = /s/{tok}/status.json {{\n"
            f"    default_type application/json;\n"
            f"{rl_dir}"
            f"    add_header Cache-Control \"no-store\" always;\n"
            f"    alias {c_dir}/status.json;\n"
            f"}}"
        )

        if is_paused:
            continue

        portal_url_full = f"https://{domain}/s/{tok}/portal"
        for redir_fn, app_title, deep_target in (
            ("open-karing.html", "Karing", karing_deep),
            ("open-throne.html", "Throne", throne_deep),
            ("open-incy.html",   "Incy",   incy_deep),
        ):
            rp = os.path.join(c_dir, redir_fn)
            with open(rp, "w", encoding="utf-8") as rf:
                rf.write(_render_app_redirect_html(app_title, deep_target, portal_url_full, pal))
            os.chmod(rp, 0o640)

        announce_b64 = base64.b64encode(f"Профиль: {c}".encode("utf-8")).decode("ascii")
        isp_name_enc = urllib.parse.quote(f"Angum - {c}", safe="")
        _safe_bot_u = re.sub(r"[^A-Za-z0-9_]", "", (bot_username or "").strip().lstrip("@"))
        _isp_faq_hdr = f'    add_header isp-faq "https://t.me/{_safe_bot_u}" always;\n' if _safe_bot_u else ""
        common_hdrs = (
            f"{rl_dir}"
            f"    add_header Profile-Title \"base64:{title_b64}\" always;\n"
            f"    add_header Profile-Update-Interval \"12\" always;\n"
            f"    add_header Subscription-Userinfo \"{userinfo_hdr}\" always;\n"
            f"    add_header Announce \"base64:{announce_b64}\" always;\n"
            f"    add_header Announce-Url \"{portal_url_full}\" always;\n"
            f"    add_header isp-name \"{isp_name_enc}\" always;\n"
            f"    add_header isp-url \"{portal_url_full}\" always;\n"
            f"{_isp_faq_hdr}"
            f"    add_header routing \"{routing_hdr}\" always;\n"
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
            f"location = /s/{tok}/throne {{\n"
            f"    default_type text/plain;\n"
            f"    add_header Content-Type \"text/plain; charset=utf-8\" always;\n"
            f"{common_hdrs}"
            f"    alias {c_dir}/sub.txt;\n"
            f"}}\n"
            f"location = /s/{tok}/incy {{\n"
            f"    default_type text/plain;\n"
            f"    add_header Content-Type \"text/plain; charset=utf-8\" always;\n"
            f"{common_hdrs}"
            f"    alias {c_dir}/incy.txt;\n"
            f"}}\n"
            f"location = /s/{tok}/open/karing {{\n"
            f"    default_type text/html;\n"
            f"{rl_dir}"
            f"    add_header Cache-Control \"no-store\" always;\n"
            f"    alias {c_dir}/open-karing.html;\n"
            f"}}\n"
            f"location = /s/{tok}/open/throne {{\n"
            f"    default_type text/html;\n"
            f"{rl_dir}"
            f"    add_header Cache-Control \"no-store\" always;\n"
            f"    alias {c_dir}/open-throne.html;\n"
            f"}}\n"
            f"location = /s/{tok}/open/incy {{\n"
            f"    default_type text/html;\n"
            f"{rl_dir}"
            f"    add_header Cache-Control \"no-store\" always;\n"
            f"    alias {c_dir}/open-incy.html;\n"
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
    parser.add_argument("--xray-fp", default="chrome")
    parser.add_argument("--xray-xmux", default="on")
    parser.add_argument("--server-country", default="")
    parser.add_argument("--bot-username", default="")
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
        xray_fp=args.xray_fp,
        xray_xmux=args.xray_xmux,
        server_country=args.server_country,
        bot_username=args.bot_username,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
