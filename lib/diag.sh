#!/bin/bash
# Angum — Server Diagnostics, Autofix, Speedtest & SSH-over-VPN Guard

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
        if [ -f "$XRAY_CONF" ]; then rebuild_xray_config >/dev/null 2>&1 || true; systemctl enable --now angum-xray.service 2>/dev/null || true; systemctl restart angum-xray.service 2>/dev/null || true; fi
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
	
    if [ -f "$XRAY_CONF" ]; then
        if systemctl is-active --quiet angum-xray.service 2>/dev/null && ss -tln 2>/dev/null | grep -qE "127\.0\.0\.1:${XRAY_DIRECT_PORT:-10443}([[:space:]]|$)"; then
            echo -e "  ${GREEN}[OK]${NC}   Xray (XHTTP): работает (${XRAY_DOMAIN:-?} -> :${XRAY_DIRECT_PORT:-10443}${XRAY_CDN_DOMAIN:+, CDN: $XRAY_CDN_DOMAIN})"
        else
            echo -e "  ${RED}[FAIL] Xray (XHTTP): служба angum-xray.service не активна или не слушает :${XRAY_DIRECT_PORT:-10443}!${NC}"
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
        if [ -f "$XRAY_CONF" ]; then rebuild_xray_config >/dev/null 2>&1 || true; systemctl enable --now angum-xray.service 2>/dev/null || true; systemctl restart angum-xray.service 2>/dev/null || true; fi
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
        echo -e "\n${RED}=========================================================${NC}"
        echo -e "${RED} ВНИМАНИЕ: Вы подключены к SSH через этот же VPN-туннель!${NC}"
        echo -e " Протокол: ${CYAN}${detected_proto}${NC} | IP сессии: ${YELLOW}${ssh_client_ip}${NC}"
        echo -e " Это действие ${RED}МГНОВЕННО ОБОРВЕТ${NC} ваше текущее SSH-соединение!"
        echo -e "${RED}=========================================================${NC}"
    else
        echo -e "\n ${YELLOW}Внимание:${NC}"
        echo -e " Соединения всех активных клиентов VPN будут прерваны."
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

run_health_check_py() {
    local mode="${1:-deep}"
    local fmt="${2:-json}"
    local layer="${3:-}"
    local use_color="${4:-0}"
    local hc_py="${ANGUM_ROOT}/py/angum/healthcheck.py"
    if [ ! -f "$hc_py" ]; then
        echo '{"ok":false,"error":"healthcheck.py not found"}'
        return 1
    fi
    load_settings 2>/dev/null || true
    local extra_args=()
    [ -n "$layer" ] && extra_args+=(--layer "$layer")
    [ "$use_color" = "1" ] && extra_args+=(--color)
    ANGUM_WORKDIR="$WORKDIR" \
    ANGUM_CONF_DIR="$CONF_DIR" \
    ANGUM_SETTINGS="$SETTINGS_CONF" \
    ANGUM_WG_CONF="$WG_CONF" \
    ANGUM_CLIENTS_DIR="$CLIENTS_DIR" \
    ANGUM_CLIENT_META="$CLIENT_META" \
    ANGUM_TRAFFIC_DB="$WORKDIR/client_traffic.json" \
    ANGUM_BOT_CONF="$BOT_CONF" \
    ANGUM_NAIVE_USERS="$NAIVE_USERS" \
    ANGUM_NAIVE_CADDYFILE="$NAIVE_CADDYFILE" \
    ANGUM_NAIVE_BIN="$NAIVE_BIN" \
    ANGUM_NAIVE_SVC="$NAIVE_SVC" \
    ANGUM_NAIVE_CERT_STORE="${NAIVE_CERT_STORE:-/var/lib/angum-certs}" \
    ANGUM_XRAY_CONF="$XRAY_CONF" \
    ANGUM_XRAY_BIN="$XRAY_BIN" \
    ANGUM_XRAY_SVC="$XRAY_SVC" \
    ANGUM_SINGBOX_BIN="$SINGBOX_BIN" \
    ANGUM_SINGBOX_CONF="$SINGBOX_CONF" \
    ANGUM_SB_RULESETS_DIR="$SB_RULESETS_DIR" \
    ANGUM_NGINX_DECOY_CONF="$NGINX_DECOY_CONF" \
    ANGUM_NGINX_DECOY_DIR="$NGINX_DECOY_DIR" \
    ANGUM_NGINX_SUBS_INC="$NGINX_SUBS_INC" \
    ANGUM_NGINX_SUBS_MAP="$NGINX_SUBS_MAP" \
    ANGUM_SUBS_DIR="$SUBS_DIR" \
    ANGUM_WATCHDOG_SCRIPT="$WATCHDOG_SCRIPT" \
    ANGUM_OPENFLUX_CONF="$OPENFLUX_CONF" \
    ANGUM_OPENFLUX_CLIENTS_DIR="$OPENFLUX_CLIENTS_DIR" \
    ANGUM_IPOPTS_GUARD="$IPOPTS_GUARD_BIN" \
    python3 "$hc_py" --mode "$mode" --format "$fmt" --version "${ANGUM_VERSION:-v4.10.5}" "${extra_args[@]}"
}

