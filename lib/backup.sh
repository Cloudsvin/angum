#!/bin/bash
# Angum — Backups & Restore (Full, Net+Clients, Clients)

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
        "var/www/angum-decoy-xray" \
        "var/www/angum-decoy-cdn" \
        "etc/systemd/system/angum-xray.service" \
        "etc/nginx/sites-available/angum-decoy.conf" \
        "etc/nginx/angum-subs.inc" \
        "etc/nginx/conf.d/angum-subs-map.conf" \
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
            _b_c = (cfg.get("SERVER_COUNTRY") or "").strip()
            _b_d = (cfg.get("NAIVE_DOMAIN") or "").strip()
            _b_lbl = f"{_b_c} - {_b_d}" if (_b_c and _b_d) else (_b_c or _b_d)
            awg_link = parse_and_generate_link(conf_text, client_name="Client", label=_b_lbl)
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

    if [ -f "$XRAY_CONF" ] && declare -F rebuild_xray_config >/dev/null 2>&1; then
        rebuild_xray_config >/dev/null 2>&1 || true
        _xray_restart_and_verify >/dev/null 2>&1 || true
    fi

    if [ ! -x "$WORKDIR/traffic_flush.sh" ] || ! grep -q "sharing_guard_v5" "$WORKDIR/traffic_flush.sh" 2>/dev/null; then
        setup_traffic_accounting "1" >/dev/null 2>&1 || true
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
    systemctl stop angum-xray.service 2>/dev/null || true
    systemctl stop angum-psiphon.service 2>/dev/null || true
    systemctl stop angum-opera.service 2>/dev/null || true
    local _c_of
    while IFS= read -r _c_of; do
        [ -n "$_c_of" ] && systemctl stop "angum-openflux@${_c_of}.service" 2>/dev/null || true
    done < <(_of_list_clients)

    echo -e " Очистка старых профилей и распаковка резервной копии..."
    rm -rf "$CLIENTS_DIR" "$NAIVE_DIR" "$XRAY_DIR" "$CONF_DIR" "$NAIVE_CADDY_DIR" "$WORKDIR/warp" "$OPENFLUX_DIR" "$SUBS_DIR" "$NGINX_DECOY_DIR" "$NGINX_DECOY_XRAY_DIR" "$NGINX_DECOY_CDN_DIR" 2>/dev/null || true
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

    if [ -f "$XRAY_CONF" ] && declare -F rebuild_xray_config >/dev/null 2>&1; then
        ensure_xray_bin "0" >/dev/null 2>&1 || true
        rebuild_xray_config >/dev/null 2>&1 || true
        setup_xray_service
        deploy_xray_decoys >/dev/null 2>&1 || true
        deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
        rebuild_naive_caddyfile >/dev/null 2>&1 || true
        reload_or_restart_naive >/dev/null 2>&1 || true
        _xray_restart_and_verify >/dev/null 2>&1 || true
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
    [ -f "$XRAY_CONF" ] && ! systemctl is-active --quiet angum-xray.service && restore_ok=0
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

ensure_offsite_backup_key() {
    local force_rotate="${1:-0}"
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    local key_f="${OFFSITE_BKP_KEY:-$WORKDIR/offsite_backup.key}"
    if [ "$force_rotate" = "1" ] || [ ! -s "$key_f" ]; then
        local new_k
        new_k=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 28)
        printf '%s\n' "$new_k" | write_atomic "$key_f" 600
    fi
    tr -d ' \t\r\n' < "$key_f"
}

setup_offsite_backup_timer() {
    ensure_offsite_backup_key "0" >/dev/null
    cat << EOF > "${OFFSITE_BKP_SVC:-/etc/systemd/system/angum-offsite-backup.service}"
[Unit]
Description=Angum Weekly Encrypted Offsite Backup to Telegram
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SHORTCUT_BIN --offsite-backup
EOF

    cat << 'EOF' > "${OFFSITE_BKP_TMR:-/etc/systemd/system/angum-offsite-backup.timer}"
[Unit]
Description=Send Encrypted Angum Offsite Backup to Telegram Owner weekly

[Timer]
OnCalendar=weekly
RandomizedDelaySec=2h
Persistent=true
Unit=angum-offsite-backup.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable --now angum-offsite-backup.timer >/dev/null 2>&1 || true
}

remove_offsite_backup_timer() {
    systemctl disable --now angum-offsite-backup.timer >/dev/null 2>&1 || true
    systemctl stop angum-offsite-backup.service >/dev/null 2>&1 || true
    rm -f "${OFFSITE_BKP_TMR:-/etc/systemd/system/angum-offsite-backup.timer}" "${OFFSITE_BKP_SVC:-/etc/systemd/system/angum-offsite-backup.service}"
    systemctl daemon-reload 2>/dev/null || true
}

run_offsite_backup_to_telegram() {
    load_settings 2>/dev/null || true
    [ -f "${BOT_CONF:-$WORKDIR/bot.json}" ] || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    local key_pass
    key_pass=$(ensure_offsite_backup_key "0")
    [ -n "$key_pass" ] || return 1

    create_backup >/dev/null 2>&1 || return 1
    local latest_f="" enc_f="" orig_name=""
    shopt -s nullglob
    latest_f=$(_list_backups_sorted "$BACKUP_DIR"/angum-backup-*.tar.gz | head -n 1)
    shopt -u nullglob
    [ -f "$latest_f" ] || return 1

    orig_name="$(basename "$latest_f").enc"
    enc_f="/tmp/${orig_name}.$$"
    if ! ANGUM_OFFSITE_PASS="$key_pass" openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt -in "$latest_f" -out "$enc_f" -pass env:ANGUM_OFFSITE_PASS >/dev/null 2>&1; then
        rm -f "$enc_f"
        return 1
    fi
    chmod 600 "$enc_f"
    local send_rc=0
    python3 "${ANGUM_ROOT}/py/tg_bot.py" --config "${BOT_CONF:-$WORKDIR/bot.json}" --send-offsite-backup "$enc_f" --orig-name "$orig_name" >/dev/null 2>&1 || send_rc=$?
    rm -f "$enc_f"
    if [ "$send_rc" -eq 0 ]; then
        date +%s | write_atomic "${OFFSITE_BKP_STAMP:-$WORKDIR/offsite_backup.last}" 600
        python3 "${ANGUM_ROOT}/py/angum/audit.py" --log "${AUDIT_LOG:-$WORKDIR/audit.jsonl}" --append             --actor-id "0" --actor-role "system" --actor-name "Timer"             --action "offsite_backup_send" --target "$orig_name" --detail "weekly_encrypted_tg" >/dev/null 2>&1 || true
    fi
    return "$send_rc"
}
