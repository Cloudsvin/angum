#!/bin/bash
# =============================================================================
# Angum — Machine-Readable JSON CLI API & Event Hook (for Telegram Bot / Automation)
# Usage: angum api <subcommand> [args...]
# =============================================================================

_api_json_err() {
    local msg="$1"
    local code="${2:-1}"
    python3 - "$msg" << 'PY_API_ERR'
import sys, re, json
s = sys.argv[1]
s = re.sub(r"\x1b\[[0-9;]*m", "", s)
s = re.sub(r"\\033\[[0-9;]*m", "", s)
s = re.sub(r"\[[0-9;]+m", "", s)
print(json.dumps({"ok": False, "error": s.strip()}, ensure_ascii=False))
PY_API_ERR
    return "$code"
}

_api_validate_client_name() {
    local name="$1"
    [[ -n "$name" && "$name" =~ ^[a-zA-Z0-9_-]{1,32}$ ]]
}

_angum_emit_event() {
    local ev_type="$1"
    local ev_target="${2:-}"
    local ev_detail="${3:-}"
    local ev_log="${ANGUM_EVENTS_LOG:-/run/angum-events.jsonl}"
    local hook_bin="${ANGUM_BOT_HOOK:-${WORKDIR}/bot_hook.sh}"

    local payload
    payload=$(python3 - "$ev_type" "$ev_target" "$ev_detail" "${ANGUM_VERSION:-}" << 'PY_API_EV' 2>/dev/null || true
import sys, json, time
print(json.dumps({
    "ts": int(time.time()),
    "event": sys.argv[1],
    "target": sys.argv[2],
    "detail": sys.argv[3],
    "version": sys.argv[4]
}, ensure_ascii=False))
PY_API_EV
    )
    [ -z "$payload" ] && return 0

    mkdir -p "$(dirname "$ev_log")" 2>/dev/null || true
    printf '%s\n' "$payload" >> "$ev_log" 2>/dev/null || true
    chmod 600 "$ev_log" 2>/dev/null || true
    if [ -f "$ev_log" ] && [ "$(wc -l < "$ev_log" 2>/dev/null || echo 0)" -gt 500 ]; then
        tail -n 300 "$ev_log" > "${ev_log}.tmp.$$" 2>/dev/null && mv -f "${ev_log}.tmp.$$" "$ev_log" 2>/dev/null || true
    fi

    if [ -x "$hook_bin" ]; then
        timeout 10 "$hook_bin" "$payload" >/dev/null 2>&1 || true
    fi
}