_apply_single_fix_id() {
    local fid="$1"
    load_settings 2>/dev/null || true
    case "$fid" in
        dpkg_repair)
            dpkg --configure -a >> "$LOG_FILE" 2>&1 || return 1
            apt_safe install -f -y >> "$LOG_FILE" 2>&1 || return 1
            ;;
        perms)
            check_file_permissions >/dev/null 2>&1 || true
            [ -f "$NAIVE_USERS" ] && chmod 600 "$NAIVE_USERS" 2>/dev/null || true
            [ -f "$CLIENT_META" ] && chmod 600 "$CLIENT_META" 2>/dev/null || true
            [ -f "$BOT_CONF" ] && chmod 600 "$BOT_CONF" 2>/dev/null || true
            [ -f "$XRAY_CONF" ] && chmod 600 "$XRAY_CONF" 2>/dev/null || true
            ;;
        sysctl)
            apply_sysctl_tuning >/dev/null 2>&1 || return 1
            [ -f "$SYSCTL_SEC_CONF" ] && sysctl -p "$SYSCTL_SEC_CONF" >> "$LOG_FILE" 2>&1 || true
            ;;
        unit_naive)
            [ -f "$NAIVE_SVC" ] || return 0
            local _chg=0
            if ! grep -q "^TimeoutStopSec=" "$NAIVE_SVC" 2>/dev/null; then
                sed -i '/^Restart=always/i TimeoutStopSec=10' "$NAIVE_SVC" 2>/dev/null || true
                _chg=1
            fi
            if ! grep -q "^StartLimitIntervalSec=" "$NAIVE_SVC" 2>/dev/null; then
                sed -i '/^\[Service\]/i StartLimitIntervalSec=0' "$NAIVE_SVC" 2>/dev/null || true
                _chg=1
            fi
            if ! grep -q "^Environment=GOMEMLIMIT=" "$NAIVE_SVC" 2>/dev/null; then
                local _nv_gml
                _nv_gml=$(_angum_go_memlimit naive)
                sed -i "/^ExecStart=/i Environment=GOMEMLIMIT=${_nv_gml}" "$NAIVE_SVC" 2>/dev/null || true
                _chg=1
            fi
            [ "$_chg" -eq 1 ] && systemctl daemon-reload >/dev/null 2>&1 || true
            ;;
        unit_xray)
            [ -f "$XRAY_SVC" ] || return 0
            if ! grep -q "^StartLimitIntervalSec=" "$XRAY_SVC" 2>/dev/null; then
                sed -i '/^\[Service\]/i StartLimitIntervalSec=0' "$XRAY_SVC" 2>/dev/null || true
                systemctl daemon-reload >/dev/null 2>&1 || true
            fi
            ;;
        caddy_contract)
            [ -f "$NAIVE_CADDYFILE" ] || return 0
            local _cbak="${SESSION_TMP:-/tmp}/Caddyfile.bak.$$"
            cp -f "$NAIVE_CADDYFILE" "$_cbak" 2>/dev/null || true
            rebuild_naive_caddyfile >/dev/null 2>&1 || { cp -f "$_cbak" "$NAIVE_CADDYFILE" 2>/dev/null; rm -f "$_cbak"; return 1; }
            if [ -x "$NAIVE_BIN" ] && ! "$NAIVE_BIN" validate --config "$NAIVE_CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
                cp -f "$_cbak" "$NAIVE_CADDYFILE" 2>/dev/null || true
                rm -f "$_cbak"
                return 1
            fi
            rm -f "$_cbak"
            systemctl restart angum-naive.service >/dev/null 2>&1 || reload_or_restart_naive >/dev/null 2>&1 || true
            ;;
        naive_rebuild)
            ensure_caddy_naive_bin "1" >/dev/null 2>&1 || return 1
            [ -f "$NAIVE_CADDYFILE" ] && rebuild_naive_caddyfile >/dev/null 2>&1 || true
            systemctl is-active --quiet angum-naive.service 2>/dev/null && systemctl restart angum-naive.service >/dev/null 2>&1 || true
            ;;
        xray_tff)
            [ -f "$XRAY_CONF" ] || return 0
            local _xbak="${SESSION_TMP:-/tmp}/xray.bak.$$"
            cp -f "$XRAY_CONF" "$_xbak" 2>/dev/null || true
            rebuild_xray_config >/dev/null 2>&1 || { cp -f "$_xbak" "$XRAY_CONF" 2>/dev/null; rm -f "$_xbak"; return 1; }
            if [ -x "$XRAY_BIN" ] && ! "$XRAY_BIN" run -test -c "$XRAY_CONF" >/dev/null 2>&1; then
                cp -f "$_xbak" "$XRAY_CONF" 2>/dev/null || true
                rm -f "$_xbak"
                return 1
            fi
            rm -f "$_xbak"
            [ -f /run/angum-xray-access.log ] && : > /run/angum-xray-access.log 2>/dev/null || true
            if systemctl is-active --quiet angum-xray.service 2>/dev/null; then
                systemctl restart angum-xray.service >/dev/null 2>&1 || return 1
            fi
            ;;
        watchdog_update)
            setup_ext_watchdog >/dev/null 2>&1 || return 1
            ;;
        traffic_flush_update)
            setup_traffic_accounting "1" >/dev/null 2>&1 || return 1
            ;;
        awg_sync)
            [ -f "$WG_CONF" ] || return 0
            ensure_vpn_gen "force" >/dev/null 2>&1 || true
            update_all_clients_obfuscation >/dev/null 2>&1 || return 1
            ;;
        geo_srs)
            ensure_sb_geo_resources "0" >/dev/null 2>&1 || return 1
            ;;
        decoy_fouc)
            deploy_nginx_decoy "preserve" >/dev/null 2>&1 || return 1
            ;;
        ipopts_fix)
            [ -x "$IPOPTS_GUARD_BIN" ] && _vps_setup_ipopts_guard >/dev/null 2>&1 || true
            ;;
        ufw_sync)
            if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qiwE "(active|активен)"; then
                _ensure_ufw_ssh_ports_allowed
                if [ -f "$WG_CONF" ]; then
                    ufw allow "$SERVER_PORT/udp" >> "$LOG_FILE" 2>&1 || true
                    ufw allow in on wg0 to any port 10880 proto tcp >> "$LOG_FILE" 2>&1 || true
                    ufw allow in on sb0 >> "$LOG_FILE" 2>&1 || true
                    ufw route allow in on wg0 out on sb0 >> "$LOG_FILE" 2>&1 || true
                    ufw route allow in on sb0 out on wg0 >> "$LOG_FILE" 2>&1 || true
                fi
                if [ -f "$NAIVE_CADDYFILE" ]; then
                    ufw allow 80/tcp >> "$LOG_FILE" 2>&1 || true
                    ufw allow "${NAIVE_PORT:-443}/tcp" >> "$LOG_FILE" 2>&1 || true
                fi
                ufw reload >> "$LOG_FILE" 2>&1 || true
            fi
            ;;
        awg_ks)
            [ -f "$WG_CONF" ] || return 0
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
            systemctl restart awg-quick@wg0 >/dev/null 2>&1 || return 1
            ;;
        awg_restart)
            [ -f "$WG_CONF" ] || return 0
            ensure_kernel_dkms_sync >/dev/null 2>&1 || true
            modprobe amneziawg 2>/dev/null || true
            systemctl reset-failed awg-quick@wg0 2>/dev/null || true
            systemctl enable --now awg-quick@wg0 >/dev/null 2>&1 || return 1
            systemctl restart awg-quick@wg0 >/dev/null 2>&1 || return 1
            ;;
        singbox_restart)
            setup_singbox_service >/dev/null 2>&1 || return 1
            invalidate_exit_ip_cache
            ;;
        naive_restart)
            [ -f "$NAIVE_CADDYFILE" ] || return 0
            systemctl reset-failed angum-naive.service 2>/dev/null || true
            systemctl enable --now angum-naive.service >/dev/null 2>&1 || return 1
            systemctl restart angum-naive.service >/dev/null 2>&1 || return 1
            ;;
        nginx_restart)
            if command -v nginx >/dev/null 2>&1 && ! nginx -t >/dev/null 2>&1; then
                deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
                rebuild_client_subscriptions >/dev/null 2>&1 || true
            fi
            systemctl reset-failed nginx.service 2>/dev/null || true
            systemctl restart nginx.service >/dev/null 2>&1 || return 1
            ;;
        xray_restart)
            [ -f "$XRAY_CONF" ] || return 0
            systemctl reset-failed angum-xray.service 2>/dev/null || true
            systemctl enable --now angum-xray.service >/dev/null 2>&1 || return 1
            systemctl restart angum-xray.service >/dev/null 2>&1 || return 1
            ;;
        openflux_restart)
            [ -f "$OPENFLUX_CONF" ] && [ "${OPENFLUX_ENABLED:-off}" = "on" ] || return 0
            local _c_of
            while IFS= read -r _c_of; do
                [ -z "$_c_of" ] && continue
                _of_read_client_conf "$_c_of" || continue
                if [ "$OF_C_PAUSED" != "1" ]; then
                    systemctl reset-failed "angum-openflux@${_c_of}.service" 2>/dev/null || true
                    systemctl restart "angum-openflux@${_c_of}.service" >/dev/null 2>&1 || true
                fi
            done < <(_of_list_clients)
            ;;
        tunnel_extwg1)
            systemctl restart awg-quick@extwg1 >/dev/null 2>&1 || return 1
            invalidate_exit_ip_cache
            ;;
        tunnel_extwg2)
            systemctl restart awg-quick@extwg2 >/dev/null 2>&1 || return 1
            invalidate_exit_ip_cache
            ;;
        warp_reprobe)
            auto_reprobe_warp_endpoint "1000" >/dev/null 2>&1 || reprobe_warp_endpoint >/dev/null 2>&1 || return 1
            invalidate_exit_ip_cache
            ;;
        tunnel_psiphon)
            systemctl restart angum-psiphon.service >/dev/null 2>&1 || return 1
            invalidate_exit_ip_cache
            ;;
        tunnel_opera)
            systemctl restart angum-opera.service >/dev/null 2>&1 || return 1
            invalidate_exit_ip_cache
            ;;
        f2b_restart)
            command -v fail2ban-client >/dev/null 2>&1 && _vps_configure_fail2ban "$(_vps_detect_current_ssh_port)" >/dev/null 2>&1 || return 1
            ;;
        bot_restart)
            systemctl reset-failed angum-bot.service 2>/dev/null || true
            systemctl restart angum-bot.service >/dev/null 2>&1 || return 1
            ;;
        subs_rebuild)
            ensure_server_country "0" >/dev/null 2>&1 || true
            rebuild_client_subscriptions >/dev/null 2>&1 || return 1
            ;;
        timers_enable)
            [ -f /etc/systemd/system/angum-traffic.timer ] && systemctl enable --now angum-traffic.timer >/dev/null 2>&1 || setup_traffic_accounting "1" >/dev/null 2>&1 || true
            [ -f "$WATCHDOG_TMR" ] && systemctl enable --now angum-watchdog.timer >/dev/null 2>&1 || setup_ext_watchdog >/dev/null 2>&1 || true
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

