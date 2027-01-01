#!/bin/bash
# Angum — Maintenance Menu, Uninstall/Cleanup, Logs & CLI Dispatcher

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
        local xr_svc_st="${YELLOW}НЕ УСТАНОВЛЕНА${NC}"
        if [ -f "$XRAY_CONF" ]; then
            xr_svc_st="${RED}ОСТАНОВЛЕНА${NC}"
            systemctl is-active --quiet angum-xray.service 2>/dev/null && xr_svc_st="${GREEN}РАБОТАЕТ${NC}"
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
        [ -f "$XRAY_CONF" ]       && echo -e " Протокол Xray XHTTP:  $xr_svc_st"
        [ -f "$OPENFLUX_CONF" ]   && echo -e " Протокол OpenFlux:    $of_svc_st"
        echo -e " Ядро Linux:           ${YELLOW}$(uname -r)${NC}"
        echo -e " Фаервол UFW:          $ufw_hdr"
        echo -e " Статус ребута:        $reb_st"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Полная диагностика сервера и автоисправление"
        echo " 2. Резервное копирование и восстановление (Бэкап)"
        echo " 3. Обновление компонентов"
        if [ ! -f "$WG_CONF" ]; then
            echo -e " 4. ${GREEN}Доустановить второй протокол AmneziaWG 3.1${NC}"
        elif [ ! -f "$NAIVE_CADDYFILE" ]; then
            echo -e " 4. ${GREEN}Доустановить второй протокол NaiveProxy (TCP:443)${NC}"
        else
            echo " 4. Перезапустить все службы VPN и маршрутизации"
        fi
        if [ ! -f "$OPENFLUX_CONF" ]; then
            echo -e " 5. ${GREEN}Установить протокол OpenFlux (обход белых списков)${NC}"
        else
            echo " 5. Настройки и управление OpenFlux"
        fi
        echo " 6. Watchdog: мониторинг, логи и аудит"
        echo " 7. Telegram-бот управления"
        echo " 8. Защита SSH и харденинг сервера"
        echo " 9. Перезагрузить сервер VPS"
        echo -e " 10. ${RED}Полное удаление сервера и всех клиентов${NC}"
        echo " 0. Назад в главное меню"
        echo -e "${CYAN}=========================================================${NC}"
        local m_opt
        read -r -p " Выберите действие (0-10): " m_opt
        case "${m_opt:-0}" in
            1) run_health_menu ;;
            2) backup_menu ;;
            3) external_resources_menu ;;
            4)
                if [ ! -f "$WG_CONF" ]; then
                    install_server_awg
                elif [ ! -f "$NAIVE_CADDYFILE" ]; then
                    install_naive_server
                else
                    warn_if_ssh_over_vpn
                    [ -f "$WG_CONF" ] && systemctl restart awg-quick@wg0 2>/dev/null || true
                    [ -f "$NAIVE_CADDYFILE" ] && systemctl restart angum-naive.service 2>/dev/null || true
                    [ -f "$XRAY_CONF" ] && systemctl restart angum-xray.service 2>/dev/null || true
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
            5)
                if [ ! -f "$OPENFLUX_CONF" ]; then
                    install_openflux_server
                else
                    openflux_server_menu
                fi
                ;;
            6) watchdog_menu ;;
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
        angum-xray.service \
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
    rm -f "$WATCHDOG_TMR" "$WATCHDOG_SVC" "$SINGBOX_SVC" "$PSIPHON_SVC" "$OPERA_SVC" "$NAIVE_SVC" "$XRAY_SVC" "$OPENFLUX_SVC_TPL" \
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
    rm -rf "$NAIVE_CADDY_DIR" "$NAIVE_DIR" "$XRAY_DIR" "$NGINX_DECOY_DIR" "$NGINX_DECOY_XRAY_DIR" "$NGINX_DECOY_CDN_DIR" "$OPENFLUX_DIR" "$SUBS_DIR"
    rm -f "$NAIVE_BIN" "$OPENFLUX_BIN" "$NGINX_DECOY_CONF" /etc/nginx/sites-enabled/angum-decoy.conf "$NGINX_SUBS_INC" "$NGINX_SUBS_MAP" \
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
          /run/angum-naive-stats.json /run/angum-xray-access.log /run/angum-traffic.lock 2>/dev/null || true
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

