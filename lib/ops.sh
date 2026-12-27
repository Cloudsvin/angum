#!/bin/bash
# Angum — Backups, Restore, Diagnostics, Speedtest, Updates, Maintenance & CLI

_list_backups_sorted() {
    local files=() f
    for f in "$@"; do
        [ -f "$f" ] && files+=("$f")
    done
    [ ${#files[@]} -eq 0 ] && return 0
    stat -c '%Y|%n' "${files[@]}" 2>/dev/null | sort -t'|' -k1,1rn | cut -d'|' -f2-
}

create_backup() {
    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        echo -e "${RED}Ни один из протоколов (AWG / NaiveProxy / OpenFlux) не установлен — нечего копировать!${NC}"
        sleep 2
        return 1
    fi

    load_settings 2>/dev/null || true

    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true

    if [ -f "$WG_CONF" ]; then
        local actual_port actual_hpk
        actual_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
        actual_hpk=$(grep -m1 "^[[:space:]]*HeaderProtectionKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
        [ -n "$actual_port" ] && SERVER_PORT="$actual_port"
        [ -n "$actual_hpk" ] && HEADER_KEY="$actual_hpk"
        save_settings
        ensure_vpn_gen
        update_all_clients_obfuscation >/dev/null 2>&1 || true
    fi

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    local timestamp backup_file
    timestamp=$(date +"%Y%m%d_%H%M%S")
    backup_file="$BACKUP_DIR/angum-backup-${timestamp}.tar.gz"

    local tar_items=()
    local item
    for item in \
        "etc/amnezia/amneziawg" \
        "opt/angum" \
        "etc/angum-naive" \
        "var/lib/angum-certs" \
        "etc/systemd/system/angum-naive.service" \
        "var/www/angum-decoy" \
        "etc/nginx/sites-available/angum-decoy.conf" \
        "etc/nginx/angum-subs.inc" \
        "var/lib/angum-subs" \
        "etc/wireguard/extwg1.conf" \
        "etc/wireguard/extwg2.conf" \
        "etc/systemd/system/angum-singbox.service" \
        "etc/systemd/system/angum-psiphon.service" \
        "etc/systemd/system/angum-opera.service" \
        "etc/systemd/system/angum-watchdog.service" \
        "etc/systemd/system/angum-watchdog.timer" \
        "etc/systemd/system/angum-geo-update.service" \
        "etc/systemd/system/angum-geo-update.timer" \
        "var/lib/angum-openflux" \
        "etc/systemd/system/angum-openflux@.service" \
        "etc/systemd/system/angum-bot.service"
    do
        [ -e "/$item" ] && tar_items+=("$item")
    done

    if [ ${#tar_items[@]} -eq 0 ]; then
        echo -e " ${RED}Ошибка: Не найдены файлы для архивации!${NC}"
        return 1
    fi

    if tar -czf "$backup_file" -C / "${tar_items[@]}" 2>/dev/null; then
        chmod 600 "$backup_file"
        echo -e " ${GREEN}Полная резервная копия успешно создана!${NC}"
        echo -e " ${YELLOW}Путь к архиву:${NC}"
        echo -e " $backup_file"
    else
        echo -e " ${RED}Ошибка при создании архива резервной копии!${NC}"
        rm -f "$backup_file"
        return 1
    fi
}

_stage_clients_backup_dir() {
    local stage_opt_dir="$1"
    local timestamp="$2"

    ensure_vpn_gen
    mkdir -p "$stage_opt_dir/clients" "$stage_opt_dir/naive"

    python3 - "$WG_CONF" "$CLIENTS_DIR" "$SETTINGS_CONF" "$NAIVE_USERS" "$WORKDIR" "$stage_opt_dir" "$timestamp" << 'PY_EOF'
import sys, os, re, json, glob, shutil, subprocess

wg_conf, clients_dir, settings_conf, naive_users, workdir, stage_dir, ts = sys.argv[1:8]
sys.path.insert(0, workdir)
from vpn_gen import load_settings_dict, render_client_conf, parse_and_generate_link

def clean_key(val):
    if not val:
        return ""
    m = re.match(r"^([A-Za-z0-9+/]{43})=?", str(val).strip())
    return (m.group(1) + "=") if m else ""

def clean_ip(val):
    if not val:
        return ""
    m = re.search(r"(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})", str(val))
    return m.group(1) if m else ""

def pubkey_from_priv(priv):
    if not priv:
        return ""
    try:
        return subprocess.check_output(["awg", "pubkey"], input=priv, text=True, stderr=subprocess.DEVNULL).strip()
    except Exception:
        return ""

cfg = load_settings_dict(settings_conf)

srv_priv = ""
wg_peers = {}
if os.path.exists(wg_conf):
    cur_c = None
    with open(wg_conf, "r", encoding="utf-8", errors="ignore") as f:
        for raw_line in f:
            s = raw_line.strip()
            if s.startswith("# Client:"):
                raw_name = s.split(":", 1)[1].strip()
                paused = False
                if raw_name.endswith("[PAUSED]"):
                    raw_name = raw_name[:-8].strip()
                    paused = True
                cur_c = raw_name
                wg_peers[cur_c] = {"paused": paused, "pub": "", "psk": "", "ip": ""}
                continue
            s_clean = s[8:].strip() if s.startswith("#PAUSED#") else s
            if "=" in s_clean and not s_clean.startswith("#"):
                k, v = [x.strip() for x in s_clean.split("=", 1)]
                kl = k.lower()
                if cur_c is None and kl == "privatekey" and not srv_priv:
                    srv_priv = clean_key(v)
                elif cur_c and cur_c in wg_peers:
                    if kl == "publickey":
                        wg_peers[cur_c]["pub"] = clean_key(v)
                    elif kl == "presharedkey":
                        wg_peers[cur_c]["psk"] = clean_key(v)
                    elif kl == "allowedips":
                        wg_peers[cur_c]["ip"] = clean_ip(v)

srv_pub = pubkey_from_priv(srv_priv)

conf_clients = {}
if os.path.isdir(clients_dir):
    for c_path in sorted(glob.glob(os.path.join(clients_dir, "*.conf"))):
        c_name = os.path.splitext(os.path.basename(c_path))[0]
        rec = {"ip": "", "priv": "", "pub": "", "psk": "", "allowed": "0.0.0.0/0"}
        in_peer = False
        with open(c_path, "r", encoding="utf-8", errors="ignore") as f:
            for raw in f:
                s = raw.strip()
                if not s or s.startswith("#"):
                    continue
                if s.lower() == "[peer]":
                    in_peer = True
                    continue
                elif s.startswith("["):
                    in_peer = False
                    continue
                if "=" not in s:
                    continue
                k, v = [x.strip() for x in s.split("=", 1)]
                kl = k.lower()
                if not in_peer:
                    if kl == "address":
                        rec["ip"] = clean_ip(v)
                    elif kl == "privatekey":
                        rec["priv"] = clean_key(v)
                else:
                    if kl == "publickey":
                        rec["pub"] = clean_key(v)
                    elif kl == "presharedkey":
                        rec["psk"] = clean_key(v)
                    elif kl == "allowedips":
                        rec["allowed"] = "0.0.0.0/0" if "::" in v else (v.strip() or "0.0.0.0/0")
        conf_clients[c_name] = rec

naive_map = {}
if os.path.exists(naive_users):
    with open(naive_users, "r", encoding="utf-8", errors="ignore") as f:
        for line in f:
            s = line.strip()
            if not s or ":" not in s:
                continue
            u, p = s.split(":", 1)
            paused = False
            if u.startswith("#PAUSED#"):
                u = u[8:]
                paused = True
            if u and not u.startswith("#"):
                naive_map[u] = {"password": p.strip(), "paused": paused}
    shutil.copy2(naive_users, os.path.join(stage_dir, "naive", "users.conf"))

all_names = sorted(set(wg_peers.keys()) | set(conf_clients.keys()) | set(naive_map.keys()))
clients_manifest = {}
summary_lines = [
    "=========================================================",
    f" Экспорт клиентов AmneziaWG 3.1 & NaiveProxy ({ts})",
    "========================================================="
]

for c_name in all_names:
    w_rec = wg_peers.get(c_name, {})
    f_rec = conf_clients.get(c_name, {})
    n_rec = naive_map.get(c_name, {})

    c_priv = f_rec.get("priv", "")
    c_pub = pubkey_from_priv(c_priv) or w_rec.get("pub", "")
    c_psk = w_rec.get("psk", "") or f_rec.get("psk", "")
    c_ip = w_rec.get("ip", "") or f_rec.get("ip", "")
    c_paused = bool(w_rec.get("paused", False))
    c_allowed = f_rec.get("allowed", "0.0.0.0/0")
    has_awg = bool(c_priv or c_pub or c_ip)

    clients_manifest[c_name] = {
        "has_awg": has_awg,
        "awg_paused": c_paused,
        "address": c_ip,
        "private_key": c_priv,
        "public_key": c_pub,
        "preshared_key": c_psk,
        "allowed_ips": c_allowed,
        "has_naive": bool(n_rec),
        "naive_paused": bool(n_rec.get("paused", False)),
        "naive_password": n_rec.get("password", "")
    }

    summary_lines.append("")
    summary_lines.append(f"Клиент: {c_name}")

    if has_awg:
        conf_text = render_client_conf(cfg, c_ip, c_priv, srv_pub or f_rec.get("pub", ""), c_psk, c_allowed)
        stage_c_path = os.path.join(stage_dir, "clients", f"{c_name}.conf")
        with open(stage_c_path, "w", encoding="utf-8") as cf:
            cf.write(conf_text)
        os.chmod(stage_c_path, 0o600)
        try:
            awg_link = parse_and_generate_link(conf_text, c_name)
            if awg_link:
                summary_lines.append(f"  AWG 3.1 (vpn://): {awg_link}")
        except Exception:
            pass

    if n_rec and n_rec.get("password"):
        ndom = cfg.get("NAIVE_DOMAIN") or "domain"
        nport = cfg.get("NAIVE_PORT") or "443"
        summary_lines.append(f"  NaiveProxy:       naive+https://{c_name}:{n_rec['password']}@{ndom}:{nport}?padding=true#Naive-{c_name}")

manifest_data = {
    "version": 2,
    "timestamp": ts,
    "server": {
        "srv_private_key": srv_priv,
        "srv_public_key": srv_pub,
        "settings": cfg
    },
    "clients": clients_manifest
}

manifest_path = os.path.join(stage_dir, "clients_manifest.json")
with open(manifest_path, "w", encoding="utf-8") as mf:
    json.dump(manifest_data, mf, indent=2, ensure_ascii=False)
os.chmod(manifest_path, 0o600)

summary_path = os.path.join(stage_dir, "clients_export_summary.txt")
with open(summary_path, "w", encoding="utf-8") as sf:
    sf.write("\n".join(summary_lines) + "\n")
os.chmod(summary_path, 0o600)
PY_EOF

    if [ -d "$OPENFLUX_CLIENTS_DIR" ]; then
        mkdir -p "$stage_opt_dir/openflux_clients" && chmod 700 "$stage_opt_dir/openflux_clients"
        cp -a "$OPENFLUX_CLIENTS_DIR"/. "$stage_opt_dir/openflux_clients/" 2>/dev/null || true
        local of_c of_lnk
        while IFS= read -r of_c; do
            [ -z "$of_c" ] && continue
            _of_read_client_conf "$of_c" || continue
            of_lnk=""
            [ -s "$OPENFLUX_CLIENTS_DIR/$of_c/share.link" ] && of_lnk=$(< "$OPENFLUX_CLIENTS_DIR/$of_c/share.link")
            {
                echo ""
                echo "Клиент (OpenFlux): ${of_c} [${OF_C_TRANSPORT}]"
                [ -n "$OF_C_URL" ] && echo "  URL:              ${OF_C_URL}"
                [ -n "$of_lnk" ]   && echo "  OpenFlux:         ${of_lnk}"
            } >> "$stage_opt_dir/clients_export_summary.txt"
        done < <(_of_list_clients)
    fi
}

create_clients_backup() {
    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        echo -e "${RED}Ни один из протоколов (AWG / NaiveProxy / OpenFlux) не установлен!${NC}"
        sleep 2
        return 1
    fi

    mapfile -t ALL_CLIENTS < <(get_all_unified_clients)
    if [ ${#ALL_CLIENTS[@]} -eq 0 ]; then
        echo -e "${YELLOW}На сервере еще нет созданных клиентов для резервного копирования.${NC}"
        return 1
    fi

    load_settings 2>/dev/null || true
    ensure_vpn_gen
    [ -f "$WG_CONF" ] && update_all_clients_obfuscation >/dev/null 2>&1 || true
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    local timestamp backup_file tmp_stage
    timestamp=$(date +"%Y%m%d_%H%M%S")
    backup_file="$BACKUP_DIR/angum-clients-backup-${timestamp}.tar.gz"
    tmp_stage=$(mktemp -d "$SESSION_TMP/angum-bkp-stage.XXXXXX") || return 1

    if ! _stage_clients_backup_dir "$tmp_stage/opt/angum" "$timestamp"; then
        rm -rf "$tmp_stage"
        echo -e "${RED}Ошибка формирования манифеста клиентов!${NC}"
        return 1
    fi

    [ -f "$WORKDIR/client_traffic.json" ] && cp -a "$WORKDIR/client_traffic.json" "$tmp_stage/opt/angum/" 2>/dev/null || true
    [ -f "$CLIENT_META" ] && cp -a "$CLIENT_META" "$tmp_stage/opt/angum/" 2>/dev/null || true
    [ -f "$TRAFFIC_STATE" ] && cp -a "$TRAFFIC_STATE" "$tmp_stage/opt/angum/" 2>/dev/null || true

    if tar -czf "$backup_file" -C "$tmp_stage" "opt/angum" 2>/dev/null; then
        chmod 600 "$backup_file"
        rm -rf "$tmp_stage"
        echo -e " ${GREEN}Резервная копия клиентов (${#ALL_CLIENTS[@]} шт.) и их ключей создана!${NC}"
        echo -e " ${YELLOW}Путь к архиву:${NC}"
        echo -e " $backup_file"
    else
        rm -rf "$tmp_stage"
        rm -f "$backup_file"
        echo -e " ${RED}Ошибка при создании архива клиентов!${NC}"
        return 1
    fi
}

create_net_clients_backup() {
    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ] && [ ! -f "$SINGBOX_CONF" ]; then
        echo -e " ${RED}Сервер не установлен — нечего копировать!${NC}"
        sleep 2
        return 1
    fi

    load_settings 2>/dev/null || true
    ensure_vpn_gen
    [ -f "$WG_CONF" ] && update_all_clients_obfuscation >/dev/null 2>&1 || true
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true

    mapfile -t ALL_CLIENTS < <(get_all_unified_clients)

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    local timestamp backup_file tmp_stage stage_opt
    timestamp=$(date +"%Y%m%d_%H%M%S")
    backup_file="$BACKUP_DIR/angum-net-clients-backup-${timestamp}.tar.gz"
    tmp_stage=$(mktemp -d "$SESSION_TMP/angum-net-bkp.XXXXXX") || return 1
    stage_opt="$tmp_stage/opt/angum"

    # 1. Клиенты, ключи и крипто-паспорт сервера
    if ! _stage_clients_backup_dir "$stage_opt" "$timestamp"; then
        rm -rf "$tmp_stage"
        echo -e " ${RED}Ошибка формирования данных клиентов!${NC}"
        return 1
    fi

    [ -f "$WORKDIR/client_traffic.json" ] && cp -a "$WORKDIR/client_traffic.json" "$stage_opt/" 2>/dev/null || true
    [ -f "$CLIENT_META" ] && cp -a "$CLIENT_META" "$stage_opt/" 2>/dev/null || true
    [ -f "$TRAFFIC_STATE" ] && cp -a "$TRAFFIC_STATE" "$stage_opt/" 2>/dev/null || true

    # 2. Свой список доменов Sing-box, ключи Cloudflare WARP и аккаунт warpscout
    [ -f "$SB_DOM_SITES" ] && cp -a "$SB_DOM_SITES" "$stage_opt/sb_domains_sites.txt" 2>/dev/null || true
    [ -s "$WARP_CONF" ] && cp -a "$WARP_CONF" "$stage_opt/warp.json" 2>/dev/null && chmod 600 "$stage_opt/warp.json" || true
    if [ -s "$WARPSCOUT_ACC" ]; then
        mkdir -p "$stage_opt/warp" && chmod 700 "$stage_opt/warp"
        cp -a "$WARPSCOUT_ACC" "$stage_opt/warp/warpscout-account.json" 2>/dev/null && chmod 600 "$stage_opt/warp/warpscout-account.json" || true
    fi

    # 3. Все сохраненные профили внешнего WG (extwg_configs/*.conf)
    local wg_cfg_cnt=0
    mkdir -p "$stage_opt/extwg_configs"
    chmod 700 "$stage_opt/extwg_configs"
    if [ -d "$EXTWG_DIR" ]; then
        shopt -s nullglob
        local p_files=("$EXTWG_DIR"/*.conf)
        shopt -u nullglob
        local pf
        for pf in "${p_files[@]}"; do
            cp -a "$pf" "$stage_opt/extwg_configs/" 2>/dev/null && chmod 600 "$stage_opt/extwg_configs/$(basename "$pf")" && ((wg_cfg_cnt++))
        done
    fi
    if [ -f "$CONF_DIR/extwg1.conf" ]; then
        local act_wg_name="${ACTIVE_EXTWG1_CFG:-active_wg}"
        if [ ! -f "$stage_opt/extwg_configs/${act_wg_name}.conf" ]; then
            cp -a "$CONF_DIR/extwg1.conf" "$stage_opt/extwg_configs/${act_wg_name}.conf" 2>/dev/null || true
            chmod 600 "$stage_opt/extwg_configs/${act_wg_name}.conf" 2>/dev/null || true
            ((wg_cfg_cnt++))
        fi
    fi
    if [ -f "$CONF_DIR/extwg2.conf" ]; then
        local act_wg2_name="${ACTIVE_EXTWG2_CFG:-active_wg2}"
        if [ ! -f "$stage_opt/extwg_configs/${act_wg2_name}.conf" ]; then
            cp -a "$CONF_DIR/extwg2.conf" "$stage_opt/extwg_configs/${act_wg2_name}.conf" 2>/dev/null || true
            chmod 600 "$stage_opt/extwg_configs/${act_wg2_name}.conf" 2>/dev/null || true
            ((wg_cfg_cnt++))
        fi
    fi

    # 4. Конфиги Psiphon (рабочий + локальная резервная копия)
    mkdir -p "$stage_opt/psiphon"
    chmod 700 "$stage_opt/psiphon"
    [ -f "$PSIPHON_CONF" ] && cp -a "$PSIPHON_CONF" "$stage_opt/psiphon/psiphon.config" 2>/dev/null || true
    [ -f "$PSIPHON_DIR/psiphon.config.bak" ] && cp -a "$PSIPHON_DIR/psiphon.config.bak" "$stage_opt/psiphon/psiphon.config.bak" 2>/dev/null || true

    # 5. Манифест сетевой маршрутизации Sing-box (двухпуловый формат) и состояния туннелей
    local psi_on=0 op_on=0 warp_on=0 pr_on=0 pr2_on=0 wd_on=0 geo_on=0
    { systemctl is-active --quiet angum-psiphon.service 2>/dev/null || systemctl is-enabled --quiet angum-psiphon.service 2>/dev/null; } && psi_on=1
    { systemctl is-active --quiet angum-opera.service 2>/dev/null || systemctl is-enabled --quiet angum-opera.service 2>/dev/null; } && op_on=1
    [ "${WARP_ENABLED:-off}" = "on" ] && [ -s "$WARP_CONF" ] && warp_on=1
    { ip link show extwg1 >/dev/null 2>&1 || systemctl is-enabled --quiet awg-quick@extwg1 2>/dev/null; } && pr_on=1
    { ip link show extwg2 >/dev/null 2>&1 || systemctl is-enabled --quiet awg-quick@extwg2 2>/dev/null; } && pr2_on=1
    { systemctl is-active --quiet angum-watchdog.timer 2>/dev/null || systemctl is-enabled --quiet angum-watchdog.timer 2>/dev/null; } && wd_on=1
    { systemctl is-active --quiet angum-geo-update.timer 2>/dev/null || systemctl is-enabled --quiet angum-geo-update.timer 2>/dev/null; } && geo_on=1

    python3 - "$stage_opt/net_routing_manifest.json" "$timestamp" \
        "$psi_on" "$op_on" "$warp_on" "$pr_on" "$pr2_on" "$wd_on" "$geo_on" \
        "${SB_MAIN_POOL:-}" "${SB_SITES_POOL:-}" \
        "${SB_TUN_STACK:-system}" "${SB_SITES_PRESETS:-google,youtube,ai,apple,spotify,telegram,geoblock}" \
        "${SB_URLTEST_INTERVAL:-60s}" "${SB_URLTEST_TOLERANCE:-100}" "${TORRENT_BLOCK:-on}" \
        "${CLIENT_DNS:-1.1.1.1, 1.0.0.1}" "${PSIPHON_COUNTRY:-CZ}" "${OPERA_COUNTRY:-EU}" \
        "${WARP_ENABLED:-off}" "${ACTIVE_EXTWG1_CFG:-}" "${ACTIVE_EXTWG2_CFG:-}" << 'PY_EOF'
import sys, json, os

(out_p, ts, psi_on, op_on, warp_on, pr_on, pr2_on, wd_on, geo_on,
 sb_main_pool, sb_sites_pool, sb_stack, sb_presets,
 sb_int, sb_tol, t_block, c_dns, psi_c, op_c,
 warp_en, act_pr, act_pr2) = sys.argv[1:23]

data = {
    "version": 3,
    "timestamp": ts,
    "singbox": {
        "SB_MAIN_POOL": sb_main_pool,
        "SB_SITES_POOL": sb_sites_pool,
        "SB_TUN_STACK": sb_stack,
        "SB_SITES_PRESETS": sb_presets,
        "SB_URLTEST_INTERVAL": sb_int,
        "SB_URLTEST_TOLERANCE": sb_tol,
        "TORRENT_BLOCK": t_block,
        "CLIENT_DNS": c_dns
    },
    "tunnels": {
        "psiphon_enabled": (psi_on == "1"),
        "PSIPHON_COUNTRY": psi_c,
        "opera_enabled": (op_on == "1"),
        "OPERA_COUNTRY": op_c,
        "warp_enabled": (warp_on == "1"),
        "WARP_ENABLED": warp_en,
        "extwg1_enabled": (pr_on == "1"),
        "ACTIVE_EXTWG1_CFG": act_pr,
        "extwg2_enabled": (pr2_on == "1"),
        "ACTIVE_EXTWG2_CFG": act_pr2,
        "watchdog_enabled": (wd_on == "1"),
        "geo_autoupdate_enabled": (geo_on == "1")
    }
}

with open(out_p, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
os.chmod(out_p, 0o600)
PY_EOF

    if tar -czf "$backup_file" -C "$tmp_stage" "opt/angum" 2>/dev/null; then
        chmod 600 "$backup_file"
        rm -rf "$tmp_stage"
        local m_desc s_desc
        m_desc=$(_pool_pretty_formula "${SB_MAIN_POOL:-}" "Kill Switch")
        s_desc=$(_pool_pretty_formula "${SB_SITES_POOL:-}" "как Основной")
        echo -e " ${GREEN}Резервная копия сети и клиентов успешно создана!${NC}"
        echo -e " Включено: Клиенты (${YELLOW}${#ALL_CLIENTS[@]} шт.${NC}), профили WG (${YELLOW}${wg_cfg_cnt} шт.${NC})"
        echo -e "           Основной: ${CYAN}${m_desc}${NC}"
        echo -e "           Сайты:    ${CYAN}${s_desc}${NC}"
        echo -e " ${YELLOW}Путь к архиву:${NC}"
        echo -e " $backup_file"
    else
        rm -rf "$tmp_stage"
        rm -f "$backup_file"
        echo -e " ${RED}Ошибка при создании архива сети и клиентов!${NC}"
        return 1
    fi
}

restore_clients_backup() {
    local target_archive="${1:-}"
    local mode_sel="${2:-}"
    local skip_sb_reload="${3:-0}"

    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        echo -e " ${RED}Сначала установите сервер (AWG / NaiveProxy / OpenFlux), чтобы восстановить на него клиентов!${NC}"
        sleep 2
        return 1
    fi

    target_archive=$(echo "$target_archive" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    if [ -z "$target_archive" ] || [ ! -f "$target_archive" ]; then
        echo -e " ${RED}Ошибка: Файл архива '$target_archive' не найден!${NC}"
        sleep 2
        return 1
    fi

    if ! _is_safe_tar_archive "$target_archive"; then
        echo -e " ${RED}Ошибка: Архив поврежден или содержит небезопасные пути (Path Traversal)!${NC}"
        sleep 3
        return 1
    fi

    if ! tar -tzf "$target_archive" 2>/dev/null | grep -qE "(opt/angum/clients_manifest\.json|opt/angum/clients/|opt/angum/clients_peers\.bak|etc/amnezia/amneziawg/wg0\.conf|opt/angum/naive/users\.conf|opt/angum/openflux_clients/|var/lib/angum-openflux/clients/)"; then
        echo -e " ${RED}Ошибка: Архив не содержит данных клиентов AWG, NaiveProxy или OpenFlux!${NC}"
        sleep 3
        return 1
    fi

    if [ -z "$mode_sel" ]; then
        echo -e "\n Выберите режим восстановления клиентов:"
        echo -e "  ${YELLOW}1.${NC} Полное восстановление клиентов"
        echo -e "  ${YELLOW}2.${NC} Добавить клиентов к текущим"
        echo -e "     ${CYAN}-> Сохраняет текущих клиентов и настройки сервера${NC}"
        echo -e "     ${CYAN}   с их прежними PrivateKey, PresharedKey и Address,${NC}"
        echo -e "     ${CYAN}   но без изменения ключей и порта текущего сервера${NC}"
        echo -e "  ${YELLOW}0)${NC} Отмена"
        read -r -p " Ваш выбор (0-2, Enter - 1): " mode_sel
        case "${mode_sel:-1}" in
            0) return 0 ;;
            1|2) mode_sel="${mode_sel:-1}" ;;
            *) return 0 ;;
        esac
    fi

    local tmp_ext
    tmp_ext=$(mktemp -d "$SESSION_TMP/angum-restore.XXXXXX") || return 1
    if ! tar -xzf "$target_archive" -C "$tmp_ext" --no-same-owner 2>/dev/null; then
        rm -rf "$tmp_ext"
        echo -e "${RED}Ошибка распаковки архива!${NC}"
        return 1
    fi

    load_settings 2>/dev/null || true
    ensure_vpn_gen
    local old_port="$SERVER_PORT"

    if [ "$mode_sel" = "1" ]; then
        systemctl stop awg-quick@wg0 2>/dev/null || true
        delete_all_clients "silent"

        local bak_srv_priv=""
        local cur_server_ip="$SERVER_IP"
        local cur_naive_dom="$NAIVE_DOMAIN"

        if [ -f "$tmp_ext/opt/angum/clients_manifest.json" ]; then
            eval "$(python3 - "$tmp_ext/opt/angum/clients_manifest.json" << 'PY_EOF'
import sys, json, re, shlex
with open(sys.argv[1], "r", encoding="utf-8") as f:
    m = json.load(f)
srv = m.get("server", {})
st = srv.get("settings", {})
priv = srv.get("srv_private_key", "").strip().strip("\"'")
if re.match(r"^[A-Za-z0-9+/]{43}$", priv):
    priv += "="
print(f"bak_srv_priv={shlex.quote(priv)}")
allowed = [
    "VPN_SUBNET", "CLIENT_COUNTER", "SERVER_PORT", "CLIENT_DNS", "HEADER_KEY",
    "RANDOM_TRAILERS", "DISABLE_COOKIES", "JC", "JMIN", "JMAX",
    "S1", "S2", "S3", "S4", "H1", "H2", "H3", "H4",
    "CONTENT_PADDING", "PERSISTENT_KEEPALIVE", "I1", "I2", "I3", "I4", "I5",
    "REKEY_AFTER_TIME", "REKEY_TIMEOUT", "REJECT_AFTER_TIME",
    "KEEPALIVE_TIMEOUT", "MAX_HANDSHAKE_ATTEMPTS"
]
for k in allowed:
    if k in st:
        print(f"{k}={shlex.quote(str(st[k]))}")
if st.get("SERVER_IP"):
    print(f"BAK_SERVER_IP={shlex.quote(str(st['SERVER_IP']))}")
PY_EOF
)"
        elif [ -f "$tmp_ext/opt/angum/server_crypto_passport.conf" ]; then
            local p_line p_key p_val
            while IFS= read -r p_line || [ -n "$p_line" ]; do
                [[ -z "$p_line" || "$p_line" =~ ^[[:space:]]*# || "$p_line" != *=* ]] && continue
                p_key="${p_line%%=*}"
                p_val="${p_line#*=}"
                p_key="${p_key//[[:space:]]/}"
                p_val="${p_val%$'\r'}"
                p_val="${p_val#\"}"
                p_val="${p_val%\"}"
                p_val="${p_val//\\\"/\"}"
                case "$p_key" in
                    BAK_SRV_PRIV_KEY)           bak_srv_priv="$p_val" ;;
                    BAK_SERVER_IP)              BAK_SERVER_IP="$p_val" ;;
                    BAK_VPN_SUBNET)             [ -n "$p_val" ] && VPN_SUBNET="$p_val" ;;
                    BAK_CLIENT_COUNTER)         [ -n "$p_val" ] && CLIENT_COUNTER="$p_val" ;;
                    BAK_SERVER_PORT)            [ -n "$p_val" ] && SERVER_PORT="$p_val" ;;
                    BAK_CLIENT_DNS)             [ -n "$p_val" ] && CLIENT_DNS="$p_val" ;;
                    BAK_HEADER_KEY)             [ -n "$p_val" ] && HEADER_KEY="$p_val" ;;
                    BAK_RANDOM_TRAILERS)        [ -n "$p_val" ] && RANDOM_TRAILERS="$p_val" ;;
                    BAK_DISABLE_COOKIES)        [ -n "$p_val" ] && DISABLE_COOKIES="$p_val" ;;
                    BAK_JC)                     [ -n "$p_val" ] && JC="$p_val" ;;
                    BAK_JMIN)                   [ -n "$p_val" ] && JMIN="$p_val" ;;
                    BAK_JMAX)                   [ -n "$p_val" ] && JMAX="$p_val" ;;
                    BAK_S1)                     [ -n "$p_val" ] && S1="$p_val" ;;
                    BAK_S2)                     [ -n "$p_val" ] && S2="$p_val" ;;
                    BAK_S3)                     [ -n "$p_val" ] && S3="$p_val" ;;
                    BAK_S4)                     [ -n "$p_val" ] && S4="$p_val" ;;
                    BAK_H1)                     [ -n "$p_val" ] && H1="$p_val" ;;
                    BAK_H2)                     [ -n "$p_val" ] && H2="$p_val" ;;
                    BAK_H3)                     [ -n "$p_val" ] && H3="$p_val" ;;
                    BAK_H4)                     [ -n "$p_val" ] && H4="$p_val" ;;
                    BAK_CONTENT_PADDING)        [ -n "$p_val" ] && CONTENT_PADDING="$p_val" ;;
                    BAK_PERSISTENT_KEEPALIVE)   [ -n "$p_val" ] && PERSISTENT_KEEPALIVE="$p_val" ;;
                    BAK_I1)                     I1="$p_val" ;;
                    BAK_I2)                     I2="$p_val" ;;
                    BAK_I3)                     I3="$p_val" ;;
                    BAK_I4)                     I4="$p_val" ;;
                    BAK_I5)                     I5="$p_val" ;;
                    BAK_REKEY_AFTER_TIME)       [ -n "$p_val" ] && REKEY_AFTER_TIME="$p_val" ;;
                    BAK_REKEY_TIMEOUT)          [ -n "$p_val" ] && REKEY_TIMEOUT="$p_val" ;;
                    BAK_REJECT_AFTER_TIME)      [ -n "$p_val" ] && REJECT_AFTER_TIME="$p_val" ;;
                    BAK_KEEPALIVE_TIMEOUT)      [ -n "$p_val" ] && KEEPALIVE_TIMEOUT="$p_val" ;;
                    BAK_MAX_HANDSHAKE_ATTEMPTS) [ -n "$p_val" ] && MAX_HANDSHAKE_ATTEMPTS="$p_val" ;;
                esac
            done < "$tmp_ext/opt/angum/server_crypto_passport.conf"
        elif [ -f "$tmp_ext/opt/angum/settings.conf" ]; then
            if [ -f "$tmp_ext/etc/amnezia/amneziawg/wg0.conf" ]; then
                bak_srv_priv=$(grep -m1 "^[[:space:]]*PrivateKey" "$tmp_ext/etc/amnezia/amneziawg/wg0.conf" | cut -d '=' -f 2- | tr -d ' \t\r\n')
            fi
            cp -f "$tmp_ext/opt/angum/settings.conf" "$SETTINGS_CONF"
            load_settings 2>/dev/null || true
        fi

        [ -n "$cur_server_ip" ] && SERVER_IP="$cur_server_ip"
        [ -z "$SERVER_IP" ] && [ -n "${BAK_SERVER_IP:-}" ] && SERVER_IP="$BAK_SERVER_IP"
        [ -n "$cur_naive_dom" ] && NAIVE_DOMAIN="$cur_naive_dom"

        [[ "$bak_srv_priv" =~ ^[A-Za-z0-9+/]{43}$ ]] && bak_srv_priv="${bak_srv_priv}="
        save_settings
        load_settings 2>/dev/null || true

        if [ -f "$WG_CONF" ] && [ -n "$bak_srv_priv" ]; then
            local tmp_srv_conf
            tmp_srv_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || { rm -rf "$tmp_ext"; return 1; }
            write_server_interface_section "$tmp_srv_conf" "$bak_srv_priv" "$SERVER_PORT" "$HEADER_KEY"
            chmod 600 "$tmp_srv_conf"
            mv -f "$tmp_srv_conf" "$WG_CONF"

            if command -v ufw >/dev/null 2>&1; then
                if [ -n "$old_port" ] && [ "$old_port" != "$SERVER_PORT" ]; then
                    ufw --force delete allow "$old_port/udp" >/dev/null 2>&1 || true
                fi
                ufw allow "$SERVER_PORT/udp" >/dev/null 2>&1 || true
            fi
        fi
    fi

    mkdir -p "$CLIENTS_DIR" "$NAIVE_DIR"
    chmod 700 "$CLIENTS_DIR" "$NAIVE_DIR"

    local restore_stats
    if ! restore_stats=$(python3 - "$tmp_ext" "$WG_CONF" "$CLIENTS_DIR" "$SETTINGS_CONF" "$NAIVE_USERS" "$NAIVE_CADDYFILE" "$mode_sel" "$WORKDIR" << 'PY_EOF'
import sys, os, re, json, glob, zlib, base64, subprocess, tempfile

(tmp_ext, wg_conf, clients_dir, settings_conf,
 naive_users, naive_caddyfile, mode_sel, workdir) = sys.argv[1:9]
sys.path.insert(0, workdir)
from vpn_gen import load_settings_dict, render_client_conf

has_awg_srv = os.path.exists(wg_conf)
has_naive_srv = os.path.exists(naive_caddyfile)

def clean_key(val):
    if not val:
        return ""
    m = re.match(r"^([A-Za-z0-9+/]{43})=?", str(val).strip().strip("\"'"))
    return (m.group(1) + "=") if m else ""

def clean_ip(val):
    if not val:
        return ""
    m = re.search(r"(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})", str(val))
    return m.group(1) if m else ""

def pubkey_from_priv(priv):
    if not priv:
        return ""
    try:
        return subprocess.check_output(["awg", "pubkey"], input=priv, text=True, stderr=subprocess.DEVNULL).strip()
    except Exception:
        return ""

def gen_awg_key(cmd="genkey"):
    try:
        return subprocess.check_output(["awg", cmd], text=True, stderr=subprocess.DEVNULL).strip()
    except Exception:
        return ""

def decode_vpn_uri(uri):
    try:
        s = uri.strip()
        if not s.startswith("vpn://"):
            return {}
        b64 = s[6:].strip()
        b64 += "=" * ((4 - len(b64) % 4) % 4)
        raw = base64.urlsafe_b64decode(b64)
        decomp = zlib.decompress(raw[4:])
        outer = json.loads(decomp.decode("utf-8", errors="ignore"))
        for cont in outer.get("containers", []):
            lc_raw = cont.get("awg", {}).get("last_config", "")
            if lc_raw:
                lc = json.loads(lc_raw)
                return {
                    "priv": clean_key(lc.get("client_priv_key", "")),
                    "psk": clean_key(lc.get("psk_key", "")),
                    "ip": clean_ip(lc.get("client_ip", "")),
                    "config": lc.get("config", "")
                }
    except Exception:
        pass
    return {}

def parse_conf_text(text):
    res = {"ip": "", "priv": "", "pub": "", "psk": "", "allowed": "0.0.0.0/0"}
    in_peer = False
    for raw in text.splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        if s.lower() == "[peer]":
            in_peer = True
            continue
        elif s.startswith("["):
            in_peer = False
            continue
        if "=" not in s:
            continue
        k, v = [x.strip() for x in s.split("=", 1)]
        kl = k.lower()
        if not in_peer:
            if kl == "address" and not res["ip"]:
                res["ip"] = clean_ip(v)
            elif kl == "privatekey" and not res["priv"]:
                res["priv"] = clean_key(v)
        else:
            if kl == "publickey" and not res["pub"]:
                res["pub"] = clean_key(v)
            elif kl == "presharedkey" and not res["psk"]:
                res["psk"] = clean_key(v)
            elif kl == "allowedips":
                res["allowed"] = "0.0.0.0/0" if "::" in v else (v.strip() or "0.0.0.0/0")
    return res

restored_db = {}
def get_rec(name):
    return restored_db.setdefault(name, {
        "has_awg": False, "awg_paused": False,
        "ip": "", "priv": "", "pub": "", "psk": "", "allowed": "0.0.0.0/0",
        "has_naive": False, "naive_paused": False, "naive_pass": ""
    })

# Источник А: clients_manifest.json
manifest_file = os.path.join(tmp_ext, "opt/angum/clients_manifest.json")
if os.path.exists(manifest_file):
    try:
        with open(manifest_file, "r", encoding="utf-8") as f:
            m_data = json.load(f)
        for c_name, c_val in m_data.get("clients", {}).items():
            r = get_rec(c_name)
            r["has_awg"] = bool(c_val.get("has_awg", False))
            r["awg_paused"] = bool(c_val.get("awg_paused", False))
            r["ip"] = clean_ip(c_val.get("address", "")) or r["ip"]
            r["priv"] = clean_key(c_val.get("private_key", "")) or r["priv"]
            r["pub"] = clean_key(c_val.get("public_key", "")) or r["pub"]
            r["psk"] = clean_key(c_val.get("preshared_key", "")) or r["psk"]
            r["allowed"] = c_val.get("allowed_ips", "0.0.0.0/0") or "0.0.0.0/0"
            if c_val.get("has_naive") or c_val.get("naive_password"):
                r["has_naive"] = True
                r["naive_paused"] = bool(c_val.get("naive_paused", False))
                r["naive_pass"] = c_val.get("naive_password", "")
    except Exception:
        pass

# Источник Б: clients_peers.bak (старые архивы) и wg0.conf из архива
for peer_file in (
    os.path.join(tmp_ext, "opt/angum/clients_peers.bak"),
    os.path.join(tmp_ext, "etc/amnezia/amneziawg/wg0.conf")
):
    if os.path.exists(peer_file):
        cur_c = None
        with open(peer_file, "r", encoding="utf-8", errors="ignore") as pf:
            for raw_line in pf:
                s = raw_line.strip()
                if s.startswith("# Client:"):
                    cname = s.split(":", 1)[1].strip()
                    paused = False
                    if cname.endswith("[PAUSED]"):
                        cname = cname[:-8].strip()
                        paused = True
                    if cname:
                        cur_c = cname
                        r = get_rec(cur_c)
                        r["has_awg"] = True
                        if paused:
                            r["awg_paused"] = True
                    continue
                s_clean = s[8:].strip() if s.startswith("#PAUSED#") else s
                if cur_c and "=" in s_clean and not s_clean.startswith("#"):
                    k, v = [x.strip() for x in s_clean.split("=", 1)]
                    kl = k.lower()
                    r = get_rec(cur_c)
                    if kl == "publickey" and not r["pub"]:
                        r["pub"] = clean_key(v)
                    elif kl == "presharedkey" and not r["psk"]:
                        r["psk"] = clean_key(v)
                    elif kl == "allowedips" and not r["ip"]:
                        r["ip"] = clean_ip(v)

# Источник В: opt/angum/clients/*.conf
bak_clients_dir = os.path.join(tmp_ext, "opt/angum/clients")
if os.path.isdir(bak_clients_dir):
    for cf_path in sorted(glob.glob(os.path.join(bak_clients_dir, "*.conf"))):
        c_name = os.path.splitext(os.path.basename(cf_path))[0]
        with open(cf_path, "r", encoding="utf-8", errors="ignore") as cf:
            parsed = parse_conf_text(cf.read())
        r = get_rec(c_name)
        r["has_awg"] = True
        r["priv"] = r["priv"] or parsed["priv"]
        r["psk"] = r["psk"] or parsed["psk"]
        r["ip"] = r["ip"] or parsed["ip"]
        if parsed["allowed"]:
            r["allowed"] = parsed["allowed"]

# Источник Г: clients_export_summary.txt
summary_path = os.path.join(tmp_ext, "opt/angum/clients_export_summary.txt")
if os.path.exists(summary_path):
    cur_c = None
    with open(summary_path, "r", encoding="utf-8", errors="ignore") as sf:
        for line in sf:
            s = line.strip()
            if s.startswith("Клиент:"):
                cur_c = s.split(":", 1)[1].strip()
            elif cur_c and "vpn://" in s:
                v_info = decode_vpn_uri(s[s.find("vpn://"):])
                if v_info:
                    r = get_rec(cur_c)
                    r["has_awg"] = True
                    r["priv"] = r["priv"] or v_info.get("priv", "")
                    r["psk"] = r["psk"] or v_info.get("psk", "")
                    r["ip"] = r["ip"] or v_info.get("ip", "")
                    if v_info.get("config"):
                        p_cfg = parse_conf_text(v_info["config"])
                        r["priv"] = r["priv"] or p_cfg["priv"]
                        r["psk"] = r["psk"] or p_cfg["psk"]
                        r["ip"] = r["ip"] or p_cfg["ip"]

# Источник Д: opt/angum/naive/users.conf
bak_naive_file = os.path.join(tmp_ext, "opt/angum/naive/users.conf")
if os.path.exists(bak_naive_file):
    with open(bak_naive_file, "r", encoding="utf-8", errors="ignore") as nf:
        for line in nf:
            s = line.strip()
            if not s or ":" not in s:
                continue
            u, p = s.split(":", 1)
            paused = False
            if u.startswith("#PAUSED#"):
                u = u[8:]
                paused = True
            if u and not u.startswith("#"):
                r = get_rec(u)
                r["has_naive"] = True
                r["naive_paused"] = paused
                if not r["naive_pass"]:
                    r["naive_pass"] = p.strip()

cfg = load_settings_dict(settings_conf)
vpn_subnet = cfg.get("VPN_SUBNET", "10.90")
m_sub = re.match(r"^(\d+\.\d+)", vpn_subnet)
vpn_subnet = m_sub.group(1) if m_sub else "10.90"
client_counter = int(cfg.get("CLIENT_COUNTER", "0") or 0)

awg_restored = 0
naive_restored = 0

if has_awg_srv:
    srv_priv = ""
    existing_clients = set()
    used_ips = {f"{vpn_subnet}.0.1"}
    wg_lines = []

    with open(wg_conf, "r", encoding="utf-8", errors="ignore") as f:
        cur_c = None
        for raw_line in f:
            wg_lines.append(raw_line.rstrip("\r\n"))
            s = raw_line.strip()
            if s.startswith("# Client:"):
                cname = s.split(":", 1)[1].strip()
                if cname.endswith("[PAUSED]"):
                    cname = cname[:-8].strip()
                cur_c = cname
                existing_clients.add(cname)
                continue
            s_clean = s[8:].strip() if s.startswith("#PAUSED#") else s
            if "=" in s_clean and not s_clean.startswith("#"):
                k, v = [x.strip() for x in s_clean.split("=", 1)]
                kl = k.lower()
                if cur_c is None and kl == "privatekey" and not srv_priv:
                    srv_priv = clean_key(v)
                elif kl == "allowedips":
                    ip_used = clean_ip(v)
                    if ip_used:
                        used_ips.add(ip_used)

    srv_pub = pubkey_from_priv(srv_priv)

    reserved_ips = {}
    for c_name in sorted(restored_db.keys()):
        if c_name in existing_clients or os.path.exists(os.path.join(clients_dir, f"{c_name}.conf")):
            continue
        pref_ip = restored_db[c_name].get("ip", "")
        if pref_ip:
            parts = pref_ip.split(".")
            if len(parts) == 4:
                cand_ip = f"{vpn_subnet}.{parts[2]}.{parts[3]}"
                if cand_ip not in used_ips:
                    used_ips.add(cand_ip)
                    reserved_ips[c_name] = cand_ip
                    idx_calc = (int(parts[2]) * 253) + (int(parts[3]) - 2) + 1
                    if idx_calc > client_counter:
                        client_counter = idx_calc

    def allocate_free_ip():
        global client_counter
        for idx in range(1, 64001):
            c = idx - 1
            cand = f"{vpn_subnet}.{c // 253}.{(c % 253) + 2}"
            if cand not in used_ips:
                used_ips.add(cand)
                if idx > client_counter:
                    client_counter = idx
                return cand
        return ""

    new_peer_lines = []
    for c_name in sorted(restored_db.keys()):
        if c_name in existing_clients or os.path.exists(os.path.join(clients_dir, f"{c_name}.conf")):
            continue
        r = restored_db[c_name]

        c_priv = r["priv"]
        c_pub = pubkey_from_priv(c_priv) or r["pub"]
        c_psk = r["psk"]

        if not c_priv:
            c_priv = gen_awg_key("genkey")
            if not c_pub or mode_sel == "2":
                c_pub = pubkey_from_priv(c_priv)
        if not c_psk:
            c_psk = gen_awg_key("genpsk")

        target_ip = reserved_ips.get(c_name) or allocate_free_ip()
        if not target_ip or not c_pub:
            continue

        is_paused = bool(r["awg_paused"] or r["naive_paused"])
        conf_text = render_client_conf(cfg, target_ip, c_priv, srv_pub, c_psk, r.get("allowed", "0.0.0.0/0"))

        c_conf_path = os.path.join(clients_dir, f"{c_name}.conf")
        fd, tmp_c = tempfile.mkstemp(dir=clients_dir, prefix=f".{c_name}.tmp.")
        with os.fdopen(fd, "w", encoding="utf-8") as cf:
            cf.write(conf_text)
        os.chmod(tmp_c, 0o600)
        os.replace(tmp_c, c_conf_path)

        pfx = "#PAUSED# " if is_paused else ""
        hdr = f"# Client: {c_name} [PAUSED]" if is_paused else f"# Client: {c_name}"
        new_peer_lines.extend([hdr, f"{pfx}[Peer]", f"{pfx}PublicKey = {c_pub}"])
        if c_psk:
            new_peer_lines.append(f"{pfx}PresharedKey = {c_psk}")
        new_peer_lines.extend([f"{pfx}AllowedIPs = {target_ip}/32", ""])
        awg_restored += 1

    if new_peer_lines:
        while wg_lines and wg_lines[-1] == "":
            wg_lines.pop()
        wg_lines.append("")
        wg_lines.extend(new_peer_lines)
        fd, tmp_wg = tempfile.mkstemp(dir=os.path.dirname(wg_conf), prefix=".wg0.tmp.")
        with os.fdopen(fd, "w", encoding="utf-8") as wf:
            wf.write("\n".join(wg_lines) + "\n")
        os.chmod(tmp_wg, 0o600)
        os.replace(tmp_wg, wg_conf)

    if os.path.exists(settings_conf):
        with open(settings_conf, "r", encoding="utf-8", errors="ignore") as sf:
            s_text = sf.read()
        s_text = re.sub(r"^CLIENT_COUNTER=.*$", f"CLIENT_COUNTER={client_counter}", s_text, flags=re.M)
        with open(settings_conf, "w", encoding="utf-8") as sf:
            sf.write(s_text)

if has_naive_srv:
    existing_naive = set()
    naive_lines = []
    if os.path.exists(naive_users):
        with open(naive_users, "r", encoding="utf-8", errors="ignore") as nf:
            for line in nf:
                s = line.strip()
                if not s:
                    continue
                naive_lines.append(s)
                if ":" in s:
                    u = s.split(":", 1)[0]
                    if u.startswith("#PAUSED#"):
                        u = u[8:]
                    if u and not u.startswith("#"):
                        existing_naive.add(u)

    for c_name in sorted(restored_db.keys()):
        if c_name in existing_naive:
            continue
        r = restored_db[c_name]
        n_pass = r["naive_pass"]
        if not n_pass:
            n_pass = base64.urlsafe_b64encode(os.urandom(18)).decode("ascii").replace("-", "").replace("_", "").rstrip("=")[:20]
        is_paused = bool(r["naive_paused"] if r["has_naive"] else r["awg_paused"])
        prefix = "#PAUSED#" if is_paused else ""
        naive_lines.append(f"{prefix}{c_name}:{n_pass}")
        naive_restored += 1

    with open(naive_users, "w", encoding="utf-8") as nf:
        nf.write("\n".join(naive_lines) + ("\n" if naive_lines else ""))
    os.chmod(naive_users, 0o600)

print(f"{awg_restored}|{naive_restored}")
PY_EOF
    ); then
        rm -rf "$tmp_ext"
        echo -e "${RED}Ошибка при восстановлении клиентских конфигураций!${NC}"
        return 1
    fi

    load_settings 2>/dev/null || true

    local awg_cnt=0 naive_cnt=0 of_cnt=0
    IFS='|' read -r awg_cnt naive_cnt <<< "$restore_stats"

    local bak_of_dir=""
    [ -d "$tmp_ext/opt/angum/openflux_clients" ] && bak_of_dir="$tmp_ext/opt/angum/openflux_clients"
    [ -z "$bak_of_dir" ] && [ -d "$tmp_ext/var/lib/angum-openflux/clients" ] && bak_of_dir="$tmp_ext/var/lib/angum-openflux/clients"

    if [ -f "$OPENFLUX_CONF" ] && [ -n "$bak_of_dir" ]; then
        _ensure_openflux_user
        local d_of c_of
        shopt -s nullglob
        for d_of in "$bak_of_dir"/*; do
            [ -f "$d_of/client.conf" ] || continue
            c_of=$(basename "$d_of")
            [[ "$c_of" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
            if [ "$mode_sel" = "2" ] && [ -f "$OPENFLUX_CLIENTS_DIR/$c_of/client.conf" ]; then
                continue
            fi
            rm -rf "$OPENFLUX_CLIENTS_DIR/$c_of"
            cp -a "$d_of" "$OPENFLUX_CLIENTS_DIR/$c_of"
            chown -R "$OPENFLUX_USER:$OPENFLUX_USER" "$OPENFLUX_CLIENTS_DIR/$c_of"
            chmod 700 "$OPENFLUX_CLIENTS_DIR/$c_of"
            chmod 600 "$OPENFLUX_CLIENTS_DIR/$c_of"/* 2>/dev/null || true
            ((of_cnt++))
        done
        shopt -u nullglob
    fi

    if [ -f "$tmp_ext/opt/angum/client_meta.json" ]; then
        (
            flock -w 10 202 || exit 0
            if [ ! -f "$CLIENT_META" ] || [ "$mode_sel" = "1" ]; then
                cp -f "$tmp_ext/opt/angum/client_meta.json" "$CLIENT_META"
                chmod 600 "$CLIENT_META"
            else
                python3 - "$CLIENT_META" "$tmp_ext/opt/angum/client_meta.json" << 'PY_META_MERGE' 2>/dev/null || true
import sys, os, json, tempfile
cur_p, bak_p = sys.argv[1], sys.argv[2]
with open(cur_p, "r", encoding="utf-8") as f:
    cur_d = json.load(f)
with open(bak_p, "r", encoding="utf-8") as f:
    bak_d = json.load(f)
cc = cur_d.setdefault("clients", {})
for k, v in bak_d.get("clients", {}).items():
    if k not in cc:
        cc[k] = v
fd, tmp_p = tempfile.mkstemp(dir=os.path.dirname(cur_p) or ".", prefix=".meta.tmp.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(cur_d, f, indent=2, ensure_ascii=False)
os.chmod(tmp_p, 0o600)
os.replace(tmp_p, cur_p)
PY_META_MERGE
            fi
        ) 202>"${TRAFFIC_LOCK:-/run/angum-traffic.lock}"
    fi

    if [ -f "$tmp_ext/opt/angum/client_traffic.json" ]; then
        (
            flock -w 10 202 || exit 0
            if [ ! -f "$WORKDIR/client_traffic.json" ] || [ "$mode_sel" = "1" ]; then
                cp -f "$tmp_ext/opt/angum/client_traffic.json" "$WORKDIR/client_traffic.json"
                chmod 600 "$WORKDIR/client_traffic.json"
            else
                python3 - "$WORKDIR/client_traffic.json" "$tmp_ext/opt/angum/client_traffic.json" << 'PY_EOF' 2>/dev/null || true
import sys, os, json, tempfile
cur_p, bak_p = sys.argv[1], sys.argv[2]
with open(cur_p, "r", encoding="utf-8") as f:
    cur_db = json.load(f)
with open(bak_p, "r", encoding="utf-8") as f:
    bak_db = json.load(f)
cur_clients = cur_db.setdefault("clients", {})
for k, v in bak_db.get("clients", {}).items():
    if k not in cur_clients:
        cur_clients[k] = v
fd, tmp_p = tempfile.mkstemp(dir=os.path.dirname(cur_p) or ".", prefix=".traffic.tmp.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(cur_db, f, indent=2, ensure_ascii=False)
os.chmod(tmp_p, 0o600)
os.replace(tmp_p, cur_p)
PY_EOF
            fi
        ) 202>"${TRAFFIC_LOCK:-/run/angum-traffic.lock}"
    fi

    rm -rf "$tmp_ext"
    check_file_permissions

    if [ -f "$WG_CONF" ]; then
        if [ "$mode_sel" = "1" ]; then
            systemctl start awg-quick@wg0 2>/dev/null || systemctl restart awg-quick@wg0 2>/dev/null || true
            [ "$skip_sb_reload" != "1" ] && setup_singbox_service >/dev/null 2>&1 || true
        else
            sync_wg_config
        fi
    fi

    if [ -f "$NAIVE_CADDYFILE" ]; then
        rebuild_naive_caddyfile
        reload_or_restart_naive
    fi

    if [ -f "$OPENFLUX_CONF" ] && (( of_cnt > 0 )); then
        [ "$skip_sb_reload" != "1" ] && reload_active_singbox >/dev/null 2>&1 || true
        if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
            local c_of _of_rc_started=0
            while IFS= read -r c_of; do
                [ -z "$c_of" ] && continue
                _of_read_client_conf "$c_of" || continue
                if [ "$OF_C_PAUSED" != "1" ]; then
                    systemctl enable --now "angum-openflux@${c_of}.service" >/dev/null 2>&1 || true
                    _of_rc_started=1
                fi
            done < <(_of_list_clients)
            if [ "$_of_rc_started" -eq 1 ]; then
                sleep 2
                while IFS= read -r c_of; do
                    [ -n "$c_of" ] && systemctl is-active --quiet "angum-openflux@${c_of}.service" 2>/dev/null && \
                        _of_refresh_client_link "$c_of" >/dev/null 2>&1 || true
                done < <(_of_list_clients)
            fi
        fi
    fi

    rebuild_client_subscriptions >/dev/null 2>&1 || true

    invalidate_exit_ip_cache

    echo ""
    if [ "$mode_sel" = "1" ]; then
        echo -e " ${GREEN}Восстановление успешно завершено!${NC}"
        echo -e " ${GREEN}AWG 3.1: ${awg_cnt} шт., NaiveProxy: ${naive_cnt} шт., OpenFlux: ${of_cnt} шт.${NC}"
        echo -e " Все индивидуальные параметры клиентов"
        echo -e " Address, PrivateKey, PresharedKey, ключи сервера,"
        echo -e " маршрутизация и порт: $SERVER_PORT/udp восстановлены."
    else
        echo -e " ${GREEN}Клиенты из резервной копии добавлены к серверу${NC}"
        echo -e " ${GREEN}AWG 3.1: ${awg_cnt} шт., NaiveProxy: ${naive_cnt} шт., OpenFlux: ${of_cnt} шт.${NC}"
        echo -e " ${YELLOW}Примечание: для добавленных в Режиме 2 клиентов AWG 3.1${NC}"
        echo -e " ${YELLOW}выдайте обновленные ссылки vpn:// из п. 2 меню.${NC}"
    fi
}

restore_net_clients_backup() {
    local target_archive="${1:-}"

    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        echo -e " ${RED}Сначала установите сервер (AWG / NaiveProxy / OpenFlux), чтобы восстановить настройки!${NC}"
        sleep 2
        return 1
    fi

    target_archive=$(echo "$target_archive" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    if [ -z "$target_archive" ] || [ ! -f "$target_archive" ]; then
        echo -e " ${RED}Ошибка: Файл архива '$target_archive' не найден!${NC}"
        sleep 2
        return 1
    fi

    if ! _is_safe_tar_archive "$target_archive"; then
        echo -e " ${RED}Ошибка: Архив поврежден или содержит небезопасные пути (Path Traversal)!${NC}"
        sleep 3
        return 1
    fi

    if ! tar -tzf "$target_archive" 2>/dev/null | grep -qE "(opt/angum/net_routing_manifest\.json|opt/angum/sb_domains_sites\.txt|opt/angum/extwg_configs/|opt/angum/warp\.json|opt/angum/settings\.conf)"; then
        echo -e " ${RED}Ошибка: Архив не содержит сетевых настроек Sing-box / туннелей!${NC}"
        sleep 3
        return 1
    fi

    echo -e "\n Выберите режим восстановления:"
    echo -e "  ${YELLOW}1.${NC} Полное восстановление: Сеть, Sing-box, туннели, WG"
    echo -e "     ${CYAN}+ полная замена клиентов и ключей сервера AWG${NC}"
    echo -e "  ${YELLOW}2.${NC} Только сеть, правила Sing-box, туннели и профили WG"
    echo -e "     ${CYAN}(текущие клиенты и ключи сервера останутся нетронутыми)${NC}"
    echo -e "  ${YELLOW}3.${NC} Сеть, Sing-box, туннели, WG"
    echo -e "     + ДОБАВИТЬ клиентов к текущим"
    echo -e "     ${CYAN}(без изменения ключей и порта текущего сервера)${NC}"
    echo -e "  ${YELLOW}0.${NC} Отмена"
    local net_mode
    read -r -p " Ваш выбор (0-3, Enter - 1): " net_mode
    case "${net_mode:-1}" in
        0) return 0 ;;
        1|2|3) net_mode="${net_mode:-1}" ;;
        *) return 0 ;;
    esac

    warn_if_ssh_over_vpn

    load_settings 2>/dev/null || true
    local orig_server_ip="$SERVER_IP"
    local orig_naive_en="$NAIVE_ENABLED"
    local orig_naive_dom="$NAIVE_DOMAIN"
    local orig_naive_port="$NAIVE_PORT"
    local orig_naive_probe="$NAIVE_PROBE_HOST"
    local orig_naive_dmode="$NAIVE_DECOY_MODE"
    local orig_naive_dsrc="$NAIVE_DECOY_SRC"

    if [ "$net_mode" = "1" ]; then
        echo -e "\n ${CYAN}[1/4]${NC} Восстановление клиентов и крипто-паспорта..."
        restore_clients_backup "$target_archive" "1" "1" || return 1
    elif [ "$net_mode" = "3" ]; then
        echo -e "\n ${CYAN}[1/4]${NC} Добавление клиентов из резервной копии..."
        restore_clients_backup "$target_archive" "2" "1" || return 1
    else
        echo -e "\n ${CYAN}[1/4]${NC} Пропуск клиентов (режим только сетевых настроек)..."
    fi

    local tmp_ext
    tmp_ext=$(mktemp -d "$SESSION_TMP/angum-net-restore.XXXXXX") || return 1
    if ! tar -xzf "$target_archive" -C "$tmp_ext" --no-same-owner 2>/dev/null; then
        rm -rf "$tmp_ext"
        echo -e " ${RED}Ошибка распаковки архива!${NC}"
        return 1
    fi

    echo -e " ${CYAN}[2/4]${NC} Восстановление настроек Sing-box, пулов и списка доменов..."
    load_settings 2>/dev/null || true

    local bak_psi_on=0 bak_op_on=0 bak_warp_on=0 bak_pr_on=0 bak_pr2_on=0 bak_wd_on=1 bak_geo_on=1 bak_has_main_pool=0
    eval "$(python3 - "$tmp_ext" << 'PY_EOF'
import sys, os, json, shlex

root = sys.argv[1]
manifest_p = os.path.join(root, "opt/angum/net_routing_manifest.json")
settings_p = os.path.join(root, "opt/angum/settings.conf")

sb_keys = (
    "SB_MAIN_POOL", "SB_SITES_POOL",
    "SB_TUN_STACK", "SB_SITES_PRESETS",
    "SB_URLTEST_INTERVAL", "SB_URLTEST_TOLERANCE",
    "TORRENT_BLOCK", "CLIENT_DNS"
)
tun_keys = ("PSIPHON_COUNTRY", "OPERA_COUNTRY", "WARP_ENABLED", "ACTIVE_EXTWG1_CFG", "ACTIVE_EXTWG2_CFG")

out = {}
psi_on = op_on = warp_on = pr_on = pr2_on = 0
wd_on = 1
geo_on = 1
has_main_pool = 0

if os.path.exists(manifest_p):
    with open(manifest_p, "r", encoding="utf-8") as f:
        m = json.load(f)
    sb = m.get("singbox", {})
    tn = m.get("tunnels", {})
    if "SB_MAIN_POOL" in sb:
        has_main_pool = 1
    for k in sb_keys:
        if k in sb and sb[k] is not None:
            out[k] = str(sb[k])
    for k in tun_keys:
        if k in tn and tn[k] is not None:
            out[k] = str(tn[k])
    psi_on  = 1 if tn.get("psiphon_enabled") else 0
    op_on   = 1 if tn.get("opera_enabled") else 0
    warp_on = 1 if (tn.get("warp_enabled") or str(tn.get("WARP_ENABLED", "")).lower() == "on") else 0
    pr_on   = 1 if tn.get("extwg1_enabled") else 0
    pr2_on  = 1 if tn.get("extwg2_enabled") else 0
    wd_on   = 1 if tn.get("watchdog_enabled", True) else 0
    geo_on  = 1 if tn.get("geo_autoupdate_enabled", True) else 0
elif os.path.exists(settings_p):
    cfg = {}
    with open(settings_p, "r", encoding="utf-8", errors="ignore") as f:
        for line in f:
            s = line.strip()
            if not s or s.startswith("#") or "=" not in s:
                continue
            k, v = s.split("=", 1)
            cfg[k.strip()] = v.strip().strip('"')
    if "SB_MAIN_POOL" in cfg:
        has_main_pool = 1
    for k in sb_keys + tun_keys:
        if k in cfg:
            out[k] = cfg[k]
    psi_on  = 1 if os.path.exists(os.path.join(root, "opt/angum/psiphon/psiphon.config")) else 0
    op_on   = 1 if os.path.exists(os.path.join(root, "opt/angum/opera/opera.conf")) else 0
    warp_on = 1 if (cfg.get("WARP_ENABLED", "").lower() == "on" or os.path.exists(os.path.join(root, "opt/angum/warp.json"))) else 0
    pr_on   = 1 if (os.path.exists(os.path.join(root, "etc/amnezia/amneziawg/extwg1.conf")) or
                    os.path.exists(os.path.join(root, "etc/wireguard/extwg1.conf"))) else 0
    pr2_on  = 1 if (os.path.exists(os.path.join(root, "etc/amnezia/amneziawg/extwg2.conf")) or
                    os.path.exists(os.path.join(root, "etc/wireguard/extwg2.conf"))) else 0
    wd_on   = 1 if os.path.exists(os.path.join(root, "etc/systemd/system/angum-watchdog.timer")) else 0
    geo_on  = 1 if os.path.exists(os.path.join(root, "etc/systemd/system/angum-geo-update.timer")) else 1

for k, v in out.items():
    print(f"{k}={shlex.quote(v)}")
print(f"bak_psi_on={psi_on}")
print(f"bak_op_on={op_on}")
print(f"bak_warp_on={warp_on}")
print(f"bak_pr_on={pr_on}")
print(f"bak_pr2_on={pr2_on}")
print(f"bak_wd_on={wd_on}")
print(f"bak_geo_on={geo_on}")
print(f"bak_has_main_pool={has_main_pool}")
PY_EOF
)"

    if [ "$bak_has_main_pool" -eq 0 ]; then
        SB_MAIN_POOL=""
        SB_SITES_POOL=""
    fi
    _normalize_sb_pools

    [ -n "$orig_server_ip" ] && SERVER_IP="$orig_server_ip"
    NAIVE_ENABLED="$orig_naive_en"
    NAIVE_DOMAIN="$orig_naive_dom"
    NAIVE_PORT="${orig_naive_port:-443}"
    NAIVE_PROBE_HOST="$orig_naive_probe"
    NAIVE_DECOY_MODE="${orig_naive_dmode:-builtin}"
    NAIVE_DECOY_SRC="$orig_naive_dsrc"
    save_settings

    if [ -f "$tmp_ext/opt/angum/sb_domains_sites.txt" ]; then
        cat "$tmp_ext/opt/angum/sb_domains_sites.txt" | write_atomic "$SB_DOM_SITES" 600
    fi

    echo -e " ${CYAN}[3/4]${NC} Восстановление профилей WG, WARP, Psiphon и Opera..."
    mkdir -p "$EXTWG_DIR" && chmod 700 "$EXTWG_DIR"
    local restored_wg_cnt=0
    if [ -d "$tmp_ext/opt/angum/extwg_configs" ]; then
        shopt -s nullglob
        local bak_pfiles=("$tmp_ext/opt/angum/extwg_configs"/*.conf)
        shopt -u nullglob
        if [ ${#bak_pfiles[@]} -gt 0 ]; then
            rm -f "$EXTWG_DIR"/*.conf 2>/dev/null || true
            local pf
            for pf in "${bak_pfiles[@]}"; do
                cp -f "$pf" "$EXTWG_DIR/" 2>/dev/null && chmod 600 "$EXTWG_DIR/$(basename "$pf")" && ((restored_wg_cnt++))
            done
        fi
    fi

    if [ "$bak_pr_on" -eq 1 ] && [ -f "$tmp_ext/etc/amnezia/amneziawg/extwg1.conf" ]; then
        local fb_wg_name="${ACTIVE_EXTWG1_CFG:-restored_wg}"
        if [ ! -f "$EXTWG_DIR/${fb_wg_name}.conf" ]; then
            cp -f "$tmp_ext/etc/amnezia/amneziawg/extwg1.conf" "$EXTWG_DIR/${fb_wg_name}.conf"
            chmod 600 "$EXTWG_DIR/${fb_wg_name}.conf"
            ACTIVE_EXTWG1_CFG="$fb_wg_name"
            ((restored_wg_cnt++))
        fi
    fi
    if [ "$bak_pr2_on" -eq 1 ] && [ -f "$tmp_ext/etc/amnezia/amneziawg/extwg2.conf" ]; then
        local fb_wg2_name="${ACTIVE_EXTWG2_CFG:-restored_wg2}"
        if [ ! -f "$EXTWG_DIR/${fb_wg2_name}.conf" ]; then
            cp -f "$tmp_ext/etc/amnezia/amneziawg/extwg2.conf" "$EXTWG_DIR/${fb_wg2_name}.conf"
            chmod 600 "$EXTWG_DIR/${fb_wg2_name}.conf"
            ACTIVE_EXTWG2_CFG="$fb_wg2_name"
            ((restored_wg_cnt++))
        fi
    fi

    if [ -s "$tmp_ext/opt/angum/warp.json" ]; then
        cp -f "$tmp_ext/opt/angum/warp.json" "$WARP_CONF"
        chmod 600 "$WARP_CONF"
    fi
    if [ -s "$tmp_ext/opt/angum/warp/warpscout-account.json" ]; then
        mkdir -p "$WORKDIR/warp" && chmod 700 "$WORKDIR/warp"
        cp -f "$tmp_ext/opt/angum/warp/warpscout-account.json" "$WARPSCOUT_ACC"
        chmod 600 "$WARPSCOUT_ACC"
    fi
    if [ "$bak_warp_on" -eq 1 ]; then
        [ ! -s "$WARP_CONF" ] && ensure_warp_config "0" || true
        [ -s "$WARP_CONF" ] && WARP_ENABLED="on" || WARP_ENABLED="off"
    else
        WARP_ENABLED="off"
    fi

    if [ "$bak_pr_on" -eq 1 ] && [ -n "${ACTIVE_EXTWG1_CFG:-}" ] && [ -f "$EXTWG_DIR/${ACTIVE_EXTWG1_CFG}.conf" ]; then
        local src_wg="$EXTWG_DIR/${ACTIVE_EXTWG1_CFG}.conf"
        local ep_check
        ep_check=$(grep -m1 -i "^[[:space:]]*Endpoint" "$src_wg" | cut -d'=' -f2- | tr -d ' \t\r\n')
        if [[ "$ep_check" =~ ^\[.*\] ]] || [[ "$ep_check" =~ :.*: ]]; then
            echo -e " ${YELLOW}Предупреждение: профиль WG1 '${ACTIVE_EXTWG1_CFG}' содержит IPv6 Endpoint ($ep_check) — пропущен.${NC}"
            ACTIVE_EXTWG1_CFG=""
        else
            if ! command -v awg-quick >/dev/null 2>&1 || ! modinfo amneziawg >/dev/null 2>&1; then
                install_deps || true
            fi
            mkdir -p "$CONF_DIR" /etc/wireguard && chmod 700 "$CONF_DIR" /etc/wireguard
            render_ext_wg_conf "$src_wg" "$CONF_DIR/extwg1.conf" 112 995 996 angum_extwg1_nat
            ln -sf "$CONF_DIR/extwg1.conf" /etc/wireguard/extwg1.conf 2>/dev/null || true
            systemctl disable --now wg-quick@extwg1 >/dev/null 2>&1 || true
            systemctl enable --now awg-quick@extwg1 >/dev/null 2>&1 || true
            systemctl restart awg-quick@extwg1 >/dev/null 2>&1 || echo -e " ${YELLOW}Предупреждение: не удалось поднять extwg1 (${ACTIVE_EXTWG1_CFG}).${NC}"
        fi
    else
        systemctl disable --now awg-quick@extwg1 >/dev/null 2>&1 || true
        ip link delete extwg1 2>/dev/null || true
        cleanup_routing_rules "extwg1"
        rm -f "$CONF_DIR/extwg1.conf" /etc/wireguard/extwg1.conf
        ACTIVE_EXTWG1_CFG=""
    fi

    if [ "$bak_pr2_on" -eq 1 ] && [ -n "${ACTIVE_EXTWG2_CFG:-}" ] && [ -f "$EXTWG_DIR/${ACTIVE_EXTWG2_CFG}.conf" ]; then
        if [ -n "${ACTIVE_EXTWG1_CFG:-}" ] && [ "$ACTIVE_EXTWG2_CFG" = "$ACTIVE_EXTWG1_CFG" ]; then
            echo -e " ${YELLOW}Предупреждение: профиль WG2 совпадает с WG1 ('${ACTIVE_EXTWG2_CFG}') — пропущен.${NC}"
            ACTIVE_EXTWG2_CFG=""
        else
            local src_wg2="$EXTWG_DIR/${ACTIVE_EXTWG2_CFG}.conf"
            local ep_check2
            ep_check2=$(grep -m1 -i "^[[:space:]]*Endpoint" "$src_wg2" | cut -d'=' -f2- | tr -d ' \t\r\n')
            if [[ "$ep_check2" =~ ^\[.*\] ]] || [[ "$ep_check2" =~ :.*: ]]; then
                echo -e " ${YELLOW}Предупреждение: профиль WG2 '${ACTIVE_EXTWG2_CFG}' содержит IPv6 Endpoint ($ep_check2) — пропущен.${NC}"
                ACTIVE_EXTWG2_CFG=""
            else
                if ! command -v awg-quick >/dev/null 2>&1 || ! modinfo amneziawg >/dev/null 2>&1; then
                    install_deps || true
                fi
                mkdir -p "$CONF_DIR" /etc/wireguard && chmod 700 "$CONF_DIR" /etc/wireguard
                render_ext_wg_conf "$src_wg2" "$CONF_DIR/extwg2.conf" 114 991 992 angum_extwg2_nat
                ln -sf "$CONF_DIR/extwg2.conf" /etc/wireguard/extwg2.conf 2>/dev/null || true
                systemctl disable --now wg-quick@extwg2 >/dev/null 2>&1 || true
                systemctl enable --now awg-quick@extwg2 >/dev/null 2>&1 || true
                systemctl restart awg-quick@extwg2 >/dev/null 2>&1 || echo -e " ${YELLOW}Предупреждение: не удалось поднять extwg2 (${ACTIVE_EXTWG2_CFG}).${NC}"
            fi
        fi
    else
        systemctl disable --now awg-quick@extwg2 >/dev/null 2>&1 || true
        ip link delete extwg2 2>/dev/null || true
        cleanup_routing_rules "extwg2"
        rm -f "$CONF_DIR/extwg2.conf" /etc/wireguard/extwg2.conf
        ACTIVE_EXTWG2_CFG=""
    fi

    save_settings

    mkdir -p "$PSIPHON_DIR" && chmod 700 "$PSIPHON_DIR"
    [ -f "$tmp_ext/opt/angum/psiphon/psiphon.config.bak" ] && cp -f "$tmp_ext/opt/angum/psiphon/psiphon.config.bak" "$PSIPHON_DIR/psiphon.config.bak" && chmod 600 "$PSIPHON_DIR/psiphon.config.bak"
    if [ "$bak_psi_on" -eq 1 ]; then
        [ -f "$tmp_ext/opt/angum/psiphon/psiphon.config" ] && cp -f "$tmp_ext/opt/angum/psiphon/psiphon.config" "$PSIPHON_CONF" && chmod 600 "$PSIPHON_CONF"
        if [ ! -x "$PSIPHON_BIN" ] || [ ! -f "$PSIPHON_CONF" ]; then
            update_psiphon_resources || true
        fi
        if [ -f "$PSIPHON_CONF" ]; then
            apply_psiphon_country_config || true
            systemctl enable --now angum-psiphon.service >/dev/null 2>&1 || true
            systemctl restart angum-psiphon.service >/dev/null 2>&1 || true
        fi
    else
        systemctl disable --now angum-psiphon.service >/dev/null 2>&1 || true
        rm -f "$PSIPHON_SVC" "$PSIPHON_CONF"
    fi

    if [ "$bak_op_on" -eq 1 ]; then
        if download_opera_proxy_bin "0"; then
            apply_opera_config
            systemctl enable --now angum-opera.service >/dev/null 2>&1 || true
            systemctl restart angum-opera.service >/dev/null 2>&1 || true
        fi
    else
        systemctl disable --now angum-opera.service >/dev/null 2>&1 || true
        rm -f "$OPERA_SVC" "$OPERA_CONF"
    fi

    rm -rf "$tmp_ext"

    if [ "$bak_has_main_pool" -eq 0 ] && [ -z "${SB_MAIN_POOL:-}" ]; then
        _fill_missing_main_pool_from_active
    fi

    echo -e " ${CYAN}[4/4]${NC} Применение правил Sing-box, Geo-баз и Watchdog..."
    ensure_sb_geo_resources "0" || true

    local wait_start now_s psi_ok=1 op_ok=1 pr_ok=1 pr2_ok=1
    [ "$bak_psi_on" -eq 1 ] && systemctl is-active --quiet angum-psiphon.service 2>/dev/null && psi_ok=0
    [ "$bak_op_on" -eq 1 ] && systemctl is-active --quiet angum-opera.service 2>/dev/null && op_ok=0
    [ "$bak_pr_on" -eq 1 ] && ip link show extwg1 >/dev/null 2>&1 && pr_ok=0
    [ "$bak_pr2_on" -eq 1 ] && ip link show extwg2 >/dev/null 2>&1 && pr2_ok=0
    if (( psi_ok == 0 || op_ok == 0 || pr_ok == 0 || pr2_ok == 0 )); then
        local op_arg
        op_arg=$(_opera_curl_arg)

        echo -e " Ожидание готовности внешних туннелей перед запуском Sing-box (до 12 сек)..."
        wait_start=$(date +%s)
        while :; do
            [ "$psi_ok" -eq 0 ] && curl -fsSL --socks5-hostname 127.0.0.1:1081 --connect-timeout 2 --max-time 2 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 && psi_ok=1
            # shellcheck disable=SC2086
            [ "$op_ok" -eq 0 ] && curl -fsSL $op_arg --connect-timeout 2 --max-time 2 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 && op_ok=1
            [ "$pr_ok" -eq 0 ] && ping -c 1 -W 1 -I extwg1 8.8.4.4 >/dev/null 2>&1 && pr_ok=1
            [ "$pr2_ok" -eq 0 ] && ping -c 1 -W 1 -I extwg2 8.8.4.4 >/dev/null 2>&1 && pr2_ok=1
            (( psi_ok == 1 && op_ok == 1 && pr_ok == 1 && pr2_ok == 1 )) && break
            now_s=$(date +%s)
            (( now_s - wait_start >= 12 )) && break
            sleep 1
        done
    fi

    setup_singbox_service

    if [ "${WARP_ENABLED:-off}" = "on" ] && [ -s "$WARP_CONF" ]; then
        local w_sec=0
        while (( w_sec < 6 )); do
            curl -fsSL --socks5-hostname 127.0.0.1:10882 --connect-timeout 2 --max-time 2 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 && break
            sleep 1
            ((w_sec++))
        done
    fi

    if [ "$bak_wd_on" -eq 1 ]; then
        setup_ext_watchdog >/dev/null 2>&1 || true
    else
        remove_ext_watchdog
    fi

    if [ "$bak_geo_on" -eq 1 ]; then
        setup_geo_autoupdate >/dev/null 2>&1 || true
    else
        remove_geo_autoupdate
    fi
    rm -f /run/angum-wg-probes.cache 2>/dev/null || true

    invalidate_exit_ip_cache

    echo -e "\n ${GREEN}Сетевые настройки успешно восстановлены!${NC}"
    echo -e " Режим Sing-box:  $(get_active_tunnel_status_str)"
    echo -e " Активный канал:  $(get_current_active_tunnel_info 18)"
    echo -e " Профили WG:      ${YELLOW}${restored_wg_cnt} шт.${NC} (WG1: ${CYAN}${ACTIVE_EXTWG1_CFG:-нет}${NC} | WG2: ${CYAN}${ACTIVE_EXTWG2_CFG:-нет}${NC})"
    echo -e " Cloudflare WARP: ${CYAN}${WARP_ENABLED:-off}${NC}"
    echo -e " Выходной IP:     ${GREEN}$(get_real_exit_ip "1")${NC}"
    local sec_ip
    sec_ip=$(get_secondary_exit_ip "1")
    [ -n "$sec_ip" ] && echo -e " IP сайтов:       ${GREEN}${sec_ip}${NC}"
}

restore_backup() {
    local pre_archive="${1:-}"
    local target_archive="$pre_archive"

    if [ -z "$target_archive" ]; then
        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Восстановление сервера из полной резервной копии"
        echo -e "${CYAN}=========================================================${NC}"

        mkdir -p "$BACKUP_DIR"
        local backups=()
        shopt -s nullglob
        mapfile -t backups < <(_list_backups_sorted "$BACKUP_DIR"/angum-backup-*.tar.gz)
        shopt -u nullglob

        if [ ${#backups[@]} -gt 0 ]; then
            echo -e " Найденные полные резервные копии в"
            echo -e " ${YELLOW}$BACKUP_DIR${NC}:"
            local i=1 b_file
            for b_file in "${backups[@]}"; do
                echo -e " ${YELLOW}$i)${NC} $(basename "$b_file") ($(du -h "$b_file" | awk '{print $1}'))"
                ((i++))
            done
            echo -e " ${YELLOW}M)${NC} Указать произвольный путь к файлу архива (.tar.gz)"
            echo -e " ${YELLOW}0)${NC} Отмена"
            echo -e "${CYAN}=========================================================${NC}"
            local b_choice
            read -r -p " Выберите архив (1-$((i-1)), M или 0): " b_choice
            if [[ "$b_choice" == "0" || -z "$b_choice" ]]; then
                return 0
            elif [[ "$b_choice" =~ ^[mM]$ ]]; then
                read -r -p " Введите полный путь к архиву: " target_archive
            elif [[ "$b_choice" =~ ^[0-9]+$ ]] && [ "$b_choice" -ge 1 ] && [ "$b_choice" -lt "$i" ]; then
                target_archive="${backups[$((b_choice-1))]}"
            else
                echo -e " ${RED}Неверный выбор!${NC}"
                sleep 2
                return 1
            fi
        else
            echo -e " Введите полный путь к архиву резервной копии (.tar.gz)"
            read -r -p " или Enter для отмены: " target_archive
            [ -z "$target_archive" ] && return 0
        fi
    fi

    target_archive=$(echo "$target_archive" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    if [ ! -f "$target_archive" ]; then
        echo -e " ${RED}Ошибка: Файл '$target_archive' не найден!${NC}"
        sleep 2
        return 1
    fi

    if ! _is_safe_tar_archive "$target_archive"; then
        echo -e " ${RED}Ошибка: Архив поврежден или содержит небезопасные пути (Path Traversal)!${NC}"
        sleep 3
        return 1
    fi

    local archive_list
    if ! archive_list=$(tar -tzf "$target_archive" 2>/dev/null) || \
       ! echo "$archive_list" | grep -qE "(etc/amnezia/amneziawg/wg0\.conf|etc/angum-naive/Caddyfile|var/lib/angum-openflux/server\.conf)"; then
        echo -e " ${RED}Ошибка: Архив поврежден или не является полной резервной копией сервера!${NC}"
        sleep 3
        return 1
    fi

    warn_if_ssh_over_vpn
    local confirm
    echo -e " Текущие настройки сервера и клиентов будут"
    read -r -p " полностью заменены данными из архива. Продолжить? (y/n): " confirm
    [[ ! "$confirm" =~ ^[yY]$ ]] && return 0

    local prev_port=""
    if [ -f "$WG_CONF" ]; then
        prev_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    fi
    if [ -z "$prev_port" ] && [ -f "$SETTINGS_CONF" ]; then
        prev_port=$(grep -m1 "^SERVER_PORT=" "$SETTINGS_CONF" | cut -d '=' -f 2- | tr -d ' "\t\r\n')
    fi

    local archive_has_awg=0
    echo "$archive_list" | grep -q "etc/amnezia/amneziawg/wg0\.conf" && archive_has_awg=1

    if [ "$archive_has_awg" -eq 1 ]; then
        if ! check_awg31_support; then
            echo -e " Модуль ядра или утилиты AmneziaWG еще не установлены"
            echo -e "${YELLOW} Запускаем установку зависимостей...${NC}"
            install_deps || return 1
        fi
    else
        ensure_base_deps_for_standalone || return 1
    fi

    systemctl stop awg-quick@wg0 2>/dev/null || true
    systemctl stop awg-quick@extwg1 2>/dev/null || true
    systemctl stop awg-quick@extwg2 2>/dev/null || true
    systemctl stop angum-singbox.service 2>/dev/null || true
    systemctl stop angum-naive.service 2>/dev/null || true
    systemctl stop angum-psiphon.service 2>/dev/null || true
    systemctl stop angum-opera.service 2>/dev/null || true
    local _c_of
    while IFS= read -r _c_of; do
        [ -n "$_c_of" ] && systemctl stop "angum-openflux@${_c_of}.service" 2>/dev/null || true
    done < <(_of_list_clients)

    echo -e " Очистка старых профилей и распаковка резервной копии..."
    rm -rf "$CLIENTS_DIR" "$NAIVE_DIR" "$CONF_DIR" "$NAIVE_CADDY_DIR" "$WORKDIR/warp" "$OPENFLUX_DIR" "$SUBS_DIR" "$NGINX_DECOY_DIR" 2>/dev/null || true
    rm -f /etc/wireguard/extwg1.conf /etc/wireguard/extwg2.conf \
          "$PSIPHON_CONF" "$OPERA_CONF" "$WARP_CONF" \
          "$NGINX_SUBS_INC" "$CLIENT_META" \
          "$WORKDIR/client_traffic.json" "$TRAFFIC_STATE" 2>/dev/null || true

    if ! tar -xzf "$target_archive" -C / --no-same-owner --no-overwrite-dir 2>/dev/null; then
        chmod 755 / /etc /var /opt /usr 2>/dev/null || true
        echo -e "${RED}Ошибка при распаковке архива!${NC}"
        return 1
    fi

    chmod 755 / /etc /var /opt /usr /var/www 2>/dev/null || true
    [ -d "$NGINX_DECOY_DIR" ] && chmod -R 755 "$NGINX_DECOY_DIR" 2>/dev/null || true
    local bak_has_main_pool=0
    grep -q "^SB_MAIN_POOL=" "$SETTINGS_CONF" 2>/dev/null && bak_has_main_pool=1

    if [ -f "$WG_CONF" ]; then
        python3 - "$WG_CONF" "$SETTINGS_CONF" "$CLIENTS_DIR" << 'PY_EOF'
import sys, os, re, glob

wg_conf, settings_conf, clients_dir = sys.argv[1:4]

def clean_key(val):
    if not val:
        return ""
    v = str(val).strip().strip("\"'")
    for sep in ("\\n", "\n", "\r", " ", "\t"):
        if sep in v:
            v = v.split(sep, 1)[0].strip().strip("\"'")
    m = re.match(r"^([A-Za-z0-9+/]{43})=?", v)
    return (m.group(1) + "=") if m else ""

def clean_ip(val):
    if not val:
        return ""
    m = re.search(r"(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})", str(val))
    return m.group(1) if m else ""

iface_map = {}
peers_map = {}
cur_client = None

with open(wg_conf, "r", encoding="utf-8", errors="ignore") as f:
    for raw_line in f:
        s = raw_line.strip()
        if s.startswith("# Client:"):
            cname = s.split(":", 1)[1].strip()
            if cname.endswith("[PAUSED]"):
                cname = cname[:-8].strip()
            cur_client = cname
            peers_map.setdefault(cur_client, {})
            continue
        s_clean = s[8:].strip() if s.startswith("#PAUSED#") else s
        if "=" in s_clean and not s_clean.startswith("#"):
            k, v = [x.strip() for x in s_clean.split("=", 1)]
            kl = k.lower()
            if cur_client is None:
                iface_map[kl] = v
            else:
                if kl == "publickey":
                    peers_map[cur_client]["pub"] = clean_key(v)
                elif kl == "presharedkey":
                    peers_map[cur_client]["psk"] = clean_key(v)
                elif kl == "allowedips":
                    peers_map[cur_client]["ip"] = clean_ip(v)

cfg = {}
if os.path.exists(settings_conf):
    with open(settings_conf, "r", encoding="utf-8", errors="ignore") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            v_clean = v.strip().strip('"')
            cfg[k.strip()] = v_clean

for legacy_k in ("SB_ROUTE_MODE", "SB_MULTI_MODE", "SB_SNIFF"):
    cfg.pop(legacy_k, None)

wg_to_settings = {
    "listenport": "SERVER_PORT",
    "jc": "JC",
    "jmin": "JMIN",
    "jmax": "JMAX",
    "s1": "S1",
    "s2": "S2",
    "s3": "S3",
    "s4": "S4",
    "h1": "H1",
    "h2": "H2",
    "h3": "H3",
    "h4": "H4",
    "headerprotectionkey": "HEADER_KEY",
    "contentpaddingaddition": "CONTENT_PADDING",
    "rekeyaftertime": "REKEY_AFTER_TIME",
    "rekeytimeout": "REKEY_TIMEOUT",
    "rejectaftertime": "REJECT_AFTER_TIME",
    "keepalivetimeout": "KEEPALIVE_TIMEOUT",
    "maxhandshakeattempts": "MAX_HANDSHAKE_ATTEMPTS",
    "randomtrailers": "RANDOM_TRAILERS",
    "disablecookies": "DISABLE_COOKIES"
}

for wk, sk in wg_to_settings.items():
    if wk in iface_map and iface_map[wk]:
        val = iface_map[wk]
        if wk == "headerprotectionkey":
            val = clean_key(val)
        cfg[sk] = val

for idx in range(1, 6):
    cfg[f"I{idx}"] = iface_map.get(f"i{idx}", "").strip()

if "address" in iface_map:
    m_sub = re.match(r"^(\d+\.\d+)\.", iface_map["address"].strip())
    if m_sub:
        cfg["VPN_SUBNET"] = m_sub.group(1)

quoted_keys = {
    "CLIENT_DNS", "H1", "H2", "H3", "H4", "CONTENT_PADDING", "PERSISTENT_KEEPALIVE",
    "I1", "I2", "I3", "I4", "I5", "REKEY_AFTER_TIME", "REKEY_TIMEOUT",
    "REJECT_AFTER_TIME", "KEEPALIVE_TIMEOUT", "MAX_HANDSHAKE_ATTEMPTS",
    "PSIPHON_COUNTRY", "OPERA_COUNTRY", "TORRENT_BLOCK",
    "ACTIVE_EXTWG1_CFG", "ACTIVE_EXTWG2_CFG", "WARP_ENABLED",
    "NAIVE_ENABLED", "NAIVE_DOMAIN", "NAIVE_PORT", "NAIVE_PROBE_HOST",
    "NAIVE_DECOY_MODE", "NAIVE_DECOY_SRC", "SB_TUN_STACK",
    "SB_SITES_PRESETS", "SB_URLTEST_INTERVAL", "SB_URLTEST_TOLERANCE",
    "SB_MAIN_POOL", "SB_SITES_POOL",
    "OPENFLUX_ENABLED", "OPENFLUX_TRANSPORT", "OPENFLUX_URL", "OPENFLUX_ONEME_TOKEN",
    "OPENFLUX_ONEME_UID", "OPENFLUX_COOKIES_FILE", "OPENFLUX_ROUTE_MODE"
}

with open(settings_conf, "w", encoding="utf-8") as sf:
    for k, v in cfg.items():
        if k in quoted_keys:
            sf.write(f'{k}="{v}"\n')
        else:
            sf.write(f'{k}={v}\n')
os.chmod(settings_conf, 0o600)

if peers_map and os.path.isdir(clients_dir):
    for cf_path in glob.glob(os.path.join(clients_dir, "*.conf")):
        c_name = os.path.splitext(os.path.basename(cf_path))[0]
        if c_name not in peers_map:
            try:
                os.remove(cf_path)
            except Exception:
                pass
PY_EOF
    fi

    [ -f "$WG_CONF" ] && ensure_vpn_gen "force"
    check_file_permissions
    load_settings 2>/dev/null || true
    _normalize_sb_pools
    apply_sysctl_tuning

    # Приводим секцию [Interface] в wg0.conf к актуальному Kill Switch (wg0 -> sb0)
    if [ -f "$WG_CONF" ] && { grep -q "masquerade" "$WG_CONF" 2>/dev/null || ! grep -q 'oifname .*sb0.* accept' "$WG_CONF" 2>/dev/null; }; then
        local bak_srv_priv bak_hpk bak_port bak_peers tmp_wg_mig
        bak_srv_priv=$(grep -m1 "^[[:space:]]*PrivateKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
        bak_hpk=$(grep -m1 "^[[:space:]]*HeaderProtectionKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
        bak_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
        bak_peers=$(awk '/^# Client:|^\[Peer\]|^#PAUSED# \[Peer\]/{flag=1} flag{print}' "$WG_CONF")
        if [ -n "$bak_srv_priv" ]; then
            tmp_wg_mig=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX")
            write_server_interface_section "$tmp_wg_mig" "$bak_srv_priv" "${bak_port:-$SERVER_PORT}" "${bak_hpk:-$HEADER_KEY}"
            [ -n "$bak_peers" ] && printf '%s\n' "$bak_peers" >> "$tmp_wg_mig"
            chmod 600 "$tmp_wg_mig"
            mv -f "$tmp_wg_mig" "$WG_CONF"
        fi
    fi

    local current_ip
    current_ip=$(curl -s --connect-timeout 3 --max-time 5 --ipv4 https://api.ipify.org 2>/dev/null || curl -s --connect-timeout 3 --max-time 5 --ipv4 https://ifconfig.me 2>/dev/null)

    if [ -f "$WG_CONF" ] && [ -n "$current_ip" ] && [ -n "$SERVER_IP" ] && [ "$current_ip" != "$SERVER_IP" ]; then
        echo -e "${YELLOW}Обнаружена смена внешнего IP-адреса сервера!${NC}"
        echo -e "Адрес в бэкапе: ${CYAN}$SERVER_IP${NC} | Текущий IP VPS: ${GREEN}$current_ip${NC}"
        local upd_ip_ans
        echo -e " Обновить адрес (Endpoint) во всех клиентских конфигах"
        read -r -p " на $current_ip? (y/n, Enter - y): " upd_ip_ans
        if [[ -z "$upd_ip_ans" || "$upd_ip_ans" =~ ^[yY]$ ]]; then
            SERVER_IP="$current_ip"
            save_settings
            echo -e "${GREEN}Адрес сервера обновлен на ${SERVER_IP}.${NC}"
        fi
    fi

    if [ -f "$WG_CONF" ]; then
        save_settings
        update_all_clients_obfuscation >/dev/null 2>&1 || true
    fi

    if [ -f "$CONF_DIR/extwg1.conf" ]; then
        mkdir -p /etc/wireguard && chmod 700 /etc/wireguard
        ln -sf "$CONF_DIR/extwg1.conf" /etc/wireguard/extwg1.conf 2>/dev/null || true
        systemctl enable --now awg-quick@extwg1 2>/dev/null || true
        systemctl restart awg-quick@extwg1 2>/dev/null || true
    else
        systemctl disable --now awg-quick@extwg1 2>/dev/null || true
        ip link delete extwg1 2>/dev/null || true
        cleanup_routing_rules "extwg1"
    fi

    if [ -f "$CONF_DIR/extwg2.conf" ]; then
        mkdir -p /etc/wireguard && chmod 700 /etc/wireguard
        ln -sf "$CONF_DIR/extwg2.conf" /etc/wireguard/extwg2.conf 2>/dev/null || true
        systemctl enable --now awg-quick@extwg2 2>/dev/null || true
        systemctl restart awg-quick@extwg2 2>/dev/null || true
    else
        systemctl disable --now awg-quick@extwg2 2>/dev/null || true
        ip link delete extwg2 2>/dev/null || true
        cleanup_routing_rules "extwg2"
    fi

    if [ "${WARP_ENABLED:-off}" = "on" ] && [ ! -s "$WARP_CONF" ]; then
        ensure_warp_config "0" >/dev/null 2>&1 || true
    fi

    if [ -f "$PSIPHON_CONF" ]; then
        [ ! -x "$PSIPHON_BIN" ] && update_psiphon_resources
        apply_psiphon_country_config
        systemctl enable --now angum-psiphon.service 2>/dev/null || true
        systemctl restart angum-psiphon.service 2>/dev/null || true
    else
        systemctl disable --now angum-psiphon.service 2>/dev/null || true
    fi

    if [ -f "$OPERA_CONF" ]; then
        download_opera_proxy_bin "0"
        apply_opera_config
        systemctl enable --now angum-opera.service 2>/dev/null || true
        systemctl restart angum-opera.service 2>/dev/null || true
    else
        systemctl disable --now angum-opera.service 2>/dev/null || true
    fi

    if [ -f "$WG_CONF" ]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable --now awg-quick@wg0 >> "$LOG_FILE" 2>&1
        systemctl restart awg-quick@wg0 2>/dev/null
    fi

    if [ -f "$OPENFLUX_CONF" ]; then
        _ensure_openflux_user
        ensure_openflux_bin "0" >/dev/null 2>&1 || true
        rebuild_openflux_template >/dev/null 2>&1 || true
    fi

    setup_traffic_accounting "1"
    if [ "$bak_has_main_pool" -eq 0 ] && [ -z "${SB_MAIN_POOL:-}" ]; then
        _fill_missing_main_pool_from_active
    fi
    setup_singbox_service
    setup_ext_watchdog >/dev/null 2>&1 || true

    if command -v ufw >/dev/null 2>&1; then
        _ensure_ufw_ssh_ports_allowed
        if [ -f "$WG_CONF" ]; then
            if [ -n "$prev_port" ] && [ "$prev_port" != "$SERVER_PORT" ]; then
                ufw --force delete allow "$prev_port/udp" >> "$LOG_FILE" 2>&1 || true
            fi
            ufw allow "$SERVER_PORT/udp" >> "$LOG_FILE" 2>&1
            ufw allow in on wg0 to any port 10880 proto tcp >> "$LOG_FILE" 2>&1 || true
            ufw allow in on sb0 >> "$LOG_FILE" 2>&1 || true
            ufw route allow in on wg0 out on sb0 >> "$LOG_FILE" 2>&1 || true
            ufw route allow in on sb0 out on wg0 >> "$LOG_FILE" 2>&1 || true
        fi
        ufw --force enable >> "$LOG_FILE" 2>&1 || true
        ufw reload >> "$LOG_FILE" 2>&1 || true
    fi

    if [ "${NAIVE_ENABLED:-off}" = "on" ] || [ -f "$NAIVE_CADDYFILE" ]; then
        deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
        ensure_caddy_naive_bin "0" >/dev/null 2>&1 || true
        rebuild_naive_caddyfile
        if command -v ufw >/dev/null 2>&1; then
            ufw allow 80/tcp >> "$LOG_FILE" 2>&1 || true
            ufw allow "${NAIVE_PORT:-443}/tcp" >> "$LOG_FILE" 2>&1 || true
        fi
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable --now angum-naive.service >> "$LOG_FILE" 2>&1 || true
        systemctl restart angum-naive.service 2>/dev/null || true
    fi

    if [ -f "$OPENFLUX_CONF" ]; then
        local _c_of _of_started=0
        while IFS= read -r _c_of; do
            [ -z "$_c_of" ] && continue
            chown -R "$OPENFLUX_USER:$OPENFLUX_USER" "$OPENFLUX_CLIENTS_DIR/$_c_of" 2>/dev/null || true
            chmod 700 "$OPENFLUX_CLIENTS_DIR/$_c_of" 2>/dev/null || true
            chmod 600 "$OPENFLUX_CLIENTS_DIR/$_c_of"/* 2>/dev/null || true
            _of_read_client_conf "$_c_of" || continue
            if [ "${OPENFLUX_ENABLED:-off}" = "on" ] && [ "$OF_C_PAUSED" != "1" ]; then
                systemctl enable --now "angum-openflux@${_c_of}.service" >> "$LOG_FILE" 2>&1 || true
                systemctl restart "angum-openflux@${_c_of}.service" 2>/dev/null || true
                _of_started=1
            else
                systemctl disable --now "angum-openflux@${_c_of}.service" >/dev/null 2>&1 || true
            fi
        done < <(_of_list_clients)
        if [ "$_of_started" -eq 1 ]; then
            sleep 2
            while IFS= read -r _c_of; do
                [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" 2>/dev/null && \
                    _of_refresh_client_link "$_c_of" >/dev/null 2>&1 || true
            done < <(_of_list_clients)
        fi
    fi

    # Финальная пересборка подписок (учитывает обновлённые ссылки OpenFlux, SVG QR-коды и чистит старый singbox.json)
    rebuild_client_subscriptions >/dev/null 2>&1 || true

    invalidate_exit_ip_cache

    local restore_ok=1
    [ -f "$WG_CONF" ] && ! systemctl is-active --quiet awg-quick@wg0 && restore_ok=0
    [ -f "$NAIVE_CADDYFILE" ] && ! systemctl is-active --quiet angum-naive.service && restore_ok=0
    if [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
        local _c_chk
        while IFS= read -r _c_chk; do
            [ -z "$_c_chk" ] && continue
            _of_read_client_conf "$_c_chk" || continue
            [ "$OF_C_PAUSED" != "1" ] && ! systemctl is-active --quiet "angum-openflux@${_c_chk}.service" && restore_ok=0
        done < <(_of_list_clients)
    fi
    ! systemctl is-active --quiet angum-singbox.service && restore_ok=0

    if [ "$restore_ok" -eq 1 ]; then
        echo -e "${GREEN} Сервер успешно восстановлен,${NC}"
        echo -e "${GREEN} Клиенты синхронизированы и запущены!${NC}"
    else
        echo -e "${RED} Ошибка при запуске одной из служб после восстановления!${NC}"
        echo -e "${RED} Проверьте диагностику.${NC}"
    fi
}

run_speedtest_menu() {
    load_settings 2>/dev/null || true
    clear
    local WAN_IF
    WAN_IF=$(get_wan_interface)
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Замер скорости (Direct и Все активные внешние туннели)"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Интерфейс:    ${YELLOW}${WAN_IF}${NC}"
    echo -e " Туннель:      $(get_current_active_tunnel_info 15)"
    echo -e " IP выхода:    ${GREEN}$(get_real_exit_ip "0")${NC}"
    local sec_ip_line
    sec_ip_line=$(get_secondary_exit_ip "0")
    [ -n "$sec_ip_line" ] && echo -e " IP сайтов:    ${GREEN}${sec_ip_line}${NC}"
    echo -e "${CYAN}=========================================================${NC}"
    echo " 1. Проверить скорость Direct (напрямую с VPS)"
    echo " 2. Проверить скорость через ВСЕ активные внешние туннели"
    echo " 3. Полный тест подряд (Direct + Все активные туннели)"
    echo " 0. Назад в главное меню"
    echo -e "${CYAN}=========================================================${NC}"

    local st_choice
    read -r -p "Выберите режим (0-3, Enter - 2): " st_choice
    case "${st_choice:-2}" in
        0) return ;;
        1) run_single_speedtest "direct" ;;
        2) run_single_speedtest "tunnel" ;;
        3)
            run_single_speedtest "direct"
            run_single_speedtest "tunnel"
            ;;
        *) return ;;
    esac
    echo ""
    read -r -p " Нажмите Enter для возврата..."
}

_measure_curl_target_speed() {
    local title="$1"
    local curl_args="$2"

    echo -e "\n${YELLOW} Замер канала: ${title}${NC}"
    local out_ip="" cc="??"
    # shellcheck disable=SC2086
    out_ip=$(curl -s $curl_args --connect-timeout 4 --max-time 5 --ipv4 https://api.ipify.org 2>/dev/null || \
             curl -s $curl_args --connect-timeout 4 --max-time 5 --ipv4 https://ifconfig.me 2>/dev/null || true)
    if [[ "$out_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        cc=$(get_ip_country_code "$out_ip")
        echo -e " Выходной IP:      ${GREEN}${out_ip} (${cc})${NC}"
    else
        echo -e " Выходной IP:      ${RED}Нет ответа через канал${NC}"
        return 1
    fi

    local lat_ms=""
    # shellcheck disable=SC2086
    lat_ms=$(LC_ALL=C curl -s $curl_args -o /dev/null -w "%{http_code} %{time_starttransfer}" --connect-timeout 5 --max-time 8 "http://www.gstatic.com/generate_204" 2>/dev/null | LC_ALL=C awk '$1 ~ /^[0-9]+$/ && ($1 + 0) >= 200 && ($1 + 0) < 400 {printf "%.0f ms", $2 * 1000}')
    if [ -n "$lat_ms" ]; then
        echo -e " Пинг (RTT):       ${GREEN}${lat_ms}${NC}"
    else
        echo -e " Пинг (RTT):       ${RED}Таймаут${NC}"
    fi

    echo " Замер скорости скачивания (до 15 сек), подождите..."
    local test_urls=(
        "https://cachefly.cachefly.net/20mb.test"
        "https://proof.ovh.net/files/10Mb.dat"
        "https://speed.cloudflare.com/__down?bytes=25000000"
        "http://speedtest.tele2.net/10MB.zip"
    )
    local dl_mbps="0.00" u res_line
    for u in "${test_urls[@]}"; do
        # shellcheck disable=SC2086
        res_line=$(LC_ALL=C curl -sL -A "Mozilla/5.0" $curl_args --connect-timeout 6 --max-time 15 -o /dev/null -w "%{http_code} %{size_download} %{speed_download}" "$u" 2>/dev/null || true)
        dl_mbps=$(echo "$res_line" | LC_ALL=C awk '$1 == 200 && $2 > 500000 {printf "%.2f", ($3 * 8) / 1000000}')
        if [ -n "$dl_mbps" ] && [ "$dl_mbps" != "0.00" ]; then
            break
        fi
    done
    echo -e " Скорость ↓:       ${GREEN}${dl_mbps:-0.00} Мбит/с (Mbps)${NC}"
}

run_single_speedtest() {
    local mode="$1"
    load_settings 2>/dev/null || true
    local wan_if
    wan_if=$(get_wan_interface)

    if [ "$mode" = "direct" ]; then
        echo -e "\n${YELLOW}>>> Замер в режиме Direct (интерфейс: ${wan_if})...${NC}"
        local direct_ip
        direct_ip=$(curl -s --interface "$wan_if" --connect-timeout 3 --max-time 4 --ipv4 https://api.ipify.org 2>/dev/null || echo "Н/Д")
        echo -e " Прямой IP VPS: ${GREEN}${direct_ip}${NC}"

        if ensure_speedtest_cli "0"; then
            if /usr/local/bin/speedtest --accept-license --accept-gdpr --interface="$wan_if"; then
                return 0
            fi
        fi

        _measure_curl_target_speed "Direct (${wan_if})" "--interface ${wan_if}"
    else
        local tested_any=0

        if [ "${WARP_ENABLED:-off}" = "on" ] && [ -s "$WARP_CONF" ] && ss -tln 2>/dev/null | grep -q "127.0.0.1:10882"; then
            tested_any=1
            _measure_curl_target_speed "Туннель Cloudflare WARP (Sing-box WG | 127.0.0.1:10882)" "--socks5-hostname 127.0.0.1:10882" || true
        fi

        if systemctl is-active --quiet angum-psiphon.service 2>/dev/null; then
            tested_any=1
            _measure_curl_target_speed "Туннель Psiphon VPN (127.0.0.1:1081 | ${PSIPHON_COUNTRY:-CZ})" "--socks5-hostname 127.0.0.1:1081" || true
        fi

        if systemctl is-active --quiet angum-opera.service 2>/dev/null; then
            tested_any=1
            local op_arg
            op_arg=$(_opera_curl_arg)
            _measure_curl_target_speed "Туннель Opera Proxy (127.0.0.1:18080 | ${OPERA_COUNTRY:-EU})" "$op_arg" || true
        fi

        if ip link show extwg1 >/dev/null 2>&1; then
            tested_any=1
            _measure_curl_target_speed "Туннель Внешний WG1 (extwg1 | ${ACTIVE_EXTWG1_CFG:-wg1})" "--interface extwg1" || true
        fi

        if ip link show extwg2 >/dev/null 2>&1; then
            tested_any=1
            _measure_curl_target_speed "Туннель Внешний WG2 (extwg2 | ${ACTIVE_EXTWG2_CFG:-wg2})" "--interface extwg2" || true
        fi

        if [ "$tested_any" -eq 0 ]; then
            echo -e "\n ${YELLOW}Внимание: Ни один внешний туннель сейчас не активен.${NC}"
            if ss -tln 2>/dev/null | grep -q "127.0.0.1:10881"; then
                _measure_curl_target_speed "Маршрутизатор Sing-box (Direct)" "--socks5-hostname 127.0.0.1:10881" || true
            fi
        fi
    fi
}

external_resources_menu() {
    while true; do
        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Проверка и обновление всех внешних компонентов сервера"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " ${YELLOW}Опрос репозиториев Ubuntu APT, PPA и GitHub...${NC}\n"

        local tmp_upd
        tmp_upd=$(mktemp -d "$SESSION_TMP/upd.XXXXXX")
        ( get_latest_angum_release_tag > "$tmp_upd/angum" ) &
        ( apt_safe update -q >/dev/null 2>&1 || true ) &
        ( git ls-remote "https://github.com/klzgrad/forwardproxy.git" refs/heads/naive 2>/dev/null | awk '{print substr($1,1,7)}' | head -n1 > "$tmp_upd/naive" ) &
        ( get_remote_github_tag "Alexey71/opera-proxy" > "$tmp_upd/opera" ) &
        ( get_remote_git_sha "https://github.com/Psiphon-Labs/psiphon-tunnel-core-binaries.git" > "$tmp_upd/psi" ) &
        ( get_remote_github_tag "SagerNet/sing-box" > "$tmp_upd/sb" ) &
        ( get_remote_github_tag "vernette/warpscout" > "$tmp_upd/warpscout" ) &
        (
            of_r=$(get_remote_github_tag "p1neappleXpress/OpenFlux")
            [ -z "$of_r" ] && of_r=$(get_remote_git_sha "https://github.com/p1neappleXpress/OpenFlux.git")
            echo "$of_r" > "$tmp_upd/openflux"
        ) &
        wait

        # 0. Angum (сам скрипт управления и встроенная заглушка)
        local loc_angum="${ANGUM_VERSION}" rem_angum st_angum prev_angum_rel=""
        rem_angum=$(< "$tmp_upd/angum")
        if [[ "$ANGUM_REPO" == *"YOUR_GITHUB_USER"* ]] || [ -z "$ANGUM_REPO" ]; then
            rem_angum="репозиторий не задан"
            st_angum="${YELLOW}[Укажите ANGUM_REPO]${NC}"
        elif [ -z "$rem_angum" ]; then
            rem_angum="недоступен"
            st_angum="${YELLOW}[Нет связи с GitHub]${NC}"
        elif [ "$loc_angum" = "$rem_angum" ]; then
            st_angum="${GREEN}[Актуально]${NC}"
        else
            st_angum="${YELLOW}[Доступно обновление]${NC}"
        fi
        prev_angum_rel=$(get_angum_previous_release 2>/dev/null || true)

        # 1. AWG Kernel Module (APT PPA)
        local loc_kmod rem_kmod st_kmod
        loc_kmod=$(dpkg-query -W -f='${Version}' amneziawg-dkms 2>/dev/null || echo "не установлен")
        rem_kmod=$(apt-cache policy amneziawg-dkms 2>/dev/null | awk '/Candidate:/ {print $2}')
        [[ -z "$rem_kmod" || "$rem_kmod" == "(none)" ]] && rem_kmod="$loc_kmod"
        if [ "$loc_kmod" = "не установлен" ]; then
            st_kmod="${CYAN}[Не установлен]${NC}"
        elif [ "$loc_kmod" = "$rem_kmod" ]; then
            st_kmod="${GREEN}[Актуально]${NC}"
        else
            st_kmod="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 2. AWG Tools (APT PPA)
        local loc_tools rem_tools st_tools
        loc_tools=$(dpkg-query -W -f='${Version}' amneziawg-tools 2>/dev/null || echo "не установлен")
        rem_tools=$(apt-cache policy amneziawg-tools 2>/dev/null | awk '/Candidate:/ {print $2}')
        [[ -z "$rem_tools" || "$rem_tools" == "(none)" ]] && rem_tools="$loc_tools"
        if [ "$loc_tools" = "не установлен" ]; then
            st_tools="${CYAN}[Не установлен]${NC}"
        elif [ "$loc_tools" = "$rem_tools" ]; then
            st_tools="${GREEN}[Актуально]${NC}"
        else
            st_tools="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 3. NaiveProxy (angum-naive / klzgrad ветка naive)
        local loc_naive rem_naive st_naive
        if [ -x "$NAIVE_BIN" ]; then
            loc_naive=$(get_resource_version "NAIVE_SRV_VER" "")
            [ -z "$loc_naive" ] && loc_naive="установлен"
        else
            loc_naive="не скачан"
        fi
        rem_naive=$(< "$tmp_upd/naive")
        rem_naive="${rem_naive:-недоступен}"
        if [ "$loc_naive" = "$rem_naive" ]; then
            st_naive="${GREEN}[Актуально]${NC}"
        elif [ "$loc_naive" = "не скачан" ]; then
            st_naive="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_naive" = "недоступен" ]; then
            st_naive="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_naive="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 4. OpenFlux (p1neappleXpress/OpenFlux)
        local loc_of rem_of st_of
        if [ -x "$OPENFLUX_BIN" ]; then
            loc_of=$(get_resource_version "OPENFLUX_VER" "")
            [ -z "$loc_of" ] && loc_of="установлен"
        else
            loc_of="не скачан"
        fi
        rem_of=$(< "$tmp_upd/openflux")
        rem_of="${rem_of:-недоступен}"
        if [ "$loc_of" = "$rem_of" ]; then
            st_of="${GREEN}[Актуально]${NC}"
        elif [ "$loc_of" = "не скачан" ]; then
            st_of="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_of" = "недоступен" ]; then
            st_of="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_of="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 5. Opera Proxy (Alexey71/opera-proxy)
        local loc_opera rem_opera st_opera
        if [ -x "$OPERA_BIN" ]; then
            loc_opera=$(get_resource_version "OPERA_VER" "")
            [ -z "$loc_opera" ] && loc_opera=$("$OPERA_BIN" -version 2>&1 | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || echo "установлен")
        else
            loc_opera="не скачан"
        fi
        rem_opera=$(< "$tmp_upd/opera")
        rem_opera="${rem_opera:-недоступен}"
        if [ "$loc_opera" = "$rem_opera" ]; then
            st_opera="${GREEN}[Актуально]${NC}"
        elif [ "$loc_opera" = "не скачан" ]; then
            st_opera="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_opera" = "недоступен" ]; then
            st_opera="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_opera="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 6. Psiphon Tunnel Core + psiphon.config
        local loc_psi rem_psi st_psi
        if [ -x "$PSIPHON_BIN" ]; then
            loc_psi=$(get_resource_version "PSIPHON_SHA" "скачан")
        else
            loc_psi="не скачан"
        fi
        rem_psi=$(< "$tmp_upd/psi")
        rem_psi="${rem_psi:-недоступен}"
        if [ "$loc_psi" = "$rem_psi" ]; then
            st_psi="${GREEN}[Актуально]${NC}"
        elif [ "$loc_psi" = "не скачан" ]; then
            st_psi="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_psi" = "недоступен" ]; then
            st_psi="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_psi="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 7. sing-box (SagerNet)
        local loc_sb rem_sb st_sb
        if [ -x "$SINGBOX_BIN" ]; then
            loc_sb=$(get_resource_version "SINGBOX_VER" "")
            [ -z "$loc_sb" ] && loc_sb=$("$SINGBOX_BIN" version 2>/dev/null | awk '/sing-box version/ {print "v"$3}' | head -n1 || echo "скачан")
        else
            loc_sb="не скачан"
        fi
        rem_sb=$(< "$tmp_upd/sb")
        rem_sb="${rem_sb:-недоступен}"
        if [ "$loc_sb" = "$rem_sb" ]; then
            st_sb="${GREEN}[Актуально]${NC}"
        elif [ "$loc_sb" = "не скачан" ]; then
            st_sb="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_sb" = "недоступен" ]; then
            st_sb="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_sb="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 8. warpscout (vernette/warpscout)
        local loc_ws rem_ws st_ws
        if [ -x "$WARPSCOUT_BIN" ]; then
            loc_ws=$(get_resource_version "WARPSCOUT_VER" "скачан")
        else
            loc_ws="не скачан"
        fi
        rem_ws=$(< "$tmp_upd/warpscout")
        rem_ws="${rem_ws:-недоступен}"
        if [ "$loc_ws" = "$rem_ws" ]; then
            st_ws="${GREEN}[Актуально]${NC}"
        elif [ "$loc_ws" = "не скачан" ]; then
            st_ws="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_ws" = "недоступен" ]; then
            st_ws="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_ws="${YELLOW}[Доступно обновление]${NC}"
        fi
        rm -rf "$tmp_upd"

        # 9. Speedtest CLI (Ookla)
        local loc_spd rem_spd="1.2.0" st_spd
        if [ -x "/usr/local/bin/speedtest" ]; then
            loc_spd=$(/usr/local/bin/speedtest --version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
            loc_spd="${loc_spd:-1.2.0}"
            if [ "$loc_spd" = "$rem_spd" ]; then
                st_spd="${GREEN}[Актуально]${NC}"
            else
                st_spd="${YELLOW}[Доступно обновление]${NC}"
            fi
        else
            loc_spd="не установлен"
            st_spd="${CYAN}[Не установлен]${NC}"
        fi

        # 10. Системные пакеты Ubuntu (APT)
        local upg_count st_apt cur_k latest_k
        cur_k=$(uname -r)
        latest_k=$(find /boot -maxdepth 1 -name "vmlinuz-*" 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -n 1)
        latest_k="${latest_k:-$cur_k}"
        upg_count=$(apt list --upgradable 2>/dev/null | awk 'NR>1 && /\// {c++} END {print c+0}')
        if [ "${upg_count:-0}" -eq 0 ]; then
            st_apt="${GREEN}[Актуально]${NC}"
        else
            st_apt="${YELLOW}[Доступно обновлений APT: ${upg_count} шт.]${NC}"
        fi

        echo -e " ${CYAN}Angum (Скрипт и заглушка)${NC} $st_angum\n Установлено [${YELLOW}${loc_angum}${NC}]\n GitHub      [${GREEN}${rem_angum}${NC}]\n"
        echo -e " ${CYAN}AWG 3.1 Kernel Module${NC} $st_kmod\n Установлено [${YELLOW}${loc_kmod}${NC}]\n PPA         [${GREEN}${rem_kmod}${NC}]\n"
        echo -e " ${CYAN}AWG 3.1 Tools (awg)${NC} $st_tools\n Установлено [${YELLOW}${loc_tools}${NC}]\n PPA         [${GREEN}${rem_tools}${NC}]\n"
        echo -e " ${CYAN}NaiveProxy (Caddy)${NC} $st_naive\n Установлено [${YELLOW}${loc_naive}${NC}]\n GitHub      [${GREEN}${rem_naive}${NC}]\n"
        echo -e " ${CYAN}OpenFlux (Белые списки)${NC} $st_of\n Установлено [${YELLOW}${loc_of}${NC}]\n GitHub      [${GREEN}${rem_of}${NC}]\n"
        echo -e " ${CYAN}Opera Proxy (Alexey71)${NC} $st_opera\n Установлено [${YELLOW}${loc_opera}${NC}]\n GitHub      [${GREEN}${rem_opera}${NC}]\n"
        echo -e " ${CYAN}Psiphon Core + Config${NC} $st_psi\n Установлено [${YELLOW}${loc_psi}${NC}]\n GitHub      [${GREEN}${rem_psi}${NC}]\n"
        echo -e " ${CYAN}Sing-box (SagerNet)${NC} $st_sb\n Установлено [${YELLOW}${loc_sb}${NC}]\n GitHub      [${GREEN}${rem_sb}${NC}]\n"
        echo -e " ${CYAN}WARP Scanner (warpscout)${NC} $st_ws\n Установлено [${YELLOW}${loc_ws}${NC}]\n GitHub      [${GREEN}${rem_ws}${NC}]\n"
        echo -e " ${CYAN}Ookla Speedtest CLI${NC} $st_spd\n Установлено [${YELLOW}${loc_spd}${NC}]\n Официально  [${GREEN}${rem_spd}${NC}]\n"
        echo -e " ${CYAN}Пакеты ОС Ubuntu/Ядро${NC} $st_apt\n Установлено [${YELLOW}${cur_k}${NC}]\n В системе   [${GREEN}${latest_k} (обновлений: ${upg_count})${NC}]"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Обновить ВСЕ установленные компоненты и пакеты"
        echo " 2. Обновить Angum скрипт"
        echo " 3. Обновить модуль ядра и утилиты AWG 3.1"
        echo " 4. Скачать / Обновить сервер NaiveProxy"
        echo " 5. Скачать / Обновить Opera Proxy"
        echo " 6. Скачать / Обновить PsiphonVPN"
        echo " 7. Скачать / Обновить ядро маршрутизации Sing-box"
        echo " 8. Скачать / Обновить сканер WARP"
        echo " 9. Установить / Переустановить Ookla Speedtest CLI"
        echo " 10. Обновить системные пакеты Ubuntu и ядра"
        echo " 11. Скачать / Обновить OpenFlux"
        [ -n "$prev_angum_rel" ] && echo " R. Откатить Angum на предыдущую версию (${prev_angum_rel})"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"

        local u_opt
        read -r -p " Выберите действие (0-11${prev_angum_rel:+, R}): " u_opt
        case "${u_opt:-0}" in
            1)
                echo -e "\n${CYAN} Обновление всех установленных компонентов${NC}"
                if [ "${upg_count:-0}" -gt 0 ]; then
                    echo -e " ${CYAN}Обновление системных пакетов Ubuntu (APT)...${NC}"
                    apt_safe upgrade -y --with-new-pkgs >> "$LOG_FILE" 2>&1 || true
                    ensure_kernel_dkms_sync
                fi
                if [ -f "$WG_CONF" ]; then
                    if [ "$loc_kmod" != "$rem_kmod" ] || [ "$loc_tools" != "$rem_tools" ]; then
                        update_system "nopause"
                    else
                        ensure_kernel_dkms_sync
                        echo -e " ${GREEN}[OK]${NC} Модуль ядра и утилиты AWG 3.1 актуальны."
                    fi
                fi
                if [ -x "$NAIVE_BIN" ] || [ -f "$NAIVE_CADDYFILE" ]; then
                    if [ "$rem_naive" = "недоступен" ] && [ -x "$NAIVE_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} NaiveProxy: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_naive" != "$rem_naive" ] || [ ! -x "$NAIVE_BIN" ]; then
                        if ensure_caddy_naive_bin "1"; then
                            rebuild_naive_caddyfile
                            systemctl is-active --quiet angum-naive.service && systemctl restart angum-naive.service
                        fi
                    else
                        echo -e " ${GREEN}[OK]${NC} NaiveProxy (angum-naive) актуален."
                    fi
                fi
                if [ -x "$OPENFLUX_BIN" ] || [ -f "$OPENFLUX_CONF" ]; then
                    if [ "$rem_of" = "недоступен" ] && [ -x "$OPENFLUX_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} OpenFlux: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_of" != "$rem_of" ] || [ ! -x "$OPENFLUX_BIN" ]; then
                        if ensure_openflux_bin "1" && [ -f "$OPENFLUX_CONF" ]; then
                            rebuild_openflux_template
                            if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                                setup_singbox_service >/dev/null 2>&1 || true
                                local _c_of
                                while IFS= read -r _c_of; do
                                    [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" &&                                         systemctl restart "angum-openflux@${_c_of}.service" 2>/dev/null || true
                                done < <(_of_list_clients)
                                sleep 2
                                while IFS= read -r _c_of; do
                                    [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" && \
                                        _of_refresh_client_link "$_c_of" >/dev/null 2>&1 || true
                                done < <(_of_list_clients)
                            fi
                        fi
                    else
                        echo -e " ${GREEN}[OK]${NC} OpenFlux актуален."
                    fi
                fi
                if [ -x "$OPERA_BIN" ] || [ -f "$OPERA_CONF" ]; then
                    if [ "$rem_opera" = "недоступен" ] && [ -x "$OPERA_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} Opera Proxy: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_opera" != "$rem_opera" ] || [ ! -x "$OPERA_BIN" ]; then
                        if download_opera_proxy_bin "1" && systemctl is-active --quiet angum-opera.service; then
                            apply_opera_config
                            systemctl restart angum-opera.service
                            sleep 1
                            reload_active_singbox >/dev/null 2>&1 || true
                        fi
                    else
                        echo -e " ${GREEN}[OK]${NC} Opera Proxy актуален."
                    fi
                fi
                if [ -x "$PSIPHON_BIN" ] || [ -f "$PSIPHON_CONF" ]; then
                    if [ "$rem_psi" = "недоступен" ] && [ -x "$PSIPHON_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} Psiphon Tunnel Core: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_psi" != "$rem_psi" ] || [ ! -x "$PSIPHON_BIN" ]; then
                        update_psiphon_resources
                    else
                        echo -e " ${GREEN}[OK]${NC} Psiphon Tunnel Core актуален."
                    fi
                fi
                if [ "$rem_sb" = "недоступен" ] && [ -x "$SINGBOX_BIN" ]; then
                    echo -e " ${YELLOW}[WARN]${NC} Sing-box: нет связи с GitHub, обновление пропущено."
                elif [ "$loc_sb" != "$rem_sb" ] || [ ! -x "$SINGBOX_BIN" ]; then
                    if ensure_singbox_bin "1"; then
                        ensure_sb_geo_resources "1"
                        reload_active_singbox >/dev/null 2>&1 || true
                    fi
                else
                    ensure_sb_geo_resources "1"
                    reload_active_singbox >/dev/null 2>&1 || true
                    echo -e " ${GREEN}[OK]${NC} Sing-box и базы GeoIP/Geosite (.srs) актуальны."
                fi
                if [ -x "$WARPSCOUT_BIN" ] || [ -s "$WARP_CONF" ]; then
                    if [ "$rem_ws" = "недоступен" ] && [ -x "$WARPSCOUT_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} warpscout: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_ws" != "$rem_ws" ] || [ ! -x "$WARPSCOUT_BIN" ]; then
                        ensure_warpscout_bin "1"
                    else
                        echo -e " ${GREEN}[OK]${NC} Сканер WARP (warpscout) актуален."
                    fi
                fi
                if [ ! -x "/usr/local/bin/speedtest" ] || [ "$loc_spd" != "$rem_spd" ]; then
                    ensure_speedtest_cli "1"
                fi
                local angum_was_updated=0
                if [[ "$ANGUM_REPO" != *"YOUR_GITHUB_USER"* ]] && [ -n "$rem_angum" ] && [ "$rem_angum" != "недоступен" ] && [ "$loc_angum" != "$rem_angum" ]; then
                    if self_update_angum "$rem_angum" "menu"; then
                        angum_was_updated=1
                    fi
                fi
                invalidate_exit_ip_cache
                echo -e " ${GREEN}Проверка и обновление всех компонентов завершены!${NC}"
                read -r -p " Нажмите Enter..."
                if [ "$angum_was_updated" -eq 1 ]; then
                    _angum_reexec_after_update
                fi
                ;;
            2)
                if self_update_angum "" "menu"; then
                    read -r -p " Нажмите Enter для перезапуска Angum..."
                    _angum_reexec_after_update
                else
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            3) update_system ;;
            4)
                if ensure_caddy_naive_bin "1"; then
                    rebuild_naive_caddyfile
                    systemctl is-active --quiet angum-naive.service && systemctl restart angum-naive.service
                fi
                read -r -p " Нажмите Enter..."
                ;;
            5)
                if download_opera_proxy_bin "1"; then
                    if systemctl is-active --quiet angum-opera.service; then
                        apply_opera_config
                        systemctl restart angum-opera.service
                        sleep 1
                        reload_active_singbox >/dev/null 2>&1 || true
                        invalidate_exit_ip_cache
                    fi
                    echo -e " ${GREEN}Opera Proxy успешно обновлен!${NC}"
                fi
                read -r -p " Нажмите Enter..."
                ;;
            6) update_psiphon_resources; read -r -p " Нажмите Enter..." ;;
            7)
                if ensure_singbox_bin "1"; then
                    reload_active_singbox >/dev/null 2>&1 || true
                    echo -e " ${GREEN}Sing-box успешно обновлен!${NC}"
                fi
                read -r -p " Нажмите Enter..."
                ;;
            8) ensure_warpscout_bin "1"; read -r -p " Нажмите Enter..." ;;
            9) ensure_speedtest_cli "1"; read -r -p " Нажмите Enter..." ;;
            10)
                echo -e " ${CYAN}Обновление системных пакетов Ubuntu и проверка DKMS...${NC}"
                apt_safe update -q && apt_safe upgrade -y --with-new-pkgs
                ensure_kernel_dkms_sync
                echo -e " ${GREEN}Системные пакеты Ubuntu успешно обновлены!${NC}"
                read -r -p " Нажмите Enter..."
                ;;
            11)
                if ensure_openflux_bin "1" && [ -f "$OPENFLUX_CONF" ]; then
                    rebuild_openflux_template
                    if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                        setup_singbox_service >/dev/null 2>&1 || true
                        local _c_of
                        while IFS= read -r _c_of; do
                            [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" && \
                                systemctl restart "angum-openflux@${_c_of}.service" 2>/dev/null || true
                        done < <(_of_list_clients)
                        sleep 2
                        while IFS= read -r _c_of; do
                            [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" && \
                                _of_refresh_client_link "$_c_of" >/dev/null 2>&1 || true
                        done < <(_of_list_clients)
                    fi
                fi
                read -r -p " Нажмите Enter..."
                ;;
            [rR])
                if rollback_angum "menu"; then
                    read -r -p " Нажмите Enter для перезапуска Angum..."
                    _angum_reexec_after_update
                else
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            0) return ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}

run_server_autofix() {
    load_settings 2>/dev/null || true
    if ! dpkg --audit >/dev/null 2>&1 || ! apt-get check >/dev/null 2>&1; then
        dpkg --configure -a >> "$LOG_FILE" 2>&1 || true
        apt_safe install -f -y >> "$LOG_FILE" 2>&1 || true
    fi
    check_file_permissions
    apply_sysctl_tuning
    if [ -f "$SYSCTL_SEC_CONF" ]; then
        sysctl -p "$SYSCTL_SEC_CONF" >> "$LOG_FILE" 2>&1 || true
    fi
    ensure_sb_geo_resources "0" >/dev/null 2>&1 || true

    if [ -f "$WG_CONF" ]; then
        if ! check_awg31_support; then
            install_deps || true
        else
            ensure_kernel_dkms_sync
        fi
        modprobe amneziawg 2>/dev/null || true

        if grep -q "masquerade" "$WG_CONF" 2>/dev/null || ! grep -q 'oifname .*sb0.* accept' "$WG_CONF" 2>/dev/null; then
            local srv_priv cur_hpk l_port peers_blk tmp_wg_mig
            srv_priv=$(grep -m1 "^[[:space:]]*PrivateKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
            cur_hpk=$(grep -m1 "^[[:space:]]*HeaderProtectionKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
            l_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
            peers_blk=$(awk '/^# Client:|^\[Peer\]|^#PAUSED# \[Peer\]/{flag=1} flag{print}' "$WG_CONF")
            if [ -n "$srv_priv" ]; then
                tmp_wg_mig=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX")
                write_server_interface_section "$tmp_wg_mig" "$srv_priv" "${l_port:-$SERVER_PORT}" "${cur_hpk:-$HEADER_KEY}"
                [ -n "$peers_blk" ] && printf '%s\n' "$peers_blk" >> "$tmp_wg_mig"
                chmod 600 "$tmp_wg_mig"
                mv -f "$tmp_wg_mig" "$WG_CONF"
            fi
        fi

        ensure_vpn_gen "force" >/dev/null 2>&1 || true
        update_all_clients_obfuscation >/dev/null 2>&1 || true
        systemctl enable --now awg-quick@wg0 2>/dev/null || true
        systemctl restart awg-quick@wg0 2>/dev/null || true
    fi

    if [ -f "$CONF_DIR/extwg1.conf" ]; then
        mkdir -p /etc/wireguard && ln -sf "$CONF_DIR/extwg1.conf" /etc/wireguard/extwg1.conf 2>/dev/null || true
        systemctl enable --now awg-quick@extwg1 2>/dev/null || true
        systemctl restart awg-quick@extwg1 2>/dev/null || true
    fi
    if [ -f "$CONF_DIR/extwg2.conf" ]; then
        mkdir -p /etc/wireguard && ln -sf "$CONF_DIR/extwg2.conf" /etc/wireguard/extwg2.conf 2>/dev/null || true
        systemctl enable --now awg-quick@extwg2 2>/dev/null || true
        systemctl restart awg-quick@extwg2 2>/dev/null || true
    fi
    [ "${WARP_ENABLED:-off}" = "on" ] && ensure_warp_config "0" >/dev/null 2>&1 || true
    if [ -f "$PSIPHON_CONF" ]; then
        [ ! -x "$PSIPHON_BIN" ] && update_psiphon_resources >/dev/null 2>&1 || true
        apply_psiphon_country_config >/dev/null 2>&1 || true
        systemctl daemon-reload 2>/dev/null || true
        systemctl enable --now angum-psiphon.service 2>/dev/null || true
        systemctl restart angum-psiphon.service 2>/dev/null || true
    fi
    if [ -f "$OPERA_CONF" ]; then
        download_opera_proxy_bin "0" >/dev/null 2>&1 || true
        apply_opera_config >/dev/null 2>&1 || true
        systemctl enable --now angum-opera.service 2>/dev/null || true
        systemctl restart angum-opera.service 2>/dev/null || true
    fi

    if [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
        _ensure_openflux_user
        ensure_openflux_bin "0" >/dev/null 2>&1 || true
        rebuild_openflux_template >/dev/null 2>&1 || true
    fi

    setup_singbox_service >/dev/null 2>&1 || true
    setup_traffic_accounting "1" >/dev/null 2>&1 || true

    if [ "${NAIVE_ENABLED:-off}" = "on" ] || [ -f "$NAIVE_CADDYFILE" ]; then
        deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
        ensure_caddy_naive_bin "0" >/dev/null 2>&1 || true
        rebuild_naive_caddyfile >/dev/null 2>&1 || true
        if command -v ufw >/dev/null 2>&1 && ufw status | grep -qiwE "(active|активен)"; then
            ufw allow 80/tcp >> "$LOG_FILE" 2>&1 || true
            ufw allow "${NAIVE_PORT:-443}/tcp" >> "$LOG_FILE" 2>&1 || true
        fi
        systemctl enable --now angum-naive.service 2>/dev/null || true
        systemctl restart angum-naive.service 2>/dev/null || true
    fi

    if [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
        local _c_of
        while IFS= read -r _c_of; do
            [ -z "$_c_of" ] && continue
            _of_read_client_conf "$_c_of" || continue
            if [ "$OF_C_PAUSED" != "1" ]; then
                systemctl enable --now "angum-openflux@${_c_of}.service" 2>/dev/null || true
                systemctl restart "angum-openflux@${_c_of}.service" 2>/dev/null || true
            fi
        done < <(_of_list_clients)
        sleep 2
        while IFS= read -r _c_of; do
            [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" 2>/dev/null && \
                _of_refresh_client_link "$_c_of" >/dev/null 2>&1 || true
        done < <(_of_list_clients)
    fi

    if command -v ufw >/dev/null 2>&1 && ufw status | grep -qiwE "(active|активен)"; then
        _ensure_ufw_ssh_ports_allowed
        if [ -f "$WG_CONF" ]; then
            ufw allow "$SERVER_PORT/udp" >> "$LOG_FILE" 2>&1
            ufw allow in on wg0 to any port 10880 proto tcp >> "$LOG_FILE" 2>&1 || true
            ufw allow in on sb0 >> "$LOG_FILE" 2>&1 || true
            ufw route allow in on wg0 out on sb0 >> "$LOG_FILE" 2>&1 || true
            ufw route allow in on sb0 out on wg0 >> "$LOG_FILE" 2>&1 || true
        fi
        ufw reload >> "$LOG_FILE" 2>&1 || true
    fi

    rebuild_client_subscriptions >/dev/null 2>&1 || true
    if command -v fail2ban-client >/dev/null 2>&1 && [ -f "$FAIL2BAN_JAIL_CONF" ]; then
        _vps_configure_fail2ban "$(_vps_detect_current_ssh_port)" >/dev/null 2>&1 || true
    fi
    if [ -x "$IPOPTS_GUARD_BIN" ] && ! "$IPOPTS_GUARD_BIN" status >/dev/null 2>&1; then
        _vps_setup_ipopts_guard >/dev/null 2>&1 || true
    fi
    setup_ext_watchdog >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    return 0
}

run_server_diagnostics() {
    local diag_mode="${1:-interactive}"
    load_settings 2>/dev/null || true
    [ "$diag_mode" != "noninteractive" ] && clear
    local issues=0
    local unsynced_clients=0
    local wg_ks_needs_fix=0
    local f2b_needs_fix=0
    local sec_sysctl_needs_fix=0
    local ipopts_needs_fix=0
    local WAN_IF
    WAN_IF=$(get_wan_interface)

    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Диагностика сервера"
    echo -e "${CYAN}=========================================================${NC}\n"

    # 1. Ядро, DKMS и служба AWG
    echo -e " ${YELLOW}[1/8] Проверка модуля ядра, DKMS и службы AWG:${NC}"
    if [ -f "$WG_CONF" ]; then
        if lsmod 2>/dev/null | grep -q "^amneziawg"; then
            echo -e "  ${GREEN}[OK]${NC}   Модуль ядра amneziawg загружен в память"
        else
            echo -e "  ${RED}[FAIL] Модуль ядра amneziawg НЕ загружен${NC}"
            ((issues++))
        fi

        if check_awg31_support; then
            echo -e "  ${GREEN}[OK]${NC}   Пакеты AmneziaWG установлены из репозитория"
        else
            echo -e "  ${RED}[FAIL] Пакеты AmneziaWG не найдены или повреждены${NC}"
            ((issues++))
        fi

        if command -v dkms >/dev/null 2>&1 && dkms status 2>/dev/null | grep -q "amneziawg.*$(uname -r).*installed"; then
            echo -e "  ${GREEN}[OK]${NC}   DKMS-модуль собран для текущего ядра:"
            echo -e "         $(uname -r)"
        else
            echo -e "  ${RED}[FAIL] DKMS-модуль не собран для текущего ядра:${NC}"
            echo -e "  ${RED}       $(uname -r)${NC}"
            ((issues++))
        fi

        if systemctl is-active --quiet awg-quick@wg0; then
            echo -e "  ${GREEN}[OK]${NC}   Протокол AWG активен и работает"
        else
            echo -e "  ${RED}[FAIL] Протокол AWG остановлен!${NC}"
            ((issues++))
        fi
    else
        echo -e " ${YELLOW}[INFO]${NC} AWG 3.1 не установлен (работа без AmneziaWG)"
    fi
    echo ""

    # 2. Состояние ОС Ubuntu, ядра Linux и системных компонентов
    echo -e " ${YELLOW}[2/8] Проверка состояния ОС Ubuntu, ядра Linux,${NC}"
    echo -e " ${YELLOW}      обновлений APT и системных компонентов:${NC}"
    local os_pretty cur_kern latest_kern
    os_pretty=$(. /etc/os-release && echo "${PRETTY_NAME:-Ubuntu}")
    cur_kern=$(uname -r)
    latest_kern=$(find /boot -maxdepth 1 -name "vmlinuz-*" 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -n 1)

    echo -e " ${YELLOW}[INFO]${NC} Операционная система: ${CYAN}${os_pretty}${NC}"
    echo -e "         Активное ядро: ${CYAN}${cur_kern}${NC}"

    if [ -n "$latest_kern" ] && [ "$cur_kern" != "$latest_kern" ]; then
        echo -e " ${YELLOW}[WARN] Новое ядро: ${latest_kern}${NC}"
        echo -e " ${YELLOW}       (сейчас запущено: ${cur_kern})${NC}"
    else
        echo -e "  ${GREEN}[OK]${NC}   Запущена самая свежая версия ядра"
    fi

    if [ -f "$WG_CONF" ]; then
        if [ -d "/lib/modules/${cur_kern}/build" ]; then
            echo -e "  ${GREEN}[OK]${NC}   Установлены заголовки ядра"
            echo -e "         linux-headers-${cur_kern}"
        else
            echo -e "  ${RED}[FAIL] Отсутствуют заголовки ядра${NC}"
            echo -e "  ${RED}       linux-headers-${cur_kern}!${NC}"
            ((issues++))
        fi
    fi

    if dpkg --audit >/dev/null 2>&1 && apt-get check >/dev/null 2>&1; then
        echo -e "  ${GREEN}[OK]${NC}   Целостность базы пакетов dpkg/APT в норме"
    else
        echo -e "  ${RED}[FAIL] Обнаружены прерванные установки или битые зависимости пакетов dpkg/APT!${NC}"
        ((issues++))
    fi

    local pending_upg
    pending_upg=$(apt list --upgradable 2>/dev/null | awk 'NR>1 && /\// {c++} END {print c+0}')
    if [ "${pending_upg:-0}" -eq 0 ]; then
        echo -e "  ${GREEN}[OK]${NC}   Все системные пакеты Ubuntu актуальны"
    else
        echo -e " ${YELLOW}[INFO] Доступно обновлений Ubuntu (APT): ${pending_upg} шт.${NC}"
    fi

    if [ -f /var/run/reboot-required ]; then
        echo -e " ${YELLOW}[WARN] Система ожидает перезагрузки${NC}"
        echo -e " ${YELLOW}       (флаг /var/run/reboot-required активен)!${NC}"
    else
        echo -e "  ${GREEN}[OK]${NC}   Отложенных требований перезагрузки системы нет"
    fi

    if [ -f "$WG_CONF" ]; then
        if [ -x "$WORKDIR/vpn_gen.py" ] && [ -x "$WORKDIR/traffic_flush.sh" ]; then
            echo -e "  ${GREEN}[OK]${NC}   Вспомогательные модули на месте"
        else
            echo -e "  ${RED}[FAIL] Отсутствуют вспомогательные скрипты в $WORKDIR${NC}"
            ((issues++))
        fi
    fi
    echo ""

    # 3. Параметры обфускации и синхронизация клиентов
    echo -e " ${YELLOW}[3/8] Проверка параметров обфускации и клиентских конфигов:${NC}"
    if [ -f "$WG_CONF" ]; then
        if validate_obfuscation_params "0"; then
            echo -e "  ${GREEN}[OK]${NC}   Логическая проверка параметров обфускации пройдена"
        else
            echo -e "  ${RED}[FAIL] Ошибки в параметрах обфускации settings.conf${NC}"
            ((issues++))
        fi

        if validate_params_with_kernel "0"; then
            echo -e "  ${GREEN}[OK]${NC}   Тестовая инъекция параметров в ядро"
            echo -e "         (awg setconf) прошла успешно"
        else
            echo -e "  ${RED}[FAIL] Ядро отклонило текущие параметры обфускации!${NC}"
            ((issues++))
        fi

        shopt -s nullglob
        for cf in "$CLIENTS_DIR"/*.conf; do
            local c_s1 c_s2 c_s3 c_s4 c_hpk c_i1 c_ep
            c_s1=$(grep -m1 "^[[:space:]]*S1" "$cf" | cut -d'=' -f2- | tr -d ' \t\r\n')
            c_s2=$(grep -m1 "^[[:space:]]*S2" "$cf" | cut -d'=' -f2- | tr -d ' \t\r\n')
            c_s3=$(grep -m1 "^[[:space:]]*S3" "$cf" | cut -d'=' -f2- | tr -d ' \t\r\n')
            c_s4=$(grep -m1 "^[[:space:]]*S4" "$cf" | cut -d'=' -f2- | tr -d ' \t\r\n')
            c_hpk=$(grep -m1 "^[[:space:]]*HeaderProtectionKey" "$cf" | cut -d'=' -f2- | tr -d ' \t\r\n')
            c_i1=$(grep -m1 "^[[:space:]]*I1" "$cf" | cut -d'=' -f2- | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
            c_ep=$(grep -m1 "^[[:space:]]*Endpoint" "$cf" | cut -d'=' -f2- | tr -d ' \t\r\n')
            if [ "$c_s1" != "$S1" ] || [ "$c_s2" != "$S2" ] || [ "$c_s3" != "$S3" ] || [ "$c_s4" != "$S4" ] || \
               [ "$c_hpk" != "$HEADER_KEY" ] || [ "$c_i1" != "${I1:-}" ] || [ "$c_ep" != "${SERVER_IP}:${SERVER_PORT}" ]; then
                ((unsynced_clients++))
            fi
        done
        shopt -u nullglob

        if [ "$unsynced_clients" -eq 0 ]; then
            echo -e "  ${GREEN}[OK]${NC}   Все клиентские конфигурации AWG синхронизированы"
        else
            echo -e "  ${YELLOW}[WARN] Несинхронизированных клиентских конфигураций${NC}"
            echo -e "  ${YELLOW}       AWG: $unsynced_clients шт.${NC}"
            ((issues++))
        fi
    else
        echo -e " ${YELLOW}[INFO]${NC} Пропущено (AWG 3.1 не установлен)"
    fi
    echo ""

    # 4. Фаервол, Kill Switch, Sysctl и Блокировка торрентов
    echo -e " ${YELLOW}[4/8] Проверка фаервола (UFW / NFTables)${NC}"
    echo -e " ${YELLOW}      и вспомогательных настроек:${NC}"
    if command -v ufw >/dev/null 2>&1 && ufw status | grep -qiwE "(active|активен)"; then
        local ufw_verb
        ufw_verb=$(ufw status verbose 2>/dev/null)
        echo -e "  ${GREEN}[OK]${NC}   Фаервол UFW активен"
        if [ -f "$WG_CONF" ]; then
            if echo "$ufw_verb" | grep -q "$SERVER_PORT/udp"; then
                echo -e "  ${GREEN}[OK]${NC}   Порт AWG $SERVER_PORT/udp открыт в UFW"
            else
                echo -e "  ${RED}[FAIL] Порт AWG $SERVER_PORT/udp ЗАКРЫТ в UFW!${NC}"
                ((issues++))
            fi
            if echo "$ufw_verb" | grep -q "wg0"; then
                echo -e "  ${GREEN}[OK]${NC}   Правила маршрутизации для wg0 присутствуют"
            else
                echo -e "  ${RED}[FAIL] Правила маршрутизации для wg0 отсутствуют!${NC}"
                ((issues++))
            fi
        fi
        if [ -f "$NAIVE_CADDYFILE" ]; then
            if echo "$ufw_verb" | grep -q "${NAIVE_PORT:-443}/tcp"; then
                echo -e "  ${GREEN}[OK]${NC}   Порт NaiveProxy ${NAIVE_PORT:-443}/tcp открыт в UFW"
            else
                echo -e "  ${RED}[FAIL] Порт NaiveProxy ${NAIVE_PORT:-443}/tcp ЗАКРЫТ в UFW!${NC}"
                ((issues++))
            fi
        fi
    else
        echo -e "  ${RED}[WARN] Фаервол UFW отключен${NC}"
    fi

    if [ -f "$WG_CONF" ]; then
        local awg_nft_dump
        awg_nft_dump=$(nft list table ip angum-wg-wg0 2>/dev/null || true)
        if [ -n "$awg_nft_dump" ] && echo "$awg_nft_dump" | grep -q "maxseg" && \
           echo "$awg_nft_dump" | grep -q 'oifname "sb0" accept' && \
           ! echo "$awg_nft_dump" | grep -q "masquerade" && \
           ! grep -q "masquerade" "$WG_CONF" 2>/dev/null; then
            echo -e "  ${GREEN}[OK]${NC}   Таблица Kill Switch (wg0 -> sb0)"
            echo -e "         и TCP MSS Clamping активна"
        else
            echo -e "  ${RED}[FAIL] Таблица Kill Switch (wg0 -> sb0) отсутствует или устарела!${NC}"
            wg_ks_needs_fix=1
            ((issues++))
        fi

        if [ "${TORRENT_BLOCK:-on}" = "on" ]; then
            if [ -f "$SINGBOX_CONF" ] && grep -q '"bittorrent"' "$SINGBOX_CONF" 2>/dev/null; then
                echo -e "  ${GREEN}[OK]${NC}   Блокировка торрентов в Sing-box активна"
            else
                echo -e "  ${RED}[FAIL] Блокировка торрентов включена в настройках,${NC}"
                echo -e "  ${RED}       но отсутствует в $SINGBOX_CONF!${NC}"
                ((issues++))
            fi
        else
            echo -e "  ${YELLOW}[WARN] Блокировка торрент-трафика отключена в настройках (TORRENT_BLOCK=off)${NC}"
        fi
    fi

    local ip_fwd bbr_cc
    ip_fwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)
    bbr_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")
    if [ "$ip_fwd" = "1" ] && [ "$bbr_cc" = "bbr" ]; then
        echo -e "  ${GREEN}[OK]${NC}   Маршрутизация IPv4 и TCP BBR активны"
    else
        echo -e "  ${RED}[FAIL] Сетевой тюнинг не применен (ip_forward=$ip_fwd, cc=$bbr_cc)${NC}"
        ((issues++))
    fi
    echo ""

    # 5. Проверка работы sing-box и туннелей
    echo -e " ${YELLOW}[5/8] Проверка маршрутизатора Sing-box и туннелей:${NC}"
    if systemctl is-active --quiet angum-singbox.service && ip link show sb0 >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE ":10880([[:space:]]|$)"; then
        echo -e "  ${GREEN}[OK]${NC}   Центральный маршрутизатор Sing-box"
        echo -e "         (интерфейс sb0 и порт 10880) активен"
    else
        echo -e "  ${RED}[FAIL] Центральный маршрутизатор Sing-box НЕ активен!${NC}"
        ((issues++))
    fi

    if [ -x "$SINGBOX_BIN" ] && [ -f "$SINGBOX_CONF" ] && "$SINGBOX_BIN" check -c "$SINGBOX_CONF" >/dev/null 2>&1; then
        echo -e "  ${GREEN}[OK]${NC}   Конфигурация Sing-box валидна"
    else
        echo -e "  ${RED}[FAIL] Конфигурация Sing-box $SINGBOX_CONF${NC}"
        echo -e "  ${RED}       отсутствует или содержит ошибки!${NC}"
        ((issues++))
    fi

    local srs_count=0
    [ -d "$SB_RULESETS_DIR" ] && srs_count=$(find "$SB_RULESETS_DIR" -name "*.srs" -size +64c 2>/dev/null | wc -l)
    if [ "$srs_count" -ge 7 ]; then
        echo -e "  ${GREEN}[OK]${NC}   Базы GeoIP / Geosite (.srs) загружены ($srs_count шт.)"
    else
        echo -e "  ${YELLOW}[WARN] Базы GeoIP / Geosite (.srs) загружены не полностью ($srs_count шт.)${NC}"
        ((issues++))
    fi

    if nft list table ip angum_singbox >/dev/null 2>&1 && ip rule show | grep -q "lookup 111"; then
        echo -e "  ${GREEN}[OK]${NC}   Правила перехвата трафика AWG активны"
    else
        echo -e "  ${RED}[FAIL] Правила перехвата трафика в Sing-box${NC}"
        echo -e "  ${RED}       (angum_singbox / Table 111) отсутствуют!${NC}"
        ((issues++))
    fi

    if [ -f "$CONF_DIR/extwg1.conf" ]; then
        if ip link show extwg1 >/dev/null 2>&1 && systemctl is-active --quiet awg-quick@extwg1; then
            echo -e "  ${GREEN}[OK]${NC}   Внешний туннель WG1 активен"
        else
            echo -e "  ${RED}[FAIL] Внешний туннель WG1 НЕ активен!${NC}"
            ((issues++))
        fi
    fi

    if [ -f "$CONF_DIR/extwg2.conf" ]; then
        if ip link show extwg2 >/dev/null 2>&1 && systemctl is-active --quiet awg-quick@extwg2; then
            echo -e "  ${GREEN}[OK]${NC}   Внешний туннель WG2 активен"
        else
            echo -e "  ${RED}[FAIL] Внешний туннель WG2 НЕ активен!${NC}"
            ((issues++))
        fi
    fi

    if [ "${WARP_ENABLED:-off}" = "on" ]; then
        if [ -s "$WARP_CONF" ] && ss -tln 2>/dev/null | grep -q "127.0.0.1:10882"; then
            echo -e "  ${GREEN}[OK]${NC}   Туннель Cloudflare WARP активен в Sing-box"
        else
            echo -e "  ${RED}[FAIL] Cloudflare WARP включен, но не запущен!${NC}"
            ((issues++))
        fi
    fi

    if [ -f "$PSIPHON_CONF" ]; then
        if systemctl is-active --quiet angum-psiphon.service && ss -tln 2>/dev/null | grep -q "127.0.0.1:1081"; then
            echo -e "  ${GREEN}[OK]${NC}   Внешний туннель Psiphon ${PSIPHON_COUNTRY:-CZ} активен"
        else
            echo -e "  ${RED}[FAIL] Внешний туннель Psiphon НЕ активен!${NC}"
            ((issues++))
        fi
    fi

    if [ -f "$OPERA_CONF" ]; then
        if systemctl is-active --quiet angum-opera.service && ss -tln 2>/dev/null | grep -q "127.0.0.1:18080"; then
            echo -e "  ${GREEN}[OK]${NC}   Внешний туннель Opera Proxy ${OPERA_COUNTRY:-EU} активен"
        else
            echo -e "  ${RED}[FAIL] Внешний туннель Opera Proxy НЕ активен!${NC}"
            ((issues++))
        fi
    fi

    if [ -f "$NAIVE_CADDYFILE" ]; then
        if grep -q "upstream http://127.0.0.1:10881" "$NAIVE_CADDYFILE" 2>/dev/null && \
           ss -tln 2>/dev/null | grep -qE "127\.0\.0\.1:10881([[:space:]]|$)"; then
            echo -e "  ${GREEN}[OK]${NC}   Маршрутизация NaiveProxy -> Sing-box активна"
        else
            echo -e "  ${RED}[FAIL] Маршрутизация NaiveProxy (upstream :10881) не настроена!${NC}"
            ((issues++))
        fi
    fi
	
    if [ -f "$OPENFLUX_CONF" ]; then
        if [ "${OPENFLUX_ENABLED:-off}" != "on" ]; then
            echo -e " ${YELLOW}[INFO]${NC} Протокол OpenFlux остановлен вручную"
        else
            local of_tot=0 of_down=0 c_of
            while IFS= read -r c_of; do
                [ -z "$c_of" ] && continue
                _of_read_client_conf "$c_of" || continue
                [ "$OF_C_PAUSED" = "1" ] && continue
                ((of_tot++))
                if ! systemctl is-active --quiet "angum-openflux@${c_of}.service" 2>/dev/null; then
                    ((of_down++))
                fi
            done < <(_of_list_clients)

            if [ "$of_down" -eq 0 ]; then
                echo -e "  ${GREEN}[OK]${NC}   Каналы OpenFlux активны (${of_tot} шт.)"
            else
                echo -e "  ${RED}[FAIL] Не запущены каналы OpenFlux: ${of_down} из ${of_tot}!${NC}"
                ((issues++))
            fi

            local of_r_st of_r_msg
            IFS='|' read -r of_r_st of_r_msg <<< "$(check_openflux_relay_status "1")"
            case "$of_r_st" in
                OK|IDLE) echo -e "  ${GREEN}[OK]${NC}   Релей OpenFlux: ${of_r_msg}" ;;
                WARN)    echo -e "  ${YELLOW}[WARN] Релей OpenFlux: ${of_r_msg}${NC}" ;;
                *)       echo -e "  ${RED}[FAIL] Релей OpenFlux: ${of_r_msg}${NC}"; ((issues++)) ;;
            esac

            if [ "${OPENFLUX_ROUTE_MODE:-skuid}" = "socks5" ]; then
                if ss -tln 2>/dev/null | grep -qE "127\.0\.0\.1:10881([[:space:]]|$)"; then
                    echo -e "  ${GREEN}[OK]${NC}   Маршрутизация OpenFlux -> Sing-box (:10881) активна"
                else
                    echo -e "  ${RED}[FAIL] OpenFlux настроен на :10881, но Sing-box не слушает порт!${NC}"
                    ((issues++))
                fi
            elif nft list table ip angum_singbox 2>/dev/null | grep -q "meta skuid"; then
                echo -e "  ${GREEN}[OK]${NC}   Маршрутизация OpenFlux -> Sing-box (skuid -> sb0) активна"
            else
                echo -e "  ${RED}[FAIL] Правило nftables skuid для OpenFlux -> sb0 отсутствует!${NC}"
                ((issues++))
            fi
        fi
    fi

    local test_if="sb0"
    ! ip link show sb0 >/dev/null 2>&1 && test_if="$WAN_IF"
    if check_tunnel_connectivity "$test_if"; then
        echo -e "  ${GREEN}[OK]${NC}   Трафик через маршрутизатор ($test_if) работает"
    else
        echo -e "  ${RED}[FAIL] Нет трафика через интерфейс $test_if!${NC}"
        ((issues++))
    fi
    echo ""

    # 6. Учет трафика, квоты и диск
    echo -e " ${YELLOW}[6/8] Проверка учета трафика, квот и диска SSD:${NC}"
    if [ -x "$WORKDIR/traffic_flush.sh" ] && systemctl is-active --quiet angum-traffic.timer 2>/dev/null; then
        echo -e "  ${GREEN}[OK]${NC}   Модуль учета трафика и таймер квот активны"
    elif [ -x "$WORKDIR/traffic_flush.sh" ]; then
        echo -e "  ${RED}[FAIL] Таймер учета трафика и квот angum-traffic.timer НЕ активен!${NC}"
        ((issues++))
    else
        echo -e "  ${RED}[FAIL] Модуль подсчета трафика $WORKDIR/traffic_flush.sh отсутствует!${NC}"
        ((issues++))
    fi

    local free_mb
    free_mb=$(df -Pm / | awk 'NR==2 {print $4}')
    if [ "${free_mb:-0}" -gt 200 ]; then
        echo -e "  ${GREEN}[OK]${NC}   Свободное место на диске: ${free_mb} МБ"
    else
        echo -e "  ${RED}[FAIL] Критически мало места на диске: ${free_mb} МБ!${NC}"
        ((issues++))
    fi
    echo ""

    # 7. Проверка NaiveProxy, Nginx-заглушки (anti-FOUC / кэш) и единых подписок
    echo -e " ${YELLOW}[7/8] Проверка NaiveProxy, заглушки Nginx и подписок:${NC}"
    if [ "${NAIVE_ENABLED:-off}" = "on" ] || [ -f "$NAIVE_CADDYFILE" ]; then
        if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
            echo -e "  ${GREEN}[OK]${NC}   Синтаксис конфигурации Nginx корректен (nginx -t)"
        else
            echo -e "  ${RED}[FAIL] Ошибка синтаксиса конфигурации Nginx (nginx -t)!${NC}"
            ((issues++))
        fi

        local dec_code
        dec_code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 2 --max-time 4 "http://127.0.0.1:8480" 2>/dev/null || echo "000")
        if systemctl is-active --quiet nginx && [[ "$dec_code" =~ ^(200|301|302|307|308)$ ]]; then
            echo -e "  ${GREEN}[OK]${NC}   Веб-сервер Nginx (127.0.0.1:8480)"
            echo -e "         отдает сайт-заглушку (HTTP $dec_code)"
        else
            echo -e "  ${RED}[FAIL] Сайт-заглушка Nginx на 127.0.0.1:8480${NC}"
            echo -e "  ${RED}       не отвечает (HTTP $dec_code)!${NC}"
            ((issues++))
        fi

        if [ "${NAIVE_DECOY_MODE:-builtin}" != "proxy" ]; then
            if [ -f "$NGINX_DECOY_CONF" ] && grep -q "location /assets/" "$NGINX_DECOY_CONF" 2>/dev/null; then
                echo -e "  ${GREEN}[OK]${NC}   Кэширование статики заглушки в Nginx включено"
            else
                echo -e "  ${YELLOW}[WARN] В конфиге Nginx отсутствует кэширование /assets/${NC}"
                ((issues++))
            fi

            if compgen -G "$NGINX_DECOY_DIR/assets/css/cloud*.css" >/dev/null 2>&1; then
                if grep -q 'id="anti-fouc"' "$NGINX_DECOY_DIR/index.html" 2>/dev/null; then
                    echo -e "  ${GREEN}[OK]${NC}   Anti-FOUC защита в шаблоне заглушки активна"
                else
                    echo -e "  ${YELLOW}[WARN] Шаблон заглушки без anti-FOUC (будет исправлено при автофиксе)${NC}"
                    ((issues++))
                fi
            fi
        fi

        if [ -f "$NGINX_SUBS_INC" ] && [ -d "$SUBS_DIR" ] && grep -q "$NGINX_SUBS_INC" "$NGINX_DECOY_CONF" 2>/dev/null; then
            local stale_sb_cnt=0
            stale_sb_cnt=$(find "$SUBS_DIR" -maxdepth 2 -name "singbox.json" 2>/dev/null | wc -l | tr -d '[:space:]')
            if [ "${stale_sb_cnt:-0}" -gt 0 ] || grep -q "singbox.json" "$NGINX_SUBS_INC" 2>/dev/null; then
                echo -e "  ${YELLOW}[WARN] В подписках остались устаревшие маршруты singbox.json${NC}"
                ((issues++))
            else
                echo -e "  ${GREEN}[OK]${NC}   Единые подписки и веб-портал готовы"
            fi
        else
            echo -e "  ${YELLOW}[WARN] Единые подписки ($NGINX_SUBS_INC) не подключены к Nginx${NC}"
            ((issues++))
        fi

        if systemctl is-active --quiet angum-naive.service && ss -tln | grep -qE ":${NAIVE_PORT:-443}(\s|$)"; then
            echo -e "  ${GREEN}[OK]${NC}   Сервер NaiveProxy слушает порт ${NAIVE_PORT:-443}/tcp"
        else
            echo -e "  ${RED}[FAIL] Служба naive-server не слушает ${NAIVE_PORT:-443}/tcp!${NC}"
            ((issues++))
        fi

        local d_cert_code d_cert_msg
        IFS='|' read -r d_cert_code d_cert_msg <<< "$(get_naive_cert_status "$NAIVE_DOMAIN")"
        case "$d_cert_code" in
            OK)
                echo -e "  ${GREEN}[OK]${NC}   TLS-сертификат:"
                echo -e "         ${d_cert_msg}"
                ;;
            WARN)
                echo -e "  ${YELLOW}[WARN] TLS-сертификат:${NC}"
                echo -e "         ${d_cert_msg}"
                ;;
            *)
                echo -e "  ${RED}[FAIL] TLS-сертификат:${NC}"
                echo -e "         ${d_cert_msg}"
                ((issues++))
                ;;
        esac

        if ss -ulnp 2>/dev/null | grep "angum-naive" | grep -qE ":${NAIVE_PORT:-443}(\s|$)"; then
            echo -e "  ${RED}[FAIL] Обнаружен открытый UDP-сокет у angum-naive (QUIC не отключен)!${NC}"
            ((issues++))
        else
            echo -e "  ${GREEN}[OK]${NC}   UDP / QUIC у NaiveProxy отключен (только TCP)"
        fi
    else
        echo -e " ${YELLOW}[INFO]${NC} Пропущено (NaiveProxy не установлен)"
    fi
    echo ""

    # 8. Базовая защита VPS, SSH-харденинг и Fail2Ban
    echo -e " ${YELLOW}[8/8] Проверка базовой защиты VPS, SSH и Fail2Ban:${NC}"
    local d_ssh_port d_ssh_user d_ssh_home d_ssh_keys d_pw_auth
    d_ssh_port=$(_vps_detect_current_ssh_port)
    IFS='|' read -r d_ssh_user d_ssh_home <<< "$(_vps_get_ssh_target_user)"
    d_ssh_keys=$(_vps_count_valid_ssh_keys "${d_ssh_home}/.ssh/authorized_keys")
    d_pw_auth=$(sshd -T 2>/dev/null | awk '/^passwordauthentication / {print $2; exit}')

    if [ "$d_pw_auth" = "no" ]; then
        if (( d_ssh_keys > 0 )); then
            echo -e "  ${GREEN}[OK]${NC}   SSH: вход только по ключам (порт ${d_ssh_port}/tcp, ключей: ${d_ssh_keys})"
        else
            echo -e "  ${RED}[FAIL] Вход по паролю отключен, но в authorized_keys нет ни одного ключа!${NC}"
            ((issues++))
        fi
    else
        echo -e "  ${YELLOW}[WARN] Вход по паролю SSH включен (порт ${d_ssh_port}/tcp; настройте в «Защита SSH»)${NC}"
    fi

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qiwE "(active|активен)"; then
        local ufw_ssh_chk
        ufw_ssh_chk=$(ufw status 2>/dev/null || true)
        if echo "$ufw_ssh_chk" | grep -qE "(^|[[:space:]])${d_ssh_port}/tcp[[:space:]]+LIMIT([[:space:]]|$)"; then
            echo -e "  ${GREEN}[OK]${NC}   UFW rate-limit (LIMIT) для SSH ${d_ssh_port}/tcp активен"
        elif echo "$ufw_ssh_chk" | grep -qE "(^|[[:space:]])${d_ssh_port}/tcp[[:space:]]+ALLOW([[:space:]]|$)"; then
            echo -e "  ${YELLOW}[WARN] Порт SSH ${d_ssh_port}/tcp открыт в UFW без rate-limit (ALLOW)${NC}"
        else
            echo -e "  ${RED}[FAIL] Порт SSH ${d_ssh_port}/tcp не найден в правилах UFW!${NC}"
            ((issues++))
        fi
    fi

    if command -v fail2ban-client >/dev/null 2>&1; then
        if systemctl is-active --quiet fail2ban 2>/dev/null; then
            local f2b_cfg_port=""
            [ -f "$FAIL2BAN_JAIL_CONF" ] && f2b_cfg_port=$(awk -F'=' '/^[[:space:]]*port[[:space:]]*=/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "$FAIL2BAN_JAIL_CONF" 2>/dev/null)
            if [ -n "$f2b_cfg_port" ] && [ "$f2b_cfg_port" != "$d_ssh_port" ]; then
                echo -e "  ${RED}[FAIL] Рассинхрон порта Fail2Ban (${f2b_cfg_port}) и sshd (${d_ssh_port})!${NC}"
                f2b_needs_fix=1
                ((issues++))
            else
                echo -e "  ${GREEN}[OK]${NC}   Fail2Ban активен (защита SSH на порту ${d_ssh_port}/tcp)"
            fi
        elif [ -f "$FAIL2BAN_JAIL_CONF" ]; then
            echo -e "  ${RED}[FAIL] Fail2Ban настроен ($FAIL2BAN_JAIL_CONF), но служба остановлена!${NC}"
            f2b_needs_fix=1
            ((issues++))
        else
            echo -e "  ${YELLOW}[INFO]${NC} Fail2Ban установлен, но не настроен (меню «Защита SSH»)"
        fi
    else
        echo -e "  ${YELLOW}[INFO]${NC} Fail2Ban не установлен (опционально: меню «Защита SSH»)"
    fi

    local syn_c
    syn_c=$(sysctl -n net.ipv4.tcp_syncookies 2>/dev/null || echo 0)
    if [ -f "$SYSCTL_SEC_CONF" ] && [ -f "$JOURNALD_LIMIT_CONF" ]; then
        if [ "$syn_c" = "1" ]; then
            echo -e "  ${GREEN}[OK]${NC}   Харденинг ядра (SYN-cookies / Anti-Redirect)"
            echo -e "         и лимит логов 100 МБ активны"
        else
            echo -e "  ${YELLOW}[WARN] Файл $SYSCTL_SEC_CONF есть, но sysctl-защита не применена${NC}"
            sec_sysctl_needs_fix=1
            ((issues++))
        fi
    else
        echo -e "  ${YELLOW}[INFO]${NC} Базовый харденинг ядра и лимит логов не применялись (опционально)"
    fi

    if [ -x "$IPOPTS_GUARD_BIN" ]; then
        local ipopts_out
        if ipopts_out=$("$IPOPTS_GUARD_BIN" status 2>/dev/null); then
            echo -e "  ${GREEN}[OK]${NC}   Защита IPv4 IP-Options (CVE-2026-98432)"
            echo -e "         активна (${ipopts_out})"
        else
            echo -e "  ${RED}[FAIL] Служба защиты IP-Options установлена, но правило не активно!${NC}"
            ipopts_needs_fix=1
            ((issues++))
        fi
    else
        echo -e "  ${YELLOW}[INFO]${NC} Защита IP-Options не включена (меню «Защита SSH» -> п. 5)"
    fi

    echo -e "\n${CYAN}=========================================================${NC}"
    if [ "$issues" -eq 0 ]; then
        echo -e " ${GREEN}Итог диагностики: Проблем не обнаружено.${NC}"
    else
        echo -e " ${YELLOW}Итог диагностики: Обнаружено замечаний/ошибок: $issues.${NC}"
    fi

    if [ "$diag_mode" = "noninteractive" ]; then
        return $(( issues > 255 ? 255 : issues ))
    fi

    if [ "$issues" -gt 0 ]; then
        local fix_ans
        echo -e " ${YELLOW}Выполнить полное автоматическое восстановление?${NC}"
        read -r -p " (y/n, Enter - y): " fix_ans
        if [[ -z "$fix_ans" || "$fix_ans" =~ ^[yY]$ ]]; then
            echo -e " Выполняется полное автоисправление..."
            if ! dpkg --audit >/dev/null 2>&1 || ! apt-get check >/dev/null 2>&1; then
                dpkg --configure -a >> "$LOG_FILE" 2>&1 || true
                apt_safe install -f -y >> "$LOG_FILE" 2>&1 || true
            fi
            check_file_permissions
            apply_sysctl_tuning
            if [ "$sec_sysctl_needs_fix" -eq 1 ]; then
                _vps_apply_base_system_hardening
            elif [ -f "$SYSCTL_SEC_CONF" ]; then
                sysctl -p "$SYSCTL_SEC_CONF" >> "$LOG_FILE" 2>&1 || true
            fi
            ensure_sb_geo_resources "0"

            # 1. Восстановление AmneziaWG 3.1 и автомиграция Kill Switch в wg0.conf
            if [ -f "$WG_CONF" ]; then
                if ! check_awg31_support; then
                    install_deps || true
                else
                    ensure_kernel_dkms_sync
                fi
                modprobe amneziawg 2>/dev/null || true

                if [ "$wg_ks_needs_fix" -eq 1 ] || grep -q "masquerade" "$WG_CONF" 2>/dev/null || ! grep -q 'oifname .*sb0.* accept' "$WG_CONF" 2>/dev/null; then
                    local srv_priv cur_hpk l_port peers_blk tmp_wg_mig
                    srv_priv=$(grep -m1 "^[[:space:]]*PrivateKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
                    cur_hpk=$(grep -m1 "^[[:space:]]*HeaderProtectionKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
                    l_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
                    peers_blk=$(awk '/^# Client:|^\[Peer\]|^#PAUSED# \[Peer\]/{flag=1} flag{print}' "$WG_CONF")
                    if [ -n "$srv_priv" ]; then
                        tmp_wg_mig=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX")
                        write_server_interface_section "$tmp_wg_mig" "$srv_priv" "${l_port:-$SERVER_PORT}" "${cur_hpk:-$HEADER_KEY}"
                        [ -n "$peers_blk" ] && printf '%s\n' "$peers_blk" >> "$tmp_wg_mig"
                        chmod 600 "$tmp_wg_mig"
                        mv -f "$tmp_wg_mig" "$WG_CONF"
                    fi
                fi

                ensure_vpn_gen "force"
                [ "$unsynced_clients" -gt 0 ] && update_all_clients_obfuscation
                systemctl enable --now awg-quick@wg0 2>/dev/null || true
                systemctl restart awg-quick@wg0 2>/dev/null || true
            fi

            # 2. Восстановление подключенных внешних апстрим-туннелей (WG1/WG2, WARP, Psiphon, Opera)
            if [ -f "$CONF_DIR/extwg1.conf" ]; then
                mkdir -p /etc/wireguard && ln -sf "$CONF_DIR/extwg1.conf" /etc/wireguard/extwg1.conf 2>/dev/null || true
                systemctl enable --now awg-quick@extwg1 2>/dev/null || true
                systemctl restart awg-quick@extwg1 2>/dev/null || true
            fi
            if [ -f "$CONF_DIR/extwg2.conf" ]; then
                mkdir -p /etc/wireguard && ln -sf "$CONF_DIR/extwg2.conf" /etc/wireguard/extwg2.conf 2>/dev/null || true
                systemctl enable --now awg-quick@extwg2 2>/dev/null || true
                systemctl restart awg-quick@extwg2 2>/dev/null || true
            fi
            [ "${WARP_ENABLED:-off}" = "on" ] && ensure_warp_config "0" >/dev/null 2>&1 || true
            if [ -f "$PSIPHON_CONF" ]; then
                [ ! -x "$PSIPHON_BIN" ] && update_psiphon_resources
                apply_psiphon_country_config
                systemctl daemon-reload 2>/dev/null || true
                systemctl enable --now angum-psiphon.service 2>/dev/null || true
                systemctl restart angum-psiphon.service 2>/dev/null || true
            fi
            if [ -f "$OPERA_CONF" ]; then
                download_opera_proxy_bin "0"
                apply_opera_config
                systemctl enable --now angum-opera.service 2>/dev/null || true
                systemctl restart angum-opera.service 2>/dev/null || true
            fi

            # 2.5. Подготовка OpenFlux до сборки Sing-box (только если протокол не остановлен вручную)
            if [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                _ensure_openflux_user
                ensure_openflux_bin "0"
                rebuild_openflux_template
            fi

            # 3. Пересборка и перезапуск центрального маршрутизатора sing-box (sb0 + :10880) — один раз для всех протоколов
            setup_singbox_service
            setup_traffic_accounting "1"

            # 4. Восстановление NaiveProxy, Nginx-заглушки и запуск активных каналов OpenFlux
            if [ "${NAIVE_ENABLED:-off}" = "on" ] || [ -f "$NAIVE_CADDYFILE" ]; then
                deploy_nginx_decoy "preserve"
                ensure_caddy_naive_bin "0"
                rebuild_naive_caddyfile
                if command -v ufw >/dev/null 2>&1 && ufw status | grep -qiwE "(active|активен)"; then
                    ufw allow 80/tcp >> "$LOG_FILE" 2>&1 || true
                    ufw allow "${NAIVE_PORT:-443}/tcp" >> "$LOG_FILE" 2>&1 || true
                fi
                systemctl enable --now angum-naive.service 2>/dev/null || true
                systemctl restart angum-naive.service 2>/dev/null || true
            fi

            if [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                local _c_of
                while IFS= read -r _c_of; do
                    [ -z "$_c_of" ] && continue
                    _of_read_client_conf "$_c_of" || continue
                    if [ "$OF_C_PAUSED" != "1" ]; then
                        systemctl enable --now "angum-openflux@${_c_of}.service" 2>/dev/null || true
                        systemctl restart "angum-openflux@${_c_of}.service" 2>/dev/null || true
                    fi
                done < <(_of_list_clients)
                sleep 2
                while IFS= read -r _c_of; do
                    [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" 2>/dev/null && \
                        _of_refresh_client_link "$_c_of" >/dev/null 2>&1 || true
                done < <(_of_list_clients)
            fi

            # 5. Синхронизация правил UFW для SSH, AWG и интерфейса sb0 (с сохранением LIMIT)
            if command -v ufw >/dev/null 2>&1 && ufw status | grep -qiwE "(active|активен)"; then
                _ensure_ufw_ssh_ports_allowed
                if [ -f "$WG_CONF" ]; then
                    ufw allow "$SERVER_PORT/udp" >> "$LOG_FILE" 2>&1
                    ufw allow in on wg0 to any port 10880 proto tcp >> "$LOG_FILE" 2>&1 || true
                    ufw allow in on sb0 >> "$LOG_FILE" 2>&1 || true
                    ufw route allow in on wg0 out on sb0 >> "$LOG_FILE" 2>&1 || true
                    ufw route allow in on sb0 out on wg0 >> "$LOG_FILE" 2>&1 || true
                fi
                ufw reload >> "$LOG_FILE" 2>&1
            fi

            # 5.5. Пересборка подписок (после обновления OpenFlux и заглушки) и синхронизация Fail2Ban
            rebuild_client_subscriptions >/dev/null 2>&1 || true
            if [ "$f2b_needs_fix" -eq 1 ]; then
                _vps_configure_fail2ban "$(_vps_detect_current_ssh_port)" >/dev/null 2>&1 || true
            fi
            if [ "$ipopts_needs_fix" -eq 1 ]; then
                _vps_setup_ipopts_guard >/dev/null 2>&1 || true
            fi

            # 6. Перезапуск Watchdog
            setup_ext_watchdog >/dev/null 2>&1 || true

            invalidate_exit_ip_cache
            echo -e "${GREEN}Автоисправление всех узлов завершено!${NC}"
        fi
    fi
    read -r -p " Нажмите Enter для возврата в меню..."
}

delete_backup() {
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Удаление резервных копий"
    echo -e "${CYAN}=========================================================${NC}"

    mkdir -p "$BACKUP_DIR"
    local backups=()
    shopt -s nullglob
    mapfile -t backups < <(_list_backups_sorted "$BACKUP_DIR"/angum-backup-*.tar.gz "$BACKUP_DIR"/angum-net-clients-backup-*.tar.gz "$BACKUP_DIR"/angum-clients-backup-*.tar.gz)
    shopt -u nullglob

    if [ ${#backups[@]} -eq 0 ]; then
        echo -e " ${YELLOW}В каталоге $BACKUP_DIR нет резервных копий для удаления.${NC}"
        return 0
    fi

    local i=1 b_file b_base b_type
    for b_file in "${backups[@]}"; do
        b_base=$(basename "$b_file")
        if [[ "$b_base" == angum-clients-backup-* ]]; then
            b_type="${GREEN}[Только клиенты]${NC}"
        elif [[ "$b_base" == angum-net-clients-backup-* ]]; then
            b_type="${CYAN}[Сеть + Клиенты]${NC}"
        else
            b_type="${RED}[Полный бэкап]${NC}"
        fi
        echo -e " ${YELLOW}$i)${NC} $b_base ($(du -h "$b_file" | awk '{print $1}'))"
        echo -e "    $b_type"
        ((i++))
    done
    echo -e "========================================================="
    echo -e " ${YELLOW}A)${NC} Удалить ВСЕ резервные копии (${#backups[@]} шт.)"
    echo -e " ${YELLOW}0)${NC} Отмена"
    echo -e "${CYAN}=========================================================${NC}"

    local del_choice
    read -r -p " Выберите архив для удаления (1-$((i-1)), A или 0): " del_choice
    if [[ -z "$del_choice" || "$del_choice" == "0" ]]; then
        return 0
    elif [[ "$del_choice" =~ ^[aA]$ ]]; then
        local confirm_all
        read -r -p " Вы уверены, что хотите удалить ВСЕ резервные копии? (y/N): " confirm_all
        if [[ "$confirm_all" =~ ^[yY]$ ]]; then
            rm -f "$BACKUP_DIR"/angum-backup-*.tar.gz "$BACKUP_DIR"/angum-net-clients-backup-*.tar.gz "$BACKUP_DIR"/angum-clients-backup-*.tar.gz
            echo -e " ${GREEN}Все резервные копии успешно удалены!${NC}"
        fi
    elif [[ "$del_choice" =~ ^[0-9]+$ ]] && [ "$del_choice" -ge 1 ] && [ "$del_choice" -lt "$i" ]; then
        local target_del="${backups[$((del_choice-1))]}"
        local confirm_one
        read -r -p " Удалить архив $(basename "$target_del")? (y/N): " confirm_one
        if [[ "$confirm_one" =~ ^[yY]$ ]]; then
            rm -f "$target_del"
            echo -e " ${GREEN}Архив $(basename "$target_del") удален!${NC}"
        fi
    else
        echo -e " ${RED}Неверный выбор!${NC}"
    fi
}

restore_unified_backup() {
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Восстановление из резервной копии"
    echo -e "${CYAN}=========================================================${NC}"

    mkdir -p "$BACKUP_DIR"
    local backups=()
    shopt -s nullglob
    mapfile -t backups < <(_list_backups_sorted "$BACKUP_DIR"/angum-backup-*.tar.gz "$BACKUP_DIR"/angum-net-clients-backup-*.tar.gz "$BACKUP_DIR"/angum-clients-backup-*.tar.gz)
    shopt -u nullglob

    local target_archive=""
    if [ ${#backups[@]} -gt 0 ]; then
        echo -e " Архивы в ${YELLOW}$BACKUP_DIR${NC} (сверху самые свежие):"
        local i=1 b_file b_base b_type
        for b_file in "${backups[@]}"; do
            b_base=$(basename "$b_file")
            if [[ "$b_base" == angum-clients-backup-* ]]; then
                b_type="${GREEN}[Только клиенты]${NC}"
            elif [[ "$b_base" == angum-net-clients-backup-* ]]; then
                b_type="${CYAN}[Сеть + Клиенты]${NC}"
            else
                b_type="${RED}[Полный бэкап]${NC}"
            fi
            echo -e " ${YELLOW}$i)${NC} $b_base ($(du -h "$b_file" | awk '{print $1}'))"
            echo -e "    $b_type"
            ((i++))
        done
        echo -e "========================================================="
        echo -e " ${YELLOW}M)${NC} Указать произвольный путь к файлу архива (.tar.gz)"
        echo -e " ${YELLOW}0)${NC} Отмена"
        echo -e "${CYAN}=========================================================${NC}"
        local b_choice
        read -r -p " Выберите архив (1-$((i-1)), M или 0): " b_choice
        if [[ "$b_choice" == "0" || -z "$b_choice" ]]; then
            return 0
        elif [[ "$b_choice" =~ ^[mM]$ ]]; then
            read -r -p " Введите полный путь к архиву: " target_archive
        elif [[ "$b_choice" =~ ^[0-9]+$ ]] && [ "$b_choice" -ge 1 ] && [ "$b_choice" -lt "$i" ]; then
            target_archive="${backups[$((b_choice-1))]}"
        else
            echo -e " ${RED}Неверный выбор!${NC}"
            sleep 1
            return 1
        fi
    else
        echo -e " ${YELLOW}В каталоге $BACKUP_DIR резервных копий пока нет.${NC}"
        read -r -p " Введите полный путь к архиву (.tar.gz) или Enter для отмены: " target_archive
        [ -z "$target_archive" ] && return 0
    fi

    target_archive=$(echo "$target_archive" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    if [ ! -f "$target_archive" ]; then
        echo -e " ${RED}Ошибка: Файл '$target_archive' не найден!${NC}"
        return 1
    fi

    if ! _is_safe_tar_archive "$target_archive"; then
        echo -e " ${RED}Ошибка: Архив поврежден или содержит небезопасные пути (Path Traversal)!${NC}"
        return 1
    fi

    local arch_list
    arch_list=$(tar -tzf "$target_archive" 2>/dev/null) || {
        echo -e " ${RED}Ошибка чтения архива!${NC}"
        return 1
    }

    if echo "$arch_list" | grep -qE "(etc/amnezia/amneziawg/wg0\.conf|etc/angum-naive/Caddyfile|var/lib/angum-openflux/server\.conf)"; then
        echo -e "\n Выбран архив: ${YELLOW}$(basename "$target_archive")${NC} ${RED}[Полный бэкап]${NC}"
        echo " Что восстановить из этого архива?"
        echo " 1. Весь сервер целиком (сервер + сеть + клиенты)"
        echo " 2. Только сеть, Sing-box, туннели и клиентов"
        echo " 3. Только клиентов (AWG + Naive)"
        echo " 0. Отмена"
        local full_mode
        read -r -p " Ваш выбор (0-3, Enter - 1): " full_mode
        case "${full_mode:-1}" in
            1) restore_backup "$target_archive" ;;
            2) restore_net_clients_backup "$target_archive" ;;
            3) restore_clients_backup "$target_archive" ;;
            *) return 0 ;;
        esac
    elif echo "$arch_list" | grep -qE "(opt/angum/net_routing_manifest\.json|opt/angum/extwg_configs/|opt/angum/warp\.json)"; then
        echo -e "\n Выбран архив: ${YELLOW}$(basename "$target_archive")${NC} ${CYAN}[Сеть + Клиенты]${NC}"
        restore_net_clients_backup "$target_archive"
    elif echo "$arch_list" | grep -qE "(opt/angum/clients_manifest\.json|opt/angum/clients/|opt/angum/clients_peers\.bak|opt/angum/naive/users\.conf|opt/angum/openflux_clients/)"; then
        echo -e "\n Выбран архив: ${YELLOW}$(basename "$target_archive")${NC} ${GREEN}[Только клиенты]${NC}"
        restore_clients_backup "$target_archive"
    else
        echo -e " ${RED}Ошибка: Архив не является резервной копией Angum!${NC}"
        return 1
    fi
}

backup_menu() {
    while true; do
        clear
        mkdir -p "$BACKUP_DIR"
        local all_b=() b_cnt=0 b_total="0"
        shopt -s nullglob
        all_b=("$BACKUP_DIR"/angum-backup-*.tar.gz "$BACKUP_DIR"/angum-net-clients-backup-*.tar.gz "$BACKUP_DIR"/angum-clients-backup-*.tar.gz)
        shopt -u nullglob
        b_cnt=${#all_b[@]}
        if (( b_cnt > 0 )); then
            b_total=$(du -ch "${all_b[@]}" 2>/dev/null | awk 'END {print $1}')
        fi

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Резервное копирование и восстановление"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Каталог: ${YELLOW}$BACKUP_DIR${NC}"
        if (( b_cnt > 0 )); then
            echo -e " Архивов: ${GREEN}${b_cnt} шт.${NC} (${CYAN}${b_total}${NC})"
        else
            echo -e " Архивов: ${YELLOW}нет${NC}"
        fi
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Создать ПОЛНЫЙ бэкап (сервер + сеть + клиенты)"
        echo " 2. Создать бэкап СЕТИ И КЛИЕНТОВ (Sing-box + WG)"
        echo " 3. Создать бэкап ТОЛЬКО клиентов (AWG + Naive)"
        echo " -------------------------------------------------------"
        echo " 4. Восстановить из резервной копии"
        echo " 5. Удалить резервные копии"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"
        local b_opt
        read -r -p " Выберите действие (0-5): " b_opt
        case "${b_opt:-0}" in
            1) create_backup; read -r -p " Нажмите Enter..." ;;
            2) create_net_clients_backup; read -r -p " Нажмите Enter..." ;;
            3) create_clients_backup; read -r -p " Нажмите Enter..." ;;
            4) restore_unified_backup; read -r -p " Нажмите Enter..." ;;
            5) delete_backup; read -r -p " Нажмите Enter..." ;;
            0) return ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}

restart_server() {
    if [ ! -f "$WG_CONF" ]; then
        echo -e " ${RED}Сервер не установлен!${NC}"
        sleep 2
        return
    fi
    echo -e " ${YELLOW}Перезапуск службы протокола AWG...${NC}"
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" 2>/dev/null || true
    if systemctl restart awg-quick@wg0; then
        setup_traffic_accounting
        invalidate_exit_ip_cache
        echo -e " ${GREEN}Успешно!${NC}"
    else
        echo -e " ${RED}Ошибка при перезапуске! Проверьте: journalctl -u awg-quick@wg0 -e${NC}"
    fi
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

update_system() {
    local pause_mode="${1:-interactive}"
    if [ ! -f "$WG_CONF" ]; then
        echo -e " ${RED}Сервер не установлен!${NC}"
        sleep 2
        return
    fi

    echo -e " ${CYAN}Проверка обновлений модуля ядра и утилит AWG 3.1...${NC}"
    apt_safe update -q >> "$LOG_FILE" 2>&1 || true

    local old_dkms old_tools new_dkms new_tools
    old_dkms=$(dpkg-query -W -f='${Version}' amneziawg-dkms 2>/dev/null || echo "")
    old_tools=$(dpkg-query -W -f='${Version}' amneziawg-tools 2>/dev/null || echo "")

    if ! check_awg31_support; then
        install_deps "force" || return 1
    else
        apt_safe install -y --only-upgrade amneziawg amneziawg-dkms amneziawg-tools >> "$LOG_FILE" 2>&1 || true
        ensure_kernel_dkms_sync
    fi

    new_dkms=$(dpkg-query -W -f='${Version}' amneziawg-dkms 2>/dev/null || echo "")
    new_tools=$(dpkg-query -W -f='${Version}' amneziawg-tools 2>/dev/null || echo "")

    ensure_vpn_gen "force"
    apply_sysctl_tuning

    if [ "$old_dkms" = "$new_dkms" ] && [ "$old_tools" = "$new_tools" ] && lsmod 2>/dev/null | grep -q "^amneziawg"; then
        echo -e " ${GREEN}Уже установлена последняя версия AWG 3.1 (${new_tools:-актуально}). Перезапуск туннелей не требуется.${NC}"
        [[ "$pause_mode" != "nopause" && "$pause_mode" != "noninteractive" ]] && read -r -p " Нажмите Enter, чтобы продолжить..."
        return 0
    fi

    echo -e " ${GREEN}Обнаружено и установлено обновление AWG 3.1 (${old_tools:-нет} -> ${new_tools}).${NC}"
    echo -e " ${YELLOW}Перезагрузка модуля ядра amneziawg...${NC}"
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" 2>/dev/null || true

    local extwg1_was_active=0 extwg2_was_active=0
    if systemctl is-active --quiet awg-quick@extwg1 2>/dev/null || ip link show extwg1 >/dev/null 2>&1; then
        extwg1_was_active=1
        systemctl stop awg-quick@extwg1 2>/dev/null || true
        ip link delete extwg1 2>/dev/null || true
    fi
    if systemctl is-active --quiet awg-quick@extwg2 2>/dev/null || ip link show extwg2 >/dev/null 2>&1; then
        extwg2_was_active=1
        systemctl stop awg-quick@extwg2 2>/dev/null || true
        ip link delete extwg2 2>/dev/null || true
    fi

    systemctl stop awg-quick@wg0 2>/dev/null || true
    ip link delete wg0 2>/dev/null || true

    local wait_count=0
    while lsmod 2>/dev/null | grep -q "^amneziawg"; do
        modprobe -r amneziawg 2>/dev/null && break
        sleep 1
        ((wait_count++))
        [ "$wait_count" -ge 5 ] && break
    done
    modprobe amneziawg 2>/dev/null || true

    systemctl start awg-quick@wg0 2>/dev/null || true
    [ "$extwg1_was_active" -eq 1 ] && systemctl start awg-quick@extwg1 2>/dev/null || true
    [ "$extwg2_was_active" -eq 1 ] && systemctl start awg-quick@extwg2 2>/dev/null || true
    [ -x "$SINGBOX_UP" ] && systemctl is-active --quiet angum-singbox.service && "$SINGBOX_UP" >/dev/null 2>&1 || true
    setup_traffic_accounting

    if systemctl is-active --quiet awg-quick@wg0; then
        echo -e " ${GREEN}Служба перезапущена на обновленном модуле AWG 3.1${NC}"
    else
        echo -e " ${RED}Внимание: Служба не запустилась автоматически.${NC}"
        echo -e " ${RED}Проверьте логи или выполните reboot.${NC}"
    fi
    [[ "$pause_mode" != "nopause" && "$pause_mode" != "noninteractive" ]] && read -r -p " Нажмите Enter, чтобы продолжить..."
}

warn_if_ssh_over_vpn() {
    load_settings 2>/dev/null || true
    local ssh_client_ip="" ssh_client_port="" ssh_srv_ip="" ssh_srv_port=""
    if [ -n "${SSH_CONNECTION:-}" ]; then
        read -r ssh_client_ip ssh_client_port ssh_srv_ip ssh_srv_port <<< "$SSH_CONNECTION"
    else
        local my_tty
        my_tty=$(ps -o tty= -p $$ 2>/dev/null | tr -d '[:space:]')
        if [ -n "$my_tty" ] && [ "$my_tty" != "?" ]; then
            ssh_client_ip=$(who 2>/dev/null | awk -v t="$my_tty" '$2 == t && match($0, /\(([^)]+)\)/) {print substr($0, RSTART+1, RLENGTH-2); exit}')
        fi
    fi

    local detected_proto=""
    if [[ -n "$ssh_client_ip" && -n "${VPN_SUBNET:-}" && "$ssh_client_ip" == "${VPN_SUBNET}."* ]]; then
        detected_proto="AmneziaWG 3.1"
    elif [ -n "$ssh_client_ip" ]; then
        detected_proto=$(python3 - "$ssh_client_ip" "${ssh_srv_ip:-}" "${ssh_srv_port:-22}"             "${SERVER_IP:-}" "${NAIVE_DOMAIN:-}" "${NAIVE_PORT:-443}"             "$EXIT_IP_CACHE" "/run/angum-exit-ip-sec.cache" << 'PY_SSH_DETECT' 2>/dev/null || true
import sys, os, re, json, subprocess, urllib.request

(c_ip, s_ip, s_port, cfg_srv_ip, naive_dom, naive_port,
 exit_cache, sec_cache) = sys.argv[1:9]

def norm_ip(ip):
    ip = (ip or "").strip()
    return ip[7:] if ip.startswith("::ffff:") else ip

c_ip = norm_ip(c_ip)
s_ip = norm_ip(s_ip)
s_port = str(s_port or "22").strip()
naive_port = str(naive_port or "443").strip()

# 1. Collect all local IPv4 addresses on this VPS
local_ips = {"127.0.0.1"}
if s_ip:
    local_ips.add(s_ip)
if re.match(r"^\d{1,3}(?:\.\d{1,3}){3}$", cfg_srv_ip):
    local_ips.add(cfg_srv_ip)
try:
    out = subprocess.check_output(["ip", "-4", "-o", "addr", "show"], stderr=subprocess.DEVNULL, text=True)
    for m in re.finditer(r"inet\s+(\d{1,3}(?:\.\d{1,3}){3})/", out):
        local_ips.add(m.group(1))
except Exception:
    pass

local_hosts = set(local_ips) | {"localhost"}
if cfg_srv_ip:
    local_hosts.add(cfg_srv_ip.lower())
if naive_dom:
    local_hosts.add(naive_dom.lower())

# 2. Read cached exit IPs of Sing-box tunnels
exit_ips = set()
for cp in (exit_cache, sec_cache):
    if cp and os.path.exists(cp):
        try:
            parts = open(cp, "r", encoding="utf-8").read().strip().split()
            if len(parts) >= 3 and re.match(r"^\d{1,3}(?:\.\d{1,3}){3}$", parts[2]):
                exit_ips.add(parts[2])
        except Exception:
            pass

# 3. Inspect active sockets for angum-naive & openflux
naive_peers = set()
port_to_proc = {}
naive_running = False
openflux_running = False
try:
    ss_out = subprocess.check_output(["ss", "-Htnp"], stderr=subprocess.DEVNULL, text=True)
    for ln in ss_out.splitlines():
        cols = ln.split()
        if len(cols) < 5:
            continue
        l_addr, r_addr = cols[3], cols[4]
        proc_info = " ".join(cols[5:])
        is_naive = "angum-naive" in proc_info
        is_of = "openflux" in proc_info
        if is_naive:
            naive_running = True
        if is_of:
            openflux_running = True

        # Direct client IPs connected to NaiveProxy :443
        if is_naive and l_addr.endswith(f":{naive_port}"):
            rip = r_addr.rsplit(":", 1)[0].strip("[]")
            naive_peers.add(norm_ip(rip))

        # Local sockets from angum-naive / openflux to Sing-box 127.0.0.1:10881
        if r_addr == "127.0.0.1:10881" and ":" in l_addr:
            lport = l_addr.rsplit(":", 1)[1]
            if is_naive:
                port_to_proc[lport] = "NaiveProxy"
            elif is_of:
                port_to_proc[lport] = "OpenFlux"
except Exception:
    pass

# 4. Exact check via Sing-box Clash API (/connections)
try:
    with urllib.request.urlopen("http://127.0.0.1:9090/connections", timeout=1.0) as resp:
        conns = json.loads(resp.read().decode("utf-8")).get("connections") or []
    for conn in conns:
        md = conn.get("metadata") or {}
        if str(md.get("network", "")).lower() != "tcp":
            continue
        dport = str(md.get("destinationPort", "")).strip()
        if dport != s_port:
            continue
        dip = norm_ip(str(md.get("destinationIP", "")))
        host = str(md.get("host", "")).strip().lower()
        if dip not in local_ips and host not in local_hosts:
            continue

        # Confirm this SSH session did not bypass NaiveProxy directly from the same ISP IP
        if c_ip in naive_peers and c_ip not in local_ips and c_ip not in exit_ips:
            continue

        inb = str(md.get("inboundName") or md.get("inbound") or md.get("type") or "").lower()
        sport = str(md.get("sourcePort", "")).strip()
        if "local-mixed" in inb or "mixed" in inb:
            proto = port_to_proc.get(sport)
            if not proto:
                proto = "NaiveProxy" if naive_running else ("OpenFlux" if openflux_running else "NaiveProxy / Sing-box")
            print(proto)
            sys.exit(0)
        elif "tun" in inb or "redirect" in inb:
            print("AmneziaWG 3.1")
            sys.exit(0)
        else:
            print("VPN / Sing-box")
            sys.exit(0)
except Exception:
    pass

# 5. Fallback: loopback or VPS own IP
if c_ip in local_ips:
    if naive_running:
        print("NaiveProxy")
    elif openflux_running:
        print("OpenFlux")
    else:
        print("локальный туннель")
    sys.exit(0)

# 6. Fallback: SSH arrives from Sing-box cached exit IP while NaiveProxy / OpenFlux is active
if c_ip in exit_ips and c_ip not in naive_peers:
    if naive_running:
        print("NaiveProxy")
    elif openflux_running:
        print("OpenFlux")
    else:
        print("Sing-box")
    sys.exit(0)
PY_SSH_DETECT
        )
    fi

    if [ -n "$detected_proto" ]; then
        echo -e "
${RED}=========================================================${NC}"
        echo -e "${RED} ВНИМАНИЕ: Вы подключены к SSH через этот же VPN-туннель!${NC}"
        echo -e " Протокол: ${CYAN}${detected_proto}${NC} | IP сессии: ${YELLOW}${ssh_client_ip}${NC}"
        echo -e " Это действие ${RED}МГНОВЕННО ОБОРВЕТ${NC} ваше текущее SSH-соединение!"
        echo -e "${RED}=========================================================${NC}"
    else
        echo -e "
 ${YELLOW}Внимание:${NC}"
        echo -e " Соединения всех активных клиентов VPN будут прерваны."
    fi
}

stop_vpn_server() {
    if [ ! -f "$WG_CONF" ]; then
        echo -e " ${RED}Сервер не установлен!${NC}"; sleep 2; return
    fi
    if ! systemctl is-active --quiet awg-quick@wg0; then
        echo -e " ${YELLOW}Протокол AWG уже остановлен.${NC}"
        local start_ans
        read -r -p " Запустить протокол AWG сейчас? (y/n, Enter - y): " start_ans
        if [[ -z "$start_ans" || "$start_ans" =~ ^[yY]$ ]]; then
            systemctl start awg-quick@wg0 && setup_traffic_accounting && echo -e " ${GREEN}Протокол AWG запущен!${NC}"
        fi
        sleep 1
        return
    fi

    warn_if_ssh_over_vpn
    local confirm
	echo -e " Вы действительно хотите остановить протокол AWG?"
    read -r -p " (y/N): " confirm
    if [[ "$confirm" =~ ^[yY]$ ]]; then
        [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" 2>/dev/null || true
        systemctl stop awg-quick@wg0
        echo -e " ${YELLOW}Протокол AWG остановлен.${NC}"
    else
        echo -e " ${CYAN}Отменено.${NC}"
    fi
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

reboot_vps_server() {
    warn_if_ssh_over_vpn
    echo -e " Сервер VPS будет полностью перезагружен."
	echo -e " Доступ вернется через 30-60 секунд."
    local confirm
    read -r -p " Выполнить перезагрузку VPS сейчас? (y/N): " confirm
    if [[ "$confirm" =~ ^[yY]$ ]]; then
        ensure_kernel_dkms_sync
        [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" 2>/dev/null || true
        echo -e " Перезагрузка сервера..."
        sleep 2
        reboot
        exit 0
    else
        echo -e " ${CYAN}Перезагрузка отменена.${NC}"
        sleep 1
    fi
}

ensure_speedtest_cli() {
    local force="${1:-0}"
    if [ -x "/usr/local/bin/speedtest" ] && [ "$force" != "1" ]; then
        return 0
    fi

    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|aarch64) ;;
        *)
            echo -e "${RED} Архитектура $arch не поддерживается официальным Ookla Speedtest CLI.${NC}"
            return 1
            ;;
    esac

    echo -e "${CYAN} Загрузка официального Ookla Speedtest CLI ($arch)...${NC}"
    local tmp_dir
    tmp_dir=$(mktemp -d "$SESSION_TMP/speedtest.XXXXXX") || return 1
    local dl_url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-${arch}.tgz"

    if curl -fsSL --connect-timeout 10 --max-time 60 "$dl_url" -o "$tmp_dir/speedtest.tgz" && \
       tar -xzf "$tmp_dir/speedtest.tgz" -C "$tmp_dir" 2>/dev/null && \
       [ -f "$tmp_dir/speedtest" ]; then
        cp -f "$tmp_dir/speedtest" /usr/local/bin/speedtest
        chmod 755 /usr/local/bin/speedtest
        rm -rf "$tmp_dir"
        echo -e "${GREEN} Ookla Speedtest CLI успешно установлен!${NC}"
        return 0
    fi

    rm -rf "$tmp_dir"
    echo -e "${RED} Не удалось загрузить Ookla Speedtest CLI.${NC}"
    return 1
}

maintenance_menu() {
    while true; do
        clear
        load_settings 2>/dev/null || true
        local svc_st="${YELLOW}НЕ УСТАНОВЛЕНА${NC}"
        if [ -f "$WG_CONF" ]; then
            svc_st="${RED}ОСТАНОВЛЕНА${NC}"
            systemctl is-active --quiet awg-quick@wg0 && svc_st="${GREEN}РАБОТАЕТ${NC}"
        fi
        local nv_svc_st="${YELLOW}НЕ УСТАНОВЛЕНА${NC}"
        if [ -f "$NAIVE_CADDYFILE" ]; then
            nv_svc_st="${RED}ОСТАНОВЛЕНА${NC}"
            systemctl is-active --quiet angum-naive.service && nv_svc_st="${GREEN}РАБОТАЕТ${NC}"
        fi
        local of_svc_st="${YELLOW}НЕ УСТАНОВЛЕНА${NC}"
        if [ -f "$OPENFLUX_CONF" ]; then
            local _of_t _of_on _of_p _of_r
            IFS='|' read -r _of_t _of_on _of_p <<< "$(get_openflux_clients_counts)"
            _of_r=$(_of_active_instances_count)
            if [ "${OPENFLUX_ENABLED:-off}" != "on" ]; then
                of_svc_st="${YELLOW}ОСТАНОВЛЕНА ВРУЧНУЮ${NC}"
            elif (( _of_r > 0 )); then
                of_svc_st="${GREEN}РАБОТАЕТ (каналов: ${_of_r}/${_of_t})${NC}"
            elif (( _of_t == 0 )); then
                of_svc_st="${CYAN}ГОТОВА (нет клиентов)${NC}"
            else
                of_svc_st="${RED}ОСТАНОВЛЕНА (0/${_of_t})${NC}"
            fi
        fi
        local reb_st="${GREEN}Не требуется${NC}"
        [ -f /var/run/reboot-required ] && reb_st="${YELLOW}ТРЕБУЕТСЯ REBOOT (обновлено ядро)${NC}"

        local ufw_hdr="${RED}НЕ УСТАНОВЛЕН${NC}"
        if command -v ufw >/dev/null 2>&1; then
            local ufw_raw n_port ufw_open_str
            ufw_raw=$(ufw status 2>/dev/null || true)
            if echo "$ufw_raw" | grep -qiwE "(active|активен)"; then
                n_port="${NAIVE_PORT:-443}"
                local open_ports=() closed_ports=()
                if [ -f "$WG_CONF" ]; then
                    if echo "$ufw_raw" | grep -qE "(^|[[:space:]])${SERVER_PORT}/udp([[:space:]]|$)"; then
                        open_ports+=("${SERVER_PORT}/udp")
                    else
                        closed_ports+=("${SERVER_PORT}/udp")
                    fi
                fi
                if [ -f "$NAIVE_CADDYFILE" ]; then
                    if echo "$ufw_raw" | grep -qE "(^|[[:space:]])${n_port}/tcp([[:space:]]|$)"; then
                        open_ports+=("${n_port}/tcp")
                    else
                        closed_ports+=("${n_port}/tcp")
                    fi
                fi
                if [ ${#closed_ports[@]} -gt 0 ]; then
                    ufw_hdr="${RED}АКТИВЕН (ЗАКРЫТО: ${closed_ports[*]}!)${NC}"
                elif [ ${#open_ports[@]} -gt 0 ]; then
                    ufw_open_str="${open_ports[*]}"; ufw_open_str="${ufw_open_str// /, }"
                    ufw_hdr="${GREEN}АКТИВЕН (${ufw_open_str})${NC}"
                else
                    ufw_hdr="${GREEN}АКТИВЕН${NC}"
                fi
            else
                ufw_hdr="${YELLOW}ОТКЛЮЧЕН${NC}"
            fi
        fi

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Обслуживание и управление сервером VPS"
        echo -e "${CYAN}=========================================================${NC}"
        [ -f "$WG_CONF" ]         && echo -e " Протокол AWG 3.1:     $svc_st"
        [ -f "$NAIVE_CADDYFILE" ] && echo -e " Протокол NaiveProxy:  $nv_svc_st"
        [ -f "$OPENFLUX_CONF" ]   && echo -e " Протокол OpenFlux:    $of_svc_st"
        echo -e " Ядро Linux:           ${YELLOW}$(uname -r)${NC}"
        echo -e " Фаервол UFW:          $ufw_hdr"
        echo -e " Статус ребута:        $reb_st"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Полная диагностика сервера и автоисправление"
        echo " 2. Резервное копирование и восстановление (Бэкап)"
        echo " 3. Обновление компонентов"
        echo " 4. Просмотр логов установки и работы"
        if [ ! -f "$WG_CONF" ]; then
            echo -e " 5. ${GREEN}Доустановить второй протокол AmneziaWG 3.1${NC}"
        elif [ ! -f "$NAIVE_CADDYFILE" ]; then
            echo -e " 5. ${GREEN}Доустановить второй протокол NaiveProxy (TCP:443)${NC}"
        else
            echo " 5. Перезапустить все службы VPN и маршрутизации"
        fi
        if [ ! -f "$OPENFLUX_CONF" ]; then
            echo -e " 6. ${GREEN}Установить протокол OpenFlux (обход белых списков)${NC}"
        else
            echo " 6. Настройки и управление OpenFlux"
        fi
        echo " 7. Telegram-бот управления (установка / админы / логи)"
        echo " 8. Защита SSH и харденинг сервера"
        echo " 9. Перезагрузить сервер VPS (Reboot)"
        echo -e " 10. ${RED}Полное удаление сервера и всех клиентов${NC}"
        echo " 0. Назад в главное меню"
        echo -e "${CYAN}=========================================================${NC}"
        local m_opt
        read -r -p " Выберите действие (0-10): " m_opt
        case "${m_opt:-0}" in
            1) run_server_diagnostics ;;
            2) backup_menu ;;
            3) external_resources_menu ;;
            4) view_logs ;;
            5)
                if [ ! -f "$WG_CONF" ]; then
                    install_server_awg
                elif [ ! -f "$NAIVE_CADDYFILE" ]; then
                    install_naive_server
                else
                    warn_if_ssh_over_vpn
                    [ -f "$WG_CONF" ] && systemctl restart awg-quick@wg0 2>/dev/null || true
                    [ -f "$NAIVE_CADDYFILE" ] && systemctl restart angum-naive.service 2>/dev/null || true
                    reload_active_singbox >/dev/null 2>&1 || true
                    if [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                        local _c_of
                        while IFS= read -r _c_of; do
                            [ -z "$_c_of" ] && continue
                            _of_read_client_conf "$_c_of" || continue
                            [ "$OF_C_PAUSED" != "1" ] && systemctl restart "angum-openflux@${_c_of}.service" 2>/dev/null || true
                        done < <(_of_list_clients)
                    fi
                    echo -e " ${GREEN}Все активные службы успешно перезапущены!${NC}"
                    sleep 1
                fi
                ;;
            6)
                if [ ! -f "$OPENFLUX_CONF" ]; then
                    install_openflux_server
                else
                    openflux_server_menu
                fi
                ;;
            7) telegram_bot_menu ;;
            8) ssh_hardening_menu ;;
            9) reboot_vps_server ;;
            10)
                uninstall
                if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
                    return
                fi
                ;;
            0) return ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}

_purge_system_core() {
    local mode="${1:-uninstall}" # uninstall | cleanup

    load_settings 2>/dev/null || true
    local cfg_port="" wan_if
    if [ -f "$WG_CONF" ]; then
        cfg_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    fi
    wan_if=$(get_wan_interface)

    echo -e " ${CYAN}[1/6]${NC} Остановка служб, таймеров и внешних туннелей..."
    local svc
    for svc in awg-quick@wg0 awg-quick@extwg1 awg-quick@extwg2 \
               wg-quick@wg0 wg-quick@extwg1 wg-quick@extwg2 \
               angum-singbox.service \
               angum-psiphon.service \
               angum-opera.service \
               angum-naive.service \
               angum-watchdog.timer angum-watchdog.service \
               angum-geo-update.timer angum-geo-update.service \
               angum-traffic.timer angum-traffic.service angum-traffic-shutdown.service \
               angum-bot.service \
               angum-ipopts-guard.service; do
        systemctl disable --now "$svc" >/dev/null 2>&1 || true
    done
    local _c_of
    while IFS= read -r _c_of; do
        [ -n "$_c_of" ] && systemctl disable --now "angum-openflux@${_c_of}.service" >/dev/null 2>&1 || true
    done < <(_of_list_clients)
    rm -f "$WATCHDOG_TMR" "$WATCHDOG_SVC" "$SINGBOX_SVC" "$PSIPHON_SVC" "$OPERA_SVC" "$NAIVE_SVC" "$OPENFLUX_SVC_TPL" \
          /etc/systemd/system/angum-geo-update.timer /etc/systemd/system/angum-geo-update.service \
          /etc/systemd/system/angum-traffic.timer /etc/systemd/system/angum-traffic.service \
          /etc/systemd/system/angum-traffic-shutdown.service \
          "$BOT_SVC" "$IPOPTS_GUARD_SVC" "$IPOPTS_GUARD_BIN" 2>/dev/null || true

    echo -e " ${CYAN}[2/6]${NC} Удаление интерфейсов и таблиц маршрутизации..."
    awg-quick down wg0 >/dev/null 2>&1 || true
    local iface tst_if
    for iface in wg0 sb0 extwg1 extwg2 psiphon0 opera0; do
        ip link delete "$iface" 2>/dev/null || true
    done
    for tst_if in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep -E '^angumtst'); do
        ip link delete "$tst_if" 2>/dev/null || true
    done
    cleanup_routing_rules "all"

    echo -e " ${CYAN}[3/6]${NC} Очистка правил nftables, iptables и UFW..."
    nft delete table ip angum-wg-wg0 2>/dev/null || true
    nft delete table ip6 angum-wg-wg0 2>/dev/null || true
    nft delete table ip angum_tunnel_stats 2>/dev/null || true
    nft delete table ip angum_of_stats 2>/dev/null || true
    nft delete table ip angum_ipopts_guard 2>/dev/null || true

    if command -v iptables >/dev/null 2>&1; then
        iptables -D INPUT -i wg0 -p tcp --dport 10880 -j ACCEPT 2>/dev/null || true
        iptables -D INPUT -i sb0 -j ACCEPT 2>/dev/null || true
        iptables -D FORWARD -i wg0 -o sb0 -j ACCEPT 2>/dev/null || true
        iptables -D FORWARD -i sb0 -o wg0 -j ACCEPT 2>/dev/null || true
    fi

    if command -v ufw >/dev/null 2>&1; then
        [ -n "${SERVER_PORT:-}" ] && ufw --force delete allow "$SERVER_PORT/udp" >/dev/null 2>&1 || true
        [ -n "$cfg_port" ] && [ "$cfg_port" != "${SERVER_PORT:-}" ] && ufw --force delete allow "$cfg_port/udp" >/dev/null 2>&1 || true
        [ -n "${NAIVE_PORT:-}" ] && ufw --force delete allow "${NAIVE_PORT}/tcp" >/dev/null 2>&1 || true
        ufw --force delete allow 80/tcp >/dev/null 2>&1 || true
        ufw delete allow in on wg0 to any port 10880 proto tcp >/dev/null 2>&1 || true
        ufw delete allow in on sb0 >/dev/null 2>&1 || true
        ufw route delete allow in on wg0 out on sb0 >/dev/null 2>&1 || true
        ufw route delete allow in on sb0 out on wg0 >/dev/null 2>&1 || true
        ufw route delete allow in on wg0 out on "$wan_if" >/dev/null 2>&1 || true
        ufw route delete allow in on wg0 out on extwg1 >/dev/null 2>&1 || true
        ufw route delete allow in on wg0 out on extwg2 >/dev/null 2>&1 || true
        ufw route delete allow in on wg0 out on "$wan_if" to any port 53 >/dev/null 2>&1 || true
        ufw reload >/dev/null 2>&1 || true
    fi

    echo -e " ${CYAN}[4/6]${NC} Выгрузка модуля ядра и удаление пакетов DKMS..."
    local wait_count=0
    while lsmod 2>/dev/null | grep -q "^amneziawg"; do
        modprobe -r amneziawg 2>/dev/null && break
        sleep 1
        ((wait_count++))
        [ "$wait_count" -ge 5 ] && break
    done

    if dpkg -l 2>/dev/null | grep -qE "amneziawg"; then
        apt_safe purge -y amneziawg amneziawg-dkms amneziawg-tools >/dev/null 2>&1 || true
    fi
    rm -f /etc/apt/sources.list.d/*amnezia* /etc/apt/trusted.gpg.d/*amnezia* "$AMNEZIA_PPA_KEYRING" 2>/dev/null || true

    if command -v dkms >/dev/null 2>&1; then
        local dkms_mod mod_ver
        for dkms_mod in /usr/src/amneziawg-* /var/lib/dkms/amneziawg/*; do
            if [ -d "$dkms_mod" ]; then
                mod_ver=$(basename "$dkms_mod" | sed 's/^amneziawg-//')
                [[ "$mod_ver" =~ ^[0-9] ]] && dkms remove amneziawg/"$mod_ver" --all >/dev/null 2>&1 || true
            fi
        done
    fi
    rm -rf /usr/src/amneziawg-* /var/lib/dkms/amneziawg 2>/dev/null || true
    find /lib/modules/ -name "amneziawg.ko*" -delete 2>/dev/null || true
    depmod -a 2>/dev/null || true

    echo -e " ${CYAN}[5/6]${NC} Очистка NaiveProxy, OpenFlux и заглушки Nginx..."
    rm -rf "$NAIVE_CADDY_DIR" "$NAIVE_DIR" "$NGINX_DECOY_DIR" "$OPENFLUX_DIR" "$SUBS_DIR"
    rm -f "$NAIVE_BIN" "$OPENFLUX_BIN" "$NGINX_DECOY_CONF" /etc/nginx/sites-enabled/angum-decoy.conf "$NGINX_SUBS_INC" \
          /run/angum-subs-sync.stamp /run/angum-subs-sync.need /run/angum-limit-actions.tmp
    userdel "$OPENFLUX_USER" >/dev/null 2>&1 || true
    systemctl reload nginx >/dev/null 2>&1 || true

    echo -e " ${CYAN}[6/6]${NC} Удаление рабочих директорий и системных хуков..."
    rm -rf "$CONF_DIR" "$WORKDIR" /etc/wireguard/extwg1.conf /etc/wireguard/extwg2.conf
    rmdir /etc/amnezia 2>/dev/null || true
    rm -f /etc/sysctl.d/99-angum.conf /etc/sysctl.d/99-angum-ext.conf \
          /etc/modules-load.d/amneziawg.conf /etc/apt/apt.conf.d/99-angum-kernel-sync \
          /usr/bin/awg /usr/bin/awg-quick /usr/local/bin/awg /usr/local/bin/awg-quick \
          /lib/systemd/system/awg-quick@.service /usr/lib/systemd/system/awg-quick@.service \
          /etc/systemd/system/multi-user.target.wants/awg-quick@*.service \
          /etc/systemd/resolved.conf.d/99-fast-dns.conf \
          /run/angum-wg-probes.cache /run/angum-naive.sock \
          /run/angum-naive-stats.json /run/angum-traffic.lock 2>/dev/null || true
    invalidate_exit_ip_cache

    if [ "$mode" = "uninstall" ]; then
        rm -f "$LOG_FILE" "$SHORTCUT_BIN" 2>/dev/null || true
        rm -rf "$ANGUM_INSTALL_BASE" 2>/dev/null || true
        apt_safe autoremove -y >/dev/null 2>&1 || true
    fi

    systemctl is-active --quiet systemd-resolved 2>/dev/null && systemctl restart systemd-resolved >/dev/null 2>&1 || true
    systemctl daemon-reload 2>/dev/null || true
    systemctl reset-failed 2>/dev/null || true
    sysctl --system >/dev/null 2>&1 || true
}

uninstall() {
    local CONFIRM
    warn_if_ssh_over_vpn
    read -r -p " ПОЛНОСТЬЮ УДАЛИТЬ СЕРВЕР И ВСЕХ КЛИЕНТОВ? (y/n): " CONFIRM
    [[ ! "$CONFIRM" =~ ^[yY]$ ]] && return 0

    if [ -f "$WG_CONF" ] || [ -f "$NAIVE_CADDYFILE" ] || [ -f "$OPENFLUX_CONF" ]; then
        echo -e "\n ${CYAN}Создание обязательного страховочного бэкапа перед удалением...${NC}"
        if ! create_backup; then
            echo -e " ${RED}Ошибка: Не удалось создать страховочный бэкап ключей и конфигов!${NC}"
            echo -e " ${YELLOW}Удаление прервано для защиты данных.${NC}"
            local force_no_bkp
            read -r -p " Введите YES (заглавными), чтобы удалить БЕЗ бэкапа, или Enter для отмены: " force_no_bkp
            if [ "$force_no_bkp" != "YES" ]; then
                echo -e " ${CYAN}Удаление отменено.${NC}"
                return 1
            fi
        fi
    fi

    _purge_system_core "uninstall"

    echo -e " ${GREEN}Сервер полностью удален из системы!${NC}"
    if [ -d "$BACKUP_DIR" ]; then
        echo -e " ${CYAN}Страховочная копия сохранена в: ${YELLOW}${BACKUP_DIR}${NC}"
        local del_bkp
        read -r -p " Удалить папку с бэкапами ($BACKUP_DIR)? (y/n, Enter - n): " del_bkp
        if [[ "$del_bkp" =~ ^[yY]$ ]]; then
            rm -rf "$BACKUP_DIR"
            echo -e " ${GREEN}Резервные копии удалены.${NC}"
        fi
    fi
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

force_cleanup_tails() {
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Принудительная очистка всех хвостов старых установок"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Удалить все остаточные сервисы, интерфейсы и конфиги?"
    warn_if_ssh_over_vpn
    local confirm
    read -r -p " (y/N): " confirm
    [[ ! "$confirm" =~ ^[yY]$ ]] && return 0

    _purge_system_core "cleanup"

    echo -e " ${GREEN}Полная очистка всех хвостов успешно завершена!${NC}"
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

view_logs() {
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Логи установки и работы ($LOG_FILE)"
    echo -e "${CYAN}=========================================================${NC}"

    if [ -f "$LOG_FILE" ]; then
        tail -n 100 "$LOG_FILE"
    else
        echo -e "${YELLOW}Файл логов не найден. Установка еще не проводилась.${NC}"
    fi

    echo -e "\n${CYAN}=========================================================${NC}"
    read -r -p " Нажмите Enter для возврата в меню..."
}

handle_cli_args() {
    [ $# -eq 0 ] && return 0

    case "$1" in
        api)
            angum_api_dispatch "${@:2}"
            exit $?
            ;;
        --status)
            load_settings 2>/dev/null || true
            local awg_st="НЕ УСТАНОВЛЕН" naive_st="НЕ УСТАНОВЛЕН"
            if [ -f "$WG_CONF" ]; then
                systemctl is-active --quiet awg-quick@wg0 && awg_st="${GREEN}РАБОТАЕТ (${SERVER_IP:-?}:${SERVER_PORT})${NC}" || awg_st="${RED}ОСТАНОВЛЕН${NC}"
            fi
            if [ -f "$NAIVE_CADDYFILE" ]; then
                systemctl is-active --quiet angum-naive.service && naive_st="${GREEN}РАБОТАЕТ (${NAIVE_DOMAIN}:${NAIVE_PORT:-443})${NC}" || naive_st="${RED}ОСТАНОВЛЕН${NC}"
            fi
            echo -e "${CYAN}=========================================================${NC}"
            echo -e " AmneziaWG 3.1: $awg_st"
            echo -e " NaiveProxy:    $naive_st"
            if [ -f "$OPENFLUX_CONF" ]; then
                local _of_t _of_on _of_p _of_r of_st="${RED}ОСТАНОВЛЕН${NC}"
                IFS='|' read -r _of_t _of_on _of_p <<< "$(get_openflux_clients_counts)"
                _of_r=$(_of_active_instances_count)
                if [ "${OPENFLUX_ENABLED:-off}" != "on" ]; then
                    of_st="${YELLOW}ОСТАНОВЛЕН ВРУЧНУЮ${NC}"
                elif (( _of_r > 0 )); then
                    of_st="${GREEN}РАБОТАЕТ (каналов: ${_of_r}/${_of_t})${NC}"
                elif (( _of_t == 0 )); then
                    of_st="${CYAN}ГОТОВ (нет клиентов)${NC}"
                fi
                echo -e " OpenFlux:      $of_st"
            fi
            echo -e " Режим:         $(get_active_tunnel_status_str)"
            echo -e " Туннель:       $(get_current_active_tunnel_info 16)"
            echo -e " IP выхода:     ${GREEN}$(get_real_exit_ip "0")${NC}"
            local sec_ip
            sec_ip=$(get_secondary_exit_ip "0")
            [ -n "$sec_ip" ] && echo -e " IP сайтов:     ${GREEN}${sec_ip}${NC}"
            echo -e " Трафик (мес):  ${YELLOW}$(get_monthly_traffic "0")${NC}"
            echo -e "${CYAN}=========================================================${NC}"
            exit 0
            ;;
        --diag)
            run_server_diagnostics "noninteractive"
            exit $?
            ;;
        --backup)
            create_backup
            exit $?
            ;;
        --backup-net)
            create_net_clients_backup
            exit $?
            ;;
        --backup-clients)
            create_clients_backup
            exit $?
            ;;
        --update-geo)
            ensure_sb_geo_resources "1" || exit 1
            if systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
                reload_active_singbox || exit 1
            fi
            exit 0
            ;;
        --rebuild-subs)
            rebuild_client_subscriptions
            exit $?
            ;;
        --pause-auto)
            local _pc="${2:-}" _pr="${3:-quota}"
            [ -n "$_pc" ] || exit 1
            load_settings 2>/dev/null || true
            toggle_pause_client "$_pc" "force_pause" >/dev/null 2>&1 || true
            _set_client_meta_field "$_pc" "auto_paused_reason" "$_pr" >/dev/null 2>&1 || true
            logger -t angum-limits "Auto-paused client ${_pc} (reason: ${_pr})" 2>/dev/null || true
            _angum_emit_event "client_auto_paused" "$_pc" "$_pr"
            exit 0
            ;;
        --unpause-auto)
            local _uc="${2:-}"
            [ -n "$_uc" ] || exit 1
            load_settings 2>/dev/null || true
            toggle_pause_client "$_uc" "force_unpause" >/dev/null 2>&1 || true
            logger -t angum-limits "Auto-resumed client ${_uc} (monthly quota reset)" 2>/dev/null || true
            _angum_emit_event "client_auto_resumed" "$_uc" "monthly_reset"
            exit 0
            ;;
        --check-update)
            check_angum_update
            exit $?
            ;;
        --self-update)
            self_update_angum "${2:-}" "cli"
            exit $?
            ;;
        --rollback)
            rollback_angum "cli"
            exit $?
            ;;
        --bot)
            telegram_bot_menu
            exit $?
            ;;
        -v|--version)
            echo "Angum ${ANGUM_VERSION}"
            exit 0
            ;;
        -h|--help)
            echo "Использование: angum [ОПЦИЯ]  (версия ${ANGUM_VERSION})"
            echo "  (без аргументов)      Запуск интерактивного меню"
            echo "  --status              Краткий статус сервера, туннелей и трафика"
            echo "  --diag                Неинтерактивная диагностика (код возврата = числу ошибок)"
            echo "  --check-update        Проверить наличие новой версии Angum на GitHub"
            echo "  --self-update [vX.Y]  Обновить Angum до последнего (или указанного) релиза"
            echo "  --rollback            Откатить Angum на предыдущую установленную версию"
            echo "  --backup              Создать полную резервную копию"
            echo "  --backup-net          Создать бэкап сети и клиентов"
            echo "  --backup-clients      Создать бэкап только клиентов"
            echo "  --rebuild-subs        Пересобрать единые подписки клиентов (/s/...)"
            echo "  --update-geo          Обновить базы GeoIP/Geosite/GeoBlock и применить"
            echo "  --bot                 Меню установки и управления Telegram-ботом"
            echo "  api <команда> [...]   JSON API для Telegram-бота и автоматизации"
            exit 0
            ;;
        *)
            echo -e "${RED}Неизвестный аргумент: $1${NC} (используйте --help)" >&2
            exit 1
            ;;
    esac
}