run_targeted_autofix() {
    local mode="${1:-targeted}"  # targeted | seamless | full
    local out_fmt="${2:-text}"   # text | json
    local before_json
    before_json=$(run_health_check_py "deep" "json" 2>/dev/null || echo '{"ok":false,"score":0,"fix_plan":[]}')

    if [ "$mode" = "full" ]; then
        run_server_autofix >/dev/null 2>&1 || true
        local after_full
        after_full=$(run_health_check_py "deep" "json" 2>/dev/null || echo '{"ok":false,"score":0}')
        if [ "$out_fmt" = "json" ]; then
            python3 - "$before_json" "$after_full" << 'PY_AF_FULL'
import json, sys
b, a = json.loads(sys.argv[1]), json.loads(sys.argv[2])
print(json.dumps({"ok": True, "mode": "full", "steps": [{"id": "full", "title": "Полное восстановление всех узлов", "ok": True}], "before": b, "after": a}, ensure_ascii=False))
PY_AF_FULL
        else
            echo -e " ${GREEN}[OK]${NC}    Полное восстановление всех узлов завершено."
        fi
        return 0
    fi

    local plan_lines
    plan_lines=$(python3 - "$before_json" "$mode" << 'PY_AF_PLAN'
import json, sys
d = json.loads(sys.argv[1])
mode = sys.argv[2]
for step in d.get("fix_plan", []):
    if mode == "seamless" and step.get("impact") != "seamless":
        continue
    print(f"{step['id']}|{step['impact_label']}|{step['title']}")
PY_AF_PLAN
    )

    local results_log="" fid imp_lbl title rc
    while IFS='|' read -r fid imp_lbl title; do
        [ -z "$fid" ] && continue
        rc=0
        _apply_single_fix_id "$fid" >/dev/null 2>&1 || rc=$?
        if [ "$out_fmt" != "json" ]; then
            if [ "$rc" -eq 0 ]; then
                echo -e "  ${GREEN}[OK]${NC}    ${title} (${imp_lbl})"
            else
                echo -e "  ${RED}[FAIL]${NC}  ${title} (${imp_lbl})"
            fi
        fi
        results_log+="${fid}|${rc}|${imp_lbl}|${title}"$'\n'
    done <<< "$plan_lines"

    local after_json
    after_json=$(run_health_check_py "deep" "json" 2>/dev/null || echo '{"ok":false,"score":0}')
    if [ "$out_fmt" = "json" ]; then
        python3 - "$mode" "$results_log" "$before_json" "$after_json" << 'PY_AF_JSON'
import json, sys
mode, raw_res, b_s, a_s = sys.argv[1:5]
steps = []
for ln in raw_res.splitlines():
    if not ln.strip():
        continue
    sp = ln.split("|", 3)
    if len(sp) == 4:
        steps.append({"id": sp[0], "ok": sp[1] == "0", "impact_label": sp[2], "title": sp[3]})
print(json.dumps({
    "ok": True,
    "mode": mode,
    "steps": steps,
    "before": json.loads(b_s),
    "after": json.loads(a_s),
}, ensure_ascii=False))
PY_AF_JSON
    fi
    return 0
}