view_audit_log() {
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Журнал аудита действий (последние 30 записей)"
    echo -e "${CYAN}=========================================================${NC}"
    python3 "${ANGUM_ROOT}/py/angum/audit.py" --read 30 2>/dev/null | python3 -c '
import json, sys, datetime
try:
    items = json.load(sys.stdin)
except Exception:
    items = []
if not items:
    print(" Записей аудита пока нет.")
    sys.exit(0)
for e in items:
    ts = int(e.get("ts", 0) or 0)
    dt = datetime.datetime.fromtimestamp(ts).strftime("%d.%m %H:%M") if ts else "--.-- --:--"
    role = e.get("actor_role", "")
    name = e.get("actor_name", "")
    act = e.get("action", "")
    tgt = f" [{e.get('target')}]" if e.get("target") else ""
    det = f" — {e.get('detail')}" if e.get("detail") else ""
    print(f" {dt} ({role}) {name}: {act}{tgt}{det}")
' || echo " Журнал аудита недоступен."
    echo -e "${CYAN}=========================================================${NC}"
    read -r -p " Нажмите Enter для возврата..."
}

view_logs() {
    while true; do
        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Просмотр логов установки и служб"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Лог установки и операций ($LOG_FILE)"
        echo " 2. AmneziaWG 3.1 (awg-quick@wg0)"
        echo " 3. NaiveProxy / Caddy (angum-naive.service)"
        echo " 4. Xray (XHTTP) (angum-xray.service)"
        echo " 5. Sing-box (angum-singbox.service)"
        echo " 6. Watchdog (angum-watchdog)"
        echo " 7. Telegram-бот (angum-bot.service)"
        echo " 0. Назад в меню"
        echo -e "${CYAN}=========================================================${NC}"
        local l_ch
        read -r -p " Выберите источник (0-7, Enter - 1): " l_ch
        case "${l_ch:-1}" in
            0) return ;;
            1)
                clear
                [ -f "$LOG_FILE" ] && tail -n 100 "$LOG_FILE" || echo -e "${YELLOW}Файл логов не найден.${NC}"
                ;;
            2) clear; journalctl -u awg-quick@wg0 -n 80 --no-pager 2>&1 || true ;;
            3) clear; journalctl -u angum-naive.service -n 80 --no-pager 2>&1 || true ;;
            4) clear; journalctl -u angum-xray.service -n 80 --no-pager 2>&1 || true ;;
            5) clear; journalctl -u angum-singbox.service -n 80 --no-pager 2>&1 || true ;;
            6) clear; journalctl -t angum-watchdog -n 80 --no-pager 2>&1 || true ;;
            7) clear; journalctl -u angum-bot.service -n 80 --no-pager 2>&1 || true ;;
            *) continue ;;
        esac
        echo -e "\n${CYAN}=========================================================${NC}"
        read -r -p " Нажмите Enter для возврата..."
    done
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
            if [ -f "$XRAY_CONF" ]; then
                local xray_st="${RED}ОСТАНОВЛЕН${NC}"
                systemctl is-active --quiet angum-xray.service 2>/dev/null && xray_st="${GREEN}РАБОТАЕТ (${XRAY_DOMAIN:-?}${XRAY_CDN_DOMAIN:+, CDN: $XRAY_CDN_DOMAIN})${NC}"
                echo -e " Xray (XHTTP):  $xray_st"
            fi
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
        --diag|--health|--health-deep)
            run_health_check_py "deep" "text" "" "1"
            exit $?
            ;;
        --health-json)
            run_health_check_py "${2:-deep}" "json"
            exit $?
            ;;
        --autofix)
            run_targeted_autofix "${2:-targeted}" "text"
            exit $?
            ;;
        --health-daily)
            run_health_daily_check
            exit $?
            ;;
        --offsite-backup)
            run_offsite_backup_to_telegram
            exit $?
            ;;
        --reprobe-warp-auto)
            auto_reprobe_warp_endpoint "${2:-0}"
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
        --update-client-routing)
            ensure_client_routing_rules "1"
            rebuild_client_subscriptions
            exit $?
            ;;
        --rebuild-subs)
            rebuild_client_subscriptions
            exit $?
            ;;
        --notify-event)
            local _ev="${2:-}" _tgt="${3:-}" _det="${4:-}"
            [ -n "$_ev" ] || exit 1
            _angum_emit_event "$_ev" "$_tgt" "$_det"
            exit 0
            ;;
        --post-update)
            load_settings 2>/dev/null || true
            if [ -f /etc/systemd/system/angum-traffic.timer ]; then
                setup_traffic_accounting >/dev/null 2>&1 && echo "[OK] traffic_flush.sh обновлён" || true
            fi
            if [ -f "$WORKDIR/render_wg.sh" ] && ! grep -q "mangle_postrouting" "$WORKDIR/render_wg.sh" 2>/dev/null; then
                ensure_wg_render_helper >/dev/null 2>&1 && echo "[OK] render_wg.sh обновлён (mangle MSS)" || true
            fi
            if [ -f "$WATCHDOG_TMR" ] && ! grep -q "watchdog_v6_full_guard" "$WATCHDOG_SCRIPT" 2>/dev/null; then
                setup_ext_watchdog >/dev/null 2>&1 && echo "[OK] watchdog.sh обновлён (v6)" || true
            fi
            if [ ! -f "$HEALTH_TMR" ]; then
                setup_health_autocheck >/dev/null 2>&1 && echo "[OK] суточный авточек включён" || true
            fi
            if [ -f "$NAIVE_SVC" ]; then
                local _nv_u_chg=0
                if ! grep -q "^TimeoutStopSec=" "$NAIVE_SVC" 2>/dev/null; then
                    sed -i '/^Restart=always/i TimeoutStopSec=10' "$NAIVE_SVC" 2>/dev/null || true
                    _nv_u_chg=1
                fi
                if ! grep -q "^StartLimitIntervalSec=" "$NAIVE_SVC" 2>/dev/null; then
                    sed -i '/^\[Service\]/i StartLimitIntervalSec=0' "$NAIVE_SVC" 2>/dev/null || true
                    _nv_u_chg=1
                fi
                if ! grep -q "^Environment=GOMEMLIMIT=" "$NAIVE_SVC" 2>/dev/null; then
                    local _nv_gml
                    _nv_gml=$(_angum_go_memlimit naive)
                    sed -i "/^ExecStart=/i Environment=GOMEMLIMIT=${_nv_gml}" "$NAIVE_SVC" 2>/dev/null || true
                    _nv_u_chg=1
                fi
                if [ "$_nv_u_chg" -eq 1 ]; then
                    systemctl daemon-reload >/dev/null 2>&1 || true
                    echo "[OK] юнит angum-naive.service обновлён (GOMEMLIMIT)"
                fi
            fi
            if [ -f "$SINGBOX_SVC" ]; then
                local _sb_u_chg=0
                if ! grep -q "^StartLimitIntervalSec=" "$SINGBOX_SVC" 2>/dev/null; then
                    sed -i '/^\[Service\]/i StartLimitIntervalSec=0' "$SINGBOX_SVC" 2>/dev/null || true
                    _sb_u_chg=1
                fi
                if ! grep -q "^Environment=GOMEMLIMIT=" "$SINGBOX_SVC" 2>/dev/null; then
                    local _sb_gml
                    _sb_gml=$(_angum_go_memlimit singbox)
                    sed -i "/^ExecStart=/i Environment=GOMEMLIMIT=${_sb_gml}" "$SINGBOX_SVC" 2>/dev/null || true
                    _sb_u_chg=1
                fi
                if [ "$_sb_u_chg" -eq 1 ]; then
                    systemctl daemon-reload >/dev/null 2>&1 || true
                    echo "[OK] юнит angum-singbox.service обновлён (GOMEMLIMIT)"
                fi
            fi
            if [ -f /etc/sysctl.d/99-angum.conf ] && (( $(_angum_ram_mb) <= 2500 )) && grep -q "16777216" /etc/sysctl.d/99-angum.conf 2>/dev/null; then
                apply_sysctl_tuning >/dev/null 2>&1 && echo "[OK] sysctl буферы адаптированы под RAM" || true
            fi
            if [ -f "$XRAY_SVC" ] && ! grep -q "^StartLimitIntervalSec=" "$XRAY_SVC" 2>/dev/null; then
                sed -i '/^\[Service\]/i StartLimitIntervalSec=0' "$XRAY_SVC" 2>/dev/null || true
                systemctl daemon-reload >/dev/null 2>&1 || true
                echo "[OK] юнит angum-xray.service обновлён"
            fi
            if [ -f "$NAIVE_CADDYFILE" ] && { ! grep -q "grace_period 5s" "$NAIVE_CADDYFILE" 2>/dev/null || grep -qE "^:443,[[:space:]]*${NAIVE_DOMAIN:-__none__}:443" "$NAIVE_CADDYFILE" 2>/dev/null || ! grep -q "^(angum_naive_route)" "$NAIVE_CADDYFILE" 2>/dev/null || grep -A3 "handle @xray_direct" "$NAIVE_CADDYFILE" 2>/dev/null | grep -q "max_size" || { grep -q "@xray_direct" "$NAIVE_CADDYFILE" 2>/dev/null && ! grep -q "@naive_connect" "$NAIVE_CADDYFILE" 2>/dev/null; }; }; then
                local _pu_cbak="${SESSION_TMP:-/tmp}/Caddyfile.pu.$$"
                cp -f "$NAIVE_CADDYFILE" "$_pu_cbak" 2>/dev/null || true
                rebuild_naive_caddyfile >/dev/null 2>&1 || true
                if [ -x "$NAIVE_BIN" ] && "$NAIVE_BIN" validate --config "$NAIVE_CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
                    systemctl restart angum-naive.service >/dev/null 2>&1 || reload_or_restart_naive >/dev/null 2>&1 || true
                    echo "[OK] Caddyfile обновлён (TLS + CONNECT :443)"
                elif [ -f "$_pu_cbak" ]; then
                    cp -f "$_pu_cbak" "$NAIVE_CADDYFILE" 2>/dev/null || true
                    echo "[WARN] Caddyfile не прошёл валидацию — откат"
                fi
                rm -f "$_pu_cbak"
            fi
            if [ -f "$XRAY_CONF" ] && { ! grep -q '"X-Real-IP"' "$XRAY_CONF" 2>/dev/null || grep -q '"blackhole"' "$XRAY_CONF" 2>/dev/null || { grep -q '"vless-xhttp-cdn"' "$XRAY_CONF" 2>/dev/null && ! grep -q '"CF-Connecting-IP"' "$XRAY_CONF" 2>/dev/null; } || ! grep -q '"connIdle"' "$XRAY_CONF" 2>/dev/null; }; then
                local _pu_xbak="${SESSION_TMP:-/tmp}/xray.pu.$$"
                cp -f "$XRAY_CONF" "$_pu_xbak" 2>/dev/null || true
                rebuild_xray_config >/dev/null 2>&1 || true
                if [ -x "$XRAY_BIN" ] && "$XRAY_BIN" run -test -c "$XRAY_CONF" >/dev/null 2>&1; then
                    [ -f /run/angum-xray-access.log ] && : > /run/angum-xray-access.log 2>/dev/null || true
                    if systemctl is-active --quiet angum-xray.service 2>/dev/null; then
                        systemctl restart angum-xray.service >/dev/null 2>&1 || true
                    fi
                    echo "[OK] Xray обновлён (X-Real-IP, без blackhole)"
                elif [ -f "$_pu_xbak" ]; then
                    cp -f "$_pu_xbak" "$XRAY_CONF" 2>/dev/null || true
                    echo "[WARN] Xray config не прошёл тест — откат"
                fi
                rm -f "$_pu_xbak"
            fi
            ensure_server_country "0" >/dev/null 2>&1 || true
            if [ -f "$SINGBOX_CONF" ] && [ -x "$SINGBOX_BIN" ]; then
                local _pu_sb_tmp="${SESSION_TMP:-/tmp}/singbox.pu.$$.json"
                if generate_singbox_config "$_pu_sb_tmp" >/dev/null 2>&1 && [ -s "$_pu_sb_tmp" ]; then
                    if ! cmp -s "$_pu_sb_tmp" "$SINGBOX_CONF" 2>/dev/null; then
                        if "$SINGBOX_BIN" check -c "$_pu_sb_tmp" >/dev/null 2>&1; then
                            chmod 600 "$_pu_sb_tmp"
                            mv -f "$_pu_sb_tmp" "$SINGBOX_CONF"
                            if systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
                                systemctl restart angum-singbox.service >/dev/null 2>&1 || true
                            fi
                            echo "[OK] singbox.json обновлён (diff + check)"
                        else
                            echo "[WARN] новый singbox.json не прошёл проверку — оставлен прежний"
                        fi
                    fi
                fi
                rm -f "$_pu_sb_tmp"
            fi
            if [ -f "$NAIVE_CADDYFILE" ]; then
                rebuild_client_subscriptions >/dev/null 2>&1 && echo "[OK] подписки и rate-limit обновлены" || true
                if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
                    if systemctl is-active --quiet nginx.service 2>/dev/null; then
                        systemctl reload nginx.service >/dev/null 2>&1 || systemctl restart nginx.service >/dev/null 2>&1 || true
                    else
                        systemctl restart nginx.service >/dev/null 2>&1 || true
                    fi
                fi
            fi
            if declare -F run_targeted_autofix >/dev/null 2>&1; then
                local _pu_hc_json _pu_fid _pu_imp _pu_ttl
                _pu_hc_json=$(run_health_check_py "quick" "json" 2>/dev/null || echo '{}')
                while IFS='|' read -r _pu_fid _pu_imp _pu_ttl; do
                    [ -z "$_pu_fid" ] && continue
                    [ "$_pu_imp" = "seamless" ] || continue
                    case "$_pu_fid" in
                        naive_rebuild|warp_reprobe|subs_rebuild|caddy_contract|watchdog_update|traffic_flush_update) continue ;;
                    esac
                    _apply_single_fix_id "$_pu_fid" >/dev/null 2>&1 && echo "[OK] auto-fix: ${_pu_ttl}" || true
                done < <(python3 - "$_pu_hc_json" << 'PY_PU_FIX' 2>/dev/null || true
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    d = {}
for s in d.get("fix_plan", []):
    print(f"{s.get('id','')}|{s.get('impact','')}|{s.get('title','')}")
PY_PU_FIX
                )
            fi
            exit 0
            ;;
        --pause-auto)
            local _pc="${2:-}" _pr="${3:-quota}" _meta_pr=""
            [ -n "$_pc" ] || exit 1
            _meta_pr="$_pr"
            [[ "$_pr" == sharing:* ]] && _meta_pr="sharing"
            load_settings 2>/dev/null || true
            toggle_pause_client "$_pc" "force_pause" >/dev/null 2>&1 || true
            _set_client_meta_field "$_pc" "auto_paused_reason" "$_meta_pr" >/dev/null 2>&1 || true
            logger -t angum-limits "Auto-paused client ${_pc} (reason: ${_pr})" 2>/dev/null || true
            _angum_emit_event "client_auto_paused" "$_pc" "$_pr"
            exit 0
            ;;
        --unpause-auto)
            local _uc="${2:-}" _ur="${3:-monthly_reset}"
            [ -n "$_uc" ] || exit 1
            load_settings 2>/dev/null || true
            toggle_pause_client "$_uc" "force_unpause" >/dev/null 2>&1 || true
            _set_client_meta_field "$_uc" "auto_resume_at" "0" >/dev/null 2>&1 || true
            logger -t angum-limits "Auto-resumed client ${_uc} (reason: ${_ur})" 2>/dev/null || true
            _angum_emit_event "client_auto_resumed" "$_uc" "$_ur"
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
            echo "  --health              Быстрая проверка здоровья всех узлов (~2–3 сек)"
            echo "  --health-deep         Глубокая E2E-проверка (TLS, XHTTP, подписки, туннели)"
            echo "  --health-json [mode]  Отчёт о здоровье в формате JSON (quick|deep)"
            echo "  --health-daily        Тихий суточный самоконтроль (алерт только при WARN/FAIL)"
            echo "  --offsite-backup      Создать и отправить зашифрованный оффсайт-бэкап Owner в TG"
            echo "  --check-update        Проверить наличие новой версии Angum на GitHub"
            echo "  --self-update [vX.Y]  Обновить Angum до последнего (или указанного) релиза"
            echo "  --rollback            Откатить Angum на предыдущую установленную версию"
            echo "  --backup              Создать полную резервную копию"
            echo "  --backup-net          Создать бэкап сети и клиентов"
            echo "  --backup-clients      Создать бэкап только клиентов"
            echo "  --rebuild-subs        Пересобрать единые подписки клиентов (/s/...)"
            echo "  --update-client-routing  Обновить клиентские правила (Throne/Incy) с GitHub"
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
