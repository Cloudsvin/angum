#!/bin/bash
# Angum — Watchdog Service/Timer & Geo Auto-Update

remove_ext_watchdog() {
    systemctl disable --now angum-watchdog.timer >/dev/null 2>&1 || true
    systemctl stop angum-watchdog.service >/dev/null 2>&1 || true
    rm -f "$WATCHDOG_TMR" "$WATCHDOG_SVC" "$WATCHDOG_SCRIPT"
    systemctl daemon-reload 2>/dev/null || true
}

setup_ext_watchdog() {
    mkdir -p "$WORKDIR"
    ensure_wg_render_helper
    cat << 'EOF' > "$WATCHDOG_SCRIPT"
#!/bin/bash
# watchdog_v2_entrypoints watchdog_v3_warp_reprobe
LOCK_FILE="/run/angum-installer.lock"
CONF_DIR="/etc/amnezia/amneziawg"
EXTWG_DIR="/opt/angum/extwg_configs"
SETTINGS_CONF="/opt/angum/settings.conf"
PSIPHON_CONF="/opt/angum/psiphon/psiphon.config"
OPERA_CONF="/opt/angum/opera/opera.conf"
WARP_CONF="/opt/angum/warp.json"
RENDER_WG="/opt/angum/render_wg.sh"
FAIL_DIR="/run/angum-watchdog-fails"

exec 201>"$LOCK_FILE"
if ! flock -n 201; then
    exit 0
fi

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
        out=$(LC_ALL=C curl -s --socks5 127.0.0.1:10882 --connect-timeout 6 --max-time 9 -o /dev/null -w "%{http_code} %{time_starttransfer}" "http://1.1.1.1/cdn-cgi/trace" 2>/dev/null || true)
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

# 0. Проверка входных служб (angum-naive/Caddy :443, nginx, angum-xray)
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

# 5. Проверка встроенного Cloudflare WARP (обрыв или деградация RTT > 1000 мс 3 цикла подряд -> warpscout автопереподбор с кулдауном 4 ч)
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

        if [ "$warp_degraded" -eq 0 ]; then
            fail_reset "warp"
        else
            w_fails=$(fail_inc "warp")
            if (( w_fails < 3 )); then
                logger -t angum-watchdog "Cloudflare WARP (127.0.0.1:10882) degraded/unresponsive (rtt=${warp_rtt}ms, ${w_fails}/3), waiting for next cycle..."
            else
                reprobe_stamp="/run/angum-warp-reprobe.stamp"
                now_ep=$(date +%s)
                last_rp=0
                [ -f "$reprobe_stamp" ] && last_rp=$(cat "$reprobe_stamp" 2>/dev/null || echo 0)
                [[ ! "$last_rp" =~ ^[0-9]+$ ]] && last_rp=0

                reprobed=0
                if (( now_ep - last_rp >= 14400 )) && [ -x /usr/local/bin/angum ]; then
                    printf '%s\n' "$now_ep" > "$reprobe_stamp"
                    logger -t angum-watchdog "Cloudflare WARP degraded (rtt=${warp_rtt}ms for 3 cycles), triggering warpscout auto-reprobe..."
                    if ANGUM_LOCK_HELD=1 /usr/local/bin/angum --reprobe-warp-auto "$warp_rtt" >/dev/null 2>&1; then
                        reprobed=1
                        fail_reset "warp"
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
                        logger -t angum-watchdog "Cloudflare WARP is sole active tunnel in pool and unresponsive, restarting angum-singbox.service..."
                        systemctl restart angum-singbox.service 2>/dev/null
                        sleep 2
                        warm_singbox_urltest
                        clear_caches
                    else
                        if (( w_fails == 3 || w_fails % 5 == 0 )); then
                            logger -t angum-watchdog "Cloudflare WARP unresponsive (${w_fails} cycles), skipping sing-box restart (other tunnels active in pool)"
                        fi
                        warm_singbox_urltest
                    fi
                fi
            fi
        fi
    fi
fi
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

    cat << 'EOF' > "$WATCHDOG_TMR"
[Unit]
Description=Run AmneziaWG sing-box & Tunnels Watchdog every 2 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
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