run_health_daily_check() {
    local raw_json parsed_line
    raw_json=$(run_health_check_py "deep" "json" 2>/dev/null) || return 1
    parsed_line=$(python3 - "$raw_json" << 'PY_DAILY_PARSE'
import json, sys
d = json.loads(sys.argv[1])
cnt = d.get("counts", {})
score = int(d.get("score", 0) or 0)
fail_c = int(cnt.get("fail", 0) or 0)
warn_c = int(cnt.get("warn", 0) or 0)
bad = []
for l in d.get("layers", []):
    for c in l.get("checks", []):
        if c.get("status") == "fail":
            bad.append(f"🔴 {c.get('name', '')}: {c.get('detail', '')}")
for l in d.get("layers", []):
    for c in l.get("checks", []):
        if c.get("status") == "warn":
            bad.append(f"🟡 {c.get('name', '')}: {c.get('detail', '')}")
print(f"{score}|{fail_c}|{warn_c}|{' ; '.join(bad[:5])}")
PY_DAILY_PARSE
    ) || return 1

    local h_score h_fail h_warn h_issues
    IFS='|' read -r h_score h_fail h_warn h_issues <<< "$parsed_line"
    if [ "${h_fail:-0}" -eq 0 ] && [ "${h_warn:-0}" -eq 0 ]; then
        logger -t angum-health "Daily healthcheck OK (score=${h_score:-100})" 2>/dev/null || true
        return 0
    fi
    logger -t angum-health "Daily healthcheck issues: score=${h_score} fail=${h_fail} warn=${h_warn} (${h_issues})" 2>/dev/null || true
    _angum_emit_event "health_alert" "${h_score}:${h_fail}:${h_warn}" "${h_issues}"
    return 0
}