_api_cmd_status() {
    load_settings 2>/dev/null || true
    _maybe_refresh_traffic_stats 15

    local has_awg=0 awg_act=0 awg_tot=0 awg_on=0 awg_p=0
    if [ -f "$WG_CONF" ]; then
        has_awg=1
        systemctl is-active --quiet awg-quick@wg0 2>/dev/null && awg_act=1
        IFS='|' read -r awg_tot awg_on awg_p <<< "$(get_awg_clients_counts)"
    fi

    local has_naive=0 naive_act=0 nginx_act=0 cert_code="" cert_msg=""
    if [ -f "$NAIVE_CADDYFILE" ]; then
        has_naive=1
        systemctl is-active --quiet angum-naive.service 2>/dev/null && naive_act=1
        if [ -f "$NGINX_DECOY_CONF" ] && systemctl is-active --quiet nginx 2>/dev/null; then
            nginx_act=1
        fi
        IFS='|' read -r cert_code cert_msg <<< "$(get_naive_cert_status "${NAIVE_DOMAIN:-}")"
    fi

    local has_xray=0 xray_act=0 xray_tot=0 xray_on=0 xray_p=0
    if [ -f "$XRAY_CONF" ]; then
        has_xray=1
        systemctl is-active --quiet angum-xray.service 2>/dev/null && xray_act=1
        IFS='|' read -r xray_tot xray_on xray_p <<< "$(get_xray_clients_counts)"
    fi

    local has_of=0 of_tot=0 of_on=0 of_p=0 of_run=0
    if [ -f "$OPENFLUX_CONF" ]; then
        has_of=1
        IFS='|' read -r of_tot of_on of_p <<< "$(get_openflux_clients_counts)"
        of_run=$(_of_active_instances_count)
    fi

    local sb_act=0
    systemctl is-active --quiet angum-singbox.service 2>/dev/null && sb_act=1

    local exit_ip sec_ip disk_free_mb reb_req=0 uptime_s=0
    exit_ip=$(get_real_exit_ip "0" 2>/dev/null || true)
    sec_ip=$(get_secondary_exit_ip "0" 2>/dev/null || true)
    disk_free_mb=$(df -Pm / 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
    [ -f /var/run/reboot-required ] && reb_req=1
    uptime_s=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)

    local acc_dl=0 acc_ul=0
    if [ -f "$TRAFFIC_STATE" ]; then
        local SAVED_YM="" ACCUM_RX=0 ACCUM_TX=0 cur_ym
        cur_ym=$(date +"%Y-%m")
        # shellcheck source=/dev/null
        source "$TRAFFIC_STATE" 2>/dev/null || true
        if [ "$SAVED_YM" = "$cur_ym" ]; then
            acc_ul=${ACCUM_RX:-0}
            acc_dl=${ACCUM_TX:-0}
        fi
    fi

    python3 - \
        "${ANGUM_VERSION:-}" "$(hostname 2>/dev/null || echo vps)" "$uptime_s" "$reb_req" "${disk_free_mb:-0}" \
        "$has_awg" "$awg_act" "${SERVER_IP:-}" "${SERVER_PORT:-51820}" "$awg_tot" "$awg_on" "$awg_p" \
        "$has_naive" "$naive_act" "$nginx_act" "${NAIVE_DOMAIN:-}" "${NAIVE_PORT:-443}" "$cert_code" "$cert_msg" "$NAIVE_USERS" \
        "$has_of" "${OPENFLUX_ENABLED:-off}" "${OPENFLUX_TRANSPORT:-}" "$of_run" "$of_tot" "$of_on" "$of_p" \
        "$sb_act" "${SB_MAIN_POOL:-}" "${SB_SITES_POOL:-}" \
        "$exit_ip" "$sec_ip" "$acc_dl" "$acc_ul" "$WG_CONF" "$CLIENTS_DIR" "$OPENFLUX_CLIENTS_DIR" \
        "${NODE_ROLE:-standalone}" "${NODE_ID:-local}" "${NODE_LABEL:-}" \
        "$has_xray" "$xray_act" "${XRAY_DOMAIN:-}" "${XRAY_CDN_DOMAIN:-}" "${XRAY_MODE:-packet-up}" "${XRAY_XMUX:-on}" "$xray_tot" "$xray_on" "$xray_p" \
        "${XRAY_CONF:-}" "$WORKDIR/client_traffic.json" "/run/angum-naive-stats.json" "${ANGUM_HEALTH_CACHE:-/run/angum-health.cache.json}" << 'PY_API_ST'
import sys, os, re, json, time

(ver, host, up_s, reb, disk_mb,
 has_awg, awg_act, srv_ip, srv_port, awg_tot, awg_on, awg_p,
 has_nv, nv_act, ngx_act, nv_dom, nv_port, cert_code, cert_msg, nv_users_p,
 has_of, of_en, of_tr, of_run, of_tot, of_on, of_p,
 sb_act, m_pool, s_pool,
 exit_ip, sec_ip, dl_b, ul_b, wg_conf_p, clients_dir, of_dir,
 node_role, node_id, node_label,
 has_xr, xr_act, xr_dom, xr_cdn, xr_mode, xr_xmux, xr_tot, xr_on, xr_p,
 xray_conf_p, tr_db_p, nv_stats_p, hc_cache_p) = sys.argv[1:54]

hc_protos = {}
if hc_cache_p and os.path.isfile(hc_cache_p):
    try:
        hc_c = json.load(open(hc_cache_p, "r", encoding="utf-8"))
        if (time.time() - int(hc_c.get("ts", 0) or 0)) <= 86400:
            hc_protos = hc_c.get("protocols") or {}
    except Exception:
        hc_protos = {}

def proto_diag_status(key, installed, active):
    if not installed:
        return "none", ""
    if not active:
        return "down", "остановлен"
    c_rec = hc_protos.get(key) if isinstance(hc_protos, dict) else None
    if isinstance(c_rec, dict) and c_rec.get("status") in ("fail", "warn"):
        return c_rec["status"], str(c_rec.get("note", "") or "")
    return "ok", ""

awg_h, awg_hn = proto_diag_status("awg", has_awg == "1", awg_act == "1")
nv_h, nv_hn = proto_diag_status("naive", has_nv == "1", nv_act == "1")
xr_h, xr_hn = proto_diag_status("xray", has_xr == "1", xr_act == "1")
of_h, of_hn = proto_diag_status("openflux", has_of == "1", of_en == "on" and int(of_run or 0) > 0)

def clean(s):
    s = s or ""
    s = re.sub(r"\x1b\[[0-9;]*m", "", s)
    s = re.sub(r"\\033\[[0-9;]*m", "", s)
    s = re.sub(r"\[[0-9;]+m", "", s)
    return s.strip()

uniq_clients = set()
paused_clients = set()
if os.path.isfile(wg_conf_p):
    with open(wg_conf_p, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            s = ln.strip()
            if s.startswith("# Client:"):
                c = s.split(":", 1)[1].strip()
                if c.endswith("[PAUSED]"):
                    c = c[:-8].strip()
                    if c:
                        paused_clients.add(c)
                if c:
                    uniq_clients.add(c)
if os.path.isdir(clients_dir):
    for fn in os.listdir(clients_dir):
        if fn.endswith(".conf"):
            uniq_clients.add(fn[:-5])

nv_tot = nv_p = 0
if os.path.isfile(nv_users_p):
    with open(nv_users_p, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            s = ln.strip()
            if not s or ":" not in s:
                continue
            u = s.split(":", 1)[0]
            if u.startswith("#PAUSED#"):
                nv_tot += 1; nv_p += 1
                uname = u[8:]
                uniq_clients.add(uname)
                paused_clients.add(uname)
            elif not u.startswith("#"):
                nv_tot += 1
                uniq_clients.add(u)

if os.path.isdir(of_dir):
    for entry in os.listdir(of_dir):
        cf_of = os.path.join(of_dir, entry, "client.conf")
        if os.path.isfile(cf_of):
            uniq_clients.add(entry)
            try:
                if any(l.strip().startswith("OPENFLUX_PAUSED=") and "1" in l for l in open(cf_of, "r", encoding="utf-8", errors="ignore")):
                    paused_clients.add(entry)
            except Exception:
                pass

if xray_conf_p and os.path.isfile(xray_conf_p):
    try:
        xcfg = json.load(open(xray_conf_p, "r", encoding="utf-8"))
        for inb in xcfg.get("inbounds", []):
            for cl in (inb.get("settings") or {}).get("clients", []) or []:
                em = str(cl.get("email", "") or "").strip()
                if em:
                    uniq_clients.add(em)
    except Exception:
        pass

now_ts = int(time.time())
uniq_online = set()
if tr_db_p and os.path.isfile(tr_db_p):
    try:
        tr_clients = json.load(open(tr_db_p, "r", encoding="utf-8")).get("clients", {})
        for cname, rec in tr_clients.items():
            if cname in paused_clients:
                continue
            if uniq_clients and cname not in uniq_clients:
                continue
            if not isinstance(rec, dict):
                continue
            awg_ls = int(rec.get("awg_last_seen", 0) or 0)
            nv_ls  = int(rec.get("naive_last_seen", 0) or 0)
            nv_act_c = int(rec.get("naive_active", 0) or 0)
            xr_ls  = int(rec.get("xray_last_seen", 0) or 0)
            of_ls  = int(rec.get("of_last_seen", 0) or 0)
            of_act_c = int(rec.get("of_active", 0) or 0)
            if (
                (awg_ls > 0 and (now_ts - awg_ls) <= 180) or
                nv_act_c > 0 or (nv_ls > 0 and (now_ts - nv_ls) <= 180) or
                (xr_ls > 0 and (now_ts - xr_ls) <= 180) or
                of_act_c > 0 or (of_ls > 0 and (now_ts - of_ls) <= 180)
            ):
                uniq_online.add(cname)
    except Exception:
        pass

if nv_stats_p and os.path.isfile(nv_stats_p):
    try:
        ns = json.load(open(nv_stats_p, "r", encoding="utf-8"))
        pid = int(ns.get("pid", 0) or 0)
        if pid > 0:
            os.kill(pid, 0)
            for u, rec in (ns.get("users") or {}).items():
                if u in paused_clients:
                    continue
                if uniq_clients and u not in uniq_clients:
                    continue
                if int(rec.get("active", 0) or 0) > 0 or (now_ts - int(rec.get("last_seen", 0) or 0)) <= 180:
                    uniq_online.add(u)
    except Exception:
        pass

active_clients_cnt = max(0, len(uniq_clients) - len(paused_clients))
clients_online_cnt = max(len(uniq_online), int(awg_on or 0), int(xr_on or 0), int(of_on or 0))
if len(uniq_clients) > 0 and clients_online_cnt > active_clients_cnt:
    clients_online_cnt = active_clients_cnt

dl_i, ul_i = int(dl_b or 0), int(ul_b or 0)
res = {
    "ok": True,
    "api_version": 1,
    "version": ver,
    "hostname": host,
    "node_role": node_role or "standalone",
    "node_id": node_id or "local",
    "node_label": node_label or host,
    "server_country": os.environ.get("SERVER_COUNTRY", ""),
    "uptime_sec": int(up_s or 0),
    "reboot_required": (reb == "1"),
    "disk_free_mb": int(disk_mb or 0),
    "exit_ip": clean(exit_ip),
    "sites_exit_ip": clean(sec_ip),
    "clients_unique_total": len(uniq_clients),
    "clients_unique_online": clients_online_cnt,
    "traffic_month": {
        "dl_bytes": dl_i,
        "ul_bytes": ul_i,
        "total_bytes": dl_i + ul_i
    },
    "protocols": {
        "awg": {
            "installed": (has_awg == "1"),
            "active": (awg_act == "1"),
            "endpoint": srv_ip,
            "port": int(srv_port or 0),
            "clients_total": int(awg_tot or 0),
            "clients_online": int(awg_on or 0),
            "clients_paused": int(awg_p or 0),
            "health": awg_h,
            "health_note": awg_hn
        },
        "naive": {
            "installed": (has_nv == "1"),
            "active": (nv_act == "1"),
            "decoy_active": (ngx_act == "1"),
            "domain": nv_dom,
            "port": int(nv_port or 443),
            "cert_code": cert_code,
            "cert_message": clean(cert_msg),
            "clients_total": nv_tot,
            "clients_paused": nv_p,
            "health": nv_h,
            "health_note": nv_hn
        },
        "xray": {
            "installed": has_xr == "1",
            "active": xr_act == "1",
            "domain": xr_dom,
            "cdn_domain": xr_cdn,
            "mode": xr_mode or "packet-up",
            "xmux": (xr_xmux.lower() not in ("off", "0", "false", "no")),
            "clients_total": int(xr_tot or 0),
            "clients_online": int(xr_on or 0),
            "clients_paused": int(xr_p or 0),
            "health": xr_h,
            "health_note": xr_hn
        },
        "openflux": {
            "installed": (has_of == "1"),
            "enabled": (of_en == "on"),
            "transport": of_tr,
            "running_channels": int(of_run or 0),
            "clients_total": int(of_tot or 0),
            "clients_online": int(of_on or 0),
            "clients_paused": int(of_p or 0),
            "health": of_h,
            "health_note": of_hn
        },
        "singbox": {
            "active": (sb_act == "1"),
            "main_pool": [x for x in m_pool.split(",") if x],
            "sites_pool": [x for x in s_pool.split(",") if x]
        }
    }
}
print(json.dumps(res, ensure_ascii=False))
PY_API_ST
}

_api_cmd_clients_json() {
    local single_target="${1:-}"
    load_settings 2>/dev/null || true
    _maybe_refresh_traffic_stats 15
    ensure_vpn_gen >/dev/null 2>&1 || true

    python3 - "$WORKDIR" "$WG_CONF" "$CLIENTS_DIR" "$NAIVE_USERS" "$OPENFLUX_CLIENTS_DIR" \
        "$CLIENT_META" "$WORKDIR/client_traffic.json" "${NAIVE_DOMAIN:-}" "${NAIVE_PORT:-443}" \
        "$single_target" "${ANGUM_ROOT}/py" "${XRAY_CONF:-}" "${XRAY_DOMAIN:-}" "${XRAY_CDN_DOMAIN:-}" \
        "${XRAY_PATH:-}" "${XRAY_CDN_PATH:-}" "${XRAY_MODE:-packet-up}" "${XRAY_XMUX:-on}" "${NODE_LABEL:-${SERVER_COUNTRY:-}}" "${XRAY_FP:-chrome}" << 'PY_API_CLIENTS'
import sys, os, json, time

(workdir, wg_conf, clients_dir, naive_users, of_dir,
 meta_path, traffic_path, domain, nport, single_target,
 angum_py, xray_conf, xr_dom, xr_cdn, xr_path, xr_cdn_path, xr_mode, xr_xmux, node_lbl, xr_fp) = sys.argv[1:21]
if angum_py and angum_py not in sys.path:
    sys.path.insert(0, angum_py)
try:
    from angum.subs import make_xray_vless_uri, format_node_tag
except Exception:
    make_xray_vless_uri = None
    format_node_tag = None
has_xray_srv = bool(xray_conf and os.path.isfile(xray_conf) and xr_dom and xr_path)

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

awg_set, awg_paused = set(), set()
if os.path.exists(wg_conf):
    with open(wg_conf, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            s = ln.strip()
            if s.startswith("# Client:"):
                raw = s.split(":", 1)[1].strip()
                if raw.endswith("[PAUSED]"):
                    c = raw[:-8].strip()
                    awg_set.add(c); awg_paused.add(c)
                elif raw:
                    awg_set.add(raw)
if os.path.isdir(clients_dir):
    for fn in os.listdir(clients_dir):
        if fn.endswith(".conf"):
            awg_set.add(fn[:-5])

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

of_links, of_paused, of_set, of_meta = {}, set(), set(), {}
if os.path.isdir(of_dir):
    for entry in os.listdir(of_dir):
        cf = os.path.join(of_dir, entry, "client.conf")
        if not os.path.isfile(cf):
            continue
        of_set.add(entry)
        tr_v, url_v = "", ""
        with open(cf, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
                st = ln.strip()
                if st.startswith("OPENFLUX_PAUSED=") and "1" in st:
                    of_paused.add(entry)
                elif st.startswith("OPENFLUX_TRANSPORT="):
                    tr_v = st.split("=", 1)[1].strip().strip('"')
                elif st.startswith("OPENFLUX_URL="):
                    url_v = st.split("=", 1)[1].strip().strip('"')
        of_meta[entry] = {"transport": tr_v, "url": url_v}
        sl = os.path.join(of_dir, entry, "share.link")
        if os.path.isfile(sl):
            of_links[entry] = open(sl, "r", encoding="utf-8", errors="ignore").read().strip()

xray_set = set()
if xray_conf and os.path.isfile(xray_conf):
    try:
        xcfg = json.load(open(xray_conf, "r", encoding="utf-8"))
        for inb in xcfg.get("inbounds", []):
            for xcl in (inb.get("settings") or {}).get("clients", []) or []:
                em = str(xcl.get("email", "") or "").strip()
                if em:
                    xray_set.add(em)
    except Exception:
        pass

all_names = sorted(awg_set | set(naive_pass.keys()) | of_set | xray_set)
if single_target:
    if single_target not in all_names:
        print(json.dumps({"ok": False, "error": f"client '{single_target}' not found"}, ensure_ascii=False))
        sys.exit(1)
    target_names = [single_target]
else:
    target_names = all_names

now_ts = int(time.time())
items = []
for c in target_names:
    m = meta.get(c, {})
    tr = tr_db.get(c, {})
    awg_dl = int(tr.get("awg_month_dl", 0) or 0)
    awg_ul = int(tr.get("awg_month_ul", 0) or 0)
    nv_dl  = int(tr.get("naive_month_dl", 0) or 0)
    nv_ul  = int(tr.get("naive_month_ul", 0) or 0)
    of_dl  = int(tr.get("of_month_dl", 0) or 0)
    of_ul  = int(tr.get("of_month_ul", 0) or 0)
    xr_dl  = int(tr.get("xray_month_dl", 0) or 0)
    xr_ul  = int(tr.get("xray_month_ul", 0) or 0)

    awg_ls = int(tr.get("awg_last_seen", 0) or 0)
    nv_ls  = int(tr.get("naive_last_seen", 0) or 0)
    of_ls  = int(tr.get("of_last_seen", 0) or 0)
    xr_ls  = int(tr.get("xray_last_seen", 0) or 0)
    nv_act = int(tr.get("naive_active", 0) or 0)
    of_act = int(tr.get("of_active", 0) or 0)
    last_seen = max(awg_ls, nv_ls, of_ls, xr_ls)
    is_paused = bool(c in awg_paused or c in naive_paused or c in of_paused)
    online = (not is_paused) and bool(
        (awg_ls > 0 and (now_ts - awg_ls) <= 180) or
        nv_act > 0 or (nv_ls > 0 and (now_ts - nv_ls) <= 180) or
        (xr_ls > 0 and (now_ts - xr_ls) <= 180) or
        of_act > 0 or (of_ls > 0 and (now_ts - of_ls) <= 180)
    )

    tok = str(m.get("sub_token", "") or "").strip()
    sub_url = f"https://{domain}/s/{tok}" if (domain and tok) else ""
    portal_url = f"https://{domain}/s/{tok}/portal" if (domain and tok) else ""

    active_ips_cnt = sum(
        1 for ip_ts in (tr.get("recent_ips") or {}).values()
        if (now_ts - int(ip_ts or 0)) <= 120
    )
    rec = {
        "name": c,
        "paused": is_paused,
        "auto_paused_reason": str(m.get("auto_paused_reason", "") or ""),
        "auto_resume_at": int(m.get("auto_resume_at", 0) or 0),
        "active_ips_count": active_ips_cnt,
        "online": online,
        "last_seen": last_seen,
        "protocols": {
            "awg": (c in awg_set),
            "naive": (c in naive_pass),
            "xray": bool(has_xray_srv and m.get("xray_uuid")),
            "openflux": (c in of_set)
        },
        "xray_uuid": str(m.get("xray_uuid", "") or ""),
        "openflux_info": of_meta.get(c, {}),
        "limit_gb": float(m.get("limit_gb", 0) or 0),
        "expire_date": str(m.get("expire_date", "") or ""),
        "tg_id": str(m.get("tg_id", "") or ""),
        "note": str(m.get("note", "") or ""),
        "sub_token": tok,
        "sub_url": sub_url,
        "portal_url": portal_url,
        "traffic": {
            "dl_bytes": awg_dl + nv_dl + xr_dl + of_dl,
            "ul_bytes": awg_ul + nv_ul + xr_ul + of_ul,
            "total_bytes": awg_dl + awg_ul + nv_dl + nv_ul + xr_dl + xr_ul + of_dl + of_ul,
            "awg_dl": awg_dl, "awg_ul": awg_ul, "awg_bytes": awg_dl + awg_ul,
            "naive_dl": nv_dl, "naive_ul": nv_ul, "naive_bytes": nv_dl + nv_ul,
            "xray_dl": xr_dl, "xray_ul": xr_ul, "xray_bytes": xr_dl + xr_ul,
            "openflux_dl": of_dl, "openflux_ul": of_ul, "openflux_bytes": of_dl + of_ul
        }
    }

    if single_target:
        awg_conf_p = os.path.join(clients_dir, f"{c}.conf")
        awg_uri = ""
        if os.path.isfile(awg_conf_p):
            rec["awg_conf_path"] = awg_conf_p
            if parse_and_generate_link:
                try:
                    raw_c = open(awg_conf_p, "r", encoding="utf-8", errors="ignore").read()
                    _awg_lbl = format_node_tag("AWG", country=node_lbl, domain=domain) if (format_node_tag and (node_lbl or domain)) else ""
                    awg_uri = parse_and_generate_link(raw_c, client_name="Client", label=_awg_lbl) or ""
                except Exception:
                    awg_uri = ""
        else:
            rec["awg_conf_path"] = ""
        rec["awg_vpn_uri"] = awg_uri
        np = naive_pass.get(c, "")
        import urllib.parse as _up
        _nv_lbl = format_node_tag("Naive", country=node_lbl, domain=domain) if format_node_tag else f"Naive - {node_lbl or domain}"
        _nv_frag = _up.quote(_nv_lbl, safe="-_.") if domain else ""
        rec["naive_uri"] = f"naive+https://{c}:{np}@{domain}:{nport}?padding=true#{_nv_frag}" if (np and domain) else ""
        rec["open_karing_url"] = f"https://{domain}/s/{tok}/open/karing" if (domain and tok) else ""
        rec["open_throne_url"] = f"https://{domain}/s/{tok}/open/throne" if (domain and tok) else ""
        rec["open_incy_url"] = f"https://{domain}/s/{tok}/open/incy" if (domain and tok) else ""
        x_uid = str(m.get("xray_uuid", "") or "").strip()
        xmux_b = str(xr_xmux or "on").lower() not in ("off", "0", "false", "no")
        rec["xray_direct_uri"] = (
            make_xray_vless_uri(c, x_uid, xr_dom, int(nport or 443), xr_path, mode=xr_mode, xmux_on=xmux_b, kind="direct", node_label=node_lbl, fp=xr_fp)
            if (has_xray_srv and x_uid and make_xray_vless_uri) else ""
        )
        rec["xray_cdn_uri"] = (
            make_xray_vless_uri(c, x_uid, xr_cdn, 443, xr_cdn_path, mode="packet-up", xmux_on=xmux_b, kind="cdn", node_label=node_lbl, fp=xr_fp)
            if (has_xray_srv and x_uid and xr_cdn and xr_cdn_path and make_xray_vless_uri) else ""
        )
        rec["openflux_uri"] = of_links.get(c, "")
        of_inst = os.path.isfile(os.path.join(os.path.dirname(of_dir.rstrip("/")), "openflux.conf")) or bool(of_set)
        print(json.dumps({"ok": True, "client": rec, "openflux_installed": of_inst}, ensure_ascii=False))
        sys.exit(0)

    items.append(rec)

of_inst = os.path.isfile(os.path.join(os.path.dirname(of_dir.rstrip("/")), "openflux.conf")) or bool(of_set)
print(json.dumps({"ok": True, "count": len(items), "clients": items, "openflux_installed": of_inst}, ensure_ascii=False))
PY_API_CLIENTS
}

_api_cmd_client_create() {
    local c_name="${1:-}"
    shift || true

    if ! _api_validate_client_name "$c_name"; then
        _api_json_err "invalid client name (allowed: a-zA-Z0-9_-, max 32 chars)"
        return 1
    fi

    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        _api_json_err "no VPN protocols installed"
        return 1
    fi

    local lim_gb="" exp_arg="" tg_id="" note=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --limit-gb) lim_gb="${2:-}"; shift 2 ;;
            --expire)   exp_arg="${2:-}"; shift 2 ;;
            --tg-id)    tg_id="${2:-}"; shift 2 ;;
            --note)     note="${2:-}"; shift 2 ;;
            *)          shift ;;
        esac
    done

    local exists_awg=0 exists_naive=0 exists_of=0
    if [ -f "$WG_CONF" ] && (grep -qE "^# Client: ${c_name}( \[PAUSED\])?$" "$WG_CONF" 2>/dev/null || [ -f "$CLIENTS_DIR/${c_name}.conf" ]); then
        exists_awg=1
    fi
    if [ -f "$NAIVE_CADDYFILE" ] && [ -f "$NAIVE_USERS" ] && grep -qE "^(#PAUSED#)?${c_name}:" "$NAIVE_USERS" 2>/dev/null; then
        exists_naive=1
    fi
    if [ -f "$OPENFLUX_CONF" ] && [ -f "$OPENFLUX_CLIENTS_DIR/${c_name}/client.conf" ]; then
        exists_of=1
    fi
    if [ "$exists_awg" -eq 1 ] || [ "$exists_naive" -eq 1 ] || [ "$exists_of" -eq 1 ]; then
        _api_json_err "client '${c_name}' already exists"
        return 1
    fi

    load_settings 2>/dev/null || true
    if [ -f "$WG_CONF" ]; then
        if ! _provision_awg_for_client "$c_name" >/dev/null 2>&1; then
            _api_json_err "failed to provision AmneziaWG for '${c_name}'"
            return 1
        fi
    fi
    if [ -f "$NAIVE_CADDYFILE" ]; then
        if ! _provision_naive_for_client "$c_name" >/dev/null 2>&1; then
            _api_json_err "failed to provision NaiveProxy for '${c_name}'"
            return 1
        fi
    fi
    ensure_client_meta_record "$c_name" "0" >/dev/null
    if [ -f "$XRAY_CONF" ] && declare -F _provision_xray_for_client >/dev/null 2>&1; then
        _provision_xray_for_client "$c_name" >/dev/null 2>&1 || true
    fi
    if [ -f "$OPENFLUX_CONF" ]; then
        _provision_openflux_for_client "$c_name" "auto_only" >/dev/null 2>&1 || true
    fi
    if [ -n "$lim_gb" ] && [[ "$lim_gb" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        _set_client_meta_field "$c_name" "limit_gb" "$lim_gb"
    fi
    if [ -n "$exp_arg" ]; then
        local parsed_exp=""
        if [[ "$exp_arg" =~ ^\+([0-9]+)[dD]?$ ]]; then
            parsed_exp=$(date -d "+${BASH_REMATCH[1]} days" +"%Y-%m-%d" 2>/dev/null || true)
        elif [[ "$exp_arg" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
            parsed_exp=$(date -d "$exp_arg" +"%Y-%m-%d" 2>/dev/null || true)
        fi
        [ -n "$parsed_exp" ] && _set_client_meta_field "$c_name" "expire_date" "$parsed_exp"
    fi
    [ -n "$tg_id" ] && _set_client_meta_field "$c_name" "tg_id" "$tg_id"
    [ -n "$note" ]  && _set_client_meta_field "$c_name" "note" "$note"

    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_clients_json "$c_name"
}

_api_cmd_client_delete() {
    local c_name="${1:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    delete_single_client "$c_name" >/dev/null 2>&1 || { _api_json_err "failed to delete '${c_name}'"; return 1; }
    python3 - "$c_name" << 'PY_API_DEL'
import sys, json
print(json.dumps({"ok": True, "deleted": sys.argv[1]}, ensure_ascii=False))
PY_API_DEL
}

_api_cmd_clients_delete_all() {
    delete_all_clients "silent" >/dev/null 2>&1 || { _api_json_err "failed to delete all clients"; return 1; }
    python3 -c 'import json; print(json.dumps({"ok": True, "deleted_all": True}))'
}

_api_cmd_client_pause_toggle() {
    local c_name="${1:-}"
    local mode="${2:-force_pause}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    load_settings 2>/dev/null || true
    toggle_pause_client "$c_name" "$mode" >/dev/null 2>&1
    _api_cmd_clients_json "$c_name"
}

_api_cmd_client_quota() {
    local c_name="${1:-}"
    local new_lim="${2:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    new_lim=$(echo "$new_lim" | tr ',' '.' | tr -d ' \t\r\n')
    [[ "$new_lim" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { _api_json_err "invalid limit_gb number"; return 1; }

    local _lim _exp _tok rsn
    IFS='|' read -r _lim _exp _tok rsn <<< "$(get_client_meta_summary "$c_name")"
    _set_client_meta_field "$c_name" "limit_gb" "$new_lim"
    if [ "$rsn" = "quota" ]; then
        _set_client_meta_field "$c_name" "auto_paused_reason" ""
        toggle_pause_client "$c_name" "force_unpause" >/dev/null 2>&1 || true
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_clients_json "$c_name"
}

_api_cmd_client_expire() {
    local c_name="${1:-}"
    local new_exp="${2:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    new_exp=$(echo "$new_exp" | tr -d ' \t\r\n')
    local parsed_exp=""
    if [[ "$new_exp" == "0" || "$new_exp" == "-" || -z "$new_exp" ]]; then
        parsed_exp=""
    elif [[ "$new_exp" =~ ^\+([0-9]+)[dD]?$ ]]; then
        parsed_exp=$(date -d "+${BASH_REMATCH[1]} days" +"%Y-%m-%d" 2>/dev/null || true)
    elif [[ "$new_exp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && date -d "$new_exp" +"%Y-%m-%d" >/dev/null 2>&1; then
        parsed_exp=$(date -d "$new_exp" +"%Y-%m-%d")
    else
        _api_json_err "invalid expire format (use YYYY-MM-DD, +30d, or 0)"
        return 1
    fi

    local _lim _exp _tok rsn
    IFS='|' read -r _lim _exp _tok rsn <<< "$(get_client_meta_summary "$c_name")"
    _set_client_meta_field "$c_name" "expire_date" "$parsed_exp"
    if [ "$rsn" = "expired" ]; then
        local today_s
        today_s=$(date +"%Y-%m-%d")
        if [ -z "$parsed_exp" ] || [[ "$today_s" < "$parsed_exp" || "$today_s" == "$parsed_exp" ]]; then
            _set_client_meta_field "$c_name" "auto_paused_reason" ""
            toggle_pause_client "$c_name" "force_unpause" >/dev/null 2>&1 || true
        fi
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_clients_json "$c_name"
}

_api_cmd_client_set_meta() {
    local c_name="${1:-}"
    local field="${2:-}"
    local val="${3:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    case "$field" in
        tg_id|note) ;;
        *) _api_json_err "allowed meta fields: tg_id, note"; return 1 ;;
    esac
    _set_client_meta_field "$c_name" "$field" "$val"
    _api_cmd_clients_json "$c_name"
}

_api_cmd_client_rotate_sub() {
    local c_name="${1:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    ensure_client_meta_record "$c_name" "1" >/dev/null
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_clients_json "$c_name"
}

_api_cmd_client_reissue_keys() {
    local c_name="${1:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    reissue_client_keys "$c_name" >/dev/null 2>&1 || { _api_json_err "failed to reissue keys for '${c_name}'"; return 1; }
    _api_cmd_clients_json "$c_name"
}

# =============================================================================
# AmneziaWG 3.1 API (Owner)
# =============================================================================

_api_awg_apply_server_conf() {
    local srv_priv cur_hpk l_port peers_block tmp_conf
    srv_priv=$(grep -m1 "^[[:space:]]*PrivateKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    [ -z "$srv_priv" ] && return 1
    cur_hpk=$(grep -m1 "^[[:space:]]*HeaderProtectionKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    l_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    peers_block=$(awk '/^# Client:|^\[Peer\]|^#PAUSED# \[Peer\]/{flag=1} flag{print}' "$WG_CONF")

    tmp_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || return 1
    write_server_interface_section "$tmp_conf" "$srv_priv" "${l_port:-$SERVER_PORT}" "${cur_hpk:-$HEADER_KEY}"
    if [ -n "$peers_block" ]; then
        printf '%s\n' "$peers_block" >> "$tmp_conf"
    fi
    chmod 600 "$tmp_conf"
    mv -f "$tmp_conf" "$WG_CONF"
    save_settings
    sync_wg_config >/dev/null 2>&1 || systemctl restart awg-quick@wg0 >/dev/null 2>&1 || true
    return 0
}

_api_cmd_awg_info() {
    load_settings 2>/dev/null || true
    local installed=0 active=0 tot=0 on=0 p=0
    if [ -f "$WG_CONF" ]; then
        installed=1
        systemctl is-active --quiet awg-quick@wg0 2>/dev/null && active=1
        IFS='|' read -r tot on p <<< "$(get_awg_clients_counts)"
    fi
    local cps_set=0 cps_profile=""
    [ -n "${I1:-}${I2:-}${I3:-}${I4:-}${I5:-}" ] && cps_set=1
    cps_profile=$(_awg_detect_cps_preset_name)
    local can_uninst=0
    if [ "$installed" -eq 1 ] && { [ -f "$NAIVE_CADDYFILE" ] || [ -f "$OPENFLUX_CONF" ]; }; then
        can_uninst=1
    fi

    python3 - \
        "$installed" "$active" "${SERVER_IP:-}" "${SERVER_PORT:-51820}" "${VPN_SUBNET:-10.90}" "${CLIENT_DNS:-1.1.1.1, 1.0.0.1}" \
        "${S1:-}" "${S2:-}" "${S3:-}" "${S4:-}" "${H1:-}" "${H2:-}" "${H3:-}" "${H4:-}" \
        "${JC:-}" "${JMIN:-}" "${JMAX:-}" "${CONTENT_PADDING:-}" "$cps_set" "$cps_profile" "$tot" "$on" "$p" "$can_uninst" "${AWG_UDP_GRO:-off}" << 'PY_AWG_INFO'
import sys, json
(inst, act, ip, port, sub, dns, s1, s2, s3, s4, h1, h2, h3, h4,
 jc, jmin, jmax, pad, cps, cps_prof, tot, on, p, can_un, udp_gro) = sys.argv[1:26]
print(json.dumps({
    "ok": True,
    "installed": inst == "1",
    "active": act == "1",
    "endpoint": ip,
    "port": int(port or 0),
    "subnet": f"{sub}.0.0/16",
    "dns": dns,
    "s1": s1, "s2": s2, "s3": s3, "s4": s4,
    "h1": h1, "h2": h2, "h3": h3, "h4": h4,
    "jc": jc, "jmin": jmin, "jmax": jmax,
    "content_padding": pad,
    "cps_set": cps == "1",
    "cps_profile": cps_prof,
    "udp_gro": (udp_gro == "on"),
    "clients_total": int(tot or 0),
    "clients_online": int(on or 0),
    "clients_paused": int(p or 0),
    "can_uninstall": can_un == "1"
}, ensure_ascii=False))
PY_AWG_INFO
}

_api_cmd_awg_udp_gro() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    local val="${1:-toggle}"
    load_settings 2>/dev/null || true
    case "$val" in
        on|1|true)   AWG_UDP_GRO="on" ;;
        off|0|false) AWG_UDP_GRO="off" ;;
        toggle)      if [ "${AWG_UDP_GRO:-off}" = "on" ]; then AWG_UDP_GRO="off"; else AWG_UDP_GRO="on"; fi ;;
        *)           _api_json_err "invalid udp_gro value (on|off|toggle)"; return 1 ;;
    esac
    save_settings
    local wan_if
    wan_if=$(get_wan_interface 2>/dev/null || true)
    if [ -n "$wan_if" ] && command -v ethtool >/dev/null 2>&1; then
        if [ "$AWG_UDP_GRO" = "on" ]; then
            ethtool -K "$wan_if" rx-udp-gro-forwarding on rx-gro-list off >/dev/null 2>&1 || true
        else
            ethtool -K "$wan_if" rx-udp-gro-forwarding off >/dev/null 2>&1 || true
        fi
    fi
    _api_awg_apply_server_conf >/dev/null 2>&1 || true
    _api_cmd_awg_info
}

_api_cmd_awg_obf_random() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    load_settings 2>/dev/null || true
    generate_random_params
    if ! verify_obfuscation_full >/dev/null 2>&1; then
        _api_json_err "Сгенерированные параметры не прошли проверку ядра AWG 3.1"
        return 1
    fi
    _api_awg_apply_server_conf || { _api_json_err "Не удалось обновить wg0.conf"; return 1; }
    _api_cmd_awg_info
}

_api_cmd_awg_obf_preset() {
    local preset="${1:-}"
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    load_settings 2>/dev/null || true
    if ! _awg_apply_cps_preset "$preset"; then
        _api_json_err "неизвестный пресет (1-5 или clear)"; return 1
    fi
    if ! verify_obfuscation_full >/dev/null 2>&1; then
        _api_json_err "Пресет сигнатур не прошел проверку ядра AWG 3.1"
        return 1
    fi
    _api_awg_apply_server_conf || { _api_json_err "Не удалось обновить wg0.conf"; return 1; }
    _api_cmd_awg_info
}

_api_cmd_awg_obf_set() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    local njc="${1:-}" njmin="${2:-}" njmax="${3:-}" ns1="${4:-}" ns2="${5:-}" ns3="${6:-}" ns4="${7:-}"
    if [ -z "$njc" ] || [ -z "$njmin" ] || [ -z "$njmax" ] || [ -z "$ns1" ] || [ -z "$ns2" ] || [ -z "$ns3" ] || [ -z "$ns4" ]; then
        _api_json_err "Формат: Jc Jmin Jmax S1 S2 S3 S4 (7 чисел через пробел)"
        return 1
    fi
    load_settings 2>/dev/null || true
    JC="$njc"; JMIN="$njmin"; JMAX="$njmax"
    S1="$ns1"; S2="$ns2"; S3="$ns3"; S4="$ns4"
    if ! validate_obfuscation_params >/dev/null 2>&1; then
        _api_json_err "Параметры не прошли валидацию AWG 3.1 (проверьте Jc<=122, коллизии S1-S4 и лимиты)"
        return 1
    fi
    if ! verify_obfuscation_full >/dev/null 2>&1; then
        _api_json_err "Параметры отклонены ядром AWG 3.1"
        return 1
    fi
    _api_awg_apply_server_conf || { _api_json_err "Не удалось обновить wg0.conf"; return 1; }
    _api_cmd_awg_info
}

