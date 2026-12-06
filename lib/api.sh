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
        "$exit_ip" "$sec_ip" "$acc_dl" "$acc_ul" "$WG_CONF" "$CLIENTS_DIR" "$OPENFLUX_CLIENTS_DIR" << 'PY_API_ST'
import sys, os, re, json

(ver, host, up_s, reb, disk_mb,
 has_awg, awg_act, srv_ip, srv_port, awg_tot, awg_on, awg_p,
 has_nv, nv_act, ngx_act, nv_dom, nv_port, cert_code, cert_msg, nv_users_p,
 has_of, of_en, of_tr, of_run, of_tot, of_on, of_p,
 sb_act, m_pool, s_pool,
 exit_ip, sec_ip, dl_b, ul_b, wg_conf_p, clients_dir, of_dir) = sys.argv[1:38]

def clean(s):
    s = s or ""
    s = re.sub(r"\x1b\[[0-9;]*m", "", s)
    s = re.sub(r"\\033\[[0-9;]*m", "", s)
    s = re.sub(r"\[[0-9;]+m", "", s)
    return s.strip()

uniq_clients = set()
if os.path.isfile(wg_conf_p):
    with open(wg_conf_p, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            s = ln.strip()
            if s.startswith("# Client:"):
                c = s.split(":", 1)[1].strip()
                if c.endswith("[PAUSED]"):
                    c = c[:-8].strip()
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
                uniq_clients.add(u[8:])
            elif not u.startswith("#"):
                nv_tot += 1
                uniq_clients.add(u)

if os.path.isdir(of_dir):
    for entry in os.listdir(of_dir):
        if os.path.isfile(os.path.join(of_dir, entry, "client.conf")):
            uniq_clients.add(entry)

dl_i, ul_i = int(dl_b or 0), int(ul_b or 0)
res = {
    "ok": True,
    "version": ver,
    "hostname": host,
    "uptime_sec": int(up_s or 0),
    "reboot_required": (reb == "1"),
    "disk_free_mb": int(disk_mb or 0),
    "exit_ip": clean(exit_ip),
    "sites_exit_ip": clean(sec_ip),
    "clients_unique_total": len(uniq_clients),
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
            "clients_paused": int(awg_p or 0)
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
            "clients_paused": nv_p
        },
        "openflux": {
            "installed": (has_of == "1"),
            "enabled": (of_en == "on"),
            "transport": of_tr,
            "running_channels": int(of_run or 0),
            "clients_total": int(of_tot or 0),
            "clients_online": int(of_on or 0),
            "clients_paused": int(of_p or 0)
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
    ensure_vpn_gen >/dev/null 2>&1 || true

    python3 - "$WORKDIR" "$WG_CONF" "$CLIENTS_DIR" "$NAIVE_USERS" "$OPENFLUX_CLIENTS_DIR" \
        "$CLIENT_META" "$WORKDIR/client_traffic.json" "${NAIVE_DOMAIN:-}" "${NAIVE_PORT:-443}" \
        "$single_target" << 'PY_API_CLIENTS'
import sys, os, json, time

(workdir, wg_conf, clients_dir, naive_users, of_dir,
 meta_path, traffic_path, domain, nport, single_target) = sys.argv[1:11]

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

of_links, of_paused, of_set = {}, set(), set()
if os.path.isdir(of_dir):
    for entry in os.listdir(of_dir):
        cf = os.path.join(of_dir, entry, "client.conf")
        if not os.path.isfile(cf):
            continue
        of_set.add(entry)
        with open(cf, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
                if ln.strip().startswith("OPENFLUX_PAUSED=") and "1" in ln:
                    of_paused.add(entry)
        sl = os.path.join(of_dir, entry, "share.link")
        if os.path.isfile(sl):
            of_links[entry] = open(sl, "r", encoding="utf-8", errors="ignore").read().strip()

all_names = sorted(awg_set | set(naive_pass.keys()) | of_set)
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

    awg_ls = int(tr.get("awg_last_seen", 0) or 0)
    nv_ls  = int(tr.get("naive_last_seen", 0) or 0)
    of_ls  = int(tr.get("of_last_seen", 0) or 0)
    nv_act = int(tr.get("naive_active", 0) or 0)
    of_act = int(tr.get("of_active", 0) or 0)
    last_seen = max(awg_ls, nv_ls, of_ls)
    online = bool(
        (awg_ls > 0 and (now_ts - awg_ls) <= 180) or
        nv_act > 0 or (nv_ls > 0 and (now_ts - nv_ls) <= 180) or
        of_act > 0 or (of_ls > 0 and (now_ts - of_ls) <= 180)
    )

    tok = str(m.get("sub_token", "") or "").strip()
    sub_url = f"https://{domain}/s/{tok}" if (domain and tok) else ""
    portal_url = f"https://{domain}/s/{tok}/portal" if (domain and tok) else ""

    rec = {
        "name": c,
        "paused": bool(c in awg_paused or c in naive_paused or c in of_paused),
        "auto_paused_reason": str(m.get("auto_paused_reason", "") or ""),
        "online": online,
        "last_seen": last_seen,
        "protocols": {
            "awg": (c in awg_set),
            "naive": (c in naive_pass),
            "openflux": (c in of_set)
        },
        "limit_gb": float(m.get("limit_gb", 0) or 0),
        "expire_date": str(m.get("expire_date", "") or ""),
        "tg_id": str(m.get("tg_id", "") or ""),
        "note": str(m.get("note", "") or ""),
        "sub_token": tok,
        "sub_url": sub_url,
        "portal_url": portal_url,
        "traffic": {
            "dl_bytes": awg_dl + nv_dl + of_dl,
            "ul_bytes": awg_ul + nv_ul + of_ul,
            "total_bytes": awg_dl + awg_ul + nv_dl + nv_ul + of_dl + of_ul,
            "awg_bytes": awg_dl + awg_ul,
            "naive_bytes": nv_dl + nv_ul,
            "openflux_bytes": of_dl + of_ul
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
                    awg_uri = parse_and_generate_link(raw_c, c) or ""
                except Exception:
                    awg_uri = ""
        else:
            rec["awg_conf_path"] = ""
        rec["awg_vpn_uri"] = awg_uri
        np = naive_pass.get(c, "")
        rec["naive_uri"] = f"naive+https://{c}:{np}@{domain}:{nport}?padding=true#Naive-{c}" if (np and domain) else ""
        rec["openflux_uri"] = of_links.get(c, "")
        print(json.dumps({"ok": True, "client": rec}, ensure_ascii=False))
        sys.exit(0)

    items.append(rec)

print(json.dumps({"ok": True, "count": len(items), "clients": items}, ensure_ascii=False))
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
    if [ -f "$OPENFLUX_CONF" ]; then
        _provision_openflux_for_client "$c_name" "auto_only" >/dev/null 2>&1 || true
    fi

    ensure_client_meta_record "$c_name" "0" >/dev/null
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

# =============================================================================
# AmneziaWG 3.1 API (Owner)
# =============================================================================

_api_awg_apply_server_conf() {
    local srv_priv peers_block tmp_conf
    srv_priv=$(grep -m1 "^[[:space:]]*PrivateKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    [ -z "$srv_priv" ] && return 1
    peers_block=$(awk '/^# Client:/ || /^\[Peer\]/ {f=1} f {print}' "$WG_CONF")
    tmp_conf="$SESSION_TMP/wg0.api.conf"
    write_server_interface_section "$tmp_conf" "$srv_priv"
    if [ -n "$peers_block" ]; then
        printf '\n%s\n' "$peers_block" >> "$tmp_conf"
    fi
    cp -f "$tmp_conf" "$WG_CONF"
    chmod 600 "$WG_CONF"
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
    local cps_set=0
    [ -n "${I1:-}${I2:-}${I3:-}${I4:-}${I5:-}" ] && cps_set=1
    local can_uninst=0
    if [ "$installed" -eq 1 ] && { [ -f "$NAIVE_CADDYFILE" ] || [ -f "$OPENFLUX_CONF" ]; }; then
        can_uninst=1
    fi

    python3 - \
        "$installed" "$active" "${SERVER_IP:-}" "${SERVER_PORT:-51820}" "${VPN_SUBNET:-10.90}" "${CLIENT_DNS:-1.1.1.1, 1.0.0.1}" \
        "${S1:-}" "${S2:-}" "${S3:-}" "${S4:-}" "${H1:-}" "${H2:-}" "${H3:-}" "${H4:-}" \
        "${JC:-}" "${JMIN:-}" "${JMAX:-}" "${CONTENT_PADDING:-}" "$cps_set" "$tot" "$on" "$p" "$can_uninst" << 'PY_AWG_INFO'
import sys, json
(inst, act, ip, port, sub, dns, s1, s2, s3, s4, h1, h2, h3, h4,
 jc, jmin, jmax, pad, cps, tot, on, p, can_un) = sys.argv[1:24]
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
    "clients_total": int(tot or 0),
    "clients_online": int(on or 0),
    "clients_paused": int(p or 0),
    "can_uninstall": can_un == "1"
}, ensure_ascii=False))
PY_AWG_INFO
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
    case "$preset" in
        1)
            I1="<b 0x000100082112a442><r 12><b 0x80280004><r 4>"
            I2="<b 0x0001001c2112a442><r 12><b 0x00060009><rc 9><b 0x00000080280004><r 4>"
            I3="<b 0x8002><t><r 16>"; I4=""; I5=""
            ;;
        2)
            I1="<b 0x16feff0000000000000000003a0100002e000000000000002efefd><t><r 28><b 0x000004c02bc02f0100>"
            I2="<b 0x16fefd00000000000000010020><r 32>"; I3=""; I4=""; I5=""
            ;;
        3)
            I1="<b 0x23000020000000000000000000000000000000000000000000000000000000000000000000000000><t><r 4>"
            I2="<b 0xffffffff><t><r 12>"; I3="<b 0xfeff0001><r 20>"; I4=""; I5=""
            ;;
        4)
            I1=$(generate_mobile_dns_i1); I2=""; I3=""; I4=""; I5=""
            ;;
        5)
            I1="<b 0x01><t><b 0x00ffff00fefefefefdfdfdfd12345678><r 8>"
            I2="<b 0x0500ffff00fefefefefdfdfdfd12345678><r 16>"; I3=""; I4=""; I5=""
            ;;
        clear|0)
            I1=""; I2=""; I3=""; I4=""; I5=""
            ;;
        *)
            _api_json_err "неизвестный пресет (1-5 или clear)"; return 1
            ;;
    esac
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
            local _c
            while IFS= read -r _c; do
                [ -n "$_c" ] && delete_single_client "$_c" >/dev/null 2>&1 || true
            done < <(awk '/^# Client:/ {sub(/^# Client:[[:space:]]*/,""); sub(/[[:space:]]*\[PAUSED\]$/,""); print}' "$WG_CONF" 2>/dev/null)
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
    sed -i -E "s|^([[:space:]]*ListenPort[[:space:]]*=[[:space:]]*)[0-9]+|\1${new_p}|" "$WG_CONF"
    save_settings
    if [ -d "$CLIENTS_DIR" ]; then
        shopt -s nullglob
        local c_files=("$CLIENTS_DIR"/*.conf)
        shopt -u nullglob
        [ ${#c_files[@]} -gt 0 ] && sed -i -E "s|^([[:space:]]*Endpoint[[:space:]]*=[[:space:]]*.*):[0-9]+[[:space:]]*$|\1:${new_p}|" "${c_files[@]}"
    fi
    systemctl restart awg-quick@wg0 >/dev/null 2>&1 || true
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

_api_cmd_awg_toggle() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    local act="${1:-restart}"
    case "$act" in
        start)   systemctl start awg-quick@wg0 >/dev/null 2>&1 || true ;;
        stop)    systemctl stop awg-quick@wg0 >/dev/null 2>&1 || true ;;
        restart) systemctl restart awg-quick@wg0 >/dev/null 2>&1 || true ;;
        *) _api_json_err "allowed: start, stop, restart"; return 1 ;;
    esac
    _api_cmd_awg_info
}

_api_cmd_awg_update() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    update_system "noninteractive" >/dev/null 2>&1 || { _api_json_err "Ошибка обновления AWG 3.1"; return 1; }
    _api_cmd_awg_info
}

_api_cmd_awg_uninstall() {
    [ -f "$WG_CONF" ] || { _api_json_err "AmneziaWG 3.1 не установлен"; return 1; }
    if [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        _api_json_err "AWG 3.1 — единственный протокол на сервере. Полное удаление выполняется только через SSH-консоль (angum)."
        return 1
    fi
    load_settings 2>/dev/null || true
    local cfg_port
    cfg_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
    systemctl disable --now awg-quick@wg0 >/dev/null 2>&1 || true
    awg-quick down wg0 >/dev/null 2>&1 || true
    ip link delete wg0 2>/dev/null || true
    rm -f "$WG_CONF"
    rm -rf "$CLIENTS_DIR"
    if command -v ufw >/dev/null 2>&1 && [ -n "$cfg_port" ]; then
        ufw delete allow "${cfg_port}/udp" >/dev/null 2>&1 || true
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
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
    if [[ ! "$url" =~ ^https?://[a-zA-Z0-9._-]+ ]]; then
        _api_json_err "URL должен начинаться с https:// или http://"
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
    [ -f "$src_path" ] || [ -d "$src_path" ] || { _api_json_err "Файл или папка не найдены: $src_path"; return 1; }
    local tmp_decoy
    tmp_decoy=$(mktemp -d "$SESSION_TMP/decoy-api.XXXXXX") || { _api_json_err "Ошибка создания tmp dir"; return 1; }

    if [ -d "$src_path" ]; then
        cp -a "$src_path"/. "$tmp_decoy/" 2>/dev/null || { rm -rf "$tmp_decoy"; _api_json_err "Ошибка копирования папки"; return 1; }
    elif [[ "$src_path" == *.tar.gz || "$src_path" == *.tgz ]]; then
        if ! _is_safe_tar_archive "$src_path"; then
            rm -rf "$tmp_decoy"; _api_json_err "Небезопасный архив (Path Traversal)"; return 1
        fi
        tar -xzf "$src_path" -C "$tmp_decoy" --no-same-owner 2>/dev/null || { rm -rf "$tmp_decoy"; _api_json_err "Ошибка распаковки tar.gz"; return 1; }
    elif [[ "$src_path" == *.zip ]]; then
        python3 - "$src_path" "$tmp_decoy" << 'PY_API_UNZIP' || { rm -rf "$tmp_decoy"; _api_json_err "Небезопасный или поврежденный ZIP"; return 1; }
import sys, os, zipfile
zp, dst = sys.argv[1], os.path.realpath(sys.argv[2])
with zipfile.ZipFile(zp, "r") as zf:
    for info in zf.infolist():
        if info.filename.startswith("/") or ".." in info.filename.split("/"):
            sys.exit(2)
        target = os.path.realpath(os.path.join(dst, info.filename))
        if not (target == dst or target.startswith(dst + os.sep)):
            sys.exit(2)
    zf.extractall(dst)
PY_API_UNZIP
    else
        rm -rf "$tmp_decoy"; _api_json_err "Поддерживаются только .zip, .tar.gz, .tgz или папка"; return 1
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
    if [[ ! "$git_url" =~ ^https?:// ]]; then
        _api_json_err "Git URL должен начинаться с https://"
        return 1
    fi
    local tmp_decoy
    tmp_decoy=$(mktemp -d "$SESSION_TMP/decoy-git.XXXXXX") || return 1
    if ! git clone --depth 1 "$git_url" "$tmp_decoy" >/dev/null 2>&1; then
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
    ensure_caddy_naive_bin "force" >/dev/null 2>&1 || { _api_json_err "Ошибка сборки бинарника angum-naive"; return 1; }
    systemctl restart angum-naive.service >/dev/null 2>&1 || true
    _api_cmd_naive_info
}

_api_cmd_naive_uninstall() {
    [ -f "$NAIVE_CADDYFILE" ] || { _api_json_err "NaiveProxy не установлен"; return 1; }
    if [ ! -f "$WG_CONF" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        _api_json_err "NaiveProxy — единственный протокол на сервере. Полное удаление выполняется только через SSH-консоль (angum)."
        return 1
    fi
    load_settings 2>/dev/null || true
    systemctl disable --now angum-naive.service >/dev/null 2>&1 || true
    rm -f "$NAIVE_SVC" /run/angum-naive-stats.json /run/angum-naive.sock
    rm -rf "$NAIVE_CADDY_DIR" "$NAIVE_DIR" "$NGINX_DECOY_DIR"
    rm -f "$NGINX_DECOY_CONF" /etc/nginx/sites-enabled/angum-decoy.conf
    systemctl reload nginx >/dev/null 2>&1 || true
    if command -v ufw >/dev/null 2>&1 && [ -n "${NAIVE_PORT:-}" ]; then
        ufw --force delete allow "${NAIVE_PORT}/tcp" >/dev/null 2>&1 || true
    fi
    python3 -c 'import json; print(json.dumps({"ok": True, "uninstalled": "naive"}))'
}

# =============================================================================
# Backups, Routing Constructor, Tunnels & Sites API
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

    local latest_f sz=0
    shopt -s nullglob
    latest_f=$(_list_backups_sorted "$BACKUP_DIR"/$b_glob | head -n 1)
    shopt -u nullglob
    [ -f "$latest_f" ] || { _api_json_err "backup archive not found"; return 1; }
    sz=$(stat -c%s "$latest_f" 2>/dev/null || echo 0)

    python3 - "$b_type" "$latest_f" "$sz" << 'PY_API_BKP'
import sys, json
print(json.dumps({
    "ok": True,
    "type": sys.argv[1],
    "path": sys.argv[2],
    "size_bytes": int(sys.argv[3] or 0)
}, ensure_ascii=False))
PY_API_BKP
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
    case "$act" in
        on)      install_warp_tunnel "0" >/dev/null 2>&1 || { _api_json_err "Не удалось активировать WARP"; return 1; } ;;
        off)     stop_single_tunnel "warp" >/dev/null 2>&1 || true ;;
        reprobe) reprobe_warp_endpoint >/dev/null 2>&1 || true ;;
        *)       _api_json_err "allowed: on, off, reprobe"; return 1 ;;
    esac
    invalidate_exit_ip_cache
    _api_cmd_routing_status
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
    local dom="${1:-}"
    dom=$(echo "$dom" | tr '[:upper:]' '[:lower:]' | sed -E 's|^https?://||; s|/.*$||' | tr -d ' \t\r\n')
    if [[ ! "$dom" =~ ^[a-z0-9.-]+\.[a-z]{2,}$ ]]; then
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
import sys
fp, target = sys.argv[1], sys.argv[2].strip().lower()
lines = open(fp, "r", encoding="utf-8", errors="ignore").read().splitlines()
out = [l for l in lines if l.strip().lower() != target]
with open(fp, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + ("\n" if out else ""))
PY_SD_DEL
    reload_active_singbox >/dev/null 2>&1 || true
    _api_cmd_sites_info
}

_api_cmd_restart() {
    local target="${1:-all}"
    load_settings 2>/dev/null || true
    case "$target" in
        awg)      [ -f "$WG_CONF" ] && systemctl restart awg-quick@wg0 >/dev/null 2>&1 || true ;;
        naive)    [ -f "$NAIVE_CADDYFILE" ] && systemctl restart angum-naive.service >/dev/null 2>&1 || true ;;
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
            reload_active_singbox >/dev/null 2>&1 || true
            if [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                local _c
                while IFS= read -r _c; do
                    [ -n "$_c" ] && systemctl is-active --quiet "angum-openflux@${_c}.service" 2>/dev/null && \
                        systemctl restart "angum-openflux@${_c}.service" >/dev/null 2>&1 || true
                done < <(_of_list_clients)
            fi
            ;;
        *) _api_json_err "unknown service target (use: all, awg, naive, singbox, openflux)"; return 1 ;;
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

angum_api_dispatch() {
    local subcmd="${1:-}"
    shift || true
    case "$subcmd" in
        status)              _api_cmd_status "$@" ;;
        clients)             _api_cmd_clients_json "" ;;
        client-info)         _api_cmd_clients_json "${1:-}" ;;
        client-create)       _api_cmd_client_create "$@" ;;
        client-delete)       _api_cmd_client_delete "$@" ;;
        client-pause)        _api_cmd_client_pause_toggle "${1:-}" "force_pause" ;;
        client-unpause)      _api_cmd_client_pause_toggle "${1:-}" "force_unpause" ;;
        client-quota)        _api_cmd_client_quota "$@" ;;
        client-expire)       _api_cmd_client_expire "$@" ;;
        client-set-meta)     _api_cmd_client_set_meta "$@" ;;
        client-rotate-sub)   _api_cmd_client_rotate_sub "$@" ;;
        awg-info)            _api_cmd_awg_info ;;
        awg-obf-random)      _api_cmd_awg_obf_random ;;
        awg-obf-preset)      _api_cmd_awg_obf_preset "$@" ;;
        awg-obf-set)         _api_cmd_awg_obf_set "$@" ;;
        awg-sync-clients)    _api_cmd_awg_sync_clients "$@" ;;
        awg-port)            _api_cmd_awg_port "$@" ;;
        awg-endpoint)        _api_cmd_awg_endpoint "$@" ;;
        awg-toggle)          _api_cmd_awg_toggle "$@" ;;
        awg-update)          _api_cmd_awg_update ;;
        awg-uninstall)       _api_cmd_awg_uninstall ;;
        naive-info)          _api_cmd_naive_info ;;
        naive-domain)        _api_cmd_naive_domain "$@" ;;
        naive-decoy-builtin) _api_cmd_naive_decoy_builtin ;;
        naive-decoy-proxy)   _api_cmd_naive_decoy_proxy "$@" ;;
        naive-decoy-archive) _api_cmd_naive_decoy_archive "$@" ;;
        naive-decoy-git)     _api_cmd_naive_decoy_git "$@" ;;
        naive-restart)       _api_cmd_naive_restart ;;
        naive-rebuild)       _api_cmd_naive_rebuild ;;
        naive-uninstall)     _api_cmd_naive_uninstall ;;
        backup)              _api_cmd_backup "$@" ;;
        routing-status)      _api_cmd_routing_status ;;
        routing-set)         _api_cmd_routing_set "$@" ;;
        tunnel-opera)        _api_cmd_tunnel_opera "$@" ;;
        tunnel-psiphon)      _api_cmd_tunnel_psiphon "$@" ;;
        tunnel-warp)         _api_cmd_tunnel_warp "$@" ;;
        tunnel-wg)           _api_cmd_tunnel_wg "$@" ;;
        tunnel-all-off)      _api_cmd_tunnel_all_off ;;
        sites-info)          _api_cmd_sites_info ;;
        sites-presets-set)   _api_cmd_sites_presets_set "$@" ;;
        sites-domain-add)    _api_cmd_sites_domain_add "$@" ;;
        sites-domain-del)    _api_cmd_sites_domain_del "$@" ;;
        restart)             _api_cmd_restart "$@" ;;
        diag)                _api_cmd_diag ;;
        *)
            _api_json_err "unknown api command '${subcmd}'"
            return 1
            ;;
    esac
}