run_unified_diagnostics() {
    while true; do
        clear
        echo -e "${CYAN} Выполняется глубокая E2E-диагностика всех узлов...${NC}"
        local raw_json
        raw_json=$(run_health_check_py "deep" "json" 2>/dev/null || true)
        clear
        if [ -z "$raw_json" ] || ! echo "$raw_json" | grep -q '"layers"'; then
            run_server_diagnostics
            return $?
        fi

        python3 - "${ANGUM_ROOT}/py/angum/healthcheck.py" "$raw_json" << 'PY_RENDER_TUI'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("hc", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print(mod.format_text_report(json.loads(sys.argv[2]), color=True))
PY_RENDER_TUI

        local plan_summary fix_cnt=0 seamless_cnt=0 restart_cnt=0
        plan_summary=$(python3 - "$raw_json" << 'PY_PLAN_SHOW'
import json, sys
d = json.loads(sys.argv[1])
fp = d.get("fix_plan", [])
s_c = sum(1 for x in fp if x.get("impact") == "seamless")
r_c = sum(1 for x in fp if x.get("impact") != "seamless")
print(f"{len(fp)}|{s_c}|{r_c}")
for i, x in enumerate(fp, 1):
    print(f"PLAN|{i}|{x['impact']}|{x['impact_label']}|{x['title']}")
PY_PLAN_SHOW
        )
        local hdr_ln
        hdr_ln=$(echo "$plan_summary" | head -n 1)
        IFS='|' read -r fix_cnt seamless_cnt restart_cnt <<< "$hdr_ln"

        local d_st="${RED}ВЫКЛ${NC}"
        if systemctl is-active --quiet angum-health.timer 2>/dev/null || systemctl is-enabled --quiet angum-health.timer 2>/dev/null; then
            d_st="${GREEN}ВКЛ${NC}"
        fi
        echo -e " Тихий суточный авточек: ${d_st}"

        if (( ${fix_cnt:-0} > 0 )); then
            echo ""
            echo -e " ${YELLOW}План адресного автоисправления (${fix_cnt} шагов):${NC}"
            local _t _idx _imp _ilbl _ttl
            while IFS='|' read -r _t _idx _imp _ilbl _ttl; do
                [ "$_t" = "PLAN" ] || continue
                if [ "$_imp" = "seamless" ]; then
                    echo -e "  ${_idx}. ${_ttl} ${GREEN}[${_ilbl}]${NC}"
                else
                    echo -e "  ${_idx}. ${_ttl} ${YELLOW}[${_ilbl}]${NC}"
                fi
            done <<< "$plan_summary"
            echo ""
            echo -e "  ${GREEN}y${NC} (Enter) — адресный автофикс (только найденные проблемы)"
            (( ${seamless_cnt:-0} > 0 )) && echo -e "  ${CYAN}s${NC}         — только бесшовные фиксы (${seamless_cnt} шт., без разрыва)"
            echo -e "  ${YELLOW}f${NC}         — полное аварийное восстановление всех узлов"
            echo -e "  ${CYAN}d${NC}         — переключить тихий суточный авточек"
            echo -e "  n         — назад в меню"
            local ans
            read -r -p " Выберите действие [y/s/f/d/n]: " ans
            case "${ans:-y}" in
                y|Y)
                    (( ${restart_cnt:-0} > 0 )) && warn_if_ssh_over_vpn
                    echo ""
                    run_targeted_autofix "targeted" "text"
                    echo ""
                    read -r -p " Нажмите Enter для повторной проверки..."
                    continue
                    ;;
                s|S)
                    echo ""
                    run_targeted_autofix "seamless" "text"
                    echo ""
                    read -r -p " Нажмите Enter для повторной проверки..."
                    continue
                    ;;
                f|F)
                    warn_if_ssh_over_vpn
                    echo ""
                    run_targeted_autofix "full" "text"
                    echo ""
                    read -r -p " Нажмите Enter для повторной проверки..."
                    continue
                    ;;
                d|D)
                    if systemctl is-active --quiet angum-health.timer 2>/dev/null || systemctl is-enabled --quiet angum-health.timer 2>/dev/null; then
                        remove_health_autocheck
                        echo -e " ${YELLOW}Тихий суточный авточек отключён.${NC}"
                    else
                        setup_health_autocheck
                        echo -e " ${GREEN}Тихий суточный авточек включён.${NC}"
                    fi
                    sleep 1.2
                    continue
                    ;;
                *) return 0 ;;
            esac
        else
            echo ""
            local ans2
            read -r -p " Enter — назад | d — переключить суточный авточек | f — полное восстановление: " ans2
            case "${ans2:-}" in
                d|D)
                    if systemctl is-active --quiet angum-health.timer 2>/dev/null || systemctl is-enabled --quiet angum-health.timer 2>/dev/null; then
                        remove_health_autocheck
                    else
                        setup_health_autocheck
                    fi
                    continue
                    ;;
                f|F)
                    warn_if_ssh_over_vpn
                    echo ""
                    run_targeted_autofix "full" "text"
                    echo ""
                    read -r -p " Нажмите Enter для повторной проверки..."
                    continue
                    ;;
                *) return 0 ;;
            esac
        fi
    done
}

run_health_menu() {
    run_unified_diagnostics
}
