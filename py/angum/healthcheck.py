#!/usr/bin/env python3
"""Angum Unified Deep Server Healthcheck Engine (v4.10.5).

Single comprehensive E2E self-check across 6 infrastructure layers with:
  - Structured JSON output + deduplicated, dependency-ordered `fix_plan`
  - Classic-style colored TUI output with hanging indent aligned under the first letter
  - Full Python 3.12+ compatibility (timezone-aware UTC, direct http.client E2E tests)
"""

from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import datetime
import http.client
import json
import os
import re
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import textwrap
import time
import urllib.error
import urllib.request

# Dependency-ordered catalog of targeted autofix actions
FIX_CATALOG: dict[str, tuple[int, str, str, str]] = {
    # fix_id: (order, title, impact ["seamless"|"restart"], impact_label)
    "dpkg_repair":          (10, "Восстановить базу пакетов dpkg/APT",                  "restart",  "ремонт dpkg"),
    "perms":                (15, "Исправить права (600) на секретные файлы",            "seamless", "без разрыва"),
    "sysctl":               (20, "Применить сетевой тюнинг (ip_forward + BBR + sysctl)","seamless", "без разрыва"),
    "unit_naive":           (25, "Обновить systemd-юнит angum-naive (TimeoutStopSec)",  "seamless", "без разрыва"),
    "unit_xray":            (26, "Обновить systemd-юнит angum-xray (StartLimit=0)",     "seamless", "без разрыва"),
    "caddy_contract":       (30, "Пересобрать Caddyfile (grace_period 5s, TLS reload)", "seamless", "без разрыва"),
    "naive_rebuild":        (32, "Пересобрать angum-naive (поддержка трекинга IP)",   "restart",  "пересборка 1–3 мин"),
    "xray_tff":             (35, "Включить trustedXForwardedFor в Xray + рестарт Xray", "restart",  "рестарт Xray"),
    "watchdog_update":      (40, "Обновить Watchdog (v6: AWG/Bot + внешний WARP)",       "seamless", "без разрыва"),
    "traffic_flush_update": (45, "Обновить traffic_flush.sh (v8 + IPv4-mapped + портал)", "seamless", "без разрыва"),
    "awg_sync":             (50, "Синхронизировать .conf клиентов AWG 3.1",             "seamless", "без разрыва"),
    "geo_srs":              (55, "Докачать базы GeoIP / Geosite (.srs)",                "seamless", "без разрыва"),
    "decoy_fouc":           (58, "Обновить заглушку Nginx (Anti-FOUC / кэш статики)",   "seamless", "без разрыва"),
    "ipopts_fix":           (60, "Восстановить защиту IPv4 IP-Options",                 "seamless", "без разрыва"),
    "ufw_sync":             (65, "Синхронизировать правила фаервола UFW",               "seamless", "без разрыва"),
    "awg_ks":               (70, "Восстановить AWG Kill Switch (wg0 -> sb0)",           "restart",  "рестарт AWG"),
    "awg_restart":          (72, "Перезапустить / восстановить AmneziaWG 3.1 (wg0)",    "restart",  "рестарт AWG"),
    "singbox_restart":      (75, "Пересобрать и перезапустить Sing-box",                "restart",  "рестарт Sing-box"),
    "naive_restart":        (80, "Перезапустить NaiveProxy / Caddy (:443)",             "restart",  "рестарт Caddy"),
    "nginx_restart":        (82, "Проверить и перезапустить Nginx (:8480)",             "restart",  "рестарт Nginx"),
    "xray_restart":         (84, "Перезапустить Xray XHTTP (:10443)",                   "restart",  "рестарт Xray"),
    "openflux_restart":     (86, "Восстановить каналы OpenFlux",                        "restart",  "рестарт OpenFlux"),
    "tunnel_extwg1":        (90, "Перезапустить внешний туннель WG1 (extwg1)",          "restart",  "рестарт WG1"),
    "tunnel_extwg2":        (91, "Перезапустить внешний туннель WG2 (extwg2)",          "restart",  "рестарт WG2"),
    "warp_reprobe":         (92, "Переподобрать быстрый Endpoint WARP (warpscout)",     "restart",  "рестарт Sing-box"),
    "tunnel_psiphon":       (93, "Перезапустить туннель Psiphon (:1081)",               "restart",  "рестарт Psiphon"),
    "tunnel_opera":         (94, "Перезапустить туннель Opera Proxy (:18080)",          "restart",  "рестарт Opera"),
    "f2b_restart":          (96, "Синхронизировать и перезапустить Fail2Ban",           "restart",  "рестарт Fail2Ban"),
    "bot_restart":          (97, "Перезапустить Telegram-бот angum-bot.service",        "restart",  "рестарт бота"),
    "subs_rebuild":         (98, "Пересобрать подписки, rate-limit и живой портал",     "seamless", "без разрыва"),
    "timers_enable":        (99, "Включить обязательные таймеры (traffic / watchdog)",  "seamless", "без разрыва"),
}


def _env(key: str, default: str) -> str:
    return os.environ.get(key) or default


def _run(cmd: list[str], timeout: float = 5.0) -> tuple[int, str, str]:
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout or "").strip(), (p.stderr or "").strip()
    except FileNotFoundError:
        return 127, "", "not found"
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except Exception as e:
        return 1, "", str(e)


def _which(name: str) -> bool:
    return shutil.which(name) is not None


def _read_text(path: str) -> str:
    with open(path, "r", encoding="utf-8", errors="ignore") as f:
        return f.read()


def _read_json(path: str):
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)


def _load_settings(path: str) -> dict[str, str]:
    res: dict[str, str] = {}
    if not path or not os.path.isfile(path):
        return res
    try:
        for ln in _read_text(path).splitlines():
            s = ln.strip()
            if not s or s.startswith("#") or "=" not in s:
                continue
            k, v = s.split("=", 1)
            k = k.strip()
            v = v.strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in ('"', "'"):
                v = v[1:-1]
            res[k] = v
    except Exception:
        pass
    return res


def _svc_active(name: str) -> bool:
    rc, out, _ = _run(["systemctl", "is-active", name], timeout=3.0)
    return rc == 0 and out.strip() == "active"


def _svc_enabled(name: str) -> bool:
    rc, out, _ = _run(["systemctl", "is-enabled", name], timeout=3.0)
    return rc == 0 and out.strip() in ("enabled", "static", "enabled-runtime")


def _get_listening_sockets() -> tuple[str, str]:
    _, tcp_out, _ = _run(["ss", "-tlnp"], timeout=3.0)
    if not tcp_out:
        _, tcp_out, _ = _run(["ss", "-tln"], timeout=3.0)
    _, udp_out, _ = _run(["ss", "-ulnp"], timeout=3.0)
    if not udp_out:
        _, udp_out, _ = _run(["ss", "-uln"], timeout=3.0)
    return tcp_out, udp_out


def _port_listening(ss_out: str, port: int, addr: str = "") -> bool:
    if not ss_out:
        return False
    if addr:
        pat = re.compile(rf"(?:^|\s){re.escape(addr)}:{port}(?:\s|$)")
    else:
        pat = re.compile(rf":{port}(?:\s|$)")
    return bool(pat.search(ss_out))


def _fmt_mb(mb: float) -> str:
    if mb >= 1024:
        return f"{mb / 1024.0:.1f} ГБ"
    return f"{int(mb)} МБ"


