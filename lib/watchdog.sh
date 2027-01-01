#!/bin/bash
# Angum — Watchdog Service/Timer & Geo Auto-Update

remove_ext_watchdog() {
    systemctl disable --now angum-watchdog.timer >/dev/null 2>&1 || true
    systemctl stop angum-watchdog.service >/dev/null 2>&1 || true
    rm -f "$WATCHDOG_TMR" "$WATCHDOG_SVC" "$WATCHDOG_SCRIPT"
    systemctl daemon-reload 2>/dev/null || true
}

setup_ext_watchdog() {
    load_settings 2>/dev/null || true
    local wd_int="${WATCHDOG_INTERVAL_MIN:-2}"
    case "$wd_int" in
        1|2|5|10) ;;
        *) wd_int="2" ;;
    esac
    mkdir -p "$WORKDIR"
    ensure_wg_render_helper
    cat << 'EOF' > "$WATCHDOG_SCRIPT"
#!/bin/bash
# watchdog_v2_entrypoints watchdog_v3_warp_reprobe watchdog_v4_sliding_warp watchdog_v5_ext_warp watchdog_v6_full_guard
WD_LOCK_FILE="/run/angum-watchdog.lock"
INSTALLER_LOCK="/run/angum-installer.lock"
CONF_DIR="/etc/amnezia/amneziawg"
EXTWG_DIR="/opt/angum/extwg_configs"
SETTINGS_CONF="/opt/angum/settings.conf"
PSIPHON_CONF="/opt/angum/psiphon/psiphon.config"
OPERA_CONF="/opt/angum/opera/opera.conf"
WARP_CONF="/opt/angum/warp.json"
RENDER_WG="/opt/angum/render_wg.sh"
FAIL_DIR="/run/angum-watchdog-fails"

exec 201>"$WD_LOCK_FILE"
if ! flock -n 201; then
    exit 0
fi

# Skip cycle gently if interactive installer/API holds write lock right now
installer_busy() {
    exec 203>"$INSTALLER_LOCK"
    if flock -n 203; then
        flock -u 203
        exec 203>&-
        return 1
    fi
    exec 203>&-
    return 0
}
installer_busy && exit 0

mkdir -p "$FAIL_DIR" && chmod 700 "$FAIL_DIR"
[ -x /opt/angum/traffic_flush.sh ] && /opt/angum/traffic_flush.sh >/dev/null 2>&1 || true

clear_caches() {
    rm -f /run/angum-exit-ip.cache /run/angum-exit-ip-sec.cache /run/angum-tunnels-rtt.cache /run/angum-wg-probes.cache 2>/dev/null || true
}

fail_inc() {
    local f="$FAIL_DIR/$1" c=0
    [ -f "$f" ] && c=$(cat "$f" 2>/dev/null || echo 0)
    [[ ! "$c" =~ ^[0-9]+$ ]] && c=0
    c=$(( c + 1 ))
    printf '%s\n' "$c" > "$f"
    echo "$c"
}

fail_reset() {
    rm -f "$FAIL_DIR/$1" 2>/dev/null || true
}

warm_singbox_urltest() {
    systemctl is-active --quiet angum-singbox.service 2>/dev/null || return 0
    python3 - << 'PY_WARM' >/dev/null 2>&1 || true
import json, urllib.request, urllib.parse
from concurrent.futures import ThreadPoolExecutor

base = "http://127.0.0.1:9090"
probe_url = urllib.parse.quote("http://www.gstatic.com/generate_204", safe="")

try:
    with urllib.request.urlopen(f"{base}/proxies", timeout=2.0) as r:
        proxies = json.loads(r.read().decode("utf-8")).get("proxies", {})
except Exception:
    proxies = {}

groups = [g for g in ("main-pool-auto", "sites-pool-auto", "main-udp-auto", "sites-udp-auto") if g in proxies]

def warm(g):
    url = f"{base}/group/{g}/delay?url={probe_url}&timeout=3000"
    try:
        with urllib.request.urlopen(url, timeout=4.0) as resp:
            resp.read()
    except Exception:
        pass

if groups:
    with ThreadPoolExecutor(max_workers=len(groups)) as ex:
        list(ex.map(warm, groups))
PY_WARM
}

