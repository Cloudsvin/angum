#!/bin/bash
# =============================================================================
# Angum — Machine-Readable JSON CLI API & Event Hook (for Telegram Bot / Automation)
# Usage: angum api <subcommand> [args...]
# =============================================================================

_api_json_err() {
    local msg="$1"
    local code="${2:-1}"
    python3 - "$msg" << 'PY_API_ERR'
import sys, json
print(json.dumps({"ok": False, "error": sys.argv[1]}, ensure_ascii=False))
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
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true

    local has_awg=0 awg_act=0 awg_tot=0 awg_on=0 awg_p=0
    if [ -f "$WG_CONF" ]; then
        has_awg=1
        systemctl is-active --quiet awg-quick@wg0 2>/dev/null && awg_act=1
        IFS='|' read -r awg_tot awg_on awg_p <<< "$(get_awg_clients_counts)"
    fi

    local has_naive=0 naive_act=0 cert_code="" cert_msg=""
    if [ -f "$NAIVE_CADDYFILE" ]; then
        has_naive=1
        systemctl is-active --quiet angum-naive.service 2>/dev/null && naive_act=1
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
        "$has_naive" "$naive_act" "${NAIVE_DOMAIN:-}" "${NAIVE_PORT:-443}" "$cert_code" "$cert_msg" "$NAIVE_USERS" \
        "$has_of" "${OPENFLUX_ENABLED:-off}" "${OPENFLUX_TRANSPORT:-}" "$of_run" "$of_tot" "$of_on" "$of_p" \
        "$sb_act" "${SB_MAIN_POOL:-}" "${SB_SITES_POOL:-}" \
        "$exit_ip" "$sec_ip" "$acc_dl" "$acc_ul" << 'PY_API_ST'
import sys, os, re, json

(ver, host, up_s, reb, disk_mb,
 has_awg, awg_act, srv_ip, srv_port, awg_tot, awg_on, awg_p,
 has_nv, nv_act, nv_dom, nv_port, cert_code, cert_msg, nv_users_p,
 has_of, of_en, of_tr, of_run, of_tot, of_on, of_p,
 sb_act, m_pool, s_pool,
 exit_ip, sec_ip, dl_b, ul_b) = sys.argv[1:34]

ansi_re = re.compile(r"\x1b\[[0-9;]*m")
clean = lambda s: ansi_re.sub("", s or "").strip()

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
            elif not u.startswith("#"):
                nv_tot += 1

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
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true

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

    python3 - "$has_op" "${OPERA_COUNTRY:-EU}" "$has_psi" "${PSIPHON_COUNTRY:-CZ}" \
        "$has_warp" "$has_pr1" "${ACTIVE_EXTWG1_CFG:-}" "$has_pr2" "${ACTIVE_EXTWG2_CFG:-}" \
        "${SB_MAIN_POOL:-}" "${SB_SITES_POOL:-}" << 'PY_API_RT'
import sys, json
(op, op_c, psi, psi_c, warp, w1, w1_n, w2, w2_n, mp, sp) = sys.argv[1:12]
print(json.dumps({
    "ok": True,
    "main_pool": [x for x in mp.split(",") if x],
    "sites_pool": [x for x in sp.split(",") if x],
    "tunnels": {
        "opera":   {"active": op == "1",   "country": op_c},
        "psiphon": {"active": psi == "1",  "country": psi_c},
        "warp":    {"active": warp == "1"},
        "wg1":     {"active": w1 == "1",   "profile": w1_n},
        "wg2":     {"active": w2 == "1",   "profile": w2_n}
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
    _api_cmd_routing_status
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
clean = re.sub(r"\x1b\[[0-9;]*m", "", sys.argv[2]).strip()
print(json.dumps({"ok": True, "issues": issues, "report": clean}, ensure_ascii=False))
PY_API_DIAG
}

angum_api_dispatch() {
    local subcmd="${1:-}"
    shift || true
    case "$subcmd" in
        status)            _api_cmd_status "$@" ;;
        clients)           _api_cmd_clients_json "" ;;
        client-info)       _api_cmd_clients_json "${1:-}" ;;
        client-create)     _api_cmd_client_create "$@" ;;
        client-delete)     _api_cmd_client_delete "$@" ;;
        client-pause)      _api_cmd_client_pause_toggle "${1:-}" "force_pause" ;;
        client-unpause)    _api_cmd_client_pause_toggle "${1:-}" "force_unpause" ;;
        client-quota)      _api_cmd_client_quota "$@" ;;
        client-expire)     _api_cmd_client_expire "$@" ;;
        client-set-meta)   _api_cmd_client_set_meta "$@" ;;
        client-rotate-sub) _api_cmd_client_rotate_sub "$@" ;;
        backup)            _api_cmd_backup "$@" ;;
        routing-status)    _api_cmd_routing_status ;;
        routing-set)       _api_cmd_routing_set "$@" ;;
        restart)           _api_cmd_restart "$@" ;;
        diag)              _api_cmd_diag ;;
        *)
            _api_json_err "unknown api command '${subcmd}' (available: status, clients, client-info, client-create, client-delete, client-pause, client-unpause, client-quota, client-expire, client-set-meta, client-rotate-sub, backup, routing-status, routing-set, restart)"
            return 1
            ;;
    esac
}