def _parse_cert_days(cert_path: str) -> tuple[bool, int, str]:
    rc, out, err = _run(["openssl", "x509", "-in", cert_path, "-noout", "-enddate"], timeout=4.0)
    if rc != 0 or "notAfter=" not in out:
        return False, -1, err or "cannot read cert"
    raw = out.split("notAfter=", 1)[1].strip()
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    for fmt in ("%b %d %H:%M:%S %Y %Z", "%b  %d %H:%M:%S %Y %Z"):
        try:
            dt = datetime.datetime.strptime(raw, fmt)
            days = int((dt - now).total_seconds() // 86400)
            return True, days, raw
        except ValueError:
            continue
    return False, -1, raw


def _find_cert_file(cert_store: str, domain: str) -> str:
    if not domain or not os.path.isdir(cert_store):
        return ""
    exact = f"{domain}.crt"
    fallback = ""
    for root, _, files in os.walk(cert_store):
        for fn in files:
            if fn == exact:
                return os.path.join(root, fn)
            if domain in fn and fn.endswith(".crt") and not fallback:
                fallback = os.path.join(root, fn)
    return fallback


def _perm_octal(path: str) -> int:
    try:
        return stat.S_IMODE(os.stat(path).st_mode)
    except OSError:
        return -1


class LayerBuilder:
    def __init__(self, layer_id: str, title: str, short_title: str):
        self.id = layer_id
        self.title = title
        self.short_title = short_title
        self.checks: list[dict] = []
        self.summary_parts: list[str] = []

    def add(
        self,
        cid: str,
        name: str,
        status: str,
        detail: str = "",
        fix_id: str = "",
    ) -> None:
        meta = FIX_CATALOG.get(fix_id) if (fix_id and status in ("warn", "fail")) else None
        self.checks.append({
            "id": cid,
            "name": name,
            "status": status,
            "detail": detail,
            "autofixable": bool(meta),
            "fix_id": fix_id if meta else "",
            "fix_impact": meta[2] if meta else "manual",
        })

    def note_summary(self, s: str) -> None:
        if s:
            self.summary_parts.append(s)

    def build(self) -> dict:
        ok_c = sum(1 for c in self.checks if c["status"] == "ok")
        warn_c = sum(1 for c in self.checks if c["status"] == "warn")
        fail_c = sum(1 for c in self.checks if c["status"] == "fail")
        info_c = sum(1 for c in self.checks if c["status"] == "info")
        if fail_c > 0:
            st, icon = "fail", "🔴"
        elif warn_c > 0:
            st, icon = "warn", "🟡"
        else:
            st, icon = "ok", "🟢"

        if fail_c > 0:
            first_f = next((c["name"] for c in self.checks if c["status"] == "fail"), "")
            summary = f"{fail_c} крит. ({first_f})" if first_f else f"{fail_c} крит."
        elif warn_c > 0:
            base = ", ".join(self.summary_parts[:2])
            summary = f"{base} · {warn_c} предупр." if base else f"{warn_c} предупр."
        elif self.summary_parts:
            summary = ", ".join(self.summary_parts[:3])
        elif ok_c > 0:
            summary = f"{ok_c} проверок OK"
        else:
            summary = "нет активных"

        return {
            "id": self.id,
            "title": self.title,
            "short_title": self.short_title,
            "icon": icon,
            "status": st,
            "summary": summary,
            "counts": {"ok": ok_c, "warn": warn_c, "fail": fail_c, "info": info_c},
            "checks": self.checks,
        }


def _check_system(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("system", "Система и ресурсы", "Система")

    try:
        mem: dict[str, int] = {}
        for ln in _read_text("/proc/meminfo").splitlines():
            m = re.match(r"^(\w+):\s+(\d+)", ln)
            if m:
                mem[m.group(1)] = int(m.group(2))
        tot_kb = mem.get("MemTotal", 0)
        avail_kb = mem.get("MemAvailable", mem.get("MemFree", 0))
        if tot_kb > 0:
            used_pct = int(((tot_kb - avail_kb) * 100) / tot_kb)
            st = "fail" if used_pct >= 95 else ("warn" if used_pct >= 85 else "ok")
            lb.add("ram", "Память RAM", st, f"занято {used_pct}% (свободно {_fmt_mb(avail_kb / 1024.0)} из {_fmt_mb(tot_kb / 1024.0)})")
            lb.note_summary(f"RAM {used_pct}%")
    except Exception as e:
        lb.add("ram", "Память RAM", "info", f"не удалось прочитать: {e}")

    try:
        sv = os.statvfs("/")
        tot_mb = (sv.f_blocks * sv.f_frsize) / 1048576.0
        free_mb = (sv.f_bavail * sv.f_frsize) / 1048576.0
        used_pct = int(((tot_mb - free_mb) * 100) / tot_mb) if tot_mb > 0 else 0
        st = "fail" if (free_mb < 250 or used_pct >= 95) else ("warn" if (free_mb < 1024 or used_pct >= 85) else "ok")
        lb.add("disk_root", "Диск /", st, f"свободно {_fmt_mb(free_mb)} (занято {used_pct}%)")
        lb.note_summary(f"Диск {_fmt_mb(free_mb)}")
        if sv.f_files > 0:
            ino_pct = int(((sv.f_files - sv.f_favail) * 100) / sv.f_files)
            st_i = "fail" if ino_pct >= 95 else ("warn" if ino_pct >= 85 else "ok")
            lb.add("inodes", "Inodes /", st_i, f"занято {ino_pct}%")
    except Exception as e:
        lb.add("disk_root", "Диск /", "info", str(e))

    try:
        l1, l5, _ = os.getloadavg()
        cores = os.cpu_count() or 1
        st = "fail" if l5 >= cores * 4 else ("warn" if l5 >= cores * 2 else "ok")
        lb.add("cpu_load", "Нагрузка CPU", st, f"LA {l1:.2f} / {l5:.2f} (ядер: {cores})")
    except Exception:
        pass

    if _which("timedatectl"):
        rc, out, _ = _run(["timedatectl", "show", "-p", "NTPSynchronized", "--value"], timeout=3.0)
        if rc == 0 and out in ("yes", "no"):
            if out == "yes":
                lb.add("ntp", "Синхронизация времени (NTP)", "ok", "активна")
                lb.note_summary("NTP OK")
            else:
                lb.add("ntp", "Синхронизация времени (NTP)", "warn", "часы не синхронизированы — риск ошибок TLS/AWG")

    oom_hits = 0
    if _which("journalctl"):
        rc, out, _ = _run(["journalctl", "-k", "--since", "24 hours ago", "--no-pager", "-q"], timeout=4.0)
        if rc == 0 and out:
            oom_hits = sum(1 for ln in out.splitlines() if "out of memory" in ln.lower() or "killed process" in ln.lower())
    if oom_hits > 0:
        lb.add("oom", "OOM-killer ядра (24 ч)", "fail", f"обнаружено {oom_hits} событий нехватки памяти")
    else:
        lb.add("oom", "OOM-killer ядра (24 ч)", "ok", "инцидентов не было")

    if _which("journalctl"):
        rc, out, _ = _run(["journalctl", "--disk-usage"], timeout=3.0)
        if rc == 0 and out:
            m = re.search(r"([0-9.]+)\s*([KMG])", out)
            if m:
                val, unit = float(m.group(1)), m.group(2)
                j_mb = val * 1024.0 if unit == "G" else (val / 1024.0 if unit == "K" else val)
                st = "warn" if j_mb > 250 else "ok"
                lb.add("journal_size", "Размер логов journald", st, f"{val:g}{unit}")

    if _which("systemctl"):
        rc, out, _ = _run(["systemctl", "--failed", "--no-legend", "--plain"], timeout=3.0)
        if rc == 0:
            failed_units = [ln.split()[0] for ln in out.splitlines() if ln.strip()]
            angum_failed = [u for u in failed_units if "angum" in u or "awg-quick" in u or "nginx" in u]
            if angum_failed:
                lb.add("systemd_failed", "Службы systemd", "fail", f"упавшие службы: {', '.join(angum_failed[:4])}")
            elif failed_units:
                lb.add("systemd_failed", "Службы systemd", "warn", f"сторонние failed-юниты: {', '.join(failed_units[:3])}")
            else:
                lb.add("systemd_failed", "Службы systemd", "ok", "нет упавших юнитов")

    nv_svc = ctx["naive_svc"]
    if os.path.isfile(nv_svc):
        txt = _read_text(nv_svc)
        if "TimeoutStopSec=" in txt and "StartLimitIntervalSec=0" in txt and "GOMEMLIMIT=" in txt:
            lb.add("unit_naive", "Юнит angum-naive.service", "ok", "TimeoutStopSec, StartLimitIntervalSec=0 и GOMEMLIMIT заданы")
        else:
            lb.add("unit_naive", "Юнит angum-naive.service", "warn", "нет TimeoutStopSec=10, StartLimitIntervalSec=0 или GOMEMLIMIT", fix_id="unit_naive")

    xr_svc = ctx["xray_svc"]
    if os.path.isfile(xr_svc):
        txt = _read_text(xr_svc)
        if "StartLimitIntervalSec=0" in txt:
            lb.add("unit_xray", "Юнит angum-xray.service", "ok", "StartLimitIntervalSec=0 задан")
        else:
            lb.add("unit_xray", "Юнит angum-xray.service", "warn", "нет StartLimitIntervalSec=0", fix_id="unit_xray")

    if os.path.isfile(ctx["wg_conf"]):
        try:
            krel = os.uname().release
            if os.path.isdir(f"/lib/modules/{krel}/build"):
                lb.add("kern_hdrs", "Заголовки ядра (AWG)", "ok", f"linux-headers-{krel} установлены")
            else:
                lb.add("kern_hdrs", "Заголовки ядра (AWG)", "fail", f"отсутствуют linux-headers-{krel}", fix_id="awg_restart")
        except Exception:
            pass

    if os.path.exists("/var/run/reboot-required"):
        lb.add("reboot_req", "Перезагрузка ОС", "warn", "активен флаг /var/run/reboot-required")
    else:
        lb.add("reboot_req", "Перезагрузка ОС", "ok", "не требуется")

    if deep and _which("dpkg"):
        rc, _, _ = _run(["dpkg", "--audit"], timeout=5.0)
        lb.add("dpkg", "База пакетов dpkg", "ok" if rc == 0 else "fail", "целостна" if rc == 0 else "обнаружены битые пакеты", fix_id="dpkg_repair")

    return lb.build()


def _unix_http_get_json(sock_path: str, req_path: str, timeout: float = 3.0):
    """Issue a lightweight HTTP/1.1 GET over a Unix domain socket and parse JSON response."""
    if not sock_path or not os.path.exists(sock_path):
        return None
    s = None
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(timeout)
        s.connect(sock_path)
        req = f"GET {req_path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".encode("ascii")
        s.sendall(req)
        chunks = []
        while True:
            b = s.recv(8192)
            if not b:
                break
            chunks.append(b)
            if sum(len(x) for x in chunks) > 1048576:
                break
        raw = b"".join(chunks)
        parts = raw.split(b"\r\n\r\n", 1)
        if len(parts) != 2:
            return None
        hdr_s = parts[0].decode("iso-8859-1", errors="ignore")
        first_ln = hdr_s.splitlines()[0] if hdr_s else ""
        if " 200 " not in first_ln:
            return None
        body = parts[1]
        if "transfer-encoding: chunked" in hdr_s.lower():
            out_b = bytearray()
            pos = 0
            while pos < len(body):
                nl = body.find(b"\r\n", pos)
                if nl == -1:
                    break
                sz_s = body[pos:nl].split(b";", 1)[0].strip()
                try:
                    sz = int(sz_s, 16)
                except ValueError:
                    break
                if sz == 0:
                    break
                pos = nl + 2
                out_b.extend(body[pos : pos + sz])
                pos += sz + 2
            body = bytes(out_b)
        return json.loads(body.decode("utf-8"))
    except Exception:
        return None
    finally:
        if s is not None:
            try:
                s.close()
            except Exception:
                pass


def _extract_caddy_managed_domains(http_cfg: dict) -> tuple[set[str], set[str], bool]:
    """Extract (managed_hosts, skipped_hosts, auto_https_disabled) from Caddy /config/apps/http JSON."""
    managed: set[str] = set()
    skipped: set[str] = set()
    disabled_all = False
    if not isinstance(http_cfg, dict):
        return managed, skipped, disabled_all
    servers = http_cfg.get("servers") or {}
    if not isinstance(servers, dict):
        return managed, skipped, disabled_all
    for srv in servers.values():
        if not isinstance(srv, dict):
            continue
        listens = [str(x) for x in (srv.get("listen") or [])]
        if listens and not any(":443" in x for x in listens):
            continue
        auto_https = srv.get("automatic_https") or {}
        if isinstance(auto_https, dict):
            if auto_https.get("disable"):
                disabled_all = True
            for d in (auto_https.get("skip") or []) + (auto_https.get("skip_certificates") or []):
                ds = str(d or "").strip().lower()
                if ds:
                    skipped.add(ds)
        for route in (srv.get("routes") or []):
            if not isinstance(route, dict):
                continue
            for m in (route.get("match") or []):
                if not isinstance(m, dict):
                    continue
                for h in (m.get("host") or []):
                    hs = str(h or "").strip().lower()
                    if hs and "*" not in hs:
                        managed.add(hs)
    return managed, skipped, disabled_all


def _check_caddy_tls_runtime(ctx: dict, required_domains: list[str]) -> tuple[str, str]:
    """Verify via Caddy Admin API (/run/angum-naive.sock) + journalctl that all required domains
    are actively enrolled in automatic TLS certificate management."""
    req = [d.strip().lower() for d in required_domains if d and d.strip()]
    if not req:
        return "skip", ""

    sock_path = ctx.get("naive_admin_sock", "/run/angum-naive.sock")
    api_cfg = _unix_http_get_json(sock_path, "/config/apps/http")

    if isinstance(api_cfg, dict):
        managed, skipped, disabled_all = _extract_caddy_managed_domains(api_cfg)
        if disabled_all:
            return "fail", "automatic_https отключён в живом конфиге Caddy"
        missing = [d for d in req if (d not in managed or d in skipped)]
        if missing:
            return "fail", f"не на автопродлении в Caddy Admin API: {', '.join(missing)}"
        # Cross-check journalctl if available (only flag if latest startup log explicitly lacks a domain)
        if _which("journalctl"):
            rc_j, j_out, _ = _run(["journalctl", "-u", "angum-naive.service", "-n", "200", "--no-pager", "-q"], timeout=3.0)
            if rc_j == 0 and j_out:
                auto_lns = [ln for ln in j_out.splitlines() if "enabling automatic TLS certificate management" in ln]
                if auto_lns:
                    last_ln = auto_lns[-1]
                    m_dom = re.search(r'"domains"\s*:\s*\[([^\]]*)\]', last_ln)
                    if m_dom:
                        j_doms = {x.strip().strip('"').lower() for x in m_dom.group(1).split(",") if x.strip()}
                        j_miss = [d for d in req if d not in j_doms]
                        if j_miss:
                            return "fail", f"в логе старта Caddy нет автопродления для: {', '.join(j_miss)}"
        return "ok", f"активно в Caddy для {', '.join(req)}"

    # Fallback when socket is unavailable: inspect journalctl only if service is active
    if _svc_active("angum-naive.service") and _which("journalctl"):
        rc_j, j_out, _ = _run(["journalctl", "-u", "angum-naive.service", "-n", "200", "--no-pager", "-q"], timeout=3.0)
        if rc_j == 0 and j_out:
            auto_lns = [ln for ln in j_out.splitlines() if "enabling automatic TLS certificate management" in ln]
            if auto_lns:
                m_dom = re.search(r'"domains"\s*:\s*\[([^\]]*)\]', auto_lns[-1])
                if m_dom:
                    j_doms = {x.strip().strip('"').lower() for x in m_dom.group(1).split(",") if x.strip()}
                    j_miss = [d for d in req if d not in j_doms]
                    if j_miss:
                        return "fail", f"в логе Caddy нет автопродления для: {', '.join(j_miss)}"
                    return "ok", f"подтверждено по логу Caddy для {', '.join(req)}"
    return "skip", ""


def _check_configs(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("configs", "Конфиги и TLS", "Конфиги/TLS")
    st_cfg = ctx["settings"]
    tcp_ss = ctx["tcp_ss"]

    caddy_f = ctx["naive_caddyfile"]
    naive_dom = st_cfg.get("NAIVE_DOMAIN", "")
    if os.path.isfile(caddy_f):
        c_txt = _read_text(caddy_f)
        if os.path.isfile(ctx["naive_bin"]) and os.access(ctx["naive_bin"], os.X_OK):
            rc, _, err = _run([ctx["naive_bin"], "validate", "--config", caddy_f, "--adapter", "caddyfile"], timeout=6.0)
            lb.add("caddy_val", "Валидация Caddyfile", "ok" if rc == 0 else "fail", "Valid configuration" if rc == 0 else err[:120], fix_id="caddy_contract")
        has_gp = "grace_period 5s" in c_txt
        bad_catchall = bool(naive_dom and re.search(rf"^:443,\s*{re.escape(naive_dom)}:443", c_txt, re.M))
        has_connect_blk = bool(re.search(r"^:443\s*\{", c_txt, re.M)) and (
            "import angum_naive_route" in c_txt or "forward_proxy" in c_txt.split(":443 {", 1)[-1]
        )
        bad_direct_cap = bool(re.search(r"handle\s+@xray_direct\s*\{\s*request_body\s*\{[^}]*max_size", c_txt, re.S))
        if has_gp and not bad_catchall and has_connect_blk and not bad_direct_cap:
            lb.add("caddy_contract", "Контракт Caddy (TLS/CONNECT/Grace)", "ok", "grace_period 5s, автопродление TLS и маршрут CONNECT :443 активны")
        else:
            probs = []
            if not has_gp:
                probs.append("нет grace_period 5s")
            if bad_catchall:
                probs.append("совмещённый :443 блокирует автопродление TLS")
            if not has_connect_blk:
                probs.append("нет catch-all :443 для NaiveProxy CONNECT (клиенты получат обрыв соединения!)")
            if bad_direct_cap:
                probs.append("max_size 2MB на @xray_direct обрывает stream-up/auto")
            st_cc = "fail" if not has_connect_blk else "warn"
            lb.add("caddy_contract", "Контракт Caddy (TLS/CONNECT/Grace)", st_cc, "; ".join(probs), fix_id="caddy_contract")

    xr_conf = ctx["xray_conf"]
    if os.path.isfile(xr_conf):
        try:
            xc = _read_json(xr_conf)
            vless_inbs = [i for i in xc.get("inbounds", []) if i.get("protocol") == "vless"]
            tff_lists = [
                ((i.get("streamSettings") or {}).get("sockopt") or {}).get("trustedXForwardedFor") or []
                for i in vless_inbs
            ]
            has_tff = bool(vless_inbs) and all(
                isinstance(lst, list) and any(str(x).lower() == "x-real-ip" for x in lst)
                for lst in tff_lists
            )
            cdn_inbs = [i for i in vless_inbs if i.get("tag") == "vless-xhttp-cdn"]
            cdn_cf_ok = all(
                any(str(x).lower() == "cf-connecting-ip" for x in (((i.get("streamSettings") or {}).get("sockopt") or {}).get("trustedXForwardedFor") or []))
                for i in cdn_inbs
            )
            if has_tff and cdn_cf_ok:
                lb.add("xray_tff", "Xray trustedXForwardedFor", "ok", "X-Real-IP" + (" + CF-Connecting-IP (CDN)" if cdn_inbs else "") + " настроен")
            elif has_tff and not cdn_cf_ok:
                lb.add("xray_tff", "Xray trustedXForwardedFor", "warn", "в vless-xhttp-cdn нет CF-Connecting-IP (риск ложного анти-шеринга)", fix_id="xray_tff")
            else:
                cur_tff = tff_lists[0] if tff_lists else []
                det_tff = f'устаревшее значение {cur_tff} — требуется ["X-Real-IP"]' if cur_tff else "не задан — анти-шеринг не видит реальные IP Xray"
                lb.add("xray_tff", "Xray trustedXForwardedFor", "warn", det_tff, fix_id="xray_tff")
        except Exception as e:
            lb.add("xray_json", "JSON конфиг Xray", "fail", f"ошибка чтения: {e}", fix_id="xray_tff")

        if os.path.isfile(ctx["xray_bin"]) and os.access(ctx["xray_bin"], os.X_OK):
            rc, _, err = _run([ctx["xray_bin"], "run", "-test", "-c", xr_conf], timeout=6.0)
            lb.add("xray_val", "Валидация Xray-core", "ok" if rc == 0 else "fail", "Configuration OK" if rc == 0 else err[:120], fix_id="xray_tff")

        api_port = int(st_cfg.get("XRAY_API_PORT", "10085") or 10085)
        if _svc_active("angum-xray.service"):
            ok_api = _port_listening(tcp_ss, api_port, "127.0.0.1")
            lb.add("xray_api", f"Xray gRPC API (:{api_port})", "ok" if ok_api else "warn", "доступен" if ok_api else "порт не слушается", fix_id="xray_restart")

    sb_conf = ctx["singbox_conf"]
    if os.path.isfile(sb_conf):
        if os.path.isfile(ctx["singbox_bin"]) and os.access(ctx["singbox_bin"], os.X_OK):
            rc, _, err = _run([ctx["singbox_bin"], "check", "-c", sb_conf], timeout=6.0)
            lb.add("sb_val", "Валидация Sing-box", "ok" if rc == 0 else "fail", "конфигурация валидна" if rc == 0 else err[:120], fix_id="singbox_restart")
        else:
            try:
                _read_json(sb_conf)
                lb.add("sb_val", "JSON Sing-box", "ok", "валидный JSON")
            except Exception as e:
                lb.add("sb_val", "JSON Sing-box", "fail", str(e), fix_id="singbox_restart")

    if os.path.isfile(ctx["nginx_decoy_conf"]):
        if _which("nginx"):
            rc, _, err = _run(["nginx", "-t"], timeout=5.0)
            lb.add("nginx_val", "Синтаксис Nginx (nginx -t)", "ok" if rc == 0 else "fail", "OK" if rc == 0 else err[:120], fix_id="nginx_restart")
        if st_cfg.get("NAIVE_DECOY_MODE", "builtin") != "proxy":
            dec_idx = os.path.join(ctx["nginx_decoy_dir"], "index.html")
            if os.path.isfile(dec_idx):
                idx_txt = _read_text(dec_idx)
                if 'id="anti-fouc"' in idx_txt:
                    lb.add("decoy_fouc", "Заглушка Nginx (Anti-FOUC)", "ok", "защита активна")
                else:
                    lb.add("decoy_fouc", "Заглушка Nginx (Anti-FOUC)", "warn", "устаревший шаблон без anti-fouc", fix_id="decoy_fouc")
        if os.path.isfile(ctx["nginx_subs_map"]) and os.path.isfile(ctx["nginx_subs_inc"]):
            m_txt = _read_text(ctx["nginx_subs_map"])
            i_txt = _read_text(ctx["nginx_subs_inc"])
            if "zone=angum_subs" in m_txt and "limit_req zone=angum_subs" in i_txt:
                lb.add("nginx_rl", "Rate-limit подписок (/s/)", "ok", "активен (15r/m, burst=20)")
            else:
                lb.add("nginx_rl", "Rate-limit подписок (/s/)", "warn", "не применён — пересоберите подписки", fix_id="subs_rebuild")
            if "singbox.json" in i_txt:
                lb.add("subs_stale", "Устаревшие маршруты подписок", "warn", "обнаружены ссылки на singbox.json", fix_id="subs_rebuild")

    tf_sh = os.path.join(ctx["workdir"], "traffic_flush.sh")
    if os.path.isfile(tf_sh):
        t_txt = _read_text(tf_sh)
        if "traffic_flush_v8_ipv4mapped" in t_txt:
            lb.add("tf_ver", "Скрипт traffic_flush.sh", "ok", "актуален (v8)")
        else:
            lb.add("tf_ver", "Скрипт traffic_flush.sh", "warn", "устаревшая версия (нужно обновление)", fix_id="traffic_flush_update")

    wd_sh = ctx["watchdog_script"]
    if os.path.isfile(wd_sh):
        w_txt = _read_text(wd_sh)
        if "watchdog_v6_full_guard" in w_txt:
            lb.add("wd_ver", "Скрипт watchdog.sh", "ok", "актуален (v6: AWG/Bot + внешний WARP)")
        else:
            lb.add("wd_ver", "Скрипт watchdog.sh", "warn", "устаревшая версия без контроля Caddy/Xray или WARP", fix_id="watchdog_update")

    bad_perms = []
    for p_chk in (ctx["wg_conf"], ctx["naive_users"], ctx["bot_conf"], ctx["client_meta"], ctx["xray_conf"]):
        if os.path.isfile(p_chk):
            mode = _perm_octal(p_chk)
            if mode >= 0 and (mode & 0o077):
                bad_perms.append(f"{os.path.basename(p_chk)}({oct(mode)[2:]})")
    if bad_perms:
        lb.add("perms", "Права на секретные файлы", "warn", f"слишком открытые права: {', '.join(bad_perms)}", fix_id="perms")
    else:
        lb.add("perms", "Права на секретные файлы", "ok", "защищены (600)")

    domains_to_check = []
    if naive_dom:
        domains_to_check.append((naive_dom, True))
    xr_dom = st_cfg.get("XRAY_DOMAIN", "")
    if xr_dom and xr_dom != naive_dom:
        domains_to_check.append((xr_dom, True))
    cdn_dom = st_cfg.get("XRAY_CDN_DOMAIN", "")
    if cdn_dom and cdn_dom not in (naive_dom, xr_dom):
        domains_to_check.append((cdn_dom, False))

    cert_summary = []
    for dom, required in domains_to_check:
        cpath = _find_cert_file(ctx["cert_store"], dom)
        if not cpath:
            if required and os.path.isfile(caddy_f):
                lb.add(f"tls_{dom}", f"TLS {dom}", "fail", "сертификат не найден в хранилище")
                cert_summary.append(f"{dom} НЕТ")
            else:
                lb.add(f"tls_{dom}", f"TLS {dom}", "info", "обслуживается внешним CDN")
            continue
        ok_p, days, raw = _parse_cert_days(cpath)
        if not ok_p:
            lb.add(f"tls_{dom}", f"TLS {dom}", "warn", f"не удалось прочитать дату ({raw})")
        elif days < 7:
            lb.add(f"tls_{dom}", f"TLS {dom}", "fail", f"истекает через {days} дн. ({raw})")
            cert_summary.append(f"{dom} ({days} дн.!)")
        elif days < 21:
            lb.add(f"tls_{dom}", f"TLS {dom}", "warn", f"истекает через {days} дн. ({raw})")
            cert_summary.append(f"{dom} ({days} дн.)")
        else:
            lb.add(f"tls_{dom}", f"TLS {dom}", "ok", f"действителен ещё {days} дн.")
            cert_summary.append(f"{dom} ({days} дн.)")

    req_tls_doms = [dom for dom, req in domains_to_check if req]
    if req_tls_doms and os.path.isfile(caddy_f):
        rt_st, rt_det = _check_caddy_tls_runtime(ctx, req_tls_doms)
        if rt_st == "ok":
            lb.add("caddy_tls_runtime", "Автопродление TLS (Caddy runtime)", "ok", rt_det)
        elif rt_st == "fail":
            lb.add("caddy_tls_runtime", "Автопродление TLS (Caddy runtime)", "fail", rt_det, fix_id="caddy_contract")

    if cert_summary:
        lb.note_summary(", ".join(cert_summary[:2]))

    return lb.build()


def _get_naive_probe_creds(ctx: dict) -> tuple[str, str]:
    """Return (username, password) for internal E2E NaiveProxy CONNECT test.
    Prefers dedicated __angum_probe__ credential so real client stats/IPs are untouched."""
    p_auth = os.path.join(os.path.dirname(ctx["naive_users"]), ".probe_auth")
    if os.path.isfile(p_auth):
        s = _read_text(p_auth).strip()
        if ":" in s:
            u, p = s.split(":", 1)
            if u.strip() and p.strip():
                return u.strip(), p.strip()
    if os.path.isfile(ctx["naive_caddyfile"]):
        m = re.search(r"basic_auth\s+(__angum_probe__|__angum_guard__)\s+(\S+)", _read_text(ctx["naive_caddyfile"]))
        if m:
            return m.group(1), m.group(2)
    if os.path.isfile(ctx["naive_users"]):
        for ln in _read_text(ctx["naive_users"]).splitlines():
            s = ln.strip()
            if not s or s.startswith("#") or ":" not in s:
                continue
            u, p = s.split(":", 1)
            if u.strip() and p.strip():
                return u.strip(), p.strip()
    return "", ""


def _read_http_head(sock: ssl.SSLSocket, max_bytes: int = 8192) -> tuple[str, bytes]:
    buf = b""
    while b"\r\n\r\n" not in buf and len(buf) < max_bytes:
        chunk = sock.recv(2048)
        if not chunk:
            break
        buf += chunk
    if b"\r\n\r\n" in buf:
        head, rest = buf.split(b"\r\n\r\n", 1)
        return head.decode("iso-8859-1", errors="replace"), rest
    return buf.decode("iso-8859-1", errors="replace"), b""


def _probe_naive_connect_e2e(
    sni_host: str,
    port: int,
    user: str,
    password: str,
    target_host: str = "www.gstatic.com",
    target_port: int = 80,
    target_path: str = "/generate_204",
    timeout: float = 6.0,
) -> tuple[bool, int, str]:
    """Perform a REAL authenticated TLS + HTTP/1.1 CONNECT tunnel test through NaiveProxy.
    Verifies both CONNECT handshake (200) AND actual bidirectional traffic inside the tunnel."""
    t0 = time.monotonic()
    ssl_ctx = ssl.create_default_context()
    ssl_ctx.check_hostname = False
    ssl_ctx.verify_mode = ssl.CERT_NONE
    try:
        ssl_ctx.set_alpn_protocols(["http/1.1"])
    except Exception:
        pass

    raw_sock = None
    tls_sock = None
    try:
        raw_sock = socket.create_connection(("127.0.0.1", int(port)), timeout=timeout)
        raw_sock.settimeout(timeout)
        tls_sock = ssl_ctx.wrap_socket(raw_sock, server_hostname=sni_host or "localhost")

        auth_b64 = base64.b64encode(f"{user}:{password}".encode("utf-8")).decode("ascii")
        connect_req = (
            f"CONNECT {target_host}:{target_port} HTTP/1.1\r\n"
            f"Host: {target_host}:{target_port}\r\n"
            f"Proxy-Authorization: Basic {auth_b64}\r\n"
            f"\r\n"
        ).encode("ascii")
        tls_sock.sendall(connect_req)

        head, rest = _read_http_head(tls_sock)
        first_ln = head.splitlines()[0].strip() if head else ""
        if not first_ln:
            return False, -1, "подключение закрыто на CONNECT (пустой ответ — проверьте блок :443 в Caddyfile)"
        m_st = re.match(r"^HTTP/\S+\s+(\d{3})", first_ln)
        code = int(m_st.group(1)) if m_st else 0
        if code != 200:
            return False, -1, f"CONNECT отклонён ({first_ln[:60]})"

        # Now send a real HTTP request INSIDE the established CONNECT tunnel!
        inner_req = (
            f"GET {target_path} HTTP/1.1\r\n"
            f"Host: {target_host}\r\n"
            f"Connection: close\r\n"
            f"\r\n"
        ).encode("ascii")
        tls_sock.sendall(inner_req)

        if rest and b"\r\n\r\n" in rest:
            in_head = rest.split(b"\r\n\r\n", 1)[0].decode("iso-8859-1", errors="replace")
        else:
            in_head_part, _ = _read_http_head(tls_sock)
            in_head = (rest.decode("iso-8859-1", errors="replace") + in_head_part) if rest else in_head_part

        in_first = in_head.splitlines()[0].strip() if in_head else ""
        m_in = re.match(r"^HTTP/\S+\s+(\d{3})", in_first)
        in_code = int(m_in.group(1)) if m_in else 0
        ms = int((time.monotonic() - t0) * 1000)
        if 200 <= in_code < 400:
            return True, ms, f"туннель CONNECT -> {target_host} OK (HTTP {in_code}, {ms} мс)"
        if not in_first:
            return False, -1, "CONNECT вернул 200, но туннель сразу закрыт (маршрут не попал в forward_proxy!)"
        return False, -1, f"ошибка внутри туннеля ({in_first[:60]})"
    except Exception as exc:
        return False, -1, f"сбой CONNECT ({type(exc).__name__}: {str(exc)[:60]})"
    finally:
        for s_obj in (tls_sock, raw_sock):
            if s_obj is not None:
                try:
                    s_obj.close()
                except Exception:
                    pass


def _probe_naive_unauth_resistance(
    sni_host: str,
    port: int,
    target_host: str = "www.gstatic.com",
    target_port: int = 80,
    timeout: float = 4.0,
) -> tuple[bool, str]:
    """Verify probe_resistance: unauthenticated CONNECT must NOT leak 407 Proxy-Authenticate."""
    ssl_ctx = ssl.create_default_context()
    ssl_ctx.check_hostname = False
    ssl_ctx.verify_mode = ssl.CERT_NONE
    try:
        ssl_ctx.set_alpn_protocols(["http/1.1"])
    except Exception:
        pass
    raw_sock = None
    tls_sock = None
    try:
        raw_sock = socket.create_connection(("127.0.0.1", int(port)), timeout=timeout)
        raw_sock.settimeout(timeout)
        tls_sock = ssl_ctx.wrap_socket(raw_sock, server_hostname=sni_host or "localhost")
        req = f"CONNECT {target_host}:{target_port} HTTP/1.1\r\nHost: {target_host}:{target_port}\r\n\r\n".encode("ascii")
        tls_sock.sendall(req)
        head, _ = _read_http_head(tls_sock)
        first_ln = head.splitlines()[0].strip() if head else ""
        if " 407 " in first_ln or "proxy-authenticate:" in head.lower():
            return False, f"раскрывает прокси ({first_ln[:40]})"
        return True, "маскировка probe_resistance активна"
    except Exception:
        return True, "маскировка probe_resistance активна"
    finally:
        for s_obj in (tls_sock, raw_sock):
            if s_obj is not None:
                try:
                    s_obj.close()
                except Exception:
                    pass


def _check_protocols(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("protocols", "Входные протоколы", "Протоколы")
    st_cfg = ctx["settings"]
    tcp_ss, udp_ss = ctx["tcp_ss"], ctx["udp_ss"]
    active_protos = []

    if os.path.isfile(ctx["wg_conf"]):
        rc_m, mods, _ = _run(["lsmod"], timeout=3.0)
        mod_ok = (rc_m == 0 and any(ln.startswith("amneziawg") for ln in mods.splitlines()))
        svc_ok = _svc_active("awg-quick@wg0")
        if mod_ok and svc_ok:
            lb.add("awg_svc", "AmneziaWG 3.1 (wg0)", "ok", "модуль ядра загружен, интерфейс активен")
            active_protos.append("AWG 3.1")
        else:
            det = []
            if not mod_ok:
                det.append("модуль ядра не загружен")
            if not svc_ok:
                det.append("awg-quick@wg0 остановлен")
            lb.add("awg_svc", "AmneziaWG 3.1 (wg0)", "fail", "; ".join(det), fix_id="awg_restart")

        if _which("dkms"):
            krel = os.uname().release
            rc_d, d_out, _ = _run(["dkms", "status"], timeout=4.0)
            dkms_ok = (rc_d == 0 and bool(re.search(rf"amneziawg.*{re.escape(krel)}.*installed", d_out)))
            lb.add("awg_dkms", "DKMS-модуль AmneziaWG", "ok" if dkms_ok else "fail", f"собран для {krel}" if dkms_ok else f"не собран для ядра {krel}", fix_id="awg_restart")

        rc_n, nft_out, _ = _run(["nft", "list", "table", "ip", "angum-wg-wg0"], timeout=3.0)
        ks_ok = (rc_n == 0 and 'oifname "sb0" accept' in nft_out and "maxseg" in nft_out and "masquerade" not in nft_out)
        lb.add("awg_ks", "AWG Kill Switch (wg0 -> sb0)", "ok" if ks_ok else "fail", "активен" if ks_ok else "отсутствует или устарел", fix_id="awg_ks")

    naive_port = int(st_cfg.get("NAIVE_PORT", "443") or 443)
    naive_dom = st_cfg.get("NAIVE_DOMAIN", "")
    if os.path.isfile(ctx["naive_caddyfile"]):
        nv_up = _svc_active("angum-naive.service") and _port_listening(tcp_ss, naive_port)
        lb.add("naive_svc", f"NaiveProxy / Caddy (:{naive_port})", "ok" if nv_up else "fail", "активен и слушает TCP" if nv_up else "служба остановлена или порт не слушается", fix_id="naive_restart")
        if nv_up:
            active_protos.append("NaiveProxy")

        quic_open = bool(re.search(rf"angum-naive.*:{naive_port}(?:\s|$)", udp_ss))
        lb.add("naive_udp", "NaiveProxy TCP-only (без QUIC)", "fail" if quic_open else "ok", "обнаружен UDP-сокет!" if quic_open else "UDP/QUIC отключён", fix_id="caddy_contract")

        up_ok = _port_listening(tcp_ss, 10881, "127.0.0.1")
        lb.add("naive_up", "Связка NaiveProxy -> Sing-box (:10881)", "ok" if up_ok else "fail", "порт 10881 доступен" if up_ok else "127.0.0.1:10881 не отвечает", fix_id="singbox_restart")

        nv_bin = ctx.get("naive_bin", "/usr/local/bin/angum-naive")
        if os.path.isfile(nv_bin):
            has_ip_sym = False
            try:
                with open(nv_bin, "rb") as bf:
                    raw_b = bf.read()
                has_ip_sym = (b"touchIP" in raw_b) or (b"recentIPs" in raw_b)
            except Exception:
                has_ip_sym = False
            if not has_ip_sym:
                lb.add("naive_ip_tracking", "Трекинг IP NaiveProxy (анти-шеринг)", "warn", "устаревший бинарник angum-naive без touchIP — требуется пересборка", fix_id="naive_rebuild")
            else:
                nv_st_p = ctx.get("naive_stats_file", "/run/angum-naive-stats.json")
                st_detail = "поддержка IP в бинарнике активна"
                if os.path.isfile(nv_st_p):
                    try:
                        ns_d = _read_json(nv_st_p)
                        users_d = ns_d.get("users") or {}
                        ips_cnt = sum(1 for u, r in users_d.items() if isinstance(r, dict) and r.get("ips"))
                        if ips_cnt > 0:
                            st_detail = f"активен (IP фиксируются для {ips_cnt} кл.)"
                    except Exception:
                        pass
                lb.add("naive_ip_tracking", "Трекинг IP NaiveProxy (анти-шеринг)", "ok", st_detail)

        if deep and nv_up and naive_dom and _which("curl"):
            rc, out, err = _run([
                "curl", "-sk", "--http2",
                "--resolve", f"{naive_dom}:{naive_port}:127.0.0.1",
                "--connect-timeout", "3", "--max-time", "5",
                "-o", "/dev/null", "-w", "%{http_code} %{http_version}",
                f"https://{naive_dom}:{naive_port}/",
            ], timeout=6.0)
            parts = out.split()
            code = parts[0] if parts else "000"
            hver_raw = parts[1] if len(parts) > 1 else "?"
            hver_map = {"2": "HTTP/2", "1.1": "HTTP/1.1", "3": "HTTP/3"}
            hver = hver_map.get(hver_raw, f"HTTP/{hver_raw}")
            if rc == 0 and code in ("200", "301", "302", "307", "308"):
                lb.add("e2e_naive_tls", f"E2E TLS/SNI ({naive_dom})", "ok", f"HTTP {code}, {hver}, заглушка отдаётся")
            elif code == "407":
                lb.add("e2e_naive_tls", f"E2E TLS/SNI ({naive_dom})", "fail", "вернул 407 Proxy Auth вместо заглушки (probe_resistance сломан!)", fix_id="caddy_contract")
            else:
                lb.add("e2e_naive_tls", f"E2E TLS/SNI ({naive_dom})", "fail", f"HTTP {code} ({err[:80]})", fix_id="nginx_restart")

        if deep and (nv_up or ctx.get("naive_e2e_port_override")) and naive_dom:
            nv_test_port = int(ctx.get("naive_e2e_port_override") or naive_port)
            p_user, p_pass = _get_naive_probe_creds(ctx)
            if p_user and p_pass:
                ok_c, c_ms, c_det = _probe_naive_connect_e2e(
                    naive_dom, nv_test_port, p_user, p_pass,
                    target_host=ctx["naive_e2e_target_host"],
                    target_port=ctx["naive_e2e_target_port"],
                    target_path=ctx["naive_e2e_target_path"],
                )
                if ok_c:
                    lb.add("e2e_naive_connect", "E2E NaiveProxy (CONNECT)", "ok", c_det)
                else:
                    lb.add("e2e_naive_connect", "E2E NaiveProxy (CONNECT)", "fail", c_det, fix_id="caddy_contract")
                ok_pr, pr_det = _probe_naive_unauth_resistance(
                    naive_dom, nv_test_port,
                    target_host=ctx["naive_e2e_target_host"],
                    target_port=ctx["naive_e2e_target_port"],
                )
                if not ok_pr:
                    lb.add("e2e_naive_probe", "NaiveProxy probe_resistance", "fail", pr_det, fix_id="caddy_contract")
            else:
                lb.add("e2e_naive_connect", "E2E NaiveProxy (CONNECT)", "warn", "нет учётных данных для теста — пересоберите Caddyfile", fix_id="caddy_contract")

    if os.path.isfile(ctx["xray_conf"]):
        d_port = int(st_cfg.get("XRAY_DIRECT_PORT", "10443") or 10443)
        xr_up = _svc_active("angum-xray.service") and _port_listening(tcp_ss, d_port, "127.0.0.1")
        lb.add("xray_svc", f"Xray VLESS XHTTP (:{d_port})", "ok" if xr_up else "fail", "активен" if xr_up else "служба не активна или не слушает порт", fix_id="xray_restart")
        if xr_up:
            active_protos.append("Xray XHTTP")

        if deep and xr_up:
            xr_dom = st_cfg.get("XRAY_DOMAIN", "")
            xr_path = st_cfg.get("XRAY_PATH", "")
            if xr_dom and xr_path and _which("curl"):
                xp = xr_path if xr_path.startswith("/") else "/" + xr_path
                rc, code, err = _run([
                    "curl", "-sk", "--http2",
                    "--resolve", f"{xr_dom}:{naive_port}:127.0.0.1",
                    "--connect-timeout", "3", "--max-time", "5",
                    "-o", "/dev/null", "-w", "%{http_code}",
                    f"https://{xr_dom}:{naive_port}{xp}",
                ], timeout=6.0)
                if rc == 0 and code not in ("000", "502", "503", "504"):
                    lb.add("e2e_xray_path", f"E2E XHTTP ({xr_dom})", "ok", "Caddy -> Xray h2c отвечает (путь активен)")
                else:
                    lb.add("e2e_xray_path", f"E2E XHTTP ({xr_dom})", "fail", f"Caddy -> Xray сбой (HTTP {code} {err[:60]})", fix_id="xray_restart")

            xlog = ctx["xray_access_log"]
            if os.path.isfile(xlog):
                try:
                    lines = _read_text(xlog).splitlines()[-100:]
                    cli_lines = [ln for ln in lines if "email:" in ln and "[api -> api]" not in ln]
                    if cli_lines:
                        loopback_cnt = sum(1 for ln in cli_lines if "from tcp:127.0.0.1:" in ln or "from 127.0.0.1:" in ln)
                        if loopback_cnt == len(cli_lines):
                            lb.add("xray_real_ip", "Логирование реальных IP Xray", "warn", "в access-логе только 127.0.0.1 — обновите trustedXForwardedFor и перезапустите Xray", fix_id="xray_tff")
                        else:
                            lb.add("xray_real_ip", "Логирование реальных IP Xray", "ok", "фиксируются внешние IP клиентов")
                except Exception:
                    pass

    if os.path.isfile(ctx["openflux_conf"]):
        of_en = st_cfg.get("OPENFLUX_ENABLED", "off") == "on"
        if not of_en:
            lb.add("openflux_svc", "OpenFlux", "info", "остановлен вручную")
        else:
            of_dir = ctx["openflux_clients_dir"]
            of_tot, of_down = 0, 0
            if os.path.isdir(of_dir):
                for cname in os.listdir(of_dir):
                    cf = os.path.join(of_dir, cname, "client.conf")
                    if not os.path.isfile(cf):
                        continue
                    c_txt = _read_text(cf)
                    if re.search(r"OPENFLUX_PAUSED=.*1", c_txt):
                        continue
                    of_tot += 1
                    if not _svc_active(f"angum-openflux@{cname}.service"):
                        of_down += 1
            if of_down > 0:
                lb.add("openflux_svc", "Каналы OpenFlux", "fail", f"не запущены {of_down} из {of_tot}", fix_id="openflux_restart")
            else:
                lb.add("openflux_svc", "Каналы OpenFlux", "ok", f"активны ({of_tot} шт.)")
                active_protos.append("OpenFlux")

    if active_protos:
        lb.note_summary(", ".join(active_protos))
    return lb.build()


def _probe_channel(title: str, curl_args: list[str]) -> tuple[str, bool, int, str]:
    rc, out, _ = _run(
        ["curl", "-fsS"] + curl_args + [
            "--connect-timeout", "4", "--max-time", "7",
            "-o", "/dev/null", "-w", "%{http_code} %{time_starttransfer}",
            "http://www.gstatic.com/generate_204",
        ],
        timeout=8.0,
    )
    parts = out.split()
    code = parts[0] if parts else "000"
    if rc == 0 and code.isdigit() and 200 <= int(code) < 400:
        ms = int(float(parts[1]) * 1000) if len(parts) > 1 else 0
        rc_ip, ip_s, _ = _run(
            ["curl", "-fsS", "--ipv4"] + curl_args + ["--connect-timeout", "3", "--max-time", "5", "https://api.ipify.org"],
            timeout=6.0,
        )
        ip_txt = f" · IP {ip_s}" if (rc_ip == 0 and re.match(r"^\d+\.\d+\.\d+\.\d+$", ip_s)) else ""
        return title, True, ms, f"{ms} мс{ip_txt}"
    return title, False, -1, "таймаут / нет ответа"


def _check_tunnels(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("tunnels", "Туннели и маршрутизация", "Туннели")
    st_cfg = ctx["settings"]
    tcp_ss = ctx["tcp_ss"]

    sb_active = _svc_active("angum-singbox.service")
    rc_sb0, _, _ = _run(["ip", "link", "show", "sb0"], timeout=2.0)
    sb_ports = _port_listening(tcp_ss, 10880) and _port_listening(tcp_ss, 10881, "127.0.0.1")
    if sb_active and rc_sb0 == 0 and sb_ports:
        lb.add("singbox_svc", "Маршрутизатор Sing-box", "ok", "sb0, :10880 и :10881 активны")
    else:
        lb.add("singbox_svc", "Маршрутизатор Sing-box", "fail", "служба, sb0 или порты 10880/10881 не активны", fix_id="singbox_restart")

    clash_ok = False
    try:
        with urllib.request.urlopen("http://127.0.0.1:9090/version", timeout=1.5) as r:
            if r.status == 200:
                clash_ok = True
    except Exception:
        pass
    lb.add("clash_api", "Sing-box Clash API (:9090)", "ok" if clash_ok else "warn", "отвечает" if clash_ok else "недоступен", fix_id="singbox_restart")

    rc_nft, _, _ = _run(["nft", "list", "table", "ip", "angum_singbox"], timeout=2.0)
    rc_ipr, ipr_out, _ = _run(["ip", "rule", "show"], timeout=2.0)
    if rc_nft == 0 and rc_ipr == 0 and "lookup 111" in ipr_out:
        lb.add("sb_routing", "Правила перехвата (nft / Table 111)", "ok", "активны")
    else:
        lb.add("sb_routing", "Правила перехвата (nft / Table 111)", "fail", "отсутствует angum_singbox или lookup 111", fix_id="singbox_restart")

    srs_dir = ctx["sb_rulesets_dir"]
    srs_cnt = 0
    if os.path.isdir(srs_dir):
        srs_cnt = sum(1 for fn in os.listdir(srs_dir) if fn.endswith(".srs") and os.path.getsize(os.path.join(srs_dir, fn)) > 64)
    lb.add("geo_srs", "Базы GeoIP / Geosite (.srs)", "ok" if srs_cnt >= 7 else "warn", f"загружено {srs_cnt} шт.", fix_id="geo_srs")

    probe_jobs: list[tuple[str, str, str, list[str], str]] = []
    if sb_ports:
        probe_jobs.append(("probe_sb", "Выход Sing-box (:10881)", "Sing-box", ["--socks5-hostname", "127.0.0.1:10881"], "singbox_restart"))

    for idx in (1, 2):
        iface = f"extwg{idx}"
        if os.path.isfile(os.path.join(ctx["conf_dir"], f"{iface}.conf")):
            rc_i, _, _ = _run(["ip", "link", "show", iface], timeout=2.0)
            up = (rc_i == 0 and _svc_active(f"awg-quick@{iface}"))
            lb.add(f"tun_{iface}", f"Туннель WG{idx} ({iface})", "ok" if up else "fail", "активен" if up else "остановлен", fix_id=f"tunnel_{iface}")
            if up:
                probe_jobs.append((f"probe_{iface}", f"WG{idx} ({iface})", f"WG{idx}", ["--interface", iface], f"tunnel_{iface}"))

    if st_cfg.get("WARP_ENABLED", "off") == "on":
        warp_up = os.path.isfile(os.path.join(ctx["workdir"], "warp.json")) and _port_listening(tcp_ss, 10882, "127.0.0.1")
        lb.add("tun_warp", "Cloudflare WARP (:10882)", "ok" if warp_up else "fail", "активен" if warp_up else "не запущен", fix_id="warp_reprobe")
        if warp_up:
            probe_jobs.append(("probe_warp", "WARP", "WARP", ["--socks5-hostname", "127.0.0.1:10882"], "warp_reprobe"))

    if os.path.isfile(os.path.join(ctx["workdir"], "psiphon", "psiphon.config")):
        psi_up = _svc_active("angum-psiphon.service") and _port_listening(tcp_ss, 1081, "127.0.0.1")
        lb.add("tun_psiphon", "Psiphon (:1081)", "ok" if psi_up else "fail", "активен" if psi_up else "остановлен", fix_id="tunnel_psiphon")
        if psi_up:
            probe_jobs.append(("probe_psiphon", "Psiphon", "Psiphon", ["--socks5-hostname", "127.0.0.1:1081"], "tunnel_psiphon"))

    op_conf = os.path.join(ctx["workdir"], "opera", "opera.conf")
    if os.path.isfile(op_conf):
        op_up = _svc_active("angum-opera.service") and _port_listening(tcp_ss, 18080, "127.0.0.1")
        lb.add("tun_opera", "Opera Proxy (:18080)", "ok" if op_up else "fail", "активен" if op_up else "остановлен", fix_id="tunnel_opera")
        if op_up:
            op_cfg = _load_settings(op_conf)
            op_args = ["--socks5-hostname", "127.0.0.1:18080"] if op_cfg.get("OPERA_MODE") == "socks5" else ["-x", "http://127.0.0.1:18080"]
            probe_jobs.append(("probe_opera", "Opera", "Opera", op_args, "tunnel_opera"))

    if deep and _which("curl"):
        try:
            socket.getaddrinfo("cloudflare.com", 443, socket.AF_INET)
            lb.add("dns_resolve", "DNS-резолв сервера", "ok", "cloudflare.com резолвится")
        except Exception as e:
            lb.add("dns_resolve", "DNS-резолв сервера", "fail", f"ошибка DNS: {e}")

        if probe_jobs:
            with ThreadPoolExecutor(max_workers=min(6, len(probe_jobs))) as ex:
                futs = [(cid, title, short_n, fix_id, ex.submit(_probe_channel, title, args)) for cid, title, short_n, args, fix_id in probe_jobs]
                for cid, title, short_n, fix_id, fut in futs:
                    _, ok_p, ms, det = fut.result()
                    if not ok_p:
                        lb.add(cid, f"E2E {title}", "warn", det, fix_id=fix_id)
                    elif ms > 1000:
                        hint = " — высокий пинг (>1000 мс, рекомендуется переподбор через warpscout)" if cid == "probe_warp" else " — высокий пинг (>1000 мс)"
                        lb.add(cid, f"E2E {title}", "warn", f"{det}{hint}", fix_id=fix_id if cid == "probe_warp" else "")
                        lb.note_summary(f"{short_n} {ms} мс!")
                    else:
                        lb.add(cid, f"E2E {title}", "ok", det)
                        lb.note_summary(f"{short_n} {ms} мс")

    return lb.build()


def _check_subs(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("subs", "Подписки и клиенты", "Подписки")
    st_cfg = ctx["settings"]

    meta_clients: dict = {}
    for j_id, j_lbl, j_path in (
        ("json_meta", "client_meta.json", ctx["client_meta"]),
        ("json_traffic", "client_traffic.json", ctx["traffic_db"]),
        ("json_bot", "bot.json", ctx["bot_conf"]),
    ):
        if os.path.isfile(j_path):
            try:
                data = _read_json(j_path)
                if j_id == "json_meta":
                    meta_clients = data.get("clients") or {}
                lb.add(j_id, f"База {j_lbl}", "ok", "валидный JSON")
            except Exception as e:
                lb.add(j_id, f"База {j_lbl}", "fail", f"повреждён JSON: {e}")

    tg_map: dict[str, list[str]] = {}
    for cname, m in meta_clients.items():
        tid = str((m or {}).get("tg_id", "") or "").strip()
        if tid:
            tg_map.setdefault(tid, []).append(cname)
    total_bound = sum(len(v) for v in tg_map.values())
    lb.add("tg_1to1", "Привязки Telegram", "ok", f"профилей: {total_bound} (аккаунтов: {len(tg_map)})")

    wg_clients: set[str] = set()
    paused_clients: set[str] = set()
    dup_ips: list[str] = []
    if os.path.isfile(ctx["wg_conf"]):
        seen_ips: set[str] = set()
        for ln in _read_text(ctx["wg_conf"]).splitlines():
            mc = re.match(r"^# Client:\s*([^\s\[]+)(.*)", ln)
            if mc:
                cn = mc.group(1)
                wg_clients.add(cn)
                if "[PAUSED]" in mc.group(2):
                    paused_clients.add(cn)
            mi = re.search(r"AllowedIPs\s*=\s*([0-9.]+)/32", ln)
            if mi:
                ip = mi.group(1)
                if ip in seen_ips:
                    dup_ips.append(ip)
                seen_ips.add(ip)
        if dup_ips:
            lb.add("wg_dup_ip", "Уникальность IP в wg0.conf", "fail", f"дубликаты IP: {', '.join(dup_ips[:3])}")
        else:
            lb.add("wg_dup_ip", "Уникальность IP в wg0.conf", "ok", f"{len(wg_clients)} клиентов без коллизий")

    nv_clients: set[str] = set()
    if os.path.isfile(ctx["naive_users"]):
        for ln in _read_text(ctx["naive_users"]).splitlines():
            s = ln.strip()
            if not s or ":" not in s:
                continue
            u = s.split(":", 1)[0]
            if u.startswith("#PAUSED#"):
                u = u[len("#PAUSED#"):]
                if u:
                    paused_clients.add(u)
            elif u.startswith("#"):
                continue
            if u:
                nv_clients.add(u)

    all_clients = wg_clients | nv_clients
    missing_meta = sorted(c for c in all_clients if c not in meta_clients)
    if missing_meta:
        lb.add("cli_orphans", "Синхронизация метаданных клиентов", "warn", f"нет в client_meta.json: {', '.join(missing_meta[:4])}", fix_id="subs_rebuild")
    else:
        lb.add("cli_orphans", "Синхронизация метаданных клиентов", "ok", f"{len(all_clients)}/{len(all_clients)} синхронизированы")
        lb.note_summary(f"{len(all_clients)}/{len(all_clients)} клиенты OK")

    if os.path.isfile(ctx["wg_conf"]) and os.path.isdir(ctx["clients_dir"]):
        unsynced = 0
        req_map = {
            "S1": st_cfg.get("S1", ""),
            "S2": st_cfg.get("S2", ""),
            "S3": st_cfg.get("S3", ""),
            "S4": st_cfg.get("S4", ""),
            "HeaderProtectionKey": st_cfg.get("HEADER_KEY", ""),
        }
        if any(req_map.values()):
            for fn in os.listdir(ctx["clients_dir"]):
                if not fn.endswith(".conf"):
                    continue
                c_vals: dict[str, str] = {}
                for ln in _read_text(os.path.join(ctx["clients_dir"], fn)).splitlines():
                    if "=" in ln:
                        k, v = ln.split("=", 1)
                        k = k.strip()
                        if k in req_map and k not in c_vals:
                            c_vals[k] = v.strip()
                if any(req_map[k] and c_vals.get(k, "") != req_map[k] for k in req_map):
                    unsynced += 1
            if unsynced > 0:
                lb.add("awg_sync", "Синхронизация обфускации AWG", "warn", f"рассинхрон у {unsynced} клиентов", fix_id="awg_sync")
            else:
                lb.add("awg_sync", "Синхронизация обфускации AWG", "ok", "все .conf актуальны")

    # Deep E2E subscription HTTP tests via direct http.client (fast, exact headers & bytes)
    naive_dom = st_cfg.get("NAIVE_DOMAIN", "")
    if deep and naive_dom and os.path.isfile(ctx["nginx_subs_inc"]):
        sample_tok = ""
        for cname, m in meta_clients.items():
            if cname in paused_clients:
                continue
            tok = str((m or {}).get("sub_token", "") or "").strip()
            if tok and os.path.isfile(os.path.join(ctx["subs_dir"], tok, "sub.txt")):
                sample_tok = tok
                break
        if sample_tok:
            sub_port = ctx["subs_http_port"]
            ua_tests = [
                ("Throne/1.0",  f"/s/{sample_tok}",             "b64",  "routing"),
                ("Karing/1.0",  f"/s/{sample_tok}",             "b64",  ""),
                ("Incy/1.0",    f"/s/{sample_tok}",             "b64",  ""),
                ("Mozilla/5.0", f"/s/{sample_tok}",             "html", ""),
                ("Mozilla/5.0", f"/s/{sample_tok}/status.json", "json", ""),
                ("Mozilla/5.0", f"/s/{sample_tok}/open/throne", "html", ""),
                ("Mozilla/5.0", f"/s/{sample_tok}/open/karing", "html", ""),
                ("Mozilla/5.0", f"/s/{sample_tok}/open/incy",   "html", ""),
            ]
            bad_ua = []
            for ua, path, expect_kind, must_hdr in ua_tests:
                conn = None
                try:
                    conn = http.client.HTTPConnection("127.0.0.1", sub_port, timeout=4.0)
                    conn.request("GET", path, headers={"Host": naive_dom, "User-Agent": ua})
                    resp = conn.getresponse()
                    body_bytes = resp.read()
                    if resp.status != 200:
                        bad_ua.append(f"{ua}:{path}(HTTP {resp.status})")
                        continue
                    if expect_kind == "b64":
                        try:
                            raw = base64.b64decode(body_bytes.strip(), validate=True)
                            if not raw:
                                bad_ua.append(f"{ua}(empty)")
                        except Exception:
                            bad_ua.append(f"{ua}(bad_b64)")
                    elif expect_kind == "json":
                        try:
                            json.loads(body_bytes.decode("utf-8"))
                        except Exception:
                            bad_ua.append("status.json(bad_json)")
                    if must_hdr and not resp.getheader(must_hdr):
                        bad_ua.append(f"{ua}(no_{must_hdr})")
                except Exception as exc:
                    bad_ua.append(f"{ua}:{path}({type(exc).__name__})")
                finally:
                    if conn is not None:
                        try:
                            conn.close()
                        except Exception:
                            pass
            if bad_ua:
                lb.add("e2e_subs", "E2E выдача подписок (UA/Open)", "fail", f"ошибки: {', '.join(bad_ua[:3])}", fix_id="subs_rebuild")
            else:
                lb.add("e2e_subs", "E2E выдача подписок (UA/Open)", "ok", "Throne/Karing/Incy/Portal/Status/Open — все 200 OK")
                lb.note_summary("UA-тесты OK")
        else:
            lb.add("e2e_subs", "E2E выдача подписок (UA/Open)", "info", "нет активных клиентов с подпиской")

    return lb.build()


def _check_control(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("control", "Бот, таймеры и защита", "Бот/Защита")
    st_cfg = ctx["settings"]

    if os.path.isfile(ctx["bot_conf"]):
        bot_up = _svc_active("angum-bot.service")
        lb.add("bot_svc", "Служба angum-bot.service", "ok" if bot_up else "fail", "работает" if bot_up else "остановлена", fix_id="bot_restart")
        if _which("journalctl"):
            rc, out, _ = _run(["journalctl", "-u", "angum-bot.service", "--since", "1 hour ago", "--no-pager", "-q"], timeout=3.0)
            if rc == 0:
                errs = sum(1 for ln in out.splitlines() if "Traceback" in ln or "[ERROR]" in ln)
                lb.add("bot_logs", "Ошибки бота за 1 ч", "warn" if errs > 0 else "ok", f"найдено {errs} ошибок" if errs > 0 else "чисто")
        if deep and bot_up:
            try:
                tok = str(_read_json(ctx["bot_conf"]).get("token", "") or "")
                if tok and ":" in tok and not tok.startswith("12345:TEST"):
                    with urllib.request.urlopen(f"https://api.telegram.org/bot{tok}/getMe", timeout=5.0) as r:
                        res = json.loads(r.read().decode("utf-8"))
                        if res.get("ok"):
                            uname = (res.get("result") or {}).get("username", "?")
                            lb.add("bot_api", "Telegram API (getMe)", "ok", f"@{uname} доступен")
                        else:
                            lb.add("bot_api", "Telegram API (getMe)", "fail", "токен отклонён Telegram")
            except Exception as e:
                lb.add("bot_api", "Telegram API (getMe)", "warn", f"не удалось проверить: {str(e)[:60]}")

    for t_id, t_unit, t_lbl, required in (
        ("tmr_traffic", "angum-traffic.timer", "Таймер трафика/квот", True),
        ("tmr_wd", "angum-watchdog.timer", "Таймер Watchdog", True),
        ("tmr_geo", "angum-geo-update.timer", "Таймер Geo-обновлений", False),
        ("tmr_health", "angum-health.timer", "Суточный тихий авточек", False),
        ("tmr_offsite", "angum-offsite-backup.timer", "Оффсайт-бэкап в TG (еженед.)", False),
    ):
        up = _svc_active(t_unit)
        if up:
            lb.add(t_id, t_lbl, "ok", "активен")
        elif required:
            lb.add(t_id, t_lbl, "fail", "не активен", fix_id="timers_enable")
        else:
            lb.add(t_id, t_lbl, "info", "выключен")

    ssh_port = "22"
    if _which("sshd"):
        rc, s_out, _ = _run(["sshd", "-T"], timeout=3.0)
        if rc == 0:
            mp = re.search(r"^port\s+(\d+)", s_out, re.M)
            if mp:
                ssh_port = mp.group(1)
            m = re.search(r"^passwordauthentication\s+(\S+)", s_out, re.M)
            if m:
                if m.group(1) == "no":
                    lb.add("ssh_auth", "SSH аутентификация", "ok", f"только по ключам (порт {ssh_port}/tcp)")
                else:
                    lb.add("ssh_auth", "SSH аутентификация", "warn", f"вход по паролю включён (порт {ssh_port}/tcp)")

    if _which("ufw"):
        rc, u_out, _ = _run(["ufw", "status"], timeout=3.0)
        if rc == 0 and re.search(r"\b(active|активен)\b", u_out, re.I):
            lb.add("ufw", "Фаервол UFW", "ok", "активен")
            if re.search(rf"(?:^|\s){re.escape(ssh_port)}/tcp\s+LIMIT(?:\s|$)", u_out, re.M):
                lb.add("ufw_ssh", f"UFW rate-limit SSH ({ssh_port}/tcp)", "ok", "LIMIT активен")
            elif re.search(rf"(?:^|\s){re.escape(ssh_port)}/tcp\s+ALLOW(?:\s|$)", u_out, re.M):
                lb.add("ufw_ssh", f"UFW rate-limit SSH ({ssh_port}/tcp)", "warn", "открыт ALLOW без LIMIT")
            if os.path.isfile(ctx["naive_caddyfile"]):
                np = st_cfg.get("NAIVE_PORT", "443") or "443"
                if f"{np}/tcp" not in u_out:
                    lb.add("ufw_naive", f"Порт {np}/tcp в UFW", "fail", "закрыт в UFW", fix_id="ufw_sync")
            if os.path.isfile(ctx["wg_conf"]):
                sp = st_cfg.get("SERVER_PORT", "")
                if sp and f"{sp}/udp" not in u_out:
                    lb.add("ufw_awg", f"Порт {sp}/udp в UFW", "fail", "закрыт в UFW", fix_id="ufw_sync")
        else:
            lb.add("ufw", "Фаервол UFW", "warn", "отключён или нет прав")

    if _which("fail2ban-client") and os.path.isfile("/etc/fail2ban/jail.d/angum-sshd.local"):
        f2b_up = _svc_active("fail2ban")
        lb.add("f2b", "Fail2Ban", "ok" if f2b_up else "fail", "активен" if f2b_up else "остановлен", fix_id="f2b_restart")

    if os.path.isfile(ctx["ipopts_guard"]) and os.access(ctx["ipopts_guard"], os.X_OK):
        rc_io, io_out, _ = _run([ctx["ipopts_guard"], "status"], timeout=3.0)
        lb.add("ipopts", "Защита IPv4 IP-Options", "ok" if rc_io == 0 else "fail", io_out or ("активна" if rc_io == 0 else "правило не активно"), fix_id="ipopts_fix")

    try:
        ip_fwd = _read_text("/proc/sys/net/ipv4/ip_forward").strip()
        bbr = _read_text("/proc/sys/net/ipv4/tcp_congestion_control").strip()
        if ip_fwd == "1" and bbr == "bbr":
            lb.add("sysctl", "Сетевой тюнинг (IPv4 + BBR)", "ok", "ip_forward=1, bbr")
        else:
            lb.add("sysctl", "Сетевой тюнинг (IPv4 + BBR)", "warn", f"ip_forward={ip_fwd}, cc={bbr}", fix_id="sysctl")
    except Exception:
        pass

    return lb.build()


def _build_fix_plan(layers: list[dict]) -> list[dict]:
    found_ids: set[str] = set()
    for l in layers:
        for c in l.get("checks", []):
            fid = c.get("fix_id", "")
            if fid and fid in FIX_CATALOG and c.get("status") in ("warn", "fail"):
                found_ids.add(fid)
    ordered = sorted(found_ids, key=lambda k: FIX_CATALOG[k][0])
    return [
        {
            "id": fid,
            "title": FIX_CATALOG[fid][1],
            "impact": FIX_CATALOG[fid][2],
            "impact_label": FIX_CATALOG[fid][3],
        }
        for fid in ordered
    ]


def run_healthcheck(mode: str = "deep", version: str = "v4.10.5") -> dict:
    t0 = time.monotonic()
    deep = (mode != "quick")
    workdir = _env("ANGUM_WORKDIR", "/opt/angum")
    conf_dir = _env("ANGUM_CONF_DIR", "/etc/amnezia/amneziawg")
    settings_p = _env("ANGUM_SETTINGS", os.path.join(workdir, "settings.conf"))
    tcp_ss, udp_ss = _get_listening_sockets()

    ctx = {
        "workdir": workdir,
        "conf_dir": conf_dir,
        "settings": _load_settings(settings_p),
        "wg_conf": _env("ANGUM_WG_CONF", os.path.join(conf_dir, "wg0.conf")),
        "clients_dir": _env("ANGUM_CLIENTS_DIR", os.path.join(workdir, "clients")),
        "client_meta": _env("ANGUM_CLIENT_META", os.path.join(workdir, "client_meta.json")),
        "traffic_db": _env("ANGUM_TRAFFIC_DB", os.path.join(workdir, "client_traffic.json")),
        "bot_conf": _env("ANGUM_BOT_CONF", os.path.join(workdir, "bot.json")),
        "naive_users": _env("ANGUM_NAIVE_USERS", os.path.join(workdir, "naive", "users.conf")),
        "naive_caddyfile": _env("ANGUM_NAIVE_CADDYFILE", "/etc/angum-naive/Caddyfile"),
        "naive_bin": _env("ANGUM_NAIVE_BIN", "/usr/local/bin/angum-naive"),
        "naive_svc": _env("ANGUM_NAIVE_SVC", "/etc/systemd/system/angum-naive.service"),
        "naive_admin_sock": _env("ANGUM_NAIVE_ADMIN_SOCK", "/run/angum-naive.sock"),
        "naive_stats_file": _env("ANGUM_NAIVE_STATS_FILE", "/run/angum-naive-stats.json"),
        "health_cache": _env("ANGUM_HEALTH_CACHE", "/run/angum-health.cache.json"),
        "cert_store": _env("ANGUM_NAIVE_CERT_STORE", "/var/lib/angum-certs"),
        "xray_conf": _env("ANGUM_XRAY_CONF", os.path.join(workdir, "xray", "config.json")),
        "xray_bin": _env("ANGUM_XRAY_BIN", os.path.join(workdir, "xray", "xray")),
        "xray_svc": _env("ANGUM_XRAY_SVC", "/etc/systemd/system/angum-xray.service"),
        "xray_access_log": _env("ANGUM_XRAY_ACCESS_LOG", "/run/angum-xray-access.log"),
        "singbox_bin": _env("ANGUM_SINGBOX_BIN", "/usr/local/bin/sing-box"),
        "singbox_conf": _env("ANGUM_SINGBOX_CONF", os.path.join(workdir, "singbox.json")),
        "sb_rulesets_dir": _env("ANGUM_SB_RULESETS_DIR", os.path.join(workdir, "singbox-rulesets")),
        "nginx_decoy_conf": _env("ANGUM_NGINX_DECOY_CONF", "/etc/nginx/sites-available/angum-decoy.conf"),
        "nginx_decoy_dir": _env("ANGUM_NGINX_DECOY_DIR", "/var/www/angum-decoy"),
        "nginx_subs_inc": _env("ANGUM_NGINX_SUBS_INC", "/etc/nginx/angum-subs.inc"),
        "nginx_subs_map": _env("ANGUM_NGINX_SUBS_MAP", "/etc/nginx/conf.d/angum-subs-map.conf"),
        "subs_dir": _env("ANGUM_SUBS_DIR", "/var/lib/angum-subs"),
        "subs_http_port": int(_env("ANGUM_SUBS_HTTP_PORT", "8480")),
        "naive_e2e_port_override": int(_env("ANGUM_NAIVE_E2E_PORT", "0")),
        "naive_e2e_target_host": _env("ANGUM_NAIVE_E2E_HOST", "www.gstatic.com"),
        "naive_e2e_target_port": int(_env("ANGUM_NAIVE_E2E_TARGET_PORT", "80")),
        "naive_e2e_target_path": _env("ANGUM_NAIVE_E2E_PATH", "/generate_204"),
        "watchdog_script": _env("ANGUM_WATCHDOG_SCRIPT", os.path.join(workdir, "ext_watchdog.sh")),
        "openflux_conf": _env("ANGUM_OPENFLUX_CONF", os.path.join(workdir, "openflux", "openflux.conf")),
        "openflux_clients_dir": _env("ANGUM_OPENFLUX_CLIENTS_DIR", os.path.join(workdir, "openflux", "clients")),
        "ipopts_guard": _env("ANGUM_IPOPTS_GUARD", "/usr/local/sbin/angum-ipopts-guard"),
        "tcp_ss": tcp_ss,
        "udp_ss": udp_ss,
    }

    layers = [
        _check_system(ctx, deep),
        _check_configs(ctx, deep),
        _check_protocols(ctx, deep),
        _check_tunnels(ctx, deep),
        _check_subs(ctx, deep),
        _check_control(ctx, deep),
    ]

    ok_tot = sum(l["counts"]["ok"] for l in layers)
    warn_tot = sum(l["counts"]["warn"] for l in layers)
    fail_tot = sum(l["counts"]["fail"] for l in layers)
    info_tot = sum(l["counts"]["info"] for l in layers)

    score = max(0, min(100, 100 - fail_tot * 15 - warn_tot * 5))
    overall = "fail" if fail_tot > 0 else ("warn" if warn_tot > 0 else "ok")
    fix_plan = _build_fix_plan(layers)
    daily_en = _svc_active("angum-health.timer") or _svc_enabled("angum-health.timer")

    # Persist lightweight per-protocol health summary for TUI & TG bot headers
    proto_map = {"awg": {"status": "ok", "note": ""}, "naive": {"status": "ok", "note": ""}, "xray": {"status": "ok", "note": ""}, "openflux": {"status": "ok", "note": ""}}
    def _bump_p(pk: str, st: str, note: str):
        cur = proto_map[pk]["status"]
        rank = {"ok": 0, "warn": 1, "fail": 2}
        if rank.get(st, 0) > rank.get(cur, 0):
            proto_map[pk] = {"status": st, "note": note[:60]}
    for lyr in layers:
        for chk in lyr.get("checks", []):
            cid = str(chk.get("id", ""))
            cst = str(chk.get("status", "ok"))
            if cst not in ("warn", "fail"):
                continue
            cnote = str(chk.get("name", cid))
            if cid.startswith("awg_") or cid == "dkms":
                _bump_p("awg", cst, cnote)
            elif cid.startswith(("naive_", "e2e_naive_", "caddy_")) or (cid.startswith("tls_") and cid == f"tls_{ctx['settings'].get('NAIVE_DOMAIN', '')}"):
                _bump_p("naive", cst, cnote)
            elif cid.startswith(("xray_", "e2e_xray")) or (cid.startswith("tls_") and cid == f"tls_{ctx['settings'].get('XRAY_DOMAIN', '')}"):
                _bump_p("xray", cst, cnote)
            elif cid.startswith("of_"):
                _bump_p("openflux", cst, cnote)

    hc_cache_p = ctx.get("health_cache", "")
    if hc_cache_p:
        try:
            cache_obj = {"ts": int(time.time()), "score": score, "mode": mode, "protocols": proto_map}
            c_dir = os.path.dirname(hc_cache_p) or "."
            if os.path.isdir(c_dir) and os.access(c_dir, os.W_OK):
                tmp_c = f"{hc_cache_p}.tmp.{os.getpid()}"
                with open(tmp_c, "w", encoding="utf-8") as cf:
                    json.dump(cache_obj, cf, ensure_ascii=False)
                os.chmod(tmp_c, 0o600)
                os.replace(tmp_c, hc_cache_p)
        except Exception:
            pass

    return {
        "ok": True,
        "mode": "deep" if deep else "quick",
        "version": version,
        "timestamp": int(time.time()),
        "duration_ms": int((time.monotonic() - t0) * 1000),
        "score": score,
        "status": overall,
        "counts": {"ok": ok_tot, "warn": warn_tot, "fail": fail_tot, "info": info_tot},
        "autofixable": bool(fix_plan),
        "fix_plan": fix_plan,
        "daily_enabled": daily_en,
        "layers": layers,
    }


def _wrap_notification(tag_raw: str, tag_colored: str, body: str, width: int, body_color: str = "", reset: str = "") -> list[str]:
    """Wrap body so every continuation line begins directly under the first uppercase letter of body."""
    indent_len = len(tag_raw)  # Always 10 visible columns ("  [OK]    ", "  [WARN]  ", etc.)
    avail = max(32, width - indent_len)
    wrapped = textwrap.wrap(body, width=avail, break_long_words=False, break_on_hyphens=False) or [""]
    out_lines = []
    for idx, seg in enumerate(wrapped):
        prefix = tag_colored if idx == 0 else (" " * indent_len)
        if body_color:
            out_lines.append(f"{prefix}{body_color}{seg}{reset}")
        else:
            out_lines.append(f"{prefix}{seg}")
    return out_lines


def format_text_report(res: dict, layer_id: str = "", color: bool = False, width: int = 0) -> str:
    if width <= 0:
        try:
            cols = shutil.get_terminal_size(fallback=(76, 24)).columns
            width = max(57, min(78, cols))
        except Exception:
            width = 76

    C_CYN = "\033[0;36m" if color else ""
    C_YEL = "\033[1;33m" if color else ""
    C_GRN = "\033[0;32m" if color else ""
    C_RED = "\033[0;31m" if color else ""
    C_NC  = "\033[0m"    if color else ""

    bar = f"{C_CYN}{'=' * 57}{C_NC}"
    dur_s = (res.get("duration_ms", 0) or 0) / 1000.0
    cnt = res.get("counts", {})
    score = int(res.get("score", 0) or 0)
    sc_col = C_GRN if score >= 90 else (C_YEL if score >= 70 else C_RED)

    lines = [
        bar,
        f" Диагностика сервера Angum ({C_YEL}{res.get('version', '')}{C_NC}) — {sc_col}{score}/100{C_NC} ({dur_s:.1f}с)",
        f" OK: {C_GRN}{cnt.get('ok', 0)}{C_NC} | WARN: {C_YEL}{cnt.get('warn', 0)}{C_NC} | FAIL: {C_RED}{cnt.get('fail', 0)}{C_NC}",
        bar,
    ]

    tag_map = {
        "ok":   ("  [OK]    ", f"  {C_GRN}[OK]{C_NC}    ", ""),
        "warn": ("  [WARN]  ", f"  {C_YEL}[WARN]{C_NC}  ", C_YEL),
        "fail": ("  [FAIL]  ", f"  {C_RED}[FAIL]{C_NC}  ", C_RED),
        "info": ("  [INFO]  ", f"  {C_YEL}[INFO]{C_NC}  ", ""),
    }

    layers = [l for l in res.get("layers", []) if not layer_id or l["id"] == layer_id]
    tot_l = len(layers)
    for idx, l in enumerate(layers, 1):
        lines.append("")
        lines.append(f" {C_YEL}[{idx}/{tot_l}] {l['title']}:{C_NC}")
        if not l["checks"]:
            lines.extend(_wrap_notification("  [INFO]  ", f"  {C_YEL}[INFO]{C_NC}  ", "Нет активных компонентов в этом узле", width))
            continue
        for c in l["checks"]:
            raw_t, col_t, body_c = tag_map.get(c["status"], tag_map["info"])
            det = f": {c['detail']}" if c.get("detail") else ""
            body = f"{c['name']}{det}"
            lines.extend(_wrap_notification(raw_t, col_t, body, width, body_color=body_c, reset=C_NC if body_c else ""))

    lines.append("")
    lines.append(bar)
    fail_n = int(cnt.get("fail", 0) or 0)
    warn_n = int(cnt.get("warn", 0) or 0)
    if fail_n == 0 and warn_n == 0:
        lines.append(f" {C_GRN}Итог диагностики: Проблем не обнаружено ({score}/100).{C_NC}")
    else:
        lines.append(f" {C_YEL}Итог диагностики: Крит. ошибок: {fail_n}, предупреждений: {warn_n} ({score}/100).{C_NC}")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Angum Unified Deep Server Healthcheck Engine")
    ap.add_argument("--mode", choices=("quick", "deep"), default="deep")
    ap.add_argument("--format", choices=("json", "text"), default="json")
    ap.add_argument("--layer", default="")
    ap.add_argument("--version", default="v4.10.5")
    ap.add_argument("--color", action="store_true")
    ap.add_argument("--width", type=int, default=0)
    args = ap.parse_args(argv)

    res = run_healthcheck(mode=args.mode, version=args.version)
    if args.format == "text":
        print(format_text_report(res, layer_id=args.layer, color=args.color, width=args.width))
        return min(255, int(res["counts"]["fail"]))
    print(json.dumps(res, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