check_wg_iface_alive() {
    local iface="$1" attempt
    ip link show "$iface" >/dev/null 2>&1 || return 1
    for attempt in 1 2; do
        if ping -c 2 -W 3 -I "$iface" 8.8.4.4 >/dev/null 2>&1 || \
           curl -fsSL --interface "$iface" --connect-timeout 6 --max-time 9 "http://www.gstatic.com/generate_204" >/dev/null 2>&1; then
            return 0
        fi
        [ "$attempt" -eq 1 ] && sleep 3
    done
    return 1
}

check_proxy_alive() {
    local proxy_args="$1" attempt url
    for attempt in 1 2; do
        [ "$attempt" -eq 1 ] && url="http://www.gstatic.com/generate_204" || url="http://cp.cloudflare.com/generate_204"
        # shellcheck disable=SC2086
        if curl -fsSL $proxy_args --connect-timeout 7 --max-time 10 "$url" >/dev/null 2>&1; then
            return 0
        fi
        [ "$attempt" -eq 1 ] && sleep 4
    done
    return 1
}

check_warp_rtt_ms() {
    local attempt out code ms
    for attempt in 1 2; do
        out=$(LC_ALL=C curl -s --socks5-hostname 127.0.0.1:10882 --connect-timeout 6 --max-time 9 -o /dev/null -w "%{http_code} %{time_starttransfer}" "https://www.gstatic.com/generate_204" 2>/dev/null || true)
        code=$(echo "$out" | awk '{print $1}')
        if [[ "$code" =~ ^[0-9]+$ ]] && (( code >= 200 && code < 400 )); then
            ms=$(echo "$out" | LC_ALL=C awk '{printf "%.0f", $2 * 1000}')
            echo "${ms:-0}"
            return 0
        fi
        [ "$attempt" -eq 1 ] && sleep 4
    done
    echo "FAIL"
    return 1
}

check_warp_alive() {
    local _r
    _r=$(check_warp_rtt_ms) || return 1
    [[ "$_r" =~ ^[0-9]+$ ]]
}

pool_has_other_alive() {
    local pool="$1" item
    IFS=',' read -ra _items <<< "$pool"
    for item in "${_items[@]}"; do
        case "$item" in
            opera)   systemctl is-active --quiet angum-opera.service 2>/dev/null && return 0 ;;
            psiphon) systemctl is-active --quiet angum-psiphon.service 2>/dev/null && return 0 ;;
            wg1)     ip link show extwg1 >/dev/null 2>&1 && return 0 ;;
            wg2)     ip link show extwg2 >/dev/null 2>&1 && return 0 ;;
        esac
    done
    return 1
}

