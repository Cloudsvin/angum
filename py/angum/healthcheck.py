#!/usr/bin/env python3
"""Angum Server Healthcheck Engine (v4.10.0).

Structured multi-layer self-check engine supporting:
  - quick mode (~2-3s): host resources, configs/TLS, services, DB consistency, security
  - deep mode (~10-15s): adds live TLS/SNI probes, XHTTP path probe, tunnel RTT/IP probes,
    UA-based subscription E2E tests, and Telegram Bot API getMe check.
"""

from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import datetime
import json
import os
import re
import shutil
import socket
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.request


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


def _load_settings(path: str) -> dict[str, str]:
    res: dict[str, str] = {}
    if not path or not os.path.isfile(path):
        return res
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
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
    for fmt in ("%b %d %H:%M:%S %Y %Z", "%b  %d %H:%M:%S %Y %Z"):
        try:
            dt = datetime.datetime.strptime(raw, fmt)
            now = datetime.datetime.utcnow()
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

    def add(self, cid: str, name: str, status: str, detail: str = "", autofixable: bool = False) -> None:
        self.checks.append({
            "id": cid,
            "name": name,
            "status": status,
            "detail": detail,
            "autofixable": bool(autofixable),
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

        if self.summary_parts:
            summary = ", ".join(self.summary_parts[:3])
        elif fail_c > 0:
            summary = f"{fail_c} крит., {warn_c} предупр." if warn_c else f"{fail_c} крит."
        elif warn_c > 0:
            summary = f"{warn_c} предупрежд."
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

    # 1. RAM & Swap
    try:
        mem: dict[str, int] = {}
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            for ln in f:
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

    # 2. Disk & Inodes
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

    # 3. CPU Load Average
    try:
        l1, l5, _ = os.getloadavg()
        cores = os.cpu_count() or 1
        st = "fail" if l5 >= cores * 4 else ("warn" if l5 >= cores * 2 else "ok")
        lb.add("cpu_load", "Нагрузка CPU", st, f"LA {l1:.2f} / {l5:.2f} (ядер: {cores})")
    except Exception:
        pass

    # 4. NTP time sync
    if _which("timedatectl"):
        rc, out, _ = _run(["timedatectl", "show", "-p", "NTPSynchronized", "--value"], timeout=3.0)
        if rc == 0 and out in ("yes", "no"):
            if out == "yes":
                lb.add("ntp", "Синхронизация времени (NTP)", "ok", "активна")
                lb.note_summary("NTP OK")
            else:
                lb.add("ntp", "Синхронизация времени (NTP)", "warn", "часы не синхронизированы — риск ошибок TLS/AWG")
                lb.note_summary("NTP OFF")

    # 5. OOM killer in last 24h
    oom_hits = 0
    if _which("journalctl"):
        rc, out, _ = _run(["journalctl", "-k", "--since", "24 hours ago", "--no-pager", "-q"], timeout=4.0)
        if rc == 0 and out:
            oom_hits = sum(1 for ln in out.splitlines() if "out of memory" in ln.lower() or "killed process" in ln.lower())
    if oom_hits > 0:
        lb.add("oom", "OOM-killer ядра (24 ч)", "fail", f"обнаружено {oom_hits} событий нехватки памяти")
    else:
        lb.add("oom", "OOM-killer ядра (24 ч)", "ok", "инцидентов не было")

    # 6. Journald disk usage
    if _which("journalctl"):
        rc, out, _ = _run(["journalctl", "--disk-usage"], timeout=3.0)
        if rc == 0 and out:
            m = re.search(r"([0-9.]+)\s*([KMG])", out)
            if m:
                val, unit = float(m.group(1)), m.group(2)
                j_mb = val * 1024.0 if unit == "G" else (val / 1024.0 if unit == "K" else val)
                st = "warn" if j_mb > 250 else "ok"
                lb.add("journal_size", "Размер логов journald", st, f"{val:g}{unit}")

    # 7. Systemd failed units & Angum unit hardening
    if _which("systemctl"):
        rc, out, _ = _run(["systemctl", "--failed", "--no-legend", "--plain"], timeout=3.0)
        if rc == 0:
            failed_units = [ln.split()[0] for ln in out.splitlines() if ln.strip()]
            angum_failed = [u for u in failed_units if "angum" in u or "awg-quick" in u or "nginx" in u]
            if angum_failed:
                lb.add("systemd_failed", "Службы systemd", "fail", f"упавшие службы: {', '.join(angum_failed[:4])}", autofixable=True)
            elif failed_units:
                lb.add("systemd_failed", "Службы systemd", "warn", f"сторонние failed-юниты: {', '.join(failed_units[:3])}")
            else:
                lb.add("systemd_failed", "Службы systemd", "ok", "нет упавших юнитов")

    # Unit hardening check (TimeoutStopSec / StartLimitIntervalSec=0)
    nv_svc = ctx["naive_svc"]
    if os.path.isfile(nv_svc):
        txt = open(nv_svc, "r", encoding="utf-8", errors="ignore").read()
        if "TimeoutStopSec=" in txt and "StartLimitIntervalSec=0" in txt:
            lb.add("unit_naive", "Юнит angum-naive.service", "ok", "TimeoutStopSec и StartLimitIntervalSec=0 заданы")
        else:
            lb.add("unit_naive", "Юнит angum-naive.service", "warn", "нет TimeoutStopSec=10 или StartLimitIntervalSec=0", autofixable=True)

    xr_svc = ctx["xray_svc"]
    if os.path.isfile(xr_svc):
        txt = open(xr_svc, "r", encoding="utf-8", errors="ignore").read()
        if "StartLimitIntervalSec=0" in txt:
            lb.add("unit_xray", "Юнит angum-xray.service", "ok", "StartLimitIntervalSec=0 задан")
        else:
            lb.add("unit_xray", "Юнит angum-xray.service", "warn", "нет StartLimitIntervalSec=0", autofixable=True)

    # 8. Reboot flag & dpkg integrity
    if os.path.exists("/var/run/reboot-required"):
        lb.add("reboot_req", "Перезагрузка ОС", "warn", "активен флаг /var/run/reboot-required")
    else:
        lb.add("reboot_req", "Перезагрузка ОС", "ok", "не требуется")

    if deep and _which("dpkg"):
        rc, _, _ = _run(["dpkg", "--audit"], timeout=5.0)
        lb.add("dpkg", "База пакетов dpkg", "ok" if rc == 0 else "fail", "целостна" if rc == 0 else "обнаружены битые пакеты", autofixable=(rc != 0))

    return lb.build()


def _check_configs(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("configs", "Конфиги и TLS", "Конфиги/TLS")
    st_cfg = ctx["settings"]
    tcp_ss = ctx["tcp_ss"]

    # 1. Caddyfile syntax, grace_period 5s & root TLS block
    caddy_f = ctx["naive_caddyfile"]
    naive_dom = st_cfg.get("NAIVE_DOMAIN", "")
    if os.path.isfile(caddy_f):
        c_txt = open(caddy_f, "r", encoding="utf-8", errors="ignore").read()
        if os.path.isfile(ctx["naive_bin"]) and os.access(ctx["naive_bin"], os.X_OK):
            rc, _, err = _run([ctx["naive_bin"], "validate", "--config", caddy_f, "--adapter", "caddyfile"], timeout=6.0)
            lb.add("caddy_val", "Валидация Caddyfile", "ok" if rc == 0 else "fail", "Valid configuration" if rc == 0 else err[:120], autofixable=(rc != 0))
        has_gp = "grace_period 5s" in c_txt
        bad_catchall = bool(naive_dom and re.search(rf"^:443,\s*{re.escape(naive_dom)}:443", c_txt, re.M))
        if has_gp and not bad_catchall:
            lb.add("caddy_contract", "Контракт Caddy (TLS/Grace)", "ok", "grace_period 5s, автопродление корневого домена активно")
        else:
            probs = []
            if not has_gp:
                probs.append("нет grace_period 5s")
            if bad_catchall:
                probs.append("catch-all :443 блокирует автопродление TLS")
            lb.add("caddy_contract", "Контракт Caddy (TLS/Grace)", "warn", "; ".join(probs), autofixable=True)

    # 2. Xray config syntax & trustedXForwardedFor
    xr_conf = ctx["xray_conf"]
    if os.path.isfile(xr_conf):
        try:
            xc = json.load(open(xr_conf, "r", encoding="utf-8"))
            vless_inbs = [i for i in xc.get("inbounds", []) if i.get("protocol") == "vless"]
            has_tff = bool(vless_inbs) and all(
                bool(((i.get("streamSettings") or {}).get("sockopt") or {}).get("trustedXForwardedFor"))
                for i in vless_inbs
            )
            if has_tff:
                lb.add("xray_tff", "Xray trustedXForwardedFor", "ok", "реальные IP клиентов включены")
            else:
                lb.add("xray_tff", "Xray trustedXForwardedFor", "warn", "не задан — анти-шеринг не видит реальные IP Xray", autofixable=True)
        except Exception as e:
            lb.add("xray_json", "JSON конфиг Xray", "fail", f"ошибка чтения: {e}", autofixable=True)

        if os.path.isfile(ctx["xray_bin"]) and os.access(ctx["xray_bin"], os.X_OK):
            rc, _, err = _run([ctx["xray_bin"], "run", "-test", "-c", xr_conf], timeout=6.0)
            lb.add("xray_val", "Валидация Xray-core", "ok" if rc == 0 else "fail", "Configuration OK" if rc == 0 else err[:120], autofixable=(rc != 0))

        api_port = int(st_cfg.get("XRAY_API_PORT", "10085") or 10085)
        if _svc_active("angum-xray.service"):
            ok_api = _port_listening(tcp_ss, api_port, "127.0.0.1")
            lb.add("xray_api", f"Xray gRPC API (:{api_port})", "ok" if ok_api else "warn", "доступен" if ok_api else "порт не слушается")

    # 3. Sing-box config check
    sb_conf = ctx["singbox_conf"]
    if os.path.isfile(sb_conf):
        if os.path.isfile(ctx["singbox_bin"]) and os.access(ctx["singbox_bin"], os.X_OK):
            rc, _, err = _run([ctx["singbox_bin"], "check", "-c", sb_conf], timeout=6.0)
            lb.add("sb_val", "Валидация Sing-box", "ok" if rc == 0 else "fail", "конфигурация валидна" if rc == 0 else err[:120], autofixable=(rc != 0))
        else:
            try:
                json.load(open(sb_conf, "r", encoding="utf-8"))
                lb.add("sb_val", "JSON Sing-box", "ok", "валидный JSON")
            except Exception as e:
                lb.add("sb_val", "JSON Sing-box", "fail", str(e), autofixable=True)

    # 4. Nginx syntax & rate-limit zone
    if os.path.isfile(ctx["nginx_decoy_conf"]):
        if _which("nginx"):
            rc, _, err = _run(["nginx", "-t"], timeout=5.0)
            lb.add("nginx_val", "Синтаксис Nginx (nginx -t)", "ok" if rc == 0 else "fail", "OK" if rc == 0 else err[:120], autofixable=(rc != 0))
        if os.path.isfile(ctx["nginx_subs_map"]) and os.path.isfile(ctx["nginx_subs_inc"]):
            m_txt = open(ctx["nginx_subs_map"], "r", encoding="utf-8", errors="ignore").read()
            i_txt = open(ctx["nginx_subs_inc"], "r", encoding="utf-8", errors="ignore").read()
            if "zone=angum_subs" in m_txt and "limit_req zone=angum_subs" in i_txt:
                lb.add("nginx_rl", "Rate-limit подписок (/s/)", "ok", "активен (15r/m, burst=20)")
            else:
                lb.add("nginx_rl", "Rate-limit подписок (/s/)", "warn", "не применён — пересоберите подписки", autofixable=True)
            if "singbox.json" in i_txt:
                lb.add("subs_stale", "Устаревшие маршруты подписок", "warn", "обнаружены ссылки на singbox.json", autofixable=True)

    # 5. Script freshness markers
    tf_sh = os.path.join(ctx["workdir"], "traffic_flush.sh")
    if os.path.isfile(tf_sh):
        t_txt = open(tf_sh, "r", encoding="utf-8", errors="ignore").read()
        if "sharing_guard_v4" in t_txt:
            lb.add("tf_ver", "Скрипт traffic_flush.sh", "ok", "актуален (v4)")
        else:
            lb.add("tf_ver", "Скрипт traffic_flush.sh", "warn", "устаревшая версия (нужен автофикс)", autofixable=True)

    wd_sh = ctx["watchdog_script"]
    if os.path.isfile(wd_sh):
        w_txt = open(wd_sh, "r", encoding="utf-8", errors="ignore").read()
        if "watchdog_v2_entrypoints" in w_txt:
            lb.add("wd_ver", "Скрипт watchdog.sh", "ok", "актуален (v2, входные службы)")
        else:
            lb.add("wd_ver", "Скрипт watchdog.sh", "warn", "устаревшая версия без контроля Caddy/Xray", autofixable=True)

    # 6. Secret file permissions (no world-readable bits)
    bad_perms = []
    for p_chk in (ctx["wg_conf"], ctx["naive_users"], ctx["bot_conf"], ctx["client_meta"], ctx["xray_conf"]):
        if os.path.isfile(p_chk):
            mode = _perm_octal(p_chk)
            if mode >= 0 and (mode & 0o077):
                bad_perms.append(f"{os.path.basename(p_chk)}({oct(mode)[2:]})")
    if bad_perms:
        lb.add("perms", "Права на секретные файлы", "warn", f"слишком открытые права: {', '.join(bad_perms)}", autofixable=True)
    else:
        lb.add("perms", "Права на секретные файлы", "ok", "защищены (600)")

    # 7. TLS certificates across all domains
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

    if cert_summary:
        lb.note_summary(", ".join(cert_summary[:2]))

    return lb.build()


def _check_protocols(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("protocols", "Входные протоколы", "Протоколы")
    st_cfg = ctx["settings"]
    tcp_ss, udp_ss = ctx["tcp_ss"], ctx["udp_ss"]
    active_protos = []

    # 1. AmneziaWG 3.1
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
            lb.add("awg_svc", "AmneziaWG 3.1 (wg0)", "fail", "; ".join(det), autofixable=True)

        rc_n, nft_out, _ = _run(["nft", "list", "table", "ip", "angum-wg-wg0"], timeout=3.0)
        ks_ok = (rc_n == 0 and 'oifname "sb0" accept' in nft_out and "maxseg" in nft_out and "masquerade" not in nft_out)
        lb.add("awg_ks", "AWG Kill Switch (wg0 -> sb0)", "ok" if ks_ok else "fail", "активен" if ks_ok else "отсутствует или устарел", autofixable=(not ks_ok))

    # 2. NaiveProxy / Caddy
    naive_port = int(st_cfg.get("NAIVE_PORT", "443") or 443)
    naive_dom = st_cfg.get("NAIVE_DOMAIN", "")
    if os.path.isfile(ctx["naive_caddyfile"]):
        nv_up = _svc_active("angum-naive.service") and _port_listening(tcp_ss, naive_port)
        lb.add("naive_svc", f"NaiveProxy / Caddy (:{naive_port})", "ok" if nv_up else "fail", "активен и слушает TCP" if nv_up else "служба остановлена или порт не слушается", autofixable=(not nv_up))
        if nv_up:
            active_protos.append("NaiveProxy")

        quic_open = bool(re.search(rf"angum-naive.*:{naive_port}(?:\s|$)", udp_ss))
        lb.add("naive_udp", "NaiveProxy TCP-only (без QUIC)", "fail" if quic_open else "ok", "обнаружен UDP-сокет!" if quic_open else "UDP/QUIC отключён", autofixable=quic_open)

        up_ok = _port_listening(tcp_ss, 10881, "127.0.0.1")
        lb.add("naive_up", "Связка NaiveProxy -> Sing-box (:10881)", "ok" if up_ok else "fail", "порт 10881 доступен" if up_ok else "127.0.0.1:10881 не отвечает", autofixable=(not up_ok))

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
            hver = parts[1] if len(parts) > 1 else "?"
            if rc == 0 and code in ("200", "301", "302", "307", "308"):
                lb.add("e2e_naive_tls", f"E2E TLS/SNI ({naive_dom})", "ok", f"HTTP {code}, протокол {hver}, заглушка отдаётся")
            elif code == "407":
                lb.add("e2e_naive_tls", f"E2E TLS/SNI ({naive_dom})", "fail", "вернул 407 Proxy Auth вместо заглушки (probe_resistance сломан!)")
            else:
                lb.add("e2e_naive_tls", f"E2E TLS/SNI ({naive_dom})", "fail", f"HTTP {code} ({err[:80]})")

    # 3. Xray VLESS XHTTP
    if os.path.isfile(ctx["xray_conf"]):
        d_port = int(st_cfg.get("XRAY_DIRECT_PORT", "10443") or 10443)
        xr_up = _svc_active("angum-xray.service") and _port_listening(tcp_ss, d_port, "127.0.0.1")
        lb.add("xray_svc", f"Xray VLESS XHTTP (:{d_port})", "ok" if xr_up else "fail", "активен" if xr_up else "служба не активна или не слушает порт", autofixable=(not xr_up))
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
                    lb.add("e2e_xray_path", f"E2E XHTTP ({xr_dom})", "ok", f"Caddy -> Xray h2c отвечает (HTTP {code})")
                else:
                    lb.add("e2e_xray_path", f"E2E XHTTP ({xr_dom})", "fail", f"Caddy -> Xray сбой (HTTP {code} {err[:60]})")

            # Check real client IP logging in Xray access log
            xlog = ctx["xray_access_log"]
            if os.path.isfile(xlog):
                try:
                    lines = open(xlog, "r", encoding="utf-8", errors="ignore").read().splitlines()[-100:]
                    cli_lines = [ln for ln in lines if "email:" in ln and "[api -> api]" not in ln]
                    if cli_lines:
                        loopback_cnt = sum(1 for ln in cli_lines if "from tcp:127.0.0.1:" in ln or "from 127.0.0.1:" in ln)
                        if loopback_cnt == len(cli_lines):
                            lb.add("xray_real_ip", "Логирование реальных IP Xray", "warn", "в access-логе только 127.0.0.1 — перезапустите Xray после обновления trustedXForwardedFor")
                        else:
                            lb.add("xray_real_ip", "Логирование реальных IP Xray", "ok", "фиксируются внешние IP клиентов")
                except Exception:
                    pass

    # 4. OpenFlux (ONLY if installed!)
    if os.path.isfile(ctx["openflux_conf"]):
        of_en = st_cfg.get("OPENFLUX_ENABLED", "off") == "on"
        if not of_en:
            lb.add("openflux_svc", "OpenFlux", "info", "остановлен вручную")
        else:
            lb.add("openflux_svc", "OpenFlux", "ok", "включён")
            active_protos.append("OpenFlux")

    if active_protos:
        lb.note_summary(", ".join(active_protos))
    return lb.build()


def _probe_channel(title: str, curl_args: list[str]) -> tuple[str, bool, str]:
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
        return title, True, f"{ms} мс{ip_txt}"
    return title, False, "таймаут / нет ответа"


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
        lb.add("singbox_svc", "Маршрутизатор Sing-box", "fail", "служба, sb0 или порты 10880/10881 не активны", autofixable=True)

    # Clash API
    clash_ok = False
    try:
        with urllib.request.urlopen("http://127.0.0.1:9090/version", timeout=1.5) as r:
            if r.status == 200:
                clash_ok = True
    except Exception:
        pass
    lb.add("clash_api", "Sing-box Clash API (:9090)", "ok" if clash_ok else "warn", "отвечает" if clash_ok else "недоступен")

    # nftables & ip rule 111
    rc_nft, _, _ = _run(["nft", "list", "table", "ip", "angum_singbox"], timeout=2.0)
    rc_ipr, ipr_out, _ = _run(["ip", "rule", "show"], timeout=2.0)
    if rc_nft == 0 and rc_ipr == 0 and "lookup 111" in ipr_out:
        lb.add("sb_routing", "Правила перехвата (nft / Table 111)", "ok", "активны")
    else:
        lb.add("sb_routing", "Правила перехвата (nft / Table 111)", "fail", "отсутствует angum_singbox или lookup 111", autofixable=True)

    # GeoIP / Geosite .srs count
    srs_dir = ctx["sb_rulesets_dir"]
    srs_cnt = 0
    if os.path.isdir(srs_dir):
        srs_cnt = sum(1 for fn in os.listdir(srs_dir) if fn.endswith(".srs") and os.path.getsize(os.path.join(srs_dir, fn)) > 64)
    lb.add("geo_srs", "Базы GeoIP / Geosite (.srs)", "ok" if srs_cnt >= 7 else "warn", f"загружено {srs_cnt} шт.", autofixable=(srs_cnt < 7))

    # Configured tunnels
    probe_jobs: list[tuple[str, str, list[str]]] = []
    if sb_ports:
        probe_jobs.append(("probe_sb", "Выход Sing-box (:10881)", ["--socks5-hostname", "127.0.0.1:10881"]))

    for idx in (1, 2):
        iface = f"extwg{idx}"
        if os.path.isfile(os.path.join(ctx["conf_dir"], f"{iface}.conf")):
            rc_i, _, _ = _run(["ip", "link", "show", iface], timeout=2.0)
            up = (rc_i == 0 and _svc_active(f"awg-quick@{iface}"))
            lb.add(f"tun_{iface}", f"Туннель WG{idx} ({iface})", "ok" if up else "fail", "активен" if up else "остановлен", autofixable=(not up))
            if up:
                probe_jobs.append((f"probe_{iface}", f"WG{idx} ({iface})", ["--interface", iface]))

    if st_cfg.get("WARP_ENABLED", "off") == "on":
        warp_up = os.path.isfile(os.path.join(ctx["workdir"], "warp.json")) and _port_listening(tcp_ss, 10882, "127.0.0.1")
        lb.add("tun_warp", "Cloudflare WARP (:10882)", "ok" if warp_up else "fail", "активен" if warp_up else "не запущен", autofixable=(not warp_up))
        if warp_up:
            probe_jobs.append(("probe_warp", "WARP", ["--socks5-hostname", "127.0.0.1:10882"]))

    if os.path.isfile(os.path.join(ctx["workdir"], "psiphon", "psiphon.config")):
        psi_up = _svc_active("angum-psiphon.service") and _port_listening(tcp_ss, 1081, "127.0.0.1")
        lb.add("tun_psiphon", "Psiphon (:1081)", "ok" if psi_up else "fail", "активен" if psi_up else "остановлен", autofixable=(not psi_up))
        if psi_up:
            probe_jobs.append(("probe_psiphon", "Psiphon", ["--socks5-hostname", "127.0.0.1:1081"]))

    op_conf = os.path.join(ctx["workdir"], "opera", "opera.conf")
    if os.path.isfile(op_conf):
        op_up = _svc_active("angum-opera.service") and _port_listening(tcp_ss, 18080, "127.0.0.1")
        lb.add("tun_opera", "Opera Proxy (:18080)", "ok" if op_up else "fail", "активен" if op_up else "остановлен", autofixable=(not op_up))
        if op_up:
            op_cfg = _load_settings(op_conf)
            op_args = ["--socks5-hostname", "127.0.0.1:18080"] if op_cfg.get("OPERA_MODE") == "socks5" else ["-x", "http://127.0.0.1:18080"]
            probe_jobs.append(("probe_opera", "Opera", op_args))

    if deep and _which("curl"):
        # DNS check
        try:
            socket.getaddrinfo("cloudflare.com", 443, socket.AF_INET)
            lb.add("dns_resolve", "DNS-резолв сервера", "ok", "cloudflare.com резолвится")
        except Exception as e:
            lb.add("dns_resolve", "DNS-резолв сервера", "fail", f"ошибка DNS: {e}")

        if probe_jobs:
            with ThreadPoolExecutor(max_workers=min(6, len(probe_jobs))) as ex:
                futs = [(cid, title, ex.submit(_probe_channel, title, args)) for cid, title, args in probe_jobs]
                for cid, title, fut in futs:
                    _, ok_p, det = fut.result()
                    lb.add(cid, f"E2E {title}", "ok" if ok_p else "warn", det)
                    if ok_p:
                        lb.note_summary(f"{title.split()[0]} {det.split(' ·')[0]}")

    return lb.build()


def _check_subs(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("subs", "Подписки и клиенты", "Подписки")
    st_cfg = ctx["settings"]

    # 1. JSON files integrity
    meta_clients: dict = {}
    for j_id, j_lbl, j_path in (
        ("json_meta", "client_meta.json", ctx["client_meta"]),
        ("json_traffic", "client_traffic.json", ctx["traffic_db"]),
        ("json_bot", "bot.json", ctx["bot_conf"]),
    ):
        if os.path.isfile(j_path):
            try:
                data = json.load(open(j_path, "r", encoding="utf-8"))
                if j_id == "json_meta":
                    meta_clients = data.get("clients") or {}
                lb.add(j_id, f"База {j_lbl}", "ok", "валидный JSON")
            except Exception as e:
                lb.add(j_id, f"База {j_lbl}", "fail", f"повреждён JSON: {e}")

    # 2. Duplicate TG IDs (1-to-1 invariant)
    tg_map: dict[str, list[str]] = {}
    for cname, m in meta_clients.items():
        tid = str((m or {}).get("tg_id", "") or "").strip()
        if tid:
            tg_map.setdefault(tid, []).append(cname)
    dup_tg = {k: v for k, v in tg_map.items() if len(v) > 1}
    if dup_tg:
        sample = ", ".join(f"{k}:{'/'.join(v)}" for k, v in list(dup_tg.items())[:2])
        lb.add("tg_1to1", "Привязка Telegram 1-к-1", "warn", f"дубликаты TG ID ({sample})")
    else:
        lb.add("tg_1to1", "Привязка Telegram 1-к-1", "ok", f"нарушений нет (привязано: {len(tg_map)})")

    # 3. WG duplicate IPs & client list consistency
    wg_clients: set[str] = set()
    dup_ips: list[str] = []
    if os.path.isfile(ctx["wg_conf"]):
        seen_ips: set[str] = set()
        for ln in open(ctx["wg_conf"], "r", encoding="utf-8", errors="ignore"):
            mc = re.match(r"^# Client:\s*([^\s\[]+)", ln)
            if mc:
                wg_clients.add(mc.group(1))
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
        for ln in open(ctx["naive_users"], "r", encoding="utf-8", errors="ignore"):
            s = ln.strip()
            if not s or ":" not in s:
                continue
            u = s.split(":", 1)[0]
            if u.startswith("#PAUSED#"):
                u = u[len("#PAUSED#"):]
            elif u.startswith("#"):
                continue
            if u:
                nv_clients.add(u)

    all_clients = wg_clients | nv_clients
    missing_meta = sorted(c for c in all_clients if c not in meta_clients)
    if missing_meta:
        lb.add("cli_orphans", "Синхронизация метаданных клиентов", "warn", f"нет в client_meta.json: {', '.join(missing_meta[:4])}", autofixable=True)
    else:
        lb.add("cli_orphans", "Синхронизация метаданных клиентов", "ok", f"{len(all_clients)}/{len(all_clients)} синхронизированы")
        lb.note_summary(f"{len(all_clients)}/{len(all_clients)} клиенты OK")

    # 4. AWG client obfuscation sync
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
                for ln in open(os.path.join(ctx["clients_dir"], fn), "r", encoding="utf-8", errors="ignore"):
                    if "=" in ln:
                        k, v = ln.split("=", 1)
                        k = k.strip()
                        if k in req_map and k not in c_vals:
                            c_vals[k] = v.strip()
                if any(req_map[k] and c_vals.get(k, "") != req_map[k] for k in req_map):
                    unsynced += 1
            if unsynced > 0:
                lb.add("awg_sync", "Синхронизация обфускации AWG", "warn", f"рассинхрон у {unsynced} клиентов", autofixable=True)
            else:
                lb.add("awg_sync", "Синхронизация обфускации AWG", "ok", "все .conf актуальны")

    # 5. Deep mode: E2E subscription HTTP tests by User-Agent
    naive_dom = st_cfg.get("NAIVE_DOMAIN", "")
    if deep and naive_dom and os.path.isfile(ctx["nginx_subs_inc"]) and _which("curl"):
        sample_tok = ""
        for cname, m in meta_clients.items():
            tok = str((m or {}).get("sub_token", "") or "").strip()
            if tok and os.path.isdir(os.path.join(ctx["subs_dir"], tok)):
                sample_tok = tok
                break
        if sample_tok:
            sub_port = ctx["subs_http_port"]
            ua_tests = [
                ("Throne/1.0", f"/s/{sample_tok}", True, "routing"),
                ("Karing/1.0", f"/s/{sample_tok}", True, ""),
                ("Incy/1.0", f"/s/{sample_tok}", True, ""),
                ("Mozilla/5.0", f"/s/{sample_tok}", False, ""),
                ("Mozilla/5.0", f"/s/{sample_tok}/open/throne", False, ""),
                ("Mozilla/5.0", f"/s/{sample_tok}/open/karing", False, ""),
                ("Mozilla/5.0", f"/s/{sample_tok}/open/incy", False, ""),
            ]
            bad_ua = []
            for ua, path, expect_b64, must_hdr in ua_tests:
                rc, out, _ = _run([
                    "curl", "-sS", "-i",
                    "-H", f"Host: {naive_dom}",
                    "-A", ua,
                    "--connect-timeout", "2", "--max-time", "4",
                    f"http://127.0.0.1:{sub_port}{path}",
                ], timeout=5.0)
                if rc != 0 or "\r\n\r\n" not in out:
                    bad_ua.append(f"{ua}:{path}(err)")
                    continue
                hdrs, body = out.split("\r\n\r\n", 1)
                first_ln = hdrs.splitlines()[0] if hdrs else ""
                if " 200 " not in first_ln:
                    bad_ua.append(f"{ua}:{path}({first_ln[-15:]})")
                    continue
                if expect_b64:
                    try:
                        raw = base64.b64decode(body.strip(), validate=True)
                        if not raw:
                            bad_ua.append(f"{ua}(empty)")
                    except Exception:
                        bad_ua.append(f"{ua}(bad_b64)")
                if must_hdr and f"{must_hdr}:" not in hdrs.lower():
                    bad_ua.append(f"{ua}(no_{must_hdr})")
            if bad_ua:
                lb.add("e2e_subs", "E2E выдача подписок (UA/Open)", "fail", f"ошибки: {', '.join(bad_ua[:3])}", autofixable=True)
            else:
                lb.add("e2e_subs", "E2E выдача подписок (UA/Open)", "ok", "Throne/Karing/Incy/Portal/Open — все 200 OK")
                lb.note_summary("UA-тесты OK")
        else:
            lb.add("e2e_subs", "E2E выдача подписок (UA/Open)", "info", "нет клиентов с активной подпиской")

    return lb.build()


def _check_control(ctx: dict, deep: bool) -> dict:
    lb = LayerBuilder("control", "Бот, таймеры и защита", "Бот/Защита")
    st_cfg = ctx["settings"]

    # 1. Telegram Bot service & logs & getMe
    if os.path.isfile(ctx["bot_conf"]):
        bot_up = _svc_active("angum-bot.service")
        lb.add("bot_svc", "Служба angum-bot.service", "ok" if bot_up else "fail", "работает" if bot_up else "остановлена")
        if _which("journalctl"):
            rc, out, _ = _run(["journalctl", "-u", "angum-bot.service", "--since", "1 hour ago", "--no-pager", "-q"], timeout=3.0)
            if rc == 0:
                errs = sum(1 for ln in out.splitlines() if "Traceback" in ln or "[ERROR]" in ln)
                lb.add("bot_logs", "Ошибки бота за 1 ч", "warn" if errs > 0 else "ok", f"найдено {errs} ошибок" if errs > 0 else "чисто")
        if deep and bot_up:
            try:
                tok = str(json.load(open(ctx["bot_conf"], "r", encoding="utf-8")).get("token", "") or "")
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

    # 2. Systemd timers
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
            lb.add(t_id, t_lbl, "fail", "не активен", autofixable=True)
        else:
            lb.add(t_id, t_lbl, "info", "выключен")

    # 3. VPS security (UFW, SSH, Fail2Ban, sysctl)
    if _which("ufw"):
        rc, u_out, _ = _run(["ufw", "status"], timeout=3.0)
        if rc == 0 and re.search(r"\b(active|активен)\b", u_out, re.I):
            lb.add("ufw", "Фаервол UFW", "ok", "активен")
            if os.path.isfile(ctx["naive_caddyfile"]):
                np = st_cfg.get("NAIVE_PORT", "443") or "443"
                if f"{np}/tcp" not in u_out:
                    lb.add("ufw_naive", f"Порт {np}/tcp в UFW", "fail", "закрыт в UFW", autofixable=True)
            if os.path.isfile(ctx["wg_conf"]):
                sp = st_cfg.get("SERVER_PORT", "")
                if sp and f"{sp}/udp" not in u_out:
                    lb.add("ufw_awg", f"Порт {sp}/udp в UFW", "fail", "закрыт в UFW", autofixable=True)
        else:
            lb.add("ufw", "Фаервол UFW", "warn", "отключён или нет прав")

    if _which("sshd"):
        rc, s_out, _ = _run(["sshd", "-T"], timeout=3.0)
        if rc == 0:
            m = re.search(r"^passwordauthentication\s+(\S+)", s_out, re.M)
            if m:
                if m.group(1) == "no":
                    lb.add("ssh_auth", "SSH аутентификация", "ok", "только по ключам")
                else:
                    lb.add("ssh_auth", "SSH аутентификация", "warn", "вход по паролю включён")

    if _which("fail2ban-client") and os.path.isfile("/etc/fail2ban/jail.d/angum-sshd.local"):
        f2b_up = _svc_active("fail2ban")
        lb.add("f2b", "Fail2Ban", "ok" if f2b_up else "fail", "активен" if f2b_up else "остановлен", autofixable=(not f2b_up))

    try:
        ip_fwd = open("/proc/sys/net/ipv4/ip_forward").read().strip()
        bbr = open("/proc/sys/net/ipv4/tcp_congestion_control").read().strip()
        if ip_fwd == "1" and bbr == "bbr":
            lb.add("sysctl", "Сетевой тюнинг (IPv4 + BBR)", "ok", "ip_forward=1, bbr")
        else:
            lb.add("sysctl", "Сетевой тюнинг (IPv4 + BBR)", "warn", f"ip_forward={ip_fwd}, cc={bbr}", autofixable=True)
    except Exception:
        pass

    return lb.build()


def run_healthcheck(mode: str = "quick", version: str = "v4.10.0") -> dict:
    t0 = time.monotonic()
    deep = (mode == "deep")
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
        "cert_store": _env("ANGUM_NAIVE_CERT_STORE", "/var/lib/angum-certs"),
        "xray_conf": _env("ANGUM_XRAY_CONF", os.path.join(workdir, "xray", "config.json")),
        "xray_bin": _env("ANGUM_XRAY_BIN", os.path.join(workdir, "xray", "xray")),
        "xray_svc": _env("ANGUM_XRAY_SVC", "/etc/systemd/system/angum-xray.service"),
        "xray_access_log": _env("ANGUM_XRAY_ACCESS_LOG", "/run/angum-xray-access.log"),
        "singbox_bin": _env("ANGUM_SINGBOX_BIN", "/usr/local/bin/sing-box"),
        "singbox_conf": _env("ANGUM_SINGBOX_CONF", os.path.join(workdir, "singbox.json")),
        "sb_rulesets_dir": _env("ANGUM_SB_RULESETS_DIR", os.path.join(workdir, "singbox-rulesets")),
        "nginx_decoy_conf": _env("ANGUM_NGINX_DECOY_CONF", "/etc/nginx/sites-available/angum-decoy.conf"),
        "nginx_subs_inc": _env("ANGUM_NGINX_SUBS_INC", "/etc/nginx/angum-subs.inc"),
        "nginx_subs_map": _env("ANGUM_NGINX_SUBS_MAP", "/etc/nginx/conf.d/angum-subs-map.conf"),
        "subs_dir": _env("ANGUM_SUBS_DIR", "/var/lib/angum-subs"),
        "subs_http_port": int(_env("ANGUM_SUBS_HTTP_PORT", "8480")),
        "watchdog_script": _env("ANGUM_WATCHDOG_SCRIPT", os.path.join(workdir, "ext_watchdog.sh")),
        "openflux_conf": _env("ANGUM_OPENFLUX_CONF", os.path.join(workdir, "openflux", "openflux.conf")),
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
    autofixable = any(c.get("autofixable") and c.get("status") in ("warn", "fail") for l in layers for c in l["checks"])
    daily_en = _svc_active("angum-health.timer") or _svc_enabled("angum-health.timer")

    return {
        "ok": True,
        "mode": "deep" if deep else "quick",
        "version": version,
        "timestamp": int(time.time()),
        "duration_ms": int((time.monotonic() - t0) * 1000),
        "score": score,
        "status": overall,
        "counts": {"ok": ok_tot, "warn": warn_tot, "fail": fail_tot, "info": info_tot},
        "autofixable": autofixable,
        "daily_enabled": daily_en,
        "layers": layers,
    }


def format_text_report(res: dict, layer_id: str = "") -> str:
    mode_lbl = "Глубокая E2E" if res.get("mode") == "deep" else "Быстрая"
    dur_s = (res.get("duration_ms", 0) or 0) / 1000.0
    cnt = res.get("counts", {})
    lines = [
        "=========================================================",
        f" Здоровье сервера Angum ({res.get('version', '')}) — {res.get('score', 0)}/100",
        f" Режим: {mode_lbl} ({dur_s:.1f}с) | OK: {cnt.get('ok', 0)} | WARN: {cnt.get('warn', 0)} | FAIL: {cnt.get('fail', 0)}",
        "=========================================================",
    ]
    st_tag = {"ok": "[OK]  ", "warn": "[WARN]", "fail": "[FAIL]", "info": "[INFO]"}
    for l in res.get("layers", []):
        if layer_id and l["id"] != layer_id:
            continue
        lines.append(f"\n{l['icon']} {l['title']} — {l['summary']}")
        for c in l["checks"]:
            det = f": {c['detail']}" if c.get("detail") else ""
            lines.append(f"  {st_tag.get(c['status'], '[INFO]')} {c['name']}{det}")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Angum Server Healthcheck Engine")
    ap.add_argument("--mode", choices=("quick", "deep"), default="quick")
    ap.add_argument("--format", choices=("json", "text"), default="json")
    ap.add_argument("--layer", default="")
    ap.add_argument("--version", default="v4.10.0")
    args = ap.parse_args(argv)

    res = run_healthcheck(mode=args.mode, version=args.version)
    if args.format == "text":
        print(format_text_report(res, layer_id=args.layer))
    else:
        print(json.dumps(res, ensure_ascii=False))
    # Return exit code = fail_count (capped at 255) for CLI scripting when format=text
    if args.format == "text":
        return min(255, int(res["counts"]["fail"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