_api_cmd_awg_sync_clients() {
    local act="${1:-update}"
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    case "$act" in
        update)
            update_all_clients_obfuscation >/dev/null 2>&1 || true
            rebuild_client_subscriptions >/dev/null 2>&1 || true
            ;;
        delete_all)
            load_settings 2>/dev/null || true
            local tmp_conf
            tmp_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || { _api_json_err "Ошибка создания tmp wg0.conf"; return 1; }
            awk '/^# Client:|^\[Peer\]|^#PAUSED# \[Peer\]/ {exit} {print}' "$WG_CONF" > "$tmp_conf"
            chmod 600 "$tmp_conf"
            mv -f "$tmp_conf" "$WG_CONF"
            rm -f "$CLIENTS_DIR"/*.conf 2>/dev/null || true
            CLIENT_COUNTER=0
            save_settings
            check_file_permissions
            sync_wg_config >/dev/null 2>&1 || systemctl restart awg-quick@wg0 >/dev/null 2>&1 || true
            _modify_client_traffic_db "clear_awg"
            rebuild_client_subscriptions >/dev/null 2>&1 || true
            ;;
        keep) ;;
        *) _api_json_err "allowed actions: update, delete_all, keep"; return 1 ;;
    esac
    python3 - "$act" << 'PY_AWG_SYNC'
import sys, json
print(json.dumps({"ok": True, "action": sys.argv[1]}, ensure_ascii=False))
PY_AWG_SYNC
}

_api_cmd_awg_port() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    load_settings 2>/dev/null || true
    local old_p new_p="${1:-}"
    old_p=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    old_p="${old_p:-$SERVER_PORT}"
    if [[ "$new_p" =~ ^[rR]$ ]]; then
        new_p=$(get_free_udp_port)
    fi
    if ! [[ "$new_p" =~ ^[0-9]+$ ]] || [ "$new_p" -lt 1024 ] || [ "$new_p" -gt 65535 ]; then
        _api_json_err "Порт должен быть числом от 1024 до 65535 (или R для случайного)"
        return 1
    fi
    if [ "$new_p" -eq "$old_p" ]; then
        _api_cmd_awg_info; return 0
    fi
    if ss -lun 2>/dev/null | grep -q -E ":$new_p(\s|$)"; then
        _api_json_err "UDP-порт $new_p уже занят другой службой"
        return 1
    fi
    if command -v ufw >/dev/null 2>&1; then
        ufw allow "${new_p}/udp" >/dev/null 2>&1 || true
        [ -n "$old_p" ] && ufw delete allow "${old_p}/udp" >/dev/null 2>&1 || true
    fi
    SERVER_PORT="$new_p"
    sed "s|^[[:space:]]*ListenPort[[:space:]]*=.*|ListenPort = ${new_p}|" "$WG_CONF" | write_atomic "$WG_CONF" 600
    save_settings
    if [ -d "$CLIENTS_DIR" ]; then
        shopt -s nullglob
        local c_files=("$CLIENTS_DIR"/*.conf)
        shopt -u nullglob
        [ ${#c_files[@]} -gt 0 ] && sed -i -E "s|^([[:space:]]*Endpoint[[:space:]]*=[[:space:]]*.*):[0-9]+[[:space:]]*$|\1:${new_p}|" "${c_files[@]}"
    fi
    sync_wg_config >/dev/null 2>&1 || systemctl restart awg-quick@wg0 >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_awg_info
}

_api_cmd_awg_endpoint() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    local host="${1:-}"
    host=$(echo "$host" | sed -E 's|^https?://||; s|/.*$||; s|:[0-9]+$||' | tr -d ' \t\r\n')
    if [ -z "$host" ] || [[ ! "$host" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        _api_json_err "Некорректный IP-адрес или домен"
        return 1
    fi
    load_settings 2>/dev/null || true
    SERVER_IP="$host"
    save_settings
    if [ -d "$CLIENTS_DIR" ]; then
        shopt -s nullglob
        local c_files=("$CLIENTS_DIR"/*.conf)
        shopt -u nullglob
        [ ${#c_files[@]} -gt 0 ] && sed -i -E "s|^([[:space:]]*Endpoint[[:space:]]*=[[:space:]]*).*:[0-9]+[[:space:]]*$|\1${SERVER_IP}:${SERVER_PORT}|" "${c_files[@]}"
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_awg_info
}

_api_cmd_awg_dns() {
    local dns_csv="${1:-}"
    if ! _core_set_client_dns "$dns_csv"; then
        _api_json_err "Некорректный формат IPv4 DNS (пример: 1.1.1.1, 1.0.0.1)"
        return 1
    fi
    _api_cmd_awg_info
}

_api_cmd_awg_toggle() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    local act="${1:-restart}"
    case "$act" in
        start)   systemctl start awg-quick@wg0 >/dev/null 2>&1 || true ;;
        stop)
            [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
            systemctl stop awg-quick@wg0 >/dev/null 2>&1 || true
            ;;
        restart)
            [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
            systemctl restart awg-quick@wg0 >/dev/null 2>&1 || true
            ;;
        *) _api_json_err "allowed: start, stop, restart"; return 1 ;;
    esac
    _api_cmd_awg_info
}

_api_cmd_awg_update() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    update_system "nopause" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления AWG 3.1"; return 1; }
    _api_cmd_awg_info
}

_api_cmd_awg_uninstall() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    if [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        _api_json_err "AWG 3.1 — единственный протокол на сервере. Полное удаление выполняется только через SSH-консоль (angum)."
        return 1
    fi
    _core_uninstall_awg >/dev/null 2>&1 || { _api_json_err "Ошибка удаления AWG 3.1"; return 1; }
    python3 -c 'import json; print(json.dumps({"ok": True, "uninstalled": "awg"}))'
}

# =============================================================================
# NaiveProxy & Decoy API (Owner)
# =============================================================================

_api_cmd_naive_info() {
    load_settings 2>/dev/null || true
    local installed=0 active=0 nginx_act=0 sb_up=0 cert_code="" cert_msg="" can_uninst=0
    if [ -f "$NAIVE_CADDYFILE" ]; then
        installed=1
        systemctl is-active --quiet angum-naive.service 2>/dev/null && active=1
        [ -f "$NGINX_DECOY_CONF" ] && systemctl is-active --quiet nginx 2>/dev/null && nginx_act=1
        systemctl is-active --quiet angum-singbox.service 2>/dev/null && sb_up=1
        IFS='|' read -r cert_code cert_msg <<< "$(get_naive_cert_status "${NAIVE_DOMAIN:-}")"
        if [ -f "$WG_CONF" ] || [ -f "$OPENFLUX_CONF" ]; then
            can_uninst=1
        fi
    fi

    python3 - \
        "$installed" "$active" "$nginx_act" "$sb_up" "${NAIVE_DOMAIN:-}" "${NAIVE_PORT:-443}" \
        "${NAIVE_DECOY_MODE:-builtin}" "${NAIVE_DECOY_SRC:-}" "$cert_code" "$cert_msg" "$can_uninst" << 'PY_NV_INFO'
import sys, re, json
(inst, act, ngx, sb, dom, port, dmode, dsrc, ccode, cmsg, can_un) = sys.argv[1:12]
cmsg = re.sub(r"\x1b\[[0-9;]*m|\\033\[[0-9;]*m|\[[0-9;]+m", "", cmsg or "").strip()
print(json.dumps({
    "ok": True,
    "installed": inst == "1",
    "active": act == "1",
    "nginx_active": ngx == "1",
    "singbox_upstream_active": sb == "1",
    "domain": dom,
    "port": int(port or 443),
    "decoy_mode": dmode,
    "decoy_src": dsrc,
    "cert_code": ccode,
    "cert_message": cmsg,
    "can_uninstall": can_un == "1"
}, ensure_ascii=False))
PY_NV_INFO
}

_api_cmd_naive_domain() {
    [ -f "$NAIVE_CADDYFILE" ] || { _api_json_err "NaiveProxy не установлен"; return 1; }
    local new_dom="${1:-}"
    new_dom=$(echo "$new_dom" | tr '[:upper:]' '[:lower:]' | sed -E 's|^https?://||; s|/.*$||; s|:[0-9]+$||' | tr -d ' \t\r\n')
    if [ -z "$new_dom" ] || [[ ! "$new_dom" =~ ^[a-z0-9.-]+\.[a-z]{2,}$ ]]; then
        _api_json_err "Некорректный домен (пример: example.org)"
        return 1
    fi
    load_settings 2>/dev/null || true
    if [ -n "${XRAY_DOMAIN:-}" ] && [ "${new_dom,,}" = "${XRAY_DOMAIN,,}" ]; then
        _api_json_err "Домен NaiveProxy не может совпадать с субдоменом Xray (${XRAY_DOMAIN})"
        return 1
    fi
    if [ -n "${XRAY_CDN_DOMAIN:-}" ] && [ "${new_dom,,}" = "${XRAY_CDN_DOMAIN,,}" ]; then
        _api_json_err "Домен NaiveProxy не может совпадать с CDN-субдоменом Xray (${XRAY_CDN_DOMAIN})"
        return 1
    fi
    NAIVE_DOMAIN="$new_dom"
    save_settings
    if [ "${NAIVE_DECOY_MODE:-builtin}" = "builtin" ]; then
        rm -rf "$NGINX_DECOY_DIR"
        deploy_nginx_decoy >/dev/null 2>&1 || true
    fi
    rebuild_naive_caddyfile >/dev/null 2>&1 || { _api_json_err "Не удалось пересобрать Caddyfile"; return 1; }
    reload_or_restart_naive >/dev/null 2>&1 || systemctl restart angum-naive.service >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_naive_info
}

_api_cmd_naive_decoy_builtin() {
    [ -f "$NAIVE_CADDYFILE" ] || { _api_json_err "NaiveProxy не установлен"; return 1; }
    load_settings 2>/dev/null || true
    NAIVE_DECOY_MODE="builtin"
    NAIVE_DECOY_SRC=""
    save_settings
    rm -rf "$NGINX_DECOY_DIR"
    deploy_nginx_decoy >/dev/null 2>&1 || { _api_json_err "Ошибка развертывания встроенной заглушки"; return 1; }
    _api_cmd_naive_info
}

_api_cmd_naive_decoy_proxy() {
    [ -f "$NAIVE_CADDYFILE" ] || { _api_json_err "NaiveProxy не установлен"; return 1; }
    local url="${1:-}"
    url=$(echo "$url" | tr -d ' \t\r\n')
    if [[ ! "$url" =~ ^https?://[a-zA-Z0-9.-]+(:[0-9]{1,5})?(/[a-zA-Z0-9._/-]*)?$ ]]; then
        _api_json_err "Некорректный URL (допустим формат https://domain[:port][/path])"
        return 1
    fi
    load_settings 2>/dev/null || true
    NAIVE_DECOY_MODE="proxy"
    NAIVE_DECOY_SRC="$url"
    save_settings
    deploy_nginx_decoy >/dev/null 2>&1 || { _api_json_err "Ошибка настройки Reverse Proxy Nginx"; return 1; }
    _api_cmd_naive_info
}

_api_cmd_naive_decoy_archive() {
    [ -f "$NAIVE_CADDYFILE" ] || { _api_json_err "NaiveProxy не установлен"; return 1; }
    local src_path="${1:-}"
    local uploaded_only="${2:-}"
    if [ "$uploaded_only" = "--uploaded-only" ]; then
        if [[ "$src_path" != /tmp/angum_tg_decoy_* ]] || [ ! -f "$src_path" ] || [ -L "$src_path" ]; then
            _api_json_err "Разрешена загрузка только архивов (.zip/.tar.gz), отправленных файлом в чат"
            return 1
        fi
    fi
    [ -f "$src_path" ] || { _api_json_err "Файл архива не найден: $src_path"; return 1; }
    local tmp_decoy
    tmp_decoy=$(mktemp -d "$SESSION_TMP/decoy-api.XXXXXX") || { _api_json_err "Ошибка создания tmp dir"; return 1; }

    if [[ "$src_path" == *.tar.gz || "$src_path" == *.tgz ]]; then
        if ! _is_safe_tar_archive "$src_path" "strict"; then
            rm -rf "$tmp_decoy"; _api_json_err "Небезопасный архив (Path Traversal)"; return 1
        fi
        tar -xzf "$src_path" -C "$tmp_decoy" --no-same-owner 2>/dev/null || { rm -rf "$tmp_decoy"; _api_json_err "Ошибка распаковки tar.gz"; return 1; }
    elif [[ "$src_path" == *.zip ]]; then
        python3 - "$src_path" "$tmp_decoy" << 'PY_API_UNZIP' || { rm -rf "$tmp_decoy"; _api_json_err "Небезопасный или поврежденный ZIP"; return 1; }
import sys, os, stat, zipfile
zp, dst = sys.argv[1], os.path.realpath(sys.argv[2])
max_files, max_bytes = 5000, 100 * 1024 * 1024
with zipfile.ZipFile(zp, "r") as zf:
    infos = zf.infolist()
    if not infos or len(infos) > max_files:
        sys.exit(2)
    tot = 0
    for info in infos:
        if stat.S_ISLNK((info.external_attr >> 16) & 0o170000):
            sys.exit(2)
        fn = info.filename.replace("\\", "/")
        if fn.startswith("/") or ".." in fn.split("/"):
            sys.exit(2)
        target = os.path.realpath(os.path.join(dst, fn))
        if not (target == dst or target.startswith(dst + os.sep)):
            sys.exit(2)
        tot += max(0, int(info.file_size or 0))
        if tot > max_bytes:
            sys.exit(2)
    zf.extractall(dst)
PY_API_UNZIP
    else
        rm -rf "$tmp_decoy"; _api_json_err "Поддерживаются только архивы .zip, .tar.gz или .tgz"; return 1
    fi

    local site_root="$tmp_decoy"
    if [ ! -f "$site_root/index.html" ]; then
        local found_idx
        found_idx=$(find "$tmp_decoy" -maxdepth 3 -name "index.html" | head -n 1)
        [ -n "$found_idx" ] && site_root=$(dirname "$found_idx")
    fi
    if [ ! -f "$site_root/index.html" ]; then
        rm -rf "$tmp_decoy"; _api_json_err "В архиве не найден файл index.html"; return 1
    fi

    load_settings 2>/dev/null || true
    rm -rf "$NGINX_DECOY_DIR" && mkdir -p "$NGINX_DECOY_DIR"
    cp -a "$site_root"/. "$NGINX_DECOY_DIR/"
    if [ -f "$NGINX_DECOY_DIR/.decoy-template.json" ]; then
        personalize_decoy_for_domain "$NGINX_DECOY_DIR" "${NAIVE_DOMAIN:-}" >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp_decoy"
    NAIVE_DECOY_MODE="custom_dir"
    NAIVE_DECOY_SRC="$(basename "$src_path")"
    save_settings
    deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
    _api_cmd_naive_info
}

_api_cmd_naive_decoy_git() {
    [ -f "$NAIVE_CADDYFILE" ] || { _api_json_err "NaiveProxy не установлен"; return 1; }
    local git_url="${1:-}"
    git_url=$(echo "$git_url" | tr -d ' \t\r\n')
    if [[ ! "$git_url" =~ ^https?://[a-zA-Z0-9._-]+(:[0-9]{1,5})?/[a-zA-Z0-9._/@-]+$ ]] || [[ "$git_url" == *".."* ]]; then
        _api_json_err "Некорректный Git URL (ожидается https://host/org/repo)"
        return 1
    fi
    local tmp_decoy
    tmp_decoy=$(mktemp -d "$SESSION_TMP/decoy-git.XXXXXX") || return 1
    if ! git clone --depth 1 -- "$git_url" "$tmp_decoy" >/dev/null 2>&1; then
        rm -rf "$tmp_decoy"; _api_json_err "Не удалось клонировать репозиторий $git_url"; return 1
    fi
    rm -rf "$tmp_decoy/.git"
    if [ ! -f "$tmp_decoy/index.html" ]; then
        rm -rf "$tmp_decoy"; _api_json_err "В корне репозитория не найден index.html"; return 1
    fi
    load_settings 2>/dev/null || true
    rm -rf "$NGINX_DECOY_DIR" && mkdir -p "$NGINX_DECOY_DIR"
    cp -a "$tmp_decoy"/. "$NGINX_DECOY_DIR/"
    rm -rf "$tmp_decoy"
    NAIVE_DECOY_MODE="custom_dir"
    NAIVE_DECOY_SRC="$git_url"
    save_settings
    deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
    _api_cmd_naive_info
}

_api_cmd_naive_restart() {
    [ -f "$NAIVE_CADDYFILE" ] || { _api_json_err "NaiveProxy не установлен"; return 1; }
    systemctl restart nginx >/dev/null 2>&1 || true
    systemctl restart angum-naive.service >/dev/null 2>&1 || true
    _api_cmd_naive_info
}

_api_cmd_naive_rebuild() {
    [ -f "$NAIVE_CADDYFILE" ] || { _api_json_err "NaiveProxy не установлен"; return 1; }
    ensure_caddy_naive_bin "1" >/dev/null 2>&1 || { _api_json_err "Ошибка сборки бинарника angum-naive"; return 1; }
    systemctl restart angum-naive.service >/dev/null 2>&1 || true
    _api_cmd_naive_info
}

_api_cmd_naive_uninstall() {
    [ -f "$NAIVE_CADDYFILE" ] || { _api_json_err "NaiveProxy не установлен"; return 1; }
    if [ ! -f "$WG_CONF" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        _api_json_err "NaiveProxy — единственный протокол на сервере. Полное удаление выполняется только через SSH-консоль (angum)."
        return 1
    fi
    _core_uninstall_naive >/dev/null 2>&1 || { _api_json_err "Ошибка удаления NaiveProxy"; return 1; }
    python3 -c 'import json; print(json.dumps({"ok": True, "uninstalled": "naive"}))'
}

# =============================================================================
# OpenFlux API (Owner)
# =============================================================================

_api_cmd_openflux_info() {
    load_settings 2>/dev/null || true
    local installed=0 of_tot=0 of_on=0 of_p=0 of_run=0 can_uninst=0
    local relay_state="IDLE" relay_msg="" of_ver=""
    if [ -f "$OPENFLUX_CONF" ]; then
        installed=1
        IFS='|' read -r of_tot of_on of_p <<< "$(get_openflux_clients_counts)"
        of_run=$(_of_active_instances_count)
        of_ver=$(get_resource_version "OPENFLUX_VER" "установлен")
        IFS='|' read -r relay_state relay_msg <<< "$(check_openflux_relay_status "0")"
        if [ -f "$WG_CONF" ] || [ -f "$NAIVE_CADDYFILE" ]; then
            can_uninst=1
        fi
    fi

    python3 - "$installed" "${OPENFLUX_ENABLED:-off}" "${OPENFLUX_TRANSPORT:-yandex}" "${OPENFLUX_ROUTE_MODE:-skuid}" \
        "$of_ver" "$of_run" "$of_tot" "$of_on" "$of_p" "$relay_state" "$relay_msg" "$can_uninst" "$OPENFLUX_CLIENTS_DIR" << 'PY_OF_INFO'
import sys, os, re, json, subprocess
(inst, en, tr, rmode, ver, run_c, tot, on, p, r_st, r_msg, can_un, cdir) = sys.argv[1:14]
r_msg = re.sub(r"\x1b\[[0-9;]*m|\\033\[[0-9;]*m|\[[0-9;]+m", "", r_msg or "").strip()
clients = []
if inst == "1" and os.path.isdir(cdir):
    for entry in sorted(os.listdir(cdir)):
        cf = os.path.join(cdir, entry, "client.conf")
        if not os.path.isfile(cf):
            continue
        ctr, curl, cpaused = "", "", False
        with open(cf, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
                s = ln.strip()
                if s.startswith("OPENFLUX_TRANSPORT="): ctr = s.split("=", 1)[1].strip().strip('"')
                elif s.startswith("OPENFLUX_URL="): curl = s.split("=", 1)[1].strip().strip('"')
                elif s.startswith("OPENFLUX_PAUSED=") and "1" in s: cpaused = True
        act = subprocess.run(["systemctl", "is-active", "--quiet", f"angum-openflux@{entry}.service"]).returncode == 0
        clients.append({"name": entry, "transport": ctr, "url": curl, "paused": cpaused, "active": act})
print(json.dumps({
    "ok": True,
    "installed": inst == "1",
    "enabled": en == "on",
    "transport": tr,
    "route_mode": rmode,
    "version": ver,
    "running_channels": int(run_c or 0),
    "clients_total": int(tot or 0),
    "clients_online": int(on or 0),
    "clients_paused": int(p or 0),
    "relay_state": r_st,
    "relay_message": r_msg,
    "can_uninstall": can_un == "1",
    "clients": clients
}, ensure_ascii=False))
PY_OF_INFO
}

_api_cmd_openflux_toggle() {
    [ -f "$OPENFLUX_CONF" ] || { _api_json_err "OpenFlux не установлен"; return 1; }
    local act="${1:-}"
    load_settings 2>/dev/null || true
    local c
    case "$act" in
        off)
            [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
            while IFS= read -r c; do
                [ -n "$c" ] && systemctl disable --now "angum-openflux@${c}.service" >/dev/null 2>&1 || true
            done < <(_of_list_clients)
            OPENFLUX_ENABLED="off"
            save_settings
            if [ "${OPENFLUX_ROUTE_MODE:-skuid}" = "skuid" ] && systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
                reload_active_singbox >/dev/null 2>&1 || true
                [ -x "$SINGBOX_UP" ] && "$SINGBOX_UP" >/dev/null 2>&1 || true
            fi
            ;;
        on)
            _ensure_openflux_user >/dev/null 2>&1 || { _api_json_err "Ошибка пользователя OpenFlux"; return 1; }
            ensure_openflux_bin "0" >/dev/null 2>&1 || { _api_json_err "Бинарник OpenFlux не найден"; return 1; }
            OPENFLUX_ENABLED="on"
            save_settings
            rebuild_openflux_template >/dev/null 2>&1 || true
            [ "${OPENFLUX_ROUTE_MODE:-skuid}" = "skuid" ] && [ -f "$SINGBOX_SVC" ] && setup_singbox_service >/dev/null 2>&1 || true
            while IFS= read -r c; do
                [ -z "$c" ] && continue
                _of_read_client_conf "$c" || continue
                if [ "$OF_C_PAUSED" != "1" ]; then
                    rm -f "$OPENFLUX_CLIENTS_DIR/$c/share.link" 2>/dev/null || true
                    systemctl enable --now "angum-openflux@${c}.service" >/dev/null 2>&1 || true
                fi
            done < <(_of_list_clients)
            sleep 2
            while IFS= read -r c; do
                [ -n "$c" ] && systemctl is-active --quiet "angum-openflux@${c}.service" 2>/dev/null && \
                    _of_refresh_client_link "$c" >/dev/null 2>&1 || true
            done < <(_of_list_clients)
            rebuild_client_subscriptions >/dev/null 2>&1 || true
            ;;
        *) _api_json_err "allowed: on, off"; return 1 ;;
    esac
    invalidate_exit_ip_cache
    _api_cmd_openflux_info
}

_api_cmd_openflux_transport() {
    [ -f "$OPENFLUX_CONF" ] || { _api_json_err "OpenFlux не установлен"; return 1; }
    local tr="${1:-}"
    case "$tr" in
        yandex|mailru|cupsonline|vyandex|boards|avito|telemost|oneme) ;;
        *) _api_json_err "Неизвестный транспорт OpenFlux"; return 1 ;;
    esac
    load_settings 2>/dev/null || true
    OPENFLUX_TRANSPORT="$tr"
    save_settings
    rebuild_openflux_template >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    _api_cmd_openflux_info
}

_api_cmd_openflux_restart() {
    [ -f "$OPENFLUX_CONF" ] || { _api_json_err "OpenFlux не установлен"; return 1; }
    load_settings 2>/dev/null || true
    OPENFLUX_ENABLED="on"
    save_settings
    rebuild_openflux_template >/dev/null 2>&1 || true
    [ -f "$SINGBOX_SVC" ] && setup_singbox_service >/dev/null 2>&1 || true
    local c_r
    while IFS= read -r c_r; do
        [ -z "$c_r" ] && continue
        _of_read_client_conf "$c_r" || continue
        if [ "$OF_C_PAUSED" != "1" ]; then
            rm -f "$OPENFLUX_CLIENTS_DIR/$c_r/share.link" 2>/dev/null || true
            systemctl enable --now "angum-openflux@${c_r}.service" >/dev/null 2>&1 || true
            systemctl restart "angum-openflux@${c_r}.service" >/dev/null 2>&1 || true
        fi
    done < <(_of_list_clients)
    sleep 2
    while IFS= read -r c_r; do
        [ -n "$c_r" ] && systemctl is-active --quiet "angum-openflux@${c_r}.service" 2>/dev/null && \
            _of_refresh_client_link "$c_r" >/dev/null 2>&1 || true
    done < <(_of_list_clients)
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    _api_cmd_openflux_info
}

_api_cmd_openflux_logs() {
    local c_name="${1:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    local out
    out=$(journalctl -u "angum-openflux@${c_name}.service" -n 50 --no-pager 2>&1 || true)
    python3 - "$c_name" "$out" << 'PY_OF_LOGS'
import sys, json
print(json.dumps({"ok": True, "client": sys.argv[1], "logs": sys.argv[2][-3600:]}, ensure_ascii=False))
PY_OF_LOGS
}

_api_cmd_openflux_update() {
    [ -f "$OPENFLUX_CONF" ] || { _api_json_err "OpenFlux не установлен"; return 1; }
    ensure_openflux_bin "1" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления бинарника OpenFlux"; return 1; }
    rebuild_openflux_template >/dev/null 2>&1 || true
    if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
        _api_cmd_openflux_restart
    else
        _api_cmd_openflux_info
    fi
}

_api_cmd_openflux_uninstall() {
    [ -f "$OPENFLUX_CONF" ] || { _api_json_err "OpenFlux не установлен"; return 1; }
    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ]; then
        _api_json_err "OpenFlux — единственный протокол на сервере. Полное удаление выполняется только через SSH-консоль (angum)."
        return 1
    fi
    _core_uninstall_openflux >/dev/null 2>&1 || { _api_json_err "Ошибка удаления OpenFlux"; return 1; }
    python3 -c 'import json; print(json.dumps({"ok": True, "uninstalled": "openflux"}))'
}

_api_cmd_openflux_client_setup() {
    [ -f "$OPENFLUX_CONF" ] || { _api_json_err "OpenFlux не установлен"; return 1; }
    local c_name="${1:-}" tr="${2:-}" url="${3:-}" tok="${4:-}" uid_v="${5:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    case "$tr" in
        yandex|mailru|cupsonline|vyandex|boards|avito|telemost|oneme) ;;
        *) _api_json_err "Неизвестный транспорт OpenFlux"; return 1 ;;
    esac
    if [ "$tr" = "oneme" ]; then
        [ -n "$tok" ] && [ -n "$uid_v" ] || { _api_json_err "Для oneme требуются token и uid"; return 1; }
    elif [ "$tr" != "cupsonline" ]; then
        [ -n "$url" ] || { _api_json_err "Для транспорта ${tr} требуется URL документа/комнаты"; return 1; }
    fi
    load_settings 2>/dev/null || true
    _ensure_openflux_user >/dev/null 2>&1 || { _api_json_err "Ошибка пользователя OpenFlux"; return 1; }
    local c_dir="$OPENFLUX_CLIENTS_DIR/$c_name"
    mkdir -p "$c_dir"
    if [ ! -s "$c_dir/encryption.key" ]; then
        head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | write_atomic "$c_dir/encryption.key" 600
    fi
    local was_paused="0"
    if [ -f "$c_dir/client.conf" ] && _of_read_client_conf "$c_name"; then
        was_paused="${OF_C_PAUSED:-0}"
    fi
    OF_C_TRANSPORT="$tr"
    OF_C_URL="$url"
    OF_C_ONEME_TOKEN="$tok"
    OF_C_ONEME_UID="$uid_v"
    OF_C_COOKIES_FILE=""
    OF_C_PAUSED="$was_paused"
    _of_write_client_conf "$c_name"
    rm -f "$c_dir/share.link" 2>/dev/null || true
    rebuild_openflux_template >/dev/null 2>&1 || true
    reload_active_singbox >/dev/null 2>&1 || true
    if [ "${OPENFLUX_ENABLED:-off}" = "on" ] && [ "$was_paused" != "1" ]; then
        systemctl enable --now "angum-openflux@${c_name}.service" >/dev/null 2>&1 || true
        systemctl restart "angum-openflux@${c_name}.service" >/dev/null 2>&1 || true
        sleep 2
    fi
    _of_refresh_client_link "$c_name" >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    _api_cmd_clients_json "$c_name"
}

_api_cmd_openflux_client_rotate() {
    local c_name="${1:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    local c_dir="$OPENFLUX_CLIENTS_DIR/$c_name"
    [ -f "$c_dir/client.conf" ] || { _api_json_err "У клиента '${c_name}' не подключён OpenFlux"; return 1; }
    rm -f "$c_dir/share.link" 2>/dev/null || true
    head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | write_atomic "$c_dir/encryption.key" 600
    chown "$OPENFLUX_USER:$OPENFLUX_USER" "$c_dir/encryption.key"
    if systemctl is-active --quiet "angum-openflux@${c_name}.service" 2>/dev/null; then
        systemctl restart "angum-openflux@${c_name}.service" >/dev/null 2>&1 || true
        sleep 2
    fi
    _of_refresh_client_link "$c_name" >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_clients_json "$c_name"
}

_api_cmd_openflux_client_restart() {
    local c_name="${1:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    [ -f "$OPENFLUX_CLIENTS_DIR/$c_name/client.conf" ] || { _api_json_err "У клиента '${c_name}' не подключён OpenFlux"; return 1; }
    load_settings 2>/dev/null || true
    _of_read_client_conf "$c_name" || true
    if [ "$OF_C_PAUSED" = "1" ] || [ "${OPENFLUX_ENABLED:-off}" != "on" ]; then
        _api_json_err "Невозможно перезапустить: клиент на паузе или OpenFlux остановлен глобально"
        return 1
    fi
    rm -f "$OPENFLUX_CLIENTS_DIR/$c_name/share.link" 2>/dev/null || true
    systemctl restart "angum-openflux@${c_name}.service" >/dev/null 2>&1 || true
    sleep 2
    _of_refresh_client_link "$c_name" >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    _api_cmd_clients_json "$c_name"
}

_api_cmd_openflux_client_remove() {
    local c_name="${1:-}"
    _api_validate_client_name "$c_name" || { _api_json_err "invalid client name"; return 1; }
    [ -d "$OPENFLUX_CLIENTS_DIR/$c_name" ] || { _api_json_err "У клиента '${c_name}' не подключён OpenFlux"; return 1; }
    systemctl disable --now "angum-openflux@${c_name}.service" >/dev/null 2>&1 || true
    rm -rf "$OPENFLUX_CLIENTS_DIR/$c_name"
    reload_active_singbox >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    _api_cmd_clients_json "$c_name"
}

# =============================================================================
# Backups, Routing Constructor, Engineering, Tunnels & Sites API
# =============================================================================

_api_cmd_backup() {
    local b_type="${1:-full}"
    local b_glob="angum-backup-*.tar.gz"
    case "$b_type" in
        full)    create_backup >/dev/null 2>&1 || { _api_json_err "backup failed"; return 1; }; b_glob="angum-backup-*.tar.gz" ;;
        net)     create_net_clients_backup >/dev/null 2>&1 || { _api_json_err "net backup failed"; return 1; }; b_glob="angum-net-clients-backup-*.tar.gz" ;;
        clients) create_clients_backup >/dev/null 2>&1 || { _api_json_err "clients backup failed"; return 1; }; b_glob="angum-clients-backup-*.tar.gz" ;;
        *)       _api_json_err "unknown backup type (use: full, net, clients)"; return 1 ;;
    esac

    local latest_f sz=0 enc_path="" encrypted=0
    shopt -s nullglob
    latest_f=$(_list_backups_sorted "$BACKUP_DIR"/$b_glob | head -n 1)
    shopt -u nullglob
    [ -f "$latest_f" ] || { _api_json_err "backup archive not found"; return 1; }
    sz=$(stat -c%s "$latest_f" 2>/dev/null || echo 0)

    if [ -n "${ANGUM_BACKUP_PASS:-}" ]; then
        if ! command -v openssl >/dev/null 2>&1; then
            _api_json_err "openssl не установлен для шифрования бэкапа"
            return 1
        fi
        enc_path="/tmp/$(basename "$latest_f").enc.$$"
        if openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt -in "$latest_f" -out "$enc_path" -pass env:ANGUM_BACKUP_PASS 2>/dev/null; then
            chmod 600 "$enc_path"
            sz=$(stat -c%s "$enc_path" 2>/dev/null || echo 0)
            encrypted=1
        else
            rm -f "$enc_path" 2>/dev/null || true
            _api_json_err "ошибка шифрования бэкапа openssl"
            return 1
        fi
    fi

    python3 - "$b_type" "$latest_f" "$enc_path" "$encrypted" "$sz" << 'PY_API_BKP'
import sys, json
print(json.dumps({
    "ok": True,
    "type": sys.argv[1],
    "path": sys.argv[2],
    "enc_path": sys.argv[3],
    "encrypted": (sys.argv[4] == "1"),
    "size_bytes": int(sys.argv[5] or 0)
}, ensure_ascii=False))
PY_API_BKP
}

_api_cmd_backups_list() {
    mkdir -p "$BACKUP_DIR"
    python3 - "$BACKUP_DIR" << 'PY_BKP_LST'
import sys, os, glob, json
bdir = sys.argv[1]
pats = ["angum-backup-*.tar.gz", "angum-net-clients-backup-*.tar.gz", "angum-clients-backup-*.tar.gz"]
files = []
for p in pats:
    files.extend(glob.glob(os.path.join(bdir, p)))
files = sorted(set(files), key=lambda x: os.path.getmtime(x), reverse=True)
items = []
for fp in files:
    bn = os.path.basename(fp)
    btype = "clients" if bn.startswith("angum-clients-backup-") else ("net" if bn.startswith("angum-net-clients-backup-") else "full")
    items.append({
        "name": bn,
        "path": fp,
        "type": btype,
        "size_bytes": os.path.getsize(fp),
        "mtime": int(os.path.getmtime(fp))
    })
print(json.dumps({"ok": True, "dir": bdir, "count": len(items), "backups": items}, ensure_ascii=False))
PY_BKP_LST
}

_api_cmd_backup_delete() {
    local target="${1:-}"
    mkdir -p "$BACKUP_DIR"
    if [ "$target" = "all" ]; then
        rm -f "$BACKUP_DIR"/angum-backup-*.tar.gz "$BACKUP_DIR"/angum-net-clients-backup-*.tar.gz "$BACKUP_DIR"/angum-clients-backup-*.tar.gz
        python3 -c 'import json; print(json.dumps({"ok": True, "deleted": "all"}))'
        return 0
    fi
    local bn
    bn=$(basename "$target")
    if [[ ! "$bn" =~ ^angum-(net-clients-|clients-)?backup-[0-9_]+\.tar\.gz$ ]]; then
        _api_json_err "Некорректное имя файла бэкапа"
        return 1
    fi
    local fp="$BACKUP_DIR/$bn"
    [ -f "$fp" ] || { _api_json_err "Файл бэкапа не найден"; return 1; }
    rm -f "$fp"
    python3 - "$bn" << 'PY_BKP_DEL'
import sys, json
print(json.dumps({"ok": True, "deleted": sys.argv[1]}, ensure_ascii=False))
PY_BKP_DEL
}

_api_cmd_routing_status() {
    load_settings 2>/dev/null || true
    local has_op has_psi has_warp has_pr1 has_pr2
    IFS='|' read -r has_op has_psi has_warp has_pr1 has_pr2 <<< "$(_get_active_tunnels)"

    local wm="" ws="" d_op="" d_psi="" d_warp="" d_pr1="" d_pr2=""
    if declare -F _probe_active_tunnels_rtt >/dev/null 2>&1; then
        IFS='|' read -r wm ws d_op d_psi d_warp d_pr1 d_pr2 <<< "$(_probe_active_tunnels_rtt "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2" 2>/dev/null || echo "||||||")"
    fi

    local win_main="" win_sites=""
    case "$wm" in opera-out) win_main="opera" ;; psiphon-out) win_main="psiphon" ;; warp-out) win_main="warp" ;; extwg1-out) win_main="wg1" ;; extwg2-out) win_main="wg2" ;; esac
    case "$ws" in opera-out) win_sites="opera" ;; psiphon-out) win_sites="psiphon" ;; warp-out) win_sites="warp" ;; extwg1-out) win_sites="wg1" ;; extwg2-out) win_sites="wg2" ;; esac

    local exit_ip sec_ip
    exit_ip=$(get_real_exit_ip "0" 2>/dev/null || true)
    sec_ip=$(get_secondary_exit_ip "0" 2>/dev/null || true)

    local tr_op="" tr_psi="" tr_warp="" tr_pr1="" tr_pr2=""
    if declare -F get_all_tunnels_traffic >/dev/null 2>&1; then
        IFS='#' read -r tr_op tr_psi tr_warp tr_pr1 tr_pr2 <<< "$(get_all_tunnels_traffic 2>/dev/null || echo "####")"
    fi

    local custom_cnt=0
    [ -f "$SB_DOM_SITES" ] && custom_cnt=$(awk '!/^(#|[[:space:]]*$)/ {c++} END {print c+0}' "$SB_DOM_SITES" 2>/dev/null)

    python3 - \
        "$has_op" "${OPERA_COUNTRY:-EU}" "$d_op" "$tr_op" \
        "$has_psi" "${PSIPHON_COUNTRY:-CZ}" "$d_psi" "$tr_psi" \
        "$has_warp" "$d_warp" "$tr_warp" \
        "$has_pr1" "${ACTIVE_EXTWG1_CFG:-}" "$d_pr1" "$tr_pr1" \
        "$has_pr2" "${ACTIVE_EXTWG2_CFG:-}" "$d_pr2" "$tr_pr2" \
        "${SB_MAIN_POOL:-}" "${SB_SITES_POOL:-}" "$win_main" "$win_sites" \
        "$exit_ip" "$sec_ip" "${SB_SITES_PRESETS:-google,youtube,ai,apple,spotify,telegram,geoblock}" "$custom_cnt" "$EXTWG_DIR" << 'PY_API_RT'
import sys, os, re, json

(op, op_c, d_op, tr_op,
 psi, psi_c, d_psi, tr_psi,
 warp, d_warp, tr_warp,
 w1, w1_n, d_w1, tr_w1,
 w2, w2_n, d_w2, tr_w2,
 mp, sp, wm, ws,
 exit_ip, sec_ip, presets_s, custom_cnt, extwg_dir) = sys.argv[1:29]

def clean(s):
    return re.sub(r"\x1b\[[0-9;]*m|\\033\[[0-9;]*m|\[[0-9;]+m", "", s or "").strip()

def parse_ping(val):
    v = (val or "").strip()
    if v.isdigit() and int(v) > 0:
        return int(v)
    return 0

wg_saved = []
if os.path.isdir(extwg_dir):
    for fn in sorted(os.listdir(extwg_dir)):
        if fn.endswith(".conf"):
            wg_saved.append(fn[:-5])

presets = [x for x in (presets_s or "").split(",") if x]
print(json.dumps({
    "ok": True,
    "main_pool": [x for x in mp.split(",") if x],
    "sites_pool": [x for x in sp.split(",") if x],
    "winner_main": wm,
    "winner_sites": ws,
    "exit_ip": clean(exit_ip),
    "sites_exit_ip": clean(sec_ip),
    "sites_presets_count": len(presets),
    "sites_custom_count": int(custom_cnt or 0),
    "wg_saved_configs": wg_saved,
    "tunnels": {
        "opera":   {"active": op == "1",   "country": op_c, "ping_ms": parse_ping(d_op),   "traffic": clean(tr_op)},
        "psiphon": {"active": psi == "1",  "country": psi_c, "ping_ms": parse_ping(d_psi), "traffic": clean(tr_psi)},
        "warp":    {"active": warp == "1", "ping_ms": parse_ping(d_warp), "traffic": clean(tr_warp)},
        "wg1":     {"active": w1 == "1",   "profile": w1_n, "ping_ms": parse_ping(d_w1),   "traffic": clean(tr_w1)},
        "wg2":     {"active": w2 == "1",   "profile": w2_n, "ping_ms": parse_ping(d_w2),   "traffic": clean(tr_w2)}
    }
}, ensure_ascii=False))
PY_API_RT
}

_api_cmd_routing_set() {
    local new_main="${1:-}"
    local new_sites="${2:-}"
    load_settings 2>/dev/null || true
    SB_MAIN_POOL=$(_pool_normalize "$new_main")
    SB_SITES_POOL=$(_pool_normalize "$new_sites")
    if ! _apply_sb_pools_live_or_reload >/dev/null 2>&1; then
        _api_json_err "failed to apply routing pools"
        return 1
    fi
    invalidate_exit_ip_cache
    _api_cmd_routing_status
}

_api_cmd_sb_eng_info() {
    load_settings 2>/dev/null || true
    local wd_on=0 geo_on=0 srs_cnt=0 gb_cnt=0 sb_ver=""
    systemctl is-active --quiet angum-watchdog.timer 2>/dev/null && wd_on=1
    systemctl is-active --quiet angum-geo-update.timer 2>/dev/null && geo_on=1
    [ -d "$SB_RULESETS_DIR" ] && srs_cnt=$(find "$SB_RULESETS_DIR" -name "*.srs" -size +64c 2>/dev/null | wc -l)
    [ -f "$SB_RULESETS_DIR/geoblock.count" ] && gb_cnt=$(cat "$SB_RULESETS_DIR/geoblock.count" 2>/dev/null || echo 0)
    [ -x "$SINGBOX_BIN" ] && sb_ver=$("$SINGBOX_BIN" version 2>/dev/null | awk '/sing-box version/ {print "v"$3}' | head -n1 || echo "")

    python3 - "$sb_ver" "${SB_URLTEST_INTERVAL:-60s}" "${SB_URLTEST_TOLERANCE:-100}" \
        "${SB_TUN_STACK:-system}" "${CLIENT_DNS:-1.1.1.1, 1.0.0.1}" "${TORRENT_BLOCK:-on}" \
        "$wd_on" "$geo_on" "$srs_cnt" "$gb_cnt" << 'PY_SB_ENG'
import sys, json
(ver, itv, tol, stk, dns, bt, wd, geo, srs, gb) = sys.argv[1:11]
print(json.dumps({
    "ok": True,
    "singbox_version": ver,
    "urltest_interval": itv,
    "urltest_tolerance": int(tol or 100),
    "tun_stack": stk,
    "client_dns": dns,
    "torrent_block": (bt == "on"),
    "watchdog_active": (wd == "1"),
    "geo_autoupdate_active": (geo == "1"),
    "srs_count": int(srs or 0),
    "geoblock_domains": int(gb or 0)
}, ensure_ascii=False))
PY_SB_ENG
}

_api_cmd_sb_timings() {
    local new_int="${1:-}" new_tol="${2:-}"
    new_int="${new_int%s}"
    if ! [[ "$new_int" =~ ^[0-9]+$ ]] || (( 10#$new_int < 15 || 10#$new_int > 3600 )); then
        _api_json_err "Интервал должен быть от 15 до 3600 сек"
        return 1
    fi
    if ! [[ "$new_tol" =~ ^[0-9]+$ ]] || (( 10#$new_tol < 10 || 10#$new_tol > 1000 )); then
        _api_json_err "Tolerance должен быть от 10 до 1000 мс"
        return 1
    fi
    load_settings 2>/dev/null || true
    SB_URLTEST_INTERVAL="${new_int}s"
    SB_URLTEST_TOLERANCE="$new_tol"
    save_settings
    reload_active_singbox >/dev/null 2>&1 || true
    _api_cmd_sb_eng_info
}

_api_cmd_sb_geo_update() {
    ensure_sb_geo_resources "1" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления Geo-баз"; return 1; }
    reload_active_singbox >/dev/null 2>&1 || true
    _api_cmd_sb_eng_info
}

_api_cmd_sb_geo_autoupdate() {
    case "${1:-}" in
        on)  setup_geo_autoupdate >/dev/null 2>&1 || true ;;
        off) remove_geo_autoupdate >/dev/null 2>&1 || true ;;
        *)   _api_json_err "allowed: on, off"; return 1 ;;
    esac
    _api_cmd_sb_eng_info
}

_api_cmd_sb_dns() {
    if ! _core_set_client_dns "${1:-}"; then
        _api_json_err "Некорректный формат IPv4 DNS (пример: 1.1.1.1, 1.0.0.1)"
        return 1
    fi
    _api_cmd_sb_eng_info
}

_api_cmd_sb_watchdog() {
    case "${1:-}" in
        on)  setup_ext_watchdog >/dev/null 2>&1 || true ;;
        off) remove_ext_watchdog >/dev/null 2>&1 || true ;;
        *)   _api_json_err "allowed: on, off"; return 1 ;;
    esac
    _api_cmd_sb_eng_info
}

_api_cmd_sb_torrent() {
    load_settings 2>/dev/null || true
    case "${1:-}" in
        on)  TORRENT_BLOCK="on" ;;
        off) TORRENT_BLOCK="off" ;;
        *)   _api_json_err "allowed: on, off"; return 1 ;;
    esac
    save_settings
    reload_active_singbox >/dev/null 2>&1 || true
    _api_cmd_sb_eng_info
}

_api_cmd_tunnel_opera() {
    local act="${1:-}" region="${2:-EU}"
    load_settings 2>/dev/null || true
    case "$act" in
        off)
            stop_single_tunnel "opera" >/dev/null 2>&1 || true
            ;;
        on|region)
            case "$region" in EU|AM|AS) ;; *) _api_json_err "Регион Opera: EU, AM или AS"; return 1 ;; esac
            OPERA_COUNTRY="$region"
            save_settings
            download_opera_proxy_bin "0" >/dev/null 2>&1 || { _api_json_err "Ошибка загрузки Opera Proxy"; return 1; }
            ensure_singbox_bin "0" >/dev/null 2>&1 || true
            apply_opera_config >/dev/null 2>&1
            systemctl enable --now angum-opera.service >/dev/null 2>&1 || true
            systemctl restart angum-opera.service >/dev/null 2>&1 || true
            [ "$act" = "on" ] && _auto_update_sb_mode_on_tunnel_add "opera" >/dev/null 2>&1 || true
            reload_active_singbox >/dev/null 2>&1 || true
            invalidate_exit_ip_cache
            ;;
        *) _api_json_err "allowed: on, off, region"; return 1 ;;
    esac
    _api_cmd_routing_status
}

_api_cmd_tunnel_psiphon() {
    local act="${1:-}" country="${2:-CZ}"
    load_settings 2>/dev/null || true
    case "$act" in
        off)
            stop_single_tunnel "psiphon" >/dev/null 2>&1 || true
            ;;
        on|country)
            case "$country" in NL|DE|US|GB|FI|FR|SE|CH|PL|CZ|AT|CA|SG|JP|AUTO) ;; *) _api_json_err "Неизвестный код страны Psiphon"; return 1 ;; esac
            PSIPHON_COUNTRY="$country"
            save_settings
            mkdir -p "$PSIPHON_DIR" && chmod 700 "$PSIPHON_DIR"
            if [ ! -x "$PSIPHON_BIN" ] || [ ! -f "$PSIPHON_CONF" ]; then
                update_psiphon_resources >/dev/null 2>&1 || { _api_json_err "Ошибка загрузки Psiphon"; return 1; }
            fi
            ensure_singbox_bin "0" >/dev/null 2>&1 || true
            apply_psiphon_country_config >/dev/null 2>&1 || { _api_json_err "Ошибка обновления конфига Psiphon"; return 1; }
            systemctl enable --now angum-psiphon.service >/dev/null 2>&1 || true
            systemctl restart angum-psiphon.service >/dev/null 2>&1 || true
            [ "$act" = "on" ] && _auto_update_sb_mode_on_tunnel_add "psiphon" >/dev/null 2>&1 || true
            reload_active_singbox >/dev/null 2>&1 || true
            invalidate_exit_ip_cache
            ;;
        *) _api_json_err "allowed: on, off, country"; return 1 ;;
    esac
    _api_cmd_routing_status
}

_api_cmd_tunnel_warp() {
    local act="${1:-on}"
    load_settings 2>/dev/null || true
    rm -f /run/angum-warp-last.txt 2>/dev/null || true
    local _w_msg=""
    case "$act" in
        on)
            install_warp_tunnel "0" >/dev/null 2>&1 || { _api_json_err "Не удалось активировать WARP"; return 1; }
            _w_msg="WARP активирован"
            ;;
        recreate)
            install_warp_tunnel "1" >/dev/null 2>&1 || { _api_json_err "Не удалось перегенерировать аккаунт WARP"; return 1; }
            _w_msg="Аккаунт WARP перегенерирован"
            ;;
        off)
            stop_single_tunnel "warp" >/dev/null 2>&1 || true
            logger -t angum-warp "WARP disabled via API" 2>/dev/null || true
            _w_msg="WARP отключён"
            ;;
        reprobe)
            if reprobe_warp_endpoint >/dev/null 2>&1; then
                _w_msg="Подобран лучший Endpoint WARP"
            else
                _w_msg="Более быстрый узел не найден, текущий Endpoint сохранён"
            fi
            ;;
        *) _api_json_err "allowed: on, recreate, off, reprobe"; return 1 ;;
    esac
    if [ -s /run/angum-warp-last.txt ]; then
        local _st="" _nep="" _oep="" _rtt="" _wip="" _acc=""
        IFS='|' read -r _st _nep _oep _rtt _wip _acc < /run/angum-warp-last.txt
        if [ "$_st" = "OK" ] && [ -n "$_nep" ]; then
            local _ep_part="$_nep"
            [ -n "$_oep" ] && [ "$_oep" != "$_nep" ] && _ep_part="${_oep} → ${_nep}"
            _w_msg="${_w_msg}: ${_ep_part}${_rtt:+ (${_rtt} мс)}${_wip:+ · IP ${_wip}}"
        elif [ "$_st" = "FAIL" ] && [ -n "$_acc" ]; then
            _w_msg="${_w_msg} (${_acc})"
        fi
    fi
    invalidate_exit_ip_cache
    local _rt_json=""
    _rt_json=$(_api_cmd_routing_status) || return 1
    python3 - "$_rt_json" "$_w_msg" << 'PY_TW_MSG'
import json, sys
d = json.loads(sys.argv[1])
if sys.argv[2]:
    d["warp_message"] = sys.argv[2]
print(json.dumps(d, ensure_ascii=False))
PY_TW_MSG
}

_api_cmd_tunnel_wg() {
    local slot="${1:-1}" act="${2:-}" name="${3:-}" conf_src="${4:-}"
    [[ "$slot" == "1" || "$slot" == "2" ]] || { _api_json_err "Слот должен быть 1 или 2"; return 1; }
    mkdir -p "$EXTWG_DIR" && chmod 700 "$EXTWG_DIR"

    case "$act" in
        off)
            stop_single_tunnel "extwg${slot}" >/dev/null 2>&1 || true
            ;;
        activate)
            _api_validate_client_name "$name" || { _api_json_err "Некорректное имя профиля WG"; return 1; }
            local cfg_p="$EXTWG_DIR/${name}.conf"
            [ -f "$cfg_p" ] || { _api_json_err "Профиль '$name' не найден"; return 1; }
            if ! activate_extwg_config_file "$cfg_p" "$name" "$slot" >/dev/null 2>&1; then
                _api_json_err "Не удалось активировать профиль '$name' в слот WG${slot}"
                return 1
            fi
            ;;
        add)
            _api_validate_client_name "$name" || { _api_json_err "Некорректное имя профиля WG (a-zA-Z0-9_-)"; return 1; }
            [ -f "$conf_src" ] || { _api_json_err "Файл конфига не найден"; return 1; }
            if ! grep -qi "^[[:space:]]*PrivateKey" "$conf_src" || ! grep -qi "^[[:space:]]*Endpoint" "$conf_src"; then
                _api_json_err "В конфиге отсутствует PrivateKey или Endpoint"
                return 1
            fi
            cp -f "$conf_src" "$EXTWG_DIR/${name}.conf"
            chmod 600 "$EXTWG_DIR/${name}.conf"
            if ! activate_extwg_config_file "$EXTWG_DIR/${name}.conf" "$name" "$slot" >/dev/null 2>&1; then
                _api_json_err "Профиль '$name' сохранен, но активация в WG${slot} не удалась (проверьте Endpoint IPv4)"
                return 1
            fi
            ;;
        delete)
            _api_validate_client_name "$name" || { _api_json_err "Некорректное имя профиля WG"; return 1; }
            load_settings 2>/dev/null || true
            [ "${ACTIVE_EXTWG1_CFG:-}" = "$name" ] && stop_single_tunnel "extwg1" >/dev/null 2>&1 || true
            [ "${ACTIVE_EXTWG2_CFG:-}" = "$name" ] && stop_single_tunnel "extwg2" >/dev/null 2>&1 || true
            rm -f "$EXTWG_DIR/${name}.conf"
            ;;
        *) _api_json_err "allowed: off, activate, add, delete"; return 1 ;;
    esac
    invalidate_exit_ip_cache
    _api_cmd_routing_status
}

_api_cmd_tunnel_wg_probe() {
    probe_all_extwg_configs "1" >/dev/null 2>&1 || true
    python3 - "/run/angum-wg-probes.cache" << 'PY_WG_PRB'
import sys, os, json
fp = sys.argv[1]
results = []
if os.path.isfile(fp):
    with open(fp, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            parts = ln.strip().split("|", 2)
            if len(parts) == 3:
                results.append({"name": parts[0], "status": parts[1], "detail": parts[2]})
print(json.dumps({"ok": True, "probes": results}, ensure_ascii=False))
PY_WG_PRB
}

_api_cmd_tunnel_all_off() {
    uninstall_ext_vpn >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    _api_cmd_routing_status
}

_api_cmd_sites_info() {
    load_settings 2>/dev/null || true
    ensure_sb_domains_file >/dev/null 2>&1 || true
    python3 - "${SB_SITES_PRESETS:-google,youtube,ai,apple,spotify,telegram,geoblock}" "$SB_DOM_SITES" << 'PY_SITES_INFO'
import sys, os, json
cur_s, dom_file = sys.argv[1], sys.argv[2]
enabled = set(x for x in cur_s.split(",") if x)
catalog = [
    ("google",   "Google"),
    ("youtube",  "YouTube"),
    ("ai",       "Все AI (OpenAI/Claude/Gemini)"),
    ("apple",    "Apple"),
    ("spotify",  "Spotify"),
    ("telegram", "Telegram"),
    ("discord",  "Discord"),
    ("netflix",  "Netflix"),
    ("meta",     "Meta (IG/FB/WA)"),
    ("twitter",  "X / Twitter"),
    ("geoblock", "GeoBlock (огранич. РФ)")
]
presets = [{"key": k, "label": lbl, "enabled": k in enabled} for k, lbl in catalog]
domains = []
if os.path.isfile(dom_file):
    with open(dom_file, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            s = ln.strip()
            if s and not s.startswith("#"):
                domains.append(s)
print(json.dumps({"ok": True, "presets": presets, "custom_domains": domains}, ensure_ascii=False))
PY_SITES_INFO
}

_api_cmd_sites_presets_set() {
    local csv="${1:-}"
    load_settings 2>/dev/null || true
    local clean_csv
    clean_csv=$(python3 - "$csv" << 'PY_SP_CLEAN'
import sys
allowed = {"google","youtube","ai","apple","spotify","telegram","discord","netflix","meta","twitter","geoblock"}
vals = [x.strip() for x in sys.argv[1].split(",") if x.strip() in allowed]
print(",".join(dict.fromkeys(vals)))
PY_SP_CLEAN
    )
    SB_SITES_PRESETS="$clean_csv"
    save_settings
    reload_active_singbox >/dev/null 2>&1 || true
    _api_cmd_sites_info
}

_api_cmd_sites_domain_add() {
    local raw_dom="${1:-}"
    raw_dom=$(printf '%s' "$raw_dom" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
    if [ -z "$raw_dom" ] || [[ "$raw_dom" =~ [[:space:]] ]]; then
        _api_json_err "Некорректный формат домена (пробелы запрещены, пример: rezka.ag)"
        return 1
    fi
    local dom
    dom=$(printf '%s' "$raw_dom" | tr '[:upper:]' '[:lower:]' | sed -E 's|^https?://||; s|/.*$||')
    if [[ ! "$dom" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] || [[ ! "$dom" =~ \.[a-z]{2,}$ ]]; then
        _api_json_err "Некорректный формат домена (пример: rezka.ag)"
        return 1
    fi
    ensure_sb_domains_file >/dev/null 2>&1 || true
    if ! grep -qxF "$dom" "$SB_DOM_SITES" 2>/dev/null; then
        echo "$dom" >> "$SB_DOM_SITES"
    fi
    reload_active_singbox >/dev/null 2>&1 || true
    _api_cmd_sites_info
}

_api_cmd_sites_domain_del() {
    local dom="${1:-}"
    ensure_sb_domains_file >/dev/null 2>&1 || true
    python3 - "$SB_DOM_SITES" "$dom" << 'PY_SD_DEL'
import sys, os, tempfile
fp, target = sys.argv[1], sys.argv[2].strip().lower()
lines = open(fp, "r", encoding="utf-8", errors="ignore").read().splitlines()
out = [l for l in lines if l.strip().lower() != target]
fd, tmp_p = tempfile.mkstemp(dir=os.path.dirname(fp) or ".", prefix=".doms.tmp.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + ("\n" if out else ""))
os.chmod(tmp_p, 0o600)
os.replace(tmp_p, fp)
PY_SD_DEL
    reload_active_singbox >/dev/null 2>&1 || true
    _api_cmd_sites_info
}

_api_cmd_sites_domain_del_idx() {
    local idx="${1:-}"
    [[ "$idx" =~ ^[0-9]+$ ]] || { _api_json_err "Некорректный индекс домена"; return 1; }
    ensure_sb_domains_file >/dev/null 2>&1 || true
    python3 - "$SB_DOM_SITES" "$idx" << 'PY_SD_DELI'
import sys, os, tempfile
fp, target_i = sys.argv[1], int(sys.argv[2])
lines = open(fp, "r", encoding="utf-8", errors="ignore").read().splitlines()
out = []
cur = 0
for l in lines:
    s = l.strip()
    if s and not s.startswith("#"):
        if cur == target_i:
            cur += 1
            continue
        cur += 1
    out.append(l)
fd, tmp_p = tempfile.mkstemp(dir=os.path.dirname(fp) or ".", prefix=".doms.tmp.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + ("\n" if out else ""))
os.chmod(tmp_p, 0o600)
os.replace(tmp_p, fp)
PY_SD_DELI
    reload_active_singbox >/dev/null 2>&1 || true
    _api_cmd_sites_info
}

# =============================================================================
# Speedtest, Diagnostics/Autofix, Updates, Logs, VPS/Fail2Ban & Reboot API
# =============================================================================

_api_cmd_speedtest() {
    local mode="${1:-tunnel}"
    local raw_out=""
    case "$mode" in
        direct) raw_out=$(run_single_speedtest "direct" 2>&1 || true) ;;
        tunnel) raw_out=$(run_single_speedtest "tunnel" 2>&1 || true) ;;
        full)
            raw_out=$( { run_single_speedtest "direct"; run_single_speedtest "tunnel"; } 2>&1 || true )
            ;;
        *) _api_json_err "allowed: direct, tunnel, full"; return 1 ;;
    esac
    python3 - "$mode" "$raw_out" << 'PY_API_SPD'
import sys, re, json
clean = re.sub(r"\x1b\[[0-9;]*m|\\033\[[0-9;]*m|\[[0-9;]+m", "", sys.argv[2]).strip()
print(json.dumps({"ok": True, "mode": sys.argv[1], "report": clean}, ensure_ascii=False))
PY_API_SPD
}

_api_cmd_restart() {
    local target="${1:-all}"
    load_settings 2>/dev/null || true
    case "$target" in
        awg)      [ -f "$WG_CONF" ] && systemctl restart awg-quick@wg0 >/dev/null 2>&1 || true ;;
        naive)    [ -f "$NAIVE_CADDYFILE" ] && systemctl restart angum-naive.service >/dev/null 2>&1 || true ;;
        xray)     [ -f "$XRAY_CONF" ] && systemctl restart angum-xray.service >/dev/null 2>&1 || true ;;
        singbox)  reload_active_singbox >/dev/null 2>&1 || true ;;
        openflux)
            if [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                local _c
                while IFS= read -r _c; do
                    [ -n "$_c" ] && systemctl is-active --quiet "angum-openflux@${_c}.service" 2>/dev/null && \
                        systemctl restart "angum-openflux@${_c}.service" >/dev/null 2>&1 || true
                done < <(_of_list_clients)
            fi
            ;;
        all)
            [ -f "$WG_CONF" ] && systemctl restart awg-quick@wg0 >/dev/null 2>&1 || true
            [ -f "$NAIVE_CADDYFILE" ] && systemctl restart angum-naive.service >/dev/null 2>&1 || true
            [ -f "$XRAY_CONF" ] && systemctl restart angum-xray.service >/dev/null 2>&1 || true
            reload_active_singbox >/dev/null 2>&1 || true
            if [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                local _c
                while IFS= read -r _c; do
                    [ -n "$_c" ] && systemctl is-active --quiet "angum-openflux@${_c}.service" 2>/dev/null && \
                        systemctl restart "angum-openflux@${_c}.service" >/dev/null 2>&1 || true
                done < <(_of_list_clients)
            fi
            ;;
        *) _api_json_err "unknown service target (use: all, awg, naive, xray, singbox, openflux)"; return 1 ;;
    esac
    invalidate_exit_ip_cache
    python3 - "$target" << 'PY_API_RST'
import sys, json
print(json.dumps({"ok": True, "restarted": sys.argv[1]}, ensure_ascii=False))
PY_API_RST
}

_api_cmd_diag() {
    local raw_out rc=0
    raw_out=$(run_server_diagnostics "noninteractive" 2>&1) || rc=$?
    python3 - "$rc" "$raw_out" << 'PY_API_DIAG'
import sys, re, json
issues = int(sys.argv[1] or 0)
clean = re.sub(r"\x1b\[[0-9;]*m|\\033\[[0-9;]*m|\[[0-9;]+m", "", sys.argv[2]).strip()
print(json.dumps({"ok": True, "issues": issues, "report": clean}, ensure_ascii=False))
PY_API_DIAG
}

_api_cmd_diag_fix() {
    run_server_autofix >/dev/null 2>&1 || true
    _api_cmd_diag
}

_api_cmd_healthcheck() {
    local mode="${1:-deep}"
    [[ "$mode" = "quick" ]] || mode="deep"
    run_health_check_py "$mode" "json"
}

_api_cmd_autofix() {
    local mode="${1:-targeted}"
    case "$mode" in
        targeted|seamless|full) ;;
        *) mode="targeted" ;;
    esac
    run_targeted_autofix "$mode" "json"
}

_api_cmd_health_daily_set() {
    local state="${1:-on}"
    if [ "$state" = "off" ]; then
        remove_health_autocheck >/dev/null 2>&1 || true
        printf '{"ok":true,"daily_enabled":false}
'
    else
        setup_health_autocheck >/dev/null 2>&1 || true
        printf '{"ok":true,"daily_enabled":true}
'
    fi
}

_api_cmd_offsite_backup_info() {
    local key_f="${OFFSITE_BKP_KEY:-$WORKDIR/offsite_backup.key}"
    local st_f="${OFFSITE_BKP_STAMP:-$WORKDIR/offsite_backup.last}"
    local t_en=0 has_k=0 last_ts=0
    if systemctl is-active --quiet angum-offsite-backup.timer 2>/dev/null || \
       systemctl is-enabled --quiet angum-offsite-backup.timer 2>/dev/null || \
       [ -f "${OFFSITE_BKP_TMR:-/etc/systemd/system/angum-offsite-backup.timer}" ]; then
        t_en=1
    fi
    [ -s "$key_f" ] && has_k=1
    if [ -f "$st_f" ]; then
        last_ts=$(tr -d ' \t\r\n' < "$st_f" 2>/dev/null || echo 0)
        [[ "$last_ts" =~ ^[0-9]+$ ]] || last_ts=0
    fi
    python3 - "$t_en" "$has_k" "$last_ts" << 'PY_OFF_INFO'
import json, sys
print(json.dumps({
    "ok": True,
    "enabled": sys.argv[1] == "1",
    "has_key": sys.argv[2] == "1",
    "last_sent_ts": int(sys.argv[3] or 0),
}, ensure_ascii=False))
PY_OFF_INFO
}

_api_cmd_offsite_backup_set() {
    local state="${1:-on}"
    if [ "$state" = "off" ]; then
        remove_offsite_backup_timer >/dev/null 2>&1 || true
        printf '{"ok":true,"enabled":false}\n'
    else
        setup_offsite_backup_timer >/dev/null 2>&1 || true
        printf '{"ok":true,"enabled":true}\n'
    fi
}

_api_cmd_offsite_backup_key() {
    local mode="${1:-show}"
    local rot="0"
    [ "$mode" = "rotate" ] && rot="1"
    local k
    k=$(ensure_offsite_backup_key "$rot")
    python3 - "$k" "$rot" << 'PY_OFF_KEY'
import json, sys
print(json.dumps({"ok": bool(sys.argv[1]), "key": sys.argv[1], "rotated": sys.argv[2] == "1"}, ensure_ascii=False))
PY_OFF_KEY
}

_api_cmd_offsite_backup_run() {
    local key_pass
    key_pass=$(ensure_offsite_backup_key "0")
    [ -n "$key_pass" ] || { _api_json_err "failed to get offsite backup key"; return 1; }
    ANGUM_BACKUP_PASS="$key_pass" _api_cmd_backup "full"
}

_api_cmd_audit_log() {
    local lim="${1:-20}"
    [[ "$lim" =~ ^[0-9]+$ ]] || lim=20
    python3 "${ANGUM_ROOT}/py/angum/audit.py" --log "${AUDIT_LOG:-$WORKDIR/audit.jsonl}" --limit "$lim"
}

_api_cmd_detect_country() {
    ensure_server_country "1" >/dev/null 2>&1 || true
    load_settings 2>/dev/null || true
    if [ -n "${SERVER_COUNTRY:-}" ] && [ -f "$NAIVE_CADDYFILE" ]; then
        rebuild_client_subscriptions >/dev/null 2>&1 || true
    fi
    python3 - "${SERVER_COUNTRY_CODE:-}" "${SERVER_COUNTRY:-}" << 'PY_CTRY_RES'
import json, sys
print(json.dumps({"ok": bool(sys.argv[2]), "code": sys.argv[1], "country": sys.argv[2]}, ensure_ascii=False))
PY_CTRY_RES
}

_api_cmd_updates_check() {
    local tmp_upd
    tmp_upd=$(mktemp -d "$SESSION_TMP/api-upd.XXXXXX")
    ( get_latest_angum_release_tag > "$tmp_upd/angum" 2>/dev/null || true ) &
    ( apt_safe update -q >/dev/null 2>&1 || true ) &
    ( git ls-remote "https://github.com/klzgrad/forwardproxy.git" refs/heads/naive 2>/dev/null | awk '{print substr($1,1,7)}' | head -n1 > "$tmp_upd/naive" ) &
    ( get_remote_github_tag "Alexey71/opera-proxy" > "$tmp_upd/opera" 2>/dev/null || true ) &
    ( get_remote_git_sha "https://github.com/Psiphon-Labs/psiphon-tunnel-core-binaries.git" > "$tmp_upd/psi" 2>/dev/null || true ) &
    ( get_remote_github_tag "SagerNet/sing-box" > "$tmp_upd/sb" 2>/dev/null || true ) &
    ( get_remote_github_tag "vernette/warpscout" > "$tmp_upd/ws" 2>/dev/null || true ) &
    ( get_remote_github_tag "XTLS/Xray-core" > "$tmp_upd/xray" 2>/dev/null || true ) &
    (
        of_r=$(get_remote_github_tag "p1neappleXpress/OpenFlux" 2>/dev/null || true)
        [ -z "$of_r" ] && of_r=$(get_remote_git_sha "https://github.com/p1neappleXpress/OpenFlux.git" 2>/dev/null || true)
        echo "$of_r" > "$tmp_upd/of"
    ) &
    wait

    local rem_angum rem_naive rem_opera rem_psi rem_sb rem_ws rem_of rem_xr prev_rel
    rem_angum=$(< "$tmp_upd/angum"); rem_naive=$(< "$tmp_upd/naive"); rem_opera=$(< "$tmp_upd/opera")
    rem_psi=$(< "$tmp_upd/psi"); rem_sb=$(< "$tmp_upd/sb"); rem_ws=$(< "$tmp_upd/ws"); rem_of=$(< "$tmp_upd/of"); rem_xr=$(< "$tmp_upd/xray")
    rm -rf "$tmp_upd"

    prev_rel=$(get_angum_previous_release 2>/dev/null || true)
    local loc_kmod rem_kmod loc_tools rem_tools loc_naive loc_of loc_opera loc_psi loc_sb loc_ws upg_cnt
    loc_kmod=$(dpkg-query -W -f='${Version}' amneziawg-dkms 2>/dev/null || echo "")
    rem_kmod=$(apt-cache policy amneziawg-dkms 2>/dev/null | awk '/Candidate:/ {print $2}')
    [ "$rem_kmod" = "(none)" ] && rem_kmod="$loc_kmod"
    loc_tools=$(dpkg-query -W -f='${Version}' amneziawg-tools 2>/dev/null || echo "")
    rem_tools=$(apt-cache policy amneziawg-tools 2>/dev/null | awk '/Candidate:/ {print $2}')
    [ "$rem_tools" = "(none)" ] && rem_tools="$loc_tools"
    [ -x "$NAIVE_BIN" ] && loc_naive=$(get_resource_version "NAIVE_SRV_VER" "установлен") || loc_naive=""
    local loc_xr=""
    [ -x "$XRAY_BIN" ] && loc_xr=$(get_resource_version "XRAY_VER" "установлен") || loc_xr=""
    [ -x "$OPENFLUX_BIN" ] && loc_of=$(get_resource_version "OPENFLUX_VER" "установлен") || loc_of=""
    [ -x "$OPERA_BIN" ] && loc_opera=$(get_resource_version "OPERA_VER" "установлен") || loc_opera=""
    [ -x "$PSIPHON_BIN" ] && loc_psi=$(get_resource_version "PSIPHON_SHA" "установлен") || loc_psi=""
    [ -x "$SINGBOX_BIN" ] && loc_sb=$(get_resource_version "SINGBOX_VER" "установлен") || loc_sb=""
    [ -x "$WARPSCOUT_BIN" ] && loc_ws=$(get_resource_version "WARPSCOUT_VER" "установлен") || loc_ws=""
    upg_cnt=$(apt list --upgradable 2>/dev/null | awk 'NR>1 && /\// {c++} END {print c+0}')

    python3 - "${ANGUM_VERSION:-}" "$rem_angum" "$prev_rel" \
        "$loc_kmod" "$rem_kmod" "$loc_tools" "$rem_tools" \
        "$loc_naive" "$rem_naive" "$loc_of" "$rem_of" \
        "$loc_opera" "$rem_opera" "$loc_psi" "$rem_psi" \
        "$loc_sb" "$rem_sb" "$loc_ws" "$rem_ws" "${upg_cnt:-0}" "$(uname -r)" "$loc_xr" "$rem_xr" << 'PY_UPD_CHK'
import sys, json
(la, ra, prev, lk, rk, lt, rt, ln, rn, lof, rof, lop, rop, lp, rp, lsb, rsb, lws, rws, apt_n, kern, lxr, rxr) = sys.argv[1:24]
def entry(loc, rem):
    return {"local": loc, "remote": rem, "outdated": bool(loc and rem and loc != rem)}
print(json.dumps({
    "ok": True,
    "previous_angum_release": prev,
    "kernel": kern,
    "apt_upgradable": int(apt_n or 0),
    "components": {
        "angum":     entry(la, ra),
        "awg_dkms":  entry(lk, rk),
        "awg_tools": entry(lt, rt),
        "naive":     entry(ln, rn),
        "xray":      entry(lxr, rxr),
        "openflux":  entry(lof, rof),
        "opera":     entry(lop, rop),
        "psiphon":   entry(lp, rp),
        "singbox":   entry(lsb, rsb),
        "warpscout": entry(lws, rws),
    }
}, ensure_ascii=False))
PY_UPD_CHK
}

_api_cmd_updates_run() {
    local target="${1:-all}"
    local msg=""
    case "$target" in
        angum)
            if self_update_angum "" "cli" >/dev/null 2>&1; then
                msg="Angum обновлён"
            else
                _api_json_err "Angum уже актуален или ошибка обновления"
                return 1
            fi
            ;;
        awg)
            [ -f "$WG_CONF" ] || { _api_json_err "AWG 3.1 не установлен"; return 1; }
            update_system "nopause" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления AWG 3.1"; return 1; }
            msg="AWG 3.1 обновлён"
            ;;
        naive)
            if ! ensure_caddy_naive_bin "1" >/dev/null 2>&1; then
                local _nv_err=""
                if [ -f "$LOG_FILE" ]; then
                    _nv_err=$(tail -n 30 "$LOG_FILE" 2>/dev/null | grep -iE '403 Forbidden|no space left|signal: killed|FATAL|error|ошибка' | tail -n 1 | cut -c1-120 || true)
                fi
                _api_json_err "Ошибка сборки NaiveProxy${_nv_err:+: ${_nv_err}}"
                return 1
            fi
            [ -f "$NAIVE_CADDYFILE" ] && rebuild_naive_caddyfile >/dev/null 2>&1 || true
            systemctl is-active --quiet angum-naive.service && systemctl restart angum-naive.service >/dev/null 2>&1 || true
            msg="NaiveProxy обновлён"
            ;;
        xray)
            ensure_xray_bin "1" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления Xray-core"; return 1; }
            if [ -f "$XRAY_CONF" ]; then
                rebuild_xray_config >/dev/null 2>&1 || true
                local _xr_err=""
                if ! _xr_err=$(_xray_restart_and_verify 2>&1 >/dev/null); then
                    _api_json_err "${_xr_err:-Xray-core обновлён, но служба не запустилась}"
                    return 1
                fi
            fi
            msg="Xray-core обновлён"
            ;;
        openflux)
            ensure_openflux_bin "1" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления OpenFlux"; return 1; }
            [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ] && _api_cmd_openflux_restart >/dev/null 2>&1 || true
            msg="OpenFlux обновлён"
            ;;
        opera)
            download_opera_proxy_bin "1" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления Opera Proxy"; return 1; }
            if systemctl is-active --quiet angum-opera.service 2>/dev/null; then
                apply_opera_config >/dev/null 2>&1
                systemctl restart angum-opera.service >/dev/null 2>&1 || true
                reload_active_singbox >/dev/null 2>&1 || true
            fi
            msg="Opera Proxy обновлён"
            ;;
        psiphon)
            update_psiphon_resources >/dev/null 2>&1 || { _api_json_err "Ошибка обновления Psiphon"; return 1; }
            msg="Psiphon обновлён"
            ;;
        singbox)
            ensure_singbox_bin "1" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления Sing-box"; return 1; }
            ensure_sb_geo_resources "1" >/dev/null 2>&1 || true
            reload_active_singbox >/dev/null 2>&1 || true
            msg="Sing-box и Geo-базы обновлены"
            ;;
        warpscout)
            ensure_warpscout_bin "1" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления warpscout"; return 1; }
            msg="warpscout обновлён"
            ;;
        apt)
            apt_safe update -q >/dev/null 2>&1 || true
            apt_safe upgrade -y --with-new-pkgs >> "$LOG_FILE" 2>&1 || { _api_json_err "Ошибка обновления пакетов APT"; return 1; }
            ensure_kernel_dkms_sync >/dev/null 2>&1 || true
            msg="Системные пакеты Ubuntu обновлены"
            ;;
        all)
            apt_safe update -q >/dev/null 2>&1 || true
            apt_safe upgrade -y --with-new-pkgs >> "$LOG_FILE" 2>&1 || true
            ensure_kernel_dkms_sync >/dev/null 2>&1 || true
            [ -f "$WG_CONF" ] && update_system "nopause" >/dev/null 2>&1 || true
            if [ -x "$NAIVE_BIN" ] || [ -f "$NAIVE_CADDYFILE" ]; then ensure_caddy_naive_bin "1" >/dev/null 2>&1 && [ -f "$NAIVE_CADDYFILE" ] && { rebuild_naive_caddyfile >/dev/null 2>&1 || true; systemctl is-active --quiet angum-naive.service && systemctl restart angum-naive.service >/dev/null 2>&1 || true; } || true; fi
            if [ -x "$XRAY_BIN" ]; then ensure_xray_bin "1" >/dev/null 2>&1 || true; [ -f "$XRAY_CONF" ] && { rebuild_xray_config >/dev/null 2>&1 || true; _xray_restart_and_verify >/dev/null 2>&1 || true; }; fi
            if [ -x "$OPENFLUX_BIN" ] || [ -f "$OPENFLUX_CONF" ]; then ensure_openflux_bin "1" >/dev/null 2>&1 && [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ] && _api_cmd_openflux_restart >/dev/null 2>&1 || true; fi
            [ -x "$SINGBOX_BIN" ] && ensure_singbox_bin "1" >/dev/null 2>&1 && ensure_sb_geo_resources "1" >/dev/null 2>&1 && reload_active_singbox >/dev/null 2>&1 || true
            [ -x "$OPERA_BIN" ] && download_opera_proxy_bin "1" >/dev/null 2>&1 && systemctl is-active --quiet angum-opera.service && systemctl restart angum-opera.service >/dev/null 2>&1 || true
            [ -x "$PSIPHON_BIN" ] && update_psiphon_resources >/dev/null 2>&1 || true
            [ -x "$WARPSCOUT_BIN" ] && ensure_warpscout_bin "1" >/dev/null 2>&1 || true
            self_update_angum "" "cli" >/dev/null 2>&1 || true
            msg="Обновление установленных компонентов завершено"
            ;;
        *) _api_json_err "Неизвестная цель обновления: $target"; return 1 ;;
    esac
    invalidate_exit_ip_cache
    python3 - "$target" "$msg" << 'PY_UPD_RES'
import sys, json
print(json.dumps({"ok": True, "target": sys.argv[1], "message": sys.argv[2]}, ensure_ascii=False))
PY_UPD_RES
}

_api_cmd_angum_rollback() {
    if ! rollback_angum "cli" >/dev/null 2>&1; then
        _api_json_err "Предыдущая версия Angum не найдена для отката"
        return 1
    fi
    python3 -c 'import json; print(json.dumps({"ok": True, "rolled_back": True}))'
}

_api_cmd_logs() {
    local src="${1:-install}" out=""
    case "$src" in
        install)  [ -f "$LOG_FILE" ] && out=$(tail -n 60 "$LOG_FILE" 2>/dev/null) || out="(лог пуст)" ;;
        awg)      out=$(journalctl -u awg-quick@wg0 -n 60 --no-pager 2>&1 || true) ;;
        naive)    out=$(journalctl -u angum-naive.service -n 60 --no-pager 2>&1 || true) ;;
        xray)     out=$(journalctl -u angum-xray.service -n 60 --no-pager 2>&1 || true) ;;
        singbox)  out=$(journalctl -u angum-singbox.service -n 60 --no-pager 2>&1 || true) ;;
        bot)      out=$(journalctl -u angum-bot.service -n 60 --no-pager 2>&1 || true) ;;
        watchdog) out=$(journalctl -t angum-watchdog -n 60 --no-pager 2>&1 || true) ;;
        *)        _api_json_err "allowed: install, awg, naive, xray, singbox, bot, watchdog"; return 1 ;;
    esac
    python3 - "$src" "$out" << 'PY_API_LOGS'
import sys, re, json
clean = re.sub(r"\x1b\[[0-9;]*m|\\033\[[0-9;]*m|\[[0-9;]+m", "", sys.argv[2]).strip()
print(json.dumps({"ok": True, "source": sys.argv[1], "logs": clean[-3600:]}, ensure_ascii=False))
PY_API_LOGS
}

_api_cmd_vps_info() {
    local cur_port target_user user_home key_cnt pw_auth
    cur_port=$(_vps_detect_current_ssh_port)
    IFS='|' read -r target_user user_home <<< "$(_vps_get_ssh_target_user)"
    key_cnt=$(_vps_count_valid_ssh_keys "${user_home}/.ssh/authorized_keys")
    pw_auth=$(sshd -T 2>/dev/null | awk '/^passwordauthentication / {print $2; exit}')

    local f2b_inst=0 f2b_act=0 banned_now=0 banned_tot=0 banned_list=""
    if command -v fail2ban-client >/dev/null 2>&1; then
        f2b_inst=1
        if systemctl is-active --quiet fail2ban 2>/dev/null; then
            f2b_act=1
            local f2b_out
            f2b_out=$(fail2ban-client status sshd 2>/dev/null || true)
            banned_now=$(echo "$f2b_out" | awk -F':' '/Currently banned:/ {gsub(/[[:space:]]/,"",$2); print $2}')
            banned_tot=$(echo "$f2b_out" | awk -F':' '/Total banned:/ {gsub(/[[:space:]]/,"",$2); print $2}')
            banned_list=$(echo "$f2b_out" | awk -F':' '/Banned IP list:/ {sub(/^[[:space:]]+/,"",$2); print $2}')
        fi
    fi

    local ufw_act=0
    command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qiwE "(active|активен)" && ufw_act=1

    local ram_mb swap_mb ipopts_act=0 ipopts_str=""
    ram_mb=$(awk '/MemTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    swap_mb=$(awk '/SwapTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    if [ -x "$IPOPTS_GUARD_BIN" ] && ipopts_str=$("$IPOPTS_GUARD_BIN" status 2>/dev/null); then
        ipopts_act=1
    fi

    python3 - "$cur_port" "$target_user" "$key_cnt" "${pw_auth:-yes}" \
        "$f2b_inst" "$f2b_act" "${banned_now:-0}" "${banned_tot:-0}" "$banned_list" \
        "$ufw_act" "$ram_mb" "$swap_mb" "$ipopts_act" "$ipopts_str" "$(uname -r)" << 'PY_VPS_INFO'
import sys, json
(port, usr, keys, pw, f2i, f2a, bnow, btot, blst, ufw, ram, swp, ipo, ipos, kern) = sys.argv[1:16]
print(json.dumps({
    "ok": True,
    "kernel": kern,
    "ssh_port": int(port or 22),
    "ssh_user": usr,
    "ssh_keys_count": int(keys or 0),
    "password_auth": (pw != "no"),
    "fail2ban_installed": (f2i == "1"),
    "fail2ban_active": (f2a == "1"),
    "fail2ban_banned_now": int(bnow or 0),
    "fail2ban_banned_total": int(btot or 0),
    "fail2ban_banned_ips": [x for x in blst.split() if x],
    "ufw_active": (ufw == "1"),
    "ram_mb": int(ram or 0),
    "swap_mb": int(swp or 0),
    "ipopts_active": (ipo == "1"),
    "ipopts_detail": ipos
}, ensure_ascii=False))
PY_VPS_INFO
}

_api_cmd_fail2ban_unban() {
    local target="${1:-}"
    command -v fail2ban-client >/dev/null 2>&1 || { _api_json_err "Fail2Ban не установлен"; return 1; }
    if [ "$target" = "all" ]; then
        fail2ban-client unban --all >/dev/null 2>&1 || { _api_json_err "Ошибка unban --all"; return 1; }
    elif [[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        fail2ban-client set sshd unbanip "$target" >/dev/null 2>&1 || { _api_json_err "Не удалось разбанить $target"; return 1; }
    else
        _api_json_err "Укажите IPv4 адрес или 'all'"
        return 1
    fi
    _api_cmd_vps_info
}

_api_cmd_ipopts_toggle() {
    case "${1:-}" in
        on)  _vps_setup_ipopts_guard >/dev/null 2>&1 || { _api_json_err "Не удалось включить защиту IP-Options"; return 1; } ;;
        off) _vps_remove_ipopts_guard >/dev/null 2>&1 || true ;;
        *)   _api_json_err "allowed: on, off"; return 1 ;;
    esac
    _api_cmd_vps_info
}

_api_cmd_reboot() {
    ensure_kernel_dkms_sync >/dev/null 2>&1 || true
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
    if command -v systemd-run >/dev/null 2>&1; then
        systemd-run --on-active=3s /sbin/reboot >/dev/null 2>&1 || (sleep 3 && /sbin/reboot) >/dev/null 2>&1 &
    else
        (sleep 3 && /sbin/reboot) >/dev/null 2>&1 &
    fi
    python3 -c 'import json; print(json.dumps({"ok": True, "rebooting": True}))'
}


# =============================================================================
# Multi-Node Control Plane API (Stage 1 Foundation: node-info, client-sync, client-routing-update)
# =============================================================================

_api_cmd_node_info() {
    load_settings 2>/dev/null || true
    local has_awg=0 has_naive=0 has_xray=0 has_of=0
    [ -f "$WG_CONF" ] && has_awg=1
    [ -f "$NAIVE_CADDYFILE" ] && has_naive=1
    [ -f "$XRAY_CONF" ] && has_xray=1
    [ -f "$OPENFLUX_CONF" ] && has_of=1
    python3 - "${ANGUM_VERSION:-}" "$(hostname 2>/dev/null || echo vps)" \
        "${NODE_ROLE:-standalone}" "${NODE_ID:-local}" "${NODE_LABEL:-}" \
        "${ANGUM_LOCAL_QUOTA_ENFORCE:-on}" \
        "$has_awg" "${SERVER_IP:-}" "${SERVER_PORT:-51820}" \
        "$has_naive" "${NAIVE_DOMAIN:-}" "${NAIVE_PORT:-443}" \
        "$has_xray" "${XRAY_DOMAIN:-}" "${XRAY_CDN_DOMAIN:-}" "${XRAY_PATH:-}" "${XRAY_CDN_PATH:-}" "${XRAY_MODE:-packet-up}" "${XRAY_XMUX:-on}" \
        "$has_of" "${OPENFLUX_TRANSPORT:-yandex}" << 'PY_NODE_INFO'
import sys, json
(ver, host, role, nid, lbl, lq, ha, aip, aport, hn, ndom, nport,
 hxr, xdom, xcdn, xpath, xcpath, xmode, xxmux, hof, oftr) = sys.argv[1:22]
print(json.dumps({
    "ok": True,
    "api_version": 1,
    "version": ver,
    "hostname": host,
    "node_role": role or "standalone",
    "node_id": nid or "local",
    "node_label": lbl or host,
    "local_quota_enforce": (lq.lower() not in ("off", "0", "false", "no")),
    "protocols": {
        "awg": {"installed": ha == "1", "endpoint": aip, "port": int(aport or 0)},
        "naive": {"installed": hn == "1", "domain": ndom, "port": int(nport or 443)},
        "xray": {
            "installed": hxr == "1",
            "domain": xdom,
            "cdn_domain": xcdn,
            "path": xpath,
            "cdn_path": xcpath,
            "mode": xmode or "packet-up",
            "xmux": (xxmux.lower() not in ("off", "0", "false", "no")),
        },
        "openflux": {"installed": hof == "1", "transport": oftr},
    }
}, ensure_ascii=False))
PY_NODE_INFO
}

_api_cmd_client_sync() {
    local c_name="${1:-}"
    shift || true
    if ! _api_validate_client_name "$c_name"; then
        _api_json_err "invalid client name (allowed: a-zA-Z0-9_-, max 32 chars)"
        return 1
    fi
    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        _api_json_err "no VPN protocols installed"
        return 1
    fi

    local paused_arg="" naive_pass="" xray_uuid="" lim_gb="" exp_arg="" tg_id="" note="" no_subs=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --paused)          paused_arg="${2:-}"; shift 2 ;;
            --naive-pass)      naive_pass="${2:-}"; shift 2 ;;
            --xray-uuid)       xray_uuid="${2:-}"; shift 2 ;;
            --limit-gb)        lim_gb="${2:-}"; shift 2 ;;
            --expire)          exp_arg="${2:-}"; shift 2 ;;
            --tg-id)           tg_id="${2:-}"; shift 2 ;;
            --note)            note="${2:-}"; shift 2 ;;
            --no-rebuild-subs) no_subs=1; shift ;;
            *)                 shift ;;
        esac
    done

    load_settings 2>/dev/null || true
    if [ -f "$WG_CONF" ]; then
        _provision_awg_for_client "$c_name" >/dev/null 2>&1 || { _api_json_err "failed to sync AWG for '${c_name}'"; return 1; }
    fi
    if [ -f "$NAIVE_CADDYFILE" ]; then
        _provision_naive_for_client "$c_name" "$naive_pass" >/dev/null 2>&1 || { _api_json_err "failed to sync NaiveProxy for '${c_name}'"; return 1; }
    fi
    ensure_client_meta_record "$c_name" "0" >/dev/null
    if [ -f "$XRAY_CONF" ] && declare -F _provision_xray_for_client >/dev/null 2>&1; then
        _provision_xray_for_client "$c_name" "$xray_uuid" >/dev/null 2>&1 || true
    fi
    if [ -f "$OPENFLUX_CONF" ]; then
        _provision_openflux_for_client "$c_name" "auto_only" >/dev/null 2>&1 || true
    fi
    if [ -n "$lim_gb" ] && [[ "$lim_gb" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        _set_client_meta_field "$c_name" "limit_gb" "$lim_gb"
    fi
    if [ -n "$exp_arg" ]; then
        if [[ "$exp_arg" == "0" || "$exp_arg" == "-" ]]; then
            _set_client_meta_field "$c_name" "expire_date" ""
        elif [[ "$exp_arg" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
            _set_client_meta_field "$c_name" "expire_date" "$exp_arg"
        fi
    fi
    [ -n "$tg_id" ] && _set_client_meta_field "$c_name" "tg_id" "$tg_id"
    [ -n "$note" ]  && _set_client_meta_field "$c_name" "note" "$note"

    if [ "$paused_arg" = "1" ] || [ "$paused_arg" = "true" ]; then
        toggle_pause_client "$c_name" "force_pause" >/dev/null 2>&1 || true
    elif [ "$paused_arg" = "0" ] || [ "$paused_arg" = "false" ]; then
        toggle_pause_client "$c_name" "force_unpause" >/dev/null 2>&1 || true
    fi

    if [ "$no_subs" -eq 0 ]; then
        rebuild_client_subscriptions >/dev/null 2>&1 || true
    fi
    _api_cmd_clients_json "$c_name"
}

_api_cmd_client_routing_update() {
    local out
    out=$(python3 "${ANGUM_ROOT}/py/angum/routing_rules.py" --sync \
        --repo "${ANGUM_REPO:-Cloudsvin/angum}" \
        --dst "$CLIENT_ROUTING_DIR" \
        --bundled "${ANGUM_ROOT}/client-routing" 2>/dev/null) || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    if [ -n "$out" ]; then
        printf '%s\n' "$out"
    else
        _api_json_err "failed to sync client routing rules"
        return 1
    fi
}


# =============================================================================
# Xray (VLESS + XHTTP) JSON API
# =============================================================================

_api_cmd_xray_info() {
    load_settings 2>/dev/null || true
    local installed=0 active=0 has_caddy=0 tot=0 on=0 p=0
    [ -f "$NAIVE_CADDYFILE" ] && [ -n "${NAIVE_DOMAIN:-}" ] && has_caddy=1
    if [ -f "$XRAY_CONF" ]; then
        installed=1
        systemctl is-active --quiet angum-xray.service 2>/dev/null && active=1
        IFS='|' read -r tot on p <<< "$(get_xray_clients_counts)"
    fi
    local xr_ver cert_d_code="" cert_d_msg="" cert_c_code="" cert_c_msg=""
    xr_ver=$(get_resource_version "XRAY_VER" "")
    if [ -n "${XRAY_DOMAIN:-}" ]; then
        IFS='|' read -r cert_d_code cert_d_msg <<< "$(get_naive_cert_status "${XRAY_DOMAIN}")"
    fi
    if [ -n "${XRAY_CDN_DOMAIN:-}" ]; then
        IFS='|' read -r cert_c_code cert_c_msg <<< "$(get_naive_cert_status "${XRAY_CDN_DOMAIN}")"
    fi
    python3 - "$installed" "$active" "$has_caddy" "$xr_ver" \
        "${NAIVE_DOMAIN:-}" "${XRAY_DOMAIN:-}" "${XRAY_CDN_DOMAIN:-}" \
        "${XRAY_PATH:-}" "${XRAY_CDN_PATH:-}" "${XRAY_ORIGIN_KEY:-}" \
        "${XRAY_MODE:-packet-up}" "${XRAY_XMUX:-on}" "${XRAY_FP:-chrome}" "$tot" "$on" "$p" \
        "$cert_d_code" "$cert_d_msg" "$cert_c_code" "$cert_c_msg" << 'PY_XR_INFO'
import json, re, sys
(inst, act, hc, ver, nv_d, x_d, c_d, x_p, c_p, ok_k, mode, xmux, fp, tot, on, p,
 cd_code, cd_msg, cc_code, cc_msg) = sys.argv[1:21]
def clean(s):
    return re.sub(r"\x1b\[[0-9;]*m|\\033\[[0-9;]*m", "", s or "").strip()
print(json.dumps({
    "ok": True,
    "installed": inst == "1",
    "active": act == "1",
    "caddy_ready": hc == "1",
    "version": ver or ("установлен" if inst == "1" else ""),
    "naive_domain": nv_d,
    "domain": x_d,
    "cdn_domain": c_d,
    "path": x_p,
    "cdn_path": c_p,
    "origin_key": ok_k,
    "origin_key_enabled": bool(ok_k),
    "mode": mode or "packet-up",
    "xmux": (xmux.lower() not in ("off", "0", "false", "no")),
    "fp": fp or "chrome",
    "cert_direct_code": cd_code,
    "cert_direct_msg": clean(cd_msg),
    "cert_cdn_code": cc_code,
    "cert_cdn_msg": clean(cc_msg),
    "clients_total": int(tot or 0),
    "clients_online": int(on or 0),
    "clients_paused": int(p or 0),
}, ensure_ascii=False))
PY_XR_INFO
}

_api_cmd_xray_fp() {
    [ -f "$XRAY_CONF" ] || { _api_json_err "Xray не установлен"; return 1; }
    local err_msg=""
    if ! err_msg=$(_core_set_xray_fp "${1:-}" 2>&1 >/dev/null); then
        _api_json_err "${err_msg:-Некорректный fingerprint}"
        return 1
    fi
    _api_cmd_xray_info
}

_api_cmd_watchdog_info() {
    load_settings 2>/dev/null || true
    local wd_act=0 wd_en=0 dh_act=0 last_ts=0
    systemctl is-active --quiet angum-watchdog.timer 2>/dev/null && wd_act=1
    systemctl is-enabled --quiet angum-watchdog.timer 2>/dev/null && wd_en=1
    systemctl is-active --quiet angum-health.timer 2>/dev/null && dh_act=1
    [ -f /run/angum-watchdog-last.ts ] && last_ts=$(cat /run/angum-watchdog-last.ts 2>/dev/null || echo 0)
    local next_tr="" last_tr=""
    if command -v systemctl >/dev/null 2>&1; then
        next_tr=$(systemctl show angum-watchdog.timer -p NextElapseUSecRealtime --value 2>/dev/null || true)
        last_tr=$(systemctl show angum-watchdog.timer -p LastTriggerUSec --value 2>/dev/null || true)
    fi
    local wd_logs=""
    wd_logs=$(journalctl -t angum-watchdog -t angum-warp -n 10 --no-pager -o short 2>/dev/null | grep -v '^-- ' || true)
    python3 - "$wd_act" "$wd_en" "${WATCHDOG_INTERVAL_MIN:-2}" "$dh_act" "$last_ts" "$next_tr" "$last_tr" "${WARP_ENABLED:-off}" "$wd_logs" "${ANGUM_HEALTH_CACHE:-/run/angum-health.cache.json}" << 'PY_WD_INFO'
import json, os, sys, time
(wd_act, wd_en, wd_int, dh_act, last_ts, next_tr, last_tr, warp_en, wd_logs, hc_p) = sys.argv[1:11]
fail_dir = "/run/angum-watchdog-fails"
fails = {}
w_bad = 0
w_len = 0
if os.path.isdir(fail_dir):
    for fn in sorted(os.listdir(fail_dir)):
        fp = os.path.join(fail_dir, fn)
        if not os.path.isfile(fp):
            continue
        try:
            raw = open(fp, "r", encoding="utf-8", errors="ignore").read().strip()
            if fn == "warp_window":
                bits = "".join(ch for ch in raw if ch in "01")
                w_len = len(bits)
                w_bad = bits.count("1")
            elif raw.isdigit() and int(raw) > 0:
                fails[fn] = int(raw)
        except Exception:
            pass

cd_rem = 0
rp_p = "/run/angum-warp-reprobe.stamp"
if os.path.isfile(rp_p):
    try:
        l_rp = int(open(rp_p).read().strip() or 0)
        rem_s = 14400 - (int(time.time()) - l_rp)
        if rem_s > 0:
            cd_rem = (rem_s + 59) // 60
    except Exception:
        pass

hc_score = None
hc_ts = 0
if hc_p and os.path.isfile(hc_p):
    try:
        hcd = json.load(open(hc_p, "r", encoding="utf-8"))
        hc_score = hcd.get("score")
        hc_ts = int(hcd.get("ts", 0) or 0)
    except Exception:
        pass

logs_list = [ln.strip()[:140] for ln in (wd_logs or "").splitlines() if ln.strip()][-10:]
print(json.dumps({
    "ok": True,
    "active": wd_act == "1",
    "enabled": wd_en == "1",
    "interval_min": int(wd_int) if str(wd_int).isdigit() else 2,
    "daily_health_active": dh_act == "1",
    "last_run_ts": int(last_ts) if str(last_ts).isdigit() else 0,
    "next_trigger": next_tr,
    "last_trigger": last_tr,
    "warp_enabled": warp_en == "on",
    "warp_window_bad": w_bad,
    "warp_window_len": w_len,
    "warp_cooldown_rem_min": cd_rem,
    "fail_counters": fails,
    "last_health_score": hc_score,
    "last_health_ts": hc_ts,
    "notifications_always_on": True,
    "recent_logs": logs_list,
}, ensure_ascii=False))
PY_WD_INFO
}

_api_cmd_watchdog_set() {
    local act="${1:-}" val="${2:-}"
    load_settings 2>/dev/null || true
    case "$act" in
        on)  setup_ext_watchdog >/dev/null 2>&1 || true ;;
        off) remove_ext_watchdog >/dev/null 2>&1 || true ;;
        interval)
            case "$val" in
                1|2|5|10)
                    WATCHDOG_INTERVAL_MIN="$val"
                    save_settings
                    systemctl is-active --quiet angum-watchdog.timer 2>/dev/null && setup_ext_watchdog >/dev/null 2>&1 || true
                    ;;
                *) _api_json_err "Допустимые интервалы: 1, 2, 5, 10 мин"; return 1 ;;
            esac
            ;;
        run)
            [ ! -x "$WATCHDOG_SCRIPT" ] && setup_ext_watchdog >/dev/null 2>&1 || true
            "$WATCHDOG_SCRIPT" >/dev/null 2>&1 || true
            ;;
        warp-reset)
            rm -f /run/angum-warp-reprobe.stamp /run/angum-watchdog-fails/warp /run/angum-watchdog-fails/warp_window 2>/dev/null || true
            if [ "${WARP_ENABLED:-off}" = "on" ] && [ -s "$WARP_CONF" ]; then
                reprobe_warp_endpoint >/dev/null 2>&1 || true
            fi
            ;;
        daily-on)  setup_daily_health_timer >/dev/null 2>&1 || true ;;
        daily-off) remove_daily_health_timer >/dev/null 2>&1 || true ;;
        *) _api_json_err "allowed: on, off, interval, run, warp-reset, daily-on, daily-off"; return 1 ;;
    esac
    _api_cmd_watchdog_info
}

_api_cmd_xray_install() {
    local dom="${1:-}"
    local force_dns="${2:-0}"
    local err=""
    if ! err=$(_core_install_xray "$dom" "$force_dns" 2>&1 >/dev/null); then
        _api_json_err "${err:-Ошибка установки Xray (XHTTP)}"
        return 1
    fi
    _api_cmd_xray_info
}

_api_cmd_xray_domain() {
    local dom="${1:-}"
    local force_dns="${2:-0}"
    local err=""
    if ! err=$(_core_set_xray_domain "$dom" "$force_dns" 2>&1 >/dev/null); then
        _api_json_err "${err:-Ошибка смены субдомена Xray}"
        return 1
    fi
    _api_cmd_xray_info
}

_api_cmd_xray_cdn() {
    local dom="${1:-off}"
    local err=""
    if ! err=$(_core_set_xray_cdn_domain "$dom" 2>&1 >/dev/null); then
        _api_json_err "${err:-Ошибка настройки CDN-субдомена Xray}"
        return 1
    fi
    _api_cmd_xray_info
}

_api_cmd_xray_origin_key() {
    local arg="${1:-gen}"
    local err=""
    if ! err=$(_core_set_xray_origin_key "$arg" 2>&1 >/dev/null); then
        _api_json_err "${err:-Ошибка настройки X-Origin-Key}"
        return 1
    fi
    _api_cmd_xray_info
}

_api_cmd_xray_mode() {
    local m="${1:-packet-up}"
    load_settings 2>/dev/null || true
    [ -f "$XRAY_CONF" ] || { _api_json_err "Xray не установлен"; return 1; }
    case "$m" in
        packet-up|auto|stream-up) XRAY_MODE="$m" ;;
        *) _api_json_err "invalid mode (packet-up|auto|stream-up)"; return 1 ;;
    esac
    save_settings
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_xray_info
}

_api_cmd_xray_xmux() {
    local v="${1:-toggle}"
    load_settings 2>/dev/null || true
    [ -f "$XRAY_CONF" ] || { _api_json_err "Xray не установлен"; return 1; }
    case "$v" in
        on|1|true)   XRAY_XMUX="on" ;;
        off|0|false) XRAY_XMUX="off" ;;
        toggle)      if [ "${XRAY_XMUX:-on}" = "on" ]; then XRAY_XMUX="off"; else XRAY_XMUX="on"; fi ;;
        *)           _api_json_err "invalid xmux value (on|off|toggle)"; return 1 ;;
    esac
    save_settings
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _api_cmd_xray_info
}

_api_cmd_xray_rotate_paths() {
    local err=""
    if ! err=$(_core_rotate_xray_paths 2>&1 >/dev/null); then
        _api_json_err "${err:-Ошибка ротации путей XHTTP}"
        return 1
    fi
    _api_cmd_xray_info
}

_api_cmd_xray_decoys_rebuild() {
    load_settings 2>/dev/null || true
    [ -f "$XRAY_CONF" ] || { _api_json_err "Xray не установлен"; return 1; }
    deploy_xray_decoys >/dev/null 2>&1 || true
    deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
    _api_cmd_xray_info
}

_api_cmd_xray_restart() {
    [ -f "$XRAY_CONF" ] || { _api_json_err "Xray не установлен"; return 1; }
    local err=""
    rebuild_xray_config >/dev/null 2>&1 || true
    if ! err=$(_xray_restart_and_verify 2>&1 >/dev/null); then
        _api_json_err "${err:-Ошибка запуска angum-xray.service}"
        return 1
    fi
    _api_cmd_xray_info
}

_api_cmd_xray_update() {
    [ -f "$XRAY_CONF" ] || { _api_json_err "Xray не установлен"; return 1; }
    local err=""
    ensure_xray_bin "1" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления Xray-core"; return 1; }
    rebuild_xray_config >/dev/null 2>&1 || true
    if ! err=$(_xray_restart_and_verify 2>&1 >/dev/null); then
        _api_json_err "${err:-Xray-core обновлён, но служба не запустилась}"
        return 1
    fi
    _api_cmd_xray_info
}

_api_cmd_xray_uninstall() {
    [ -f "$XRAY_CONF" ] || { _api_json_err "Xray не установлен"; return 1; }
    _core_uninstall_xray >/dev/null 2>&1 || { _api_json_err "Ошибка удаления Xray"; return 1; }
    _api_cmd_xray_info
}


# =============================================================================
# Anti-Sharing Guard (Simultaneous IP Control) JSON API
# =============================================================================

_api_cmd_sharing_info() {
    load_settings 2>/dev/null || true
    python3 - "${SHARING_GUARD:-on}" "${SHARING_MAX_IPS:-3}" "${SHARING_PAUSE_MIN:-15}" "$CLIENT_META" << 'PY_SHR_INFO'
import json, os, sys, time
en, max_ips, pause_m, meta_p = sys.argv[1:5]
paused_sharing = []
if meta_p and os.path.isfile(meta_p):
    try:
        now = int(time.time())
        mc = json.load(open(meta_p, "r", encoding="utf-8")).get("clients", {})
        for cname, rec in mc.items():
            if isinstance(rec, dict) and rec.get("auto_paused_reason") == "sharing":
                rem_s = max(0, int(rec.get("auto_resume_at", 0) or 0) - now)
                paused_sharing.append({"name": cname, "resume_in_sec": rem_s})
    except Exception:
        pass
print(json.dumps({
    "ok": True,
    "enabled": en.lower() not in ("off", "0", "false", "no"),
    "max_ips": int(max_ips or 3),
    "pause_min": int(pause_m or 15),
    "paused_clients": paused_sharing,
}, ensure_ascii=False))
PY_SHR_INFO
}

_api_cmd_sharing_set() {
    load_settings 2>/dev/null || true
    while [ $# -gt 0 ]; do
        case "$1" in
            --enabled)
                case "${2:-}" in
                    on|1|true)   SHARING_GUARD="on" ;;
                    off|0|false) SHARING_GUARD="off" ;;
                    toggle)      if [ "${SHARING_GUARD:-on}" = "on" ]; then SHARING_GUARD="off"; else SHARING_GUARD="on"; fi ;;
                    *)           _api_json_err "invalid --enabled (on|off|toggle)"; return 1 ;;
                esac
                shift 2
                ;;
            --max-ips)
                [[ "${2:-}" =~ ^[0-9]+$ ]] && (( 10#${2} >= 2 && 10#${2} <= 20 )) || { _api_json_err "max-ips must be 2..20"; return 1; }
                SHARING_MAX_IPS="$2"
                shift 2
                ;;
            --pause-min)
                [[ "${2:-}" =~ ^[0-9]+$ ]] && (( 10#${2} >= 1 && 10#${2} <= 1440 )) || { _api_json_err "pause-min must be 1..1440"; return 1; }
                SHARING_PAUSE_MIN="$2"
                shift 2
                ;;
            *) shift ;;
        esac
    done
    save_settings
    if [ "${ANGUM_TESTING:-0}" != "1" ]; then
        setup_traffic_accounting "1" >/dev/null 2>&1 || true
    fi
    _api_cmd_sharing_info
}

angum_api_dispatch() {
    local subcmd="${1:-}"
    shift || true
    case "$subcmd" in
        status)                 _api_cmd_status "$@" ;;
        node-info)              _api_cmd_node_info ;;
        client-sync)            _api_cmd_client_sync "$@" ;;
        client-routing-update)  _api_cmd_client_routing_update ;;
        clients)                _api_cmd_clients_json "" ;;
        client-info)            [ -n "${1:-}" ] && _api_cmd_clients_json "$1" || { _api_json_err "client name required"; return 1; } ;;
        client-create)          _api_cmd_client_create "$@" ;;
        client-delete)          _api_cmd_client_delete "$@" ;;
        clients-delete-all)     _api_cmd_clients_delete_all ;;
        client-pause)           _api_cmd_client_pause_toggle "${1:-}" "force_pause" ;;
        client-unpause)         _api_cmd_client_pause_toggle "${1:-}" "force_unpause" ;;
        client-quota)           _api_cmd_client_quota "$@" ;;
        client-expire)          _api_cmd_client_expire "$@" ;;
        client-set-meta)        _api_cmd_client_set_meta "$@" ;;
        client-rotate-sub)      _api_cmd_client_rotate_sub "$@" ;;
        client-reissue-keys)    _api_cmd_client_reissue_keys "$@" ;;
        awg-info)               _api_cmd_awg_info ;;
        awg-obf-random)         _api_cmd_awg_obf_random ;;
        awg-obf-preset)         _api_cmd_awg_obf_preset "$@" ;;
        awg-obf-set)            _api_cmd_awg_obf_set "$@" ;;
        awg-sync-clients)       _api_cmd_awg_sync_clients "$@" ;;
        awg-port)               _api_cmd_awg_port "$@" ;;
        awg-endpoint)           _api_cmd_awg_endpoint "$@" ;;
        awg-dns)                _api_cmd_awg_dns "$@" ;;
        awg-toggle)             _api_cmd_awg_toggle "$@" ;;
        awg-udp-gro)            _api_cmd_awg_udp_gro "$@" ;;
        awg-update)             _api_cmd_awg_update ;;
        awg-uninstall)          _api_cmd_awg_uninstall ;;
        naive-info)             _api_cmd_naive_info ;;
        naive-domain)           _api_cmd_naive_domain "$@" ;;
        naive-decoy-builtin)    _api_cmd_naive_decoy_builtin ;;
        naive-decoy-proxy)      _api_cmd_naive_decoy_proxy "$@" ;;
        naive-decoy-archive)    _api_cmd_naive_decoy_archive "$@" ;;
        naive-decoy-git)        _api_cmd_naive_decoy_git "$@" ;;
        naive-restart)          _api_cmd_naive_restart ;;
        naive-rebuild)          _api_cmd_naive_rebuild ;;
        naive-uninstall)        _api_cmd_naive_uninstall ;;
        xray-info)              _api_cmd_xray_info ;;
        xray-fp)                _api_cmd_xray_fp "$@" ;;
        watchdog-info)          _api_cmd_watchdog_info ;;
        watchdog-set)           _api_cmd_watchdog_set "$@" ;;
        xray-install)           _api_cmd_xray_install "$@" ;;
        xray-domain)            _api_cmd_xray_domain "$@" ;;
        xray-cdn)               _api_cmd_xray_cdn "$@" ;;
        xray-origin-key)        _api_cmd_xray_origin_key "$@" ;;
        xray-mode)              _api_cmd_xray_mode "$@" ;;
        xray-xmux)              _api_cmd_xray_xmux "$@" ;;
        xray-rotate-paths)      _api_cmd_xray_rotate_paths ;;
        xray-decoys-rebuild)    _api_cmd_xray_decoys_rebuild ;;
        xray-restart)           _api_cmd_xray_restart ;;
        xray-update)            _api_cmd_xray_update ;;
        xray-uninstall)         _api_cmd_xray_uninstall ;;
        sharing-info)           _api_cmd_sharing_info ;;
        sharing-set)            _api_cmd_sharing_set "$@" ;;
        openflux-info)          _api_cmd_openflux_info ;;
        openflux-toggle)        _api_cmd_openflux_toggle "$@" ;;
        openflux-transport)     _api_cmd_openflux_transport "$@" ;;
        openflux-restart)       _api_cmd_openflux_restart ;;
        openflux-logs)          _api_cmd_openflux_logs "$@" ;;
        openflux-update)        _api_cmd_openflux_update ;;
        openflux-uninstall)     _api_cmd_openflux_uninstall ;;
        openflux-client-setup)  _api_cmd_openflux_client_setup "$@" ;;
        openflux-client-rotate) _api_cmd_openflux_client_rotate "$@" ;;
        openflux-client-restart) _api_cmd_openflux_client_restart "$@" ;;
        openflux-client-remove) _api_cmd_openflux_client_remove "$@" ;;
        backup)                 _api_cmd_backup "$@" ;;
        backups-list)           _api_cmd_backups_list ;;
        backup-delete)          _api_cmd_backup_delete "$@" ;;
        routing-status)         _api_cmd_routing_status ;;
        routing-set)            _api_cmd_routing_set "$@" ;;
        sb-eng-info)            _api_cmd_sb_eng_info ;;
        sb-timings)             _api_cmd_sb_timings "$@" ;;
        sb-geo-update)          _api_cmd_sb_geo_update ;;
        sb-geo-autoupdate)      _api_cmd_sb_geo_autoupdate "$@" ;;
        sb-dns)                 _api_cmd_sb_dns "$@" ;;
        sb-watchdog)            _api_cmd_sb_watchdog "$@" ;;
        sb-torrent)             _api_cmd_sb_torrent "$@" ;;
        tunnel-opera)           _api_cmd_tunnel_opera "$@" ;;
        tunnel-psiphon)         _api_cmd_tunnel_psiphon "$@" ;;
        tunnel-warp)            _api_cmd_tunnel_warp "$@" ;;
        tunnel-wg)              _api_cmd_tunnel_wg "$@" ;;
        tunnel-wg-probe)        _api_cmd_tunnel_wg_probe ;;
        tunnel-all-off)         _api_cmd_tunnel_all_off ;;
        sites-info)             _api_cmd_sites_info ;;
        sites-presets-set)      _api_cmd_sites_presets_set "$@" ;;
        sites-domain-add)       _api_cmd_sites_domain_add "$@" ;;
        sites-domain-del)       _api_cmd_sites_domain_del "$@" ;;
        sites-domain-del-idx)   _api_cmd_sites_domain_del_idx "$@" ;;
        speedtest)              _api_cmd_speedtest "$@" ;;
        restart)                _api_cmd_restart "$@" ;;
        diag)                   _api_cmd_diag ;;
        diag-fix)               _api_cmd_diag_fix ;;
        healthcheck)            _api_cmd_healthcheck "$@" ;;
        autofix)                _api_cmd_autofix "$@" ;;
        health-daily-set)       _api_cmd_health_daily_set "$@" ;;
        offsite-backup-info)    _api_cmd_offsite_backup_info ;;
        offsite-backup-set)     _api_cmd_offsite_backup_set "$@" ;;
        offsite-backup-key)     _api_cmd_offsite_backup_key "$@" ;;
        offsite-backup-run)     _api_cmd_offsite_backup_run ;;
        audit-log)              _api_cmd_audit_log "$@" ;;
        detect-country)         _api_cmd_detect_country ;;
        updates-check)          _api_cmd_updates_check ;;
        updates-run)            _api_cmd_updates_run "$@" ;;
        angum-rollback)         _api_cmd_angum_rollback ;;
        logs)                   _api_cmd_logs "$@" ;;
        vps-info)               _api_cmd_vps_info ;;
        fail2ban-unban)         _api_cmd_fail2ban_unban "$@" ;;
        ipopts-toggle)          _api_cmd_ipopts_toggle "$@" ;;
        reboot)                 _api_cmd_reboot ;;
        *)
            _api_json_err "unknown api command '${subcmd}'"
            return 1
            ;;
    esac
}