check_and_heal_wg_slot() {
    local iface="$1"
    local cfg_var="$2"
    local other_var="$3"
    local tbl_id="$4"
    local p_oif="$5"
    local p_fwm="$6"
    local ntbl="$7"
    local sb_tag="$8"
    local dst_conf="$CONF_DIR/${iface}.conf"

    systemctl is-enabled --quiet "awg-quick@${iface}" 2>/dev/null || return 0
    [ -f "$dst_conf" ] || return 0

    if ip link show "$iface" >/dev/null 2>&1; then
        if check_wg_iface_alive "$iface"; then
            fail_reset "wg_${iface}"
            return 0
        fi
        local fails
        fails=$(fail_inc "wg_${iface}")
        if (( fails < 2 )); then
            logger -t angum-watchdog "External tunnel ${iface} unresponsive (${fails}/2), waiting for next cycle..."
            return 0
        fi
    fi

    fail_reset "wg_${iface}"
    logger -t angum-watchdog "External tunnel ${iface} unresponsive, restarting current profile..."
    systemctl restart "awg-quick@${iface}" 2>/dev/null
    sleep 3

    if ! check_wg_iface_alive "$iface" && [ -d "$EXTWG_DIR" ] && [ -x "$RENDER_WG" ]; then
        local cur_cfg other_cfg
        cur_cfg=$(grep "^${cfg_var}=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')
        other_cfg=$(grep "^${other_var}=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')

        shopt -s nullglob
        local all_cfgs=("$EXTWG_DIR"/*.conf)
        shopt -u nullglob

        if [ ${#all_cfgs[@]} -gt 1 ]; then
            local start_idx=0 idx
            for idx in "${!all_cfgs[@]}"; do
                if [ "$(basename "${all_cfgs[$idx]}" .conf)" = "$cur_cfg" ]; then
                    start_idx=$(( (idx + 1) % ${#all_cfgs[@]} ))
                    break
                fi
            done

            local switched=0 total_cfgs=${#all_cfgs[@]} step pick_idx alt_f alt_name
            for (( step=0; step<total_cfgs; step++ )); do
                pick_idx=$(( (start_idx + step) % total_cfgs ))
                alt_f="${all_cfgs[$pick_idx]}"
                alt_name=$(basename "$alt_f" .conf)
                [ "$alt_name" = "$cur_cfg" ] && continue
                [ -n "$other_cfg" ] && [ "$alt_name" = "$other_cfg" ] && continue

                logger -t angum-watchdog "Testing fallback WG profile for ${iface}: ${alt_name}..."
                systemctl stop "awg-quick@${iface}" 2>/dev/null || true
                sleep 1.5
                "$RENDER_WG" "$alt_f" "$dst_conf" "$tbl_id" "$p_oif" "$p_fwm" "$ntbl"
                systemctl start "awg-quick@${iface}" 2>/dev/null || true
                sleep 3

                if check_wg_iface_alive "$iface"; then
                    sed -i "s|^${cfg_var}=.*|${cfg_var}=\"${alt_name}\"|" "$SETTINGS_CONF" 2>/dev/null || true
                    logger -t angum-watchdog "Switched ${iface} to working profile: ${alt_name}"
                    switched=1
                    break
                fi
            done

            if [ "$switched" -eq 0 ] && [ -n "$cur_cfg" ] && [ -f "$EXTWG_DIR/${cur_cfg}.conf" ]; then
                logger -t angum-watchdog "All fallback WG profiles failed for ${iface}, restoring original: ${cur_cfg}"
                systemctl stop "awg-quick@${iface}" 2>/dev/null || true
                sleep 1
                "$RENDER_WG" "$EXTWG_DIR/${cur_cfg}.conf" "$dst_conf" "$tbl_id" "$p_oif" "$p_fwm" "$ntbl"
                systemctl start "awg-quick@${iface}" 2>/dev/null || true
            fi
        fi
    fi

    # Перезапускаем sing-box только если сам интерфейс ожил, но sing-box не видит его через Clash API
    if systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
        if check_wg_iface_alive "$iface" && \
           ! curl -fsS --connect-timeout 2 --max-time 6 \
               "http://127.0.0.1:9090/proxies/${sb_tag}/delay?url=http%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=4000" 2>/dev/null | grep -q '"delay"'; then
            logger -t angum-watchdog "Sing-box failed to reach ${sb_tag} after ${iface} recovery, restarting angum-singbox.service..."
            systemctl restart angum-singbox.service 2>/dev/null
            sleep 2
        fi
        warm_singbox_urltest
    fi
    clear_caches
}

notify_service_restart() {
    local svc="$1" reason="$2"
    if [ -x /usr/local/bin/angum ]; then
        /usr/local/bin/angum --notify-event "service_restarted" "$svc" "$reason" >/dev/null 2>&1 || true
    fi
}

# 0. Проверка входных служб (awg-quick@wg0, angum-naive/Caddy :443, nginx, angum-xray, angum-bot)
if systemctl is-enabled --quiet awg-quick@wg0 2>/dev/null && [ -f "$CONF_DIR/wg0.conf" ]; then
    if ! systemctl is-active --quiet awg-quick@wg0 || ! ip link show wg0 >/dev/null 2>&1 || \
       ! nft list table ip angum-wg-wg0 >/dev/null 2>&1; then
        logger -t angum-watchdog "Entry-point awg-quick@wg0 or Kill Switch angum-wg-wg0 is down, restarting..."
        systemctl reset-failed awg-quick@wg0 2>/dev/null || true
        systemctl restart awg-quick@wg0 2>/dev/null || true
        sleep 2
        if systemctl is-active --quiet awg-quick@wg0 && ip link show wg0 >/dev/null 2>&1 && nft list table ip angum-wg-wg0 >/dev/null 2>&1; then
            notify_service_restart "awg-quick@wg0" "restarted_ok"
        else
            notify_service_restart "awg-quick@wg0" "restart_failed"
        fi
    fi
fi

if systemctl is-enabled --quiet angum-bot.service 2>/dev/null && [ -f /opt/angum/bot.json ]; then
    if ! systemctl is-active --quiet angum-bot.service; then
        logger -t angum-watchdog "Telegram bot angum-bot.service is down, restarting..."
        systemctl reset-failed angum-bot.service 2>/dev/null || true
        systemctl restart angum-bot.service 2>/dev/null || true
        sleep 2
        if systemctl is-active --quiet angum-bot.service; then
            notify_service_restart "angum-bot" "restarted_ok"
        fi
    fi
fi
if systemctl is-enabled --quiet angum-naive.service 2>/dev/null && [ -f /etc/angum-naive/Caddyfile ]; then
    if ! systemctl is-active --quiet angum-naive.service || ! ss -tln 2>/dev/null | grep -qE ":443([[:space:]]|$)"; then
        logger -t angum-watchdog "Entry-point angum-naive.service (Caddy :443) is down, restarting..."
        systemctl reset-failed angum-naive.service 2>/dev/null || true
        systemctl restart angum-naive.service 2>/dev/null || true
        sleep 2
        if systemctl is-active --quiet angum-naive.service && ss -tln 2>/dev/null | grep -qE ":443([[:space:]]|$)"; then
            notify_service_restart "angum-naive" "restarted_ok"
        else
            notify_service_restart "angum-naive" "restart_failed"
        fi
    fi
fi

if systemctl is-enabled --quiet nginx.service 2>/dev/null && [ -f /etc/nginx/sites-available/angum-decoy.conf ]; then
    if ! systemctl is-active --quiet nginx.service; then
        logger -t angum-watchdog "Decoy/subs nginx.service is down, restarting..."
        systemctl reset-failed nginx.service 2>/dev/null || true
        systemctl restart nginx.service 2>/dev/null || true
        sleep 1
        if systemctl is-active --quiet nginx.service; then
            notify_service_restart "nginx" "restarted_ok"
        else
            notify_service_restart "nginx" "restart_failed"
        fi
    fi
fi

if systemctl is-enabled --quiet angum-xray.service 2>/dev/null && [ -f /opt/angum/xray/config.json ]; then
    if ! systemctl is-active --quiet angum-xray.service; then
        logger -t angum-watchdog "Entry-point angum-xray.service is down, restarting..."
        systemctl reset-failed angum-xray.service 2>/dev/null || true
        systemctl restart angum-xray.service 2>/dev/null || true
        sleep 1
        if systemctl is-active --quiet angum-xray.service; then
            notify_service_restart "angum-xray" "restarted_ok"
        else
            notify_service_restart "angum-xray" "restart_failed"
        fi
    fi
fi

# 1. Проверка центрального маршрутизатора sing-box (структурная — рестарт сразу при падении)
if systemctl is-enabled --quiet angum-singbox.service 2>/dev/null; then
    if ! systemctl is-active --quiet angum-singbox.service || \
       ! ip link show sb0 >/dev/null 2>&1 || \
       ! ss -tln 2>/dev/null | grep -qE ":10880([[:space:]]|$)" || \
       ! nft list table ip angum_singbox >/dev/null 2>&1 || \
       ! ip rule show 2>/dev/null | grep -q "lookup 111"; then
        logger -t angum-watchdog "Central sing-box router or routing rules are down, restarting angum-singbox.service..."
        systemctl reset-failed angum-singbox.service 2>/dev/null || true
        systemctl restart angum-singbox.service 2>/dev/null
        sleep 2
        warm_singbox_urltest
        clear_caches
        if systemctl is-active --quiet angum-singbox.service; then
            notify_service_restart "angum-singbox" "restarted_ok"
        else
            notify_service_restart "angum-singbox" "restart_failed"
        fi
    fi
fi

# 2. Проверка туннелей внешнего WG (WG1 и WG2): 2 цикла подряд перед рестартом/перебором профилей
check_and_heal_wg_slot "extwg1"  "ACTIVE_EXTWG1_CFG"   "ACTIVE_EXTWG2_CFG" 112 995 996 "angum_extwg1_nat"  "extwg1-out"
check_and_heal_wg_slot "extwg2" "ACTIVE_EXTWG2_CFG" "ACTIVE_EXTWG1_CFG"   114 991 992 "angum_extwg2_nat" "extwg2-out"

# 3. Независимая проверка демона Psiphon (краш -> сразу, таймаут -> 2 цикла подряд + прогрев urltest)
if systemctl is-enabled --quiet angum-psiphon.service 2>/dev/null && [ -f "$PSIPHON_CONF" ]; then
    psi_need_restart=0
    if ! systemctl is-active --quiet angum-psiphon.service; then
        psi_need_restart=1
    elif check_proxy_alive "--socks5-hostname 127.0.0.1:1081"; then
        fail_reset "psiphon"
    else
        psi_fails=$(fail_inc "psiphon")
        if (( psi_fails >= 2 )); then
            psi_need_restart=1
        else
            logger -t angum-watchdog "Psiphon proxy (127.0.0.1:1081) unresponsive (${psi_fails}/2), waiting for next cycle..."
        fi
    fi

    if [ "$psi_need_restart" -eq 1 ]; then
        fail_reset "psiphon"
        logger -t angum-watchdog "Psiphon proxy (127.0.0.1:1081) down/unresponsive, restarting angum-psiphon.service..."
        systemctl restart angum-psiphon.service 2>/dev/null
        for _ in 1 2 3 4 5; do
            sleep 3
            curl -fsSL --socks5-hostname 127.0.0.1:1081 --connect-timeout 2 --max-time 3 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 && break
        done
        warm_singbox_urltest
        clear_caches
    fi
fi

# 4. Независимая проверка демона Opera Proxy (краш -> сразу, таймаут -> 2 цикла подряд + прогрев urltest)
if systemctl is-enabled --quiet angum-opera.service 2>/dev/null && [ -f "$OPERA_CONF" ]; then
    op_mode=$(grep "^OPERA_MODE=" "$OPERA_CONF" 2>/dev/null | cut -d'=' -f2)
    if [ "$op_mode" = "socks5" ]; then
        op_arg="--socks5-hostname 127.0.0.1:18080"
    else
        op_arg="-x http://127.0.0.1:18080"
    fi

    op_need_restart=0
    if ! systemctl is-active --quiet angum-opera.service; then
        op_need_restart=1
    elif check_proxy_alive "$op_arg"; then
        fail_reset "opera"
    else
        op_fails=$(fail_inc "opera")
        if (( op_fails >= 2 )); then
            op_need_restart=1
        else
            logger -t angum-watchdog "Opera proxy (127.0.0.1:18080) unresponsive (${op_fails}/2), waiting for next cycle..."
        fi
    fi

    if [ "$op_need_restart" -eq 1 ]; then
        fail_reset "opera"
        logger -t angum-watchdog "Opera proxy (127.0.0.1:18080) down/unresponsive, restarting angum-opera.service..."
        systemctl restart angum-opera.service 2>/dev/null
        for _ in 1 2 3 4; do
            sleep 3
            # shellcheck disable=SC2086
            curl -fsSL $op_arg --connect-timeout 2 --max-time 3 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 && break
        done
        warm_singbox_urltest
        clear_caches
    fi
fi

# 5. Проверка встроенного Cloudflare WARP (скользящее окно: >= 4 из 6 плохих/медленных проб -> warpscout автопереподбор с кулдауном 4 ч)
warp_en=$(grep "^WARP_ENABLED=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')
sb_mpool=$(grep "^SB_MAIN_POOL=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')
sb_spool=$(grep "^SB_SITES_POOL=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')
if [ "$warp_en" = "on" ] && [ -s "$WARP_CONF" ] && ss -tln 2>/dev/null | grep -q "127.0.0.1:10882"; then
    if [[ ",${sb_mpool},${sb_spool}," == *",warp,"* ]]; then
        warp_rtt=$(check_warp_rtt_ms || echo "FAIL")
        warp_degraded=0
        warp_dead=0
        if [ "$warp_rtt" = "FAIL" ] || [[ ! "$warp_rtt" =~ ^[0-9]+$ ]]; then
            warp_dead=1
            warp_degraded=1
        elif (( warp_rtt > 1000 )); then
            warp_degraded=1
        fi

        win_file="$FAIL_DIR/warp_window"
        win_prev=""
        [ -f "$win_file" ] && win_prev=$(tr -cd '01' < "$win_file" 2>/dev/null || true)
        win_cur="${win_prev}${warp_degraded}"
        if (( ${#win_cur} > 6 )); then
            win_cur="${win_cur: -6}"
        fi
        printf '%s\n' "$win_cur" > "$win_file"
        win_bad=$(printf '%s' "$win_cur" | tr -cd '1' | wc -c | tr -d ' ')

        if [ "$warp_degraded" -eq 0 ]; then
            fail_reset "warp"
        else
            w_fails=$(fail_inc "warp")
            if (( win_bad < 4 && w_fails < 3 )); then
                logger -t angum-watchdog "Cloudflare WARP (127.0.0.1:10882) degraded/unresponsive (rtt=${warp_rtt}ms, window=${win_bad}/${#win_cur}), monitoring..."
            else
                reprobe_stamp="/run/angum-warp-reprobe.stamp"
                now_ep=$(date +%s)
                last_rp=0
                [ -f "$reprobe_stamp" ] && last_rp=$(cat "$reprobe_stamp" 2>/dev/null || echo 0)
                [[ ! "$last_rp" =~ ^[0-9]+$ ]] && last_rp=0

                reprobed=0
                if (( now_ep - last_rp >= 14400 )) && [ -x /usr/local/bin/angum ] && ! installer_busy; then
                    printf '%s\n' "$now_ep" > "$reprobe_stamp"
                    logger -t angum-watchdog "Cloudflare WARP degraded (rtt=${warp_rtt}ms, window=${win_bad}/${#win_cur}), triggering warpscout auto-reprobe..."
                    if /usr/local/bin/angum --reprobe-warp-auto "$warp_rtt" >/dev/null 2>&1; then
                        reprobed=1
                        fail_reset "warp"
                        rm -f "$win_file" 2>/dev/null || true
                        warm_singbox_urltest
                        clear_caches
                    fi
                fi

                if [ "$reprobed" -eq 0 ] && [ "$warp_dead" -eq 1 ]; then
                    warp_critical=0
                    if [[ ",${sb_mpool}," == *",warp,"* ]] && ! pool_has_other_alive "$sb_mpool"; then
                        warp_critical=1
                    fi
                    if [ -n "$sb_spool" ] && [[ ",${sb_spool}," == *",warp,"* ]] && ! pool_has_other_alive "$sb_spool"; then
                        warp_critical=1
                    fi

                    if [ "$warp_critical" -eq 1 ]; then
                        fail_reset "warp"
                        rm -f "$win_file" 2>/dev/null || true
                        logger -t angum-watchdog "Cloudflare WARP is sole active tunnel in pool and unresponsive, restarting angum-singbox.service..."
                        systemctl restart angum-singbox.service 2>/dev/null
                        sleep 2
                        warm_singbox_urltest
                        clear_caches
                    else
                        if (( w_fails == 3 || w_fails % 5 == 0 )); then
                            logger -t angum-watchdog "Cloudflare WARP unresponsive (${w_fails} cycles, window=${win_bad}/${#win_cur}), skipping sing-box restart (other tunnels active in pool)"
                        fi
                        warm_singbox_urltest
                    fi
                fi
            fi
        fi
    fi
fi

printf '%s\n' "$(date +%s)" > /run/angum-watchdog-last.ts 2>/dev/null || true
EOF
    chmod 700 "$WATCHDOG_SCRIPT"

    cat << EOF > "$WATCHDOG_SVC"
[Unit]
Description=AmneziaWG sing-box & External Tunnels Watchdog
After=network.target

[Service]
Type=oneshot
ExecStart=$WATCHDOG_SCRIPT
EOF

    cat << EOF > "$WATCHDOG_TMR"
[Unit]
Description=Run Angum Watchdog every ${wd_int} min

[Timer]
OnBootSec=2min
OnUnitActiveSec=${wd_int}min
Unit=angum-watchdog.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable --now angum-watchdog.timer >/dev/null 2>&1 || true
}

setup_geo_autoupdate() {
    cat << EOF > /etc/systemd/system/angum-geo-update.service
[Unit]
Description=AmneziaWG Sing-box GeoIP/Geosite/GeoBlock Auto-Update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SHORTCUT_BIN --update-geo
EOF

    cat << 'EOF' > /etc/systemd/system/angum-geo-update.timer
[Unit]
Description=Weekly auto-update of Sing-box GeoIP/Geosite/GeoBlock databases

[Timer]
OnCalendar=weekly
RandomizedDelaySec=6h
Persistent=true
Unit=angum-geo-update.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable --now angum-geo-update.timer >/dev/null 2>&1 || true
}

remove_geo_autoupdate() {
    systemctl disable --now angum-geo-update.timer >/dev/null 2>&1 || true
    systemctl stop angum-geo-update.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/angum-geo-update.timer /etc/systemd/system/angum-geo-update.service
    systemctl daemon-reload 2>/dev/null || true
}

setup_health_autocheck() {
    cat << EOF > "${HEALTH_SVC:-/etc/systemd/system/angum-health.service}"
[Unit]
Description=Angum Quiet Daily Self-Healthcheck
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SHORTCUT_BIN --health-daily
EOF

    cat << 'EOF' > "${HEALTH_TMR:-/etc/systemd/system/angum-health.timer}"
[Unit]
Description=Run Angum Quiet Daily Self-Healthcheck once per day

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
Unit=angum-health.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable --now angum-health.timer >/dev/null 2>&1 || true
}

remove_health_autocheck() {
    systemctl disable --now angum-health.timer >/dev/null 2>&1 || true
    systemctl stop angum-health.service >/dev/null 2>&1 || true
    rm -f "${HEALTH_TMR:-/etc/systemd/system/angum-health.timer}" "${HEALTH_SVC:-/etc/systemd/system/angum-health.service}"
    systemctl daemon-reload 2>/dev/null || true
}


watchdog_menu() {
    while true; do
        clear
        load_settings 2>/dev/null || true
        local wd_int="${WATCHDOG_INTERVAL_MIN:-2}"
        local wd_st="${YELLOW}ОТКЛЮЧЕН${NC}"
        systemctl is-active --quiet angum-watchdog.timer 2>/dev/null && wd_st="${GREEN}АКТИВЕН (каждые ${wd_int} мин)${NC}"

        local dh_st="${YELLOW}ВЫКЛ${NC}"
        systemctl is-active --quiet angum-health.timer 2>/dev/null && dh_st="${GREEN}ВКЛ (раз в сутки)${NC}"

        local last_run="нет данных"
        if [ -f /run/angum-watchdog-last.ts ]; then
            local _lts
            _lts=$(cat /run/angum-watchdog-last.ts 2>/dev/null || echo 0)
            [[ "$_lts" =~ ^[0-9]+$ ]] && (( _lts > 0 )) && last_run=$(date -d "@$_lts" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "$_lts")
        fi

        local hc_score="—"
        if [ -f /run/angum-health.cache.json ]; then
            hc_score=$(python3 -c 'import json; d=json.load(open("/run/angum-health.cache.json")); print(f"{d.get(\"score\",\"?\")}/100")' 2>/dev/null || echo "—")
        fi

        local warp_win="—"
        if [ -f /run/angum-watchdog-fails/warp_window ]; then
            local _ww _wb
            _ww=$(tr -cd '01' < /run/angum-watchdog-fails/warp_window 2>/dev/null || true)
            _wb=$(printf '%s' "$_ww" | tr -cd '1' | wc -c | tr -d ' ')
            warp_win="сбоев ${_wb}/${#_ww}"
        fi

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Watchdog: мониторинг и обслуживание служб"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Статус Watchdog:  $wd_st"
        echo -e " Последний прогон: ${CYAN}${last_run}${NC}"
        echo -e " Окно WARP:        ${CYAN}${warp_win}${NC}"
        echo -e " Суточный авточек: $dh_st (оценка: ${GREEN}${hc_score}${NC})"
        echo -e " Уведомления TG:   ${GREEN}ВКЛ (всегда активны)${NC}"
        echo -e "${CYAN}---------------------------------------------------------${NC}"
        echo -e " ${YELLOW}Последние события Watchdog / WARP:${NC}"
        local _wd_ev=""
        _wd_ev=$(journalctl -t angum-watchdog -t angum-warp -n 6 --no-pager -o short 2>/dev/null | grep -v '^-- ' || true)
        if [ -n "$_wd_ev" ]; then
            echo "$_wd_ev" | cut -c1-56 | sed 's/^/ /'
        else
            echo -e " ${GREEN}Сбоев и рестартов не зафиксировано.${NC}"
        fi
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Включить / отключить Watchdog"
        echo " 2. Изменить интервал проверки (1/2/5/10 мин)"
        echo " 3. Запустить проверку Watchdog сейчас"
        echo " 4. Переподобрать WARP (сбросить кулдаун)"
        echo " 5. Суточный авточек здоровья: вкл / выкл"
        echo " 6. Показать полный журнал Watchdog (30 строк)"
        echo " 7. Логи установки и служб"
        echo " 8. Журнал аудита действий"
        echo " 0. Назад в обслуживание"
        echo -e "${CYAN}=========================================================${NC}"

        local w_opt
        read -r -p " Выберите действие (0-8): " w_opt
        case "${w_opt:-0}" in
            1)
                if systemctl is-active --quiet angum-watchdog.timer 2>/dev/null; then
                    remove_ext_watchdog
                    echo -e " ${YELLOW}Watchdog отключён.${NC}"
                else
                    setup_ext_watchdog
                    echo -e " ${GREEN}Watchdog включён (каждые ${WATCHDOG_INTERVAL_MIN:-2} мин)!${NC}"
                fi
                sleep 1.5
                ;;
            2)
                echo " 1. 1 мин   2. 2 мин   3. 5 мин   4. 10 мин"
                local i_ch
                read -r -p " Интервал (1-4): " i_ch
                case "$i_ch" in
                    1) WATCHDOG_INTERVAL_MIN="1" ;;
                    2) WATCHDOG_INTERVAL_MIN="2" ;;
                    3) WATCHDOG_INTERVAL_MIN="5" ;;
                    4) WATCHDOG_INTERVAL_MIN="10" ;;
                    *) i_ch="" ;;
                esac
                if [ -n "$i_ch" ]; then
                    save_settings
                    if systemctl is-active --quiet angum-watchdog.timer 2>/dev/null; then
                        setup_ext_watchdog
                    fi
                    echo -e " ${GREEN}Интервал Watchdog: ${WATCHDOG_INTERVAL_MIN} мин.${NC}"
                    sleep 1.5
                fi
                ;;
            3)
                echo -e " ${CYAN}Запуск проверки Watchdog...${NC}"
                [ ! -x "$WATCHDOG_SCRIPT" ] && setup_ext_watchdog >/dev/null 2>&1 || true
                "$WATCHDOG_SCRIPT" >/dev/null 2>&1 || true
                echo -e " ${GREEN}Проверка Watchdog завершена.${NC}"
                sleep 1.5
                ;;
            4)
                rm -f /run/angum-warp-reprobe.stamp /run/angum-watchdog-fails/warp /run/angum-watchdog-fails/warp_window 2>/dev/null || true
                if [ "${WARP_ENABLED:-off}" = "on" ] && [ -s "$WARP_CONF" ]; then
                    reprobe_warp_endpoint || true
                else
                    echo -e " ${YELLOW}Кулдаун сброшен (WARP сейчас выключен).${NC}"
                fi
                read -r -p " Нажмите Enter..."
                ;;
            5)
                if systemctl is-active --quiet angum-health.timer 2>/dev/null; then
                    remove_daily_health_timer
                    echo -e " ${YELLOW}Суточный авточек отключён.${NC}"
                else
                    setup_daily_health_timer
                    echo -e " ${GREEN}Суточный авточек включён!${NC}"
                fi
                sleep 1.5
                ;;
            6)
                clear
                journalctl -t angum-watchdog -t angum-warp -n 30 --no-pager 2>/dev/null || echo "Журнал пуст"
                echo ""
                read -r -p " Нажмите Enter..."
                ;;
            7) view_logs ;;
            8) view_audit_log ;;
            0) return ;;
        esac
    done
}
