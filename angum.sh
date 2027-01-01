#!/bin/bash
# =============================================================================
# Angum — AmneziaWG 3.1 / NaiveProxy / OpenFlux / Sing-box Manager
# Modular Entrypoint
# =============================================================================

ANGUM_SELF="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
ANGUM_ROOT="$(cd "$(dirname "$ANGUM_SELF")" && pwd)"

for _angum_mod in core vps awg naive xray openflux tunnels singbox watchdog clients backup diag updates cli api bot; do
    if [ ! -f "${ANGUM_ROOT}/lib/${_angum_mod}.sh" ]; then
        echo "Ошибка: отсутствует модуль ${ANGUM_ROOT}/lib/${_angum_mod}.sh" >&2
        exit 1
    fi
    # shellcheck source=/dev/null
    source "${ANGUM_ROOT}/lib/${_angum_mod}.sh"
done
unset _angum_mod

if [ "${ANGUM_TESTING:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

if [ "$EUID" -ne 0 ]; then
    echo -e " ${RED}Пожалуйста, запустите скрипт от имени root (sudo).${NC}"
    exit 1
fi

if [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt 5242880 ]; then
    tail -n 1000 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv -f "${LOG_FILE}.tmp" "$LOG_FILE"
fi

check_ubuntu_os
CLI_MODE=0
[ $# -gt 0 ] && CLI_MODE=1

_angum_skip_lock=0
if [ "${ANGUM_LOCK_HELD:-0}" = "1" ]; then
    _angum_skip_lock=1
elif [ "${1:-}" = "api" ]; then
    case "${2:-}" in
        status|clients|client-info|routing-status|awg-info|naive-info|sites-info|tunnels-info|openflux-info|openflux-logs|sb-eng-info|backups-list|logs|vps-info|updates-check|node-info|xray-info|sharing-info|healthcheck|audit-log|offsite-backup-info)
            _angum_skip_lock=1
            ;;
    esac
fi

if [ "$_angum_skip_lock" -eq 0 ]; then
    acquire_lock
fi
SESSION_TMP=$(mktemp -d "/tmp/angum.$$.XXXXXX")
chmod 700 "$SESSION_TMP"
trap cleanup EXIT INT TERM

if [ "$_angum_skip_lock" -eq 0 ]; then
    install_shortcut
    ensure_kernel_dkms_sync "quick"
fi

handle_cli_args "$@"

# Главный цикл меню
while true; do
    clear
    check_file_permissions

    HAS_AWG=0
    HAS_NAIVE=0
    HAS_XRAY=0
    HAS_OPENFLUX=0
    [ -f "$WG_CONF" ] && HAS_AWG=1
    [ -f "$NAIVE_CADDYFILE" ] && HAS_NAIVE=1
    [ -f "$XRAY_CONF" ] && HAS_XRAY=1
    [ -f "$OPENFLUX_CONF" ] && HAS_OPENFLUX=1

    # 1. Если не установлен ни один протокол
    if [ "$HAS_AWG" -eq 0 ] && [ "$HAS_NAIVE" -eq 0 ] && [ "$HAS_OPENFLUX" -eq 0 ]; then
        echo -e "${CYAN}=========================================================${NC}"
        printf " %-40s Версия: ${YELLOW}%s${NC}\n" "Angum - AWG 3.1 / NaiveProxy / OpenFlux" "$ANGUM_VERSION"
        echo -e "${CYAN}=========================================================${NC}"
        PRE_SSH_PORT=$(_vps_detect_current_ssh_port)
        PRE_PW_AUTH=$(sshd -T 2>/dev/null | awk '/^passwordauthentication / {print $2; exit}')
        if [ "$PRE_PW_AUTH" = "no" ] && systemctl is-active --quiet fail2ban 2>/dev/null; then
            PRE_SEC_ST="${GREEN}НАСТРОЕНА (SSH:${PRE_SSH_PORT}, только ключи, Fail2Ban)${NC}"
        else
            PRE_SEC_ST="${YELLOW}НЕ НАСТРОЕНА (SSH:${PRE_SSH_PORT})${NC}"
        fi
        echo -e " Статус сервера: ${YELLOW}НЕ УСТАНОВЛЕН${NC}"
        echo -e " Базовая защита: $PRE_SEC_ST"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Базовая настройка сервера (SSH / UFW / Fail2Ban)"
        echo " 2. Установить сервер: AmneziaWG 3.1 / NaiveProxy"
        echo " 3. Восстановить сервер из резервной копии (Миграция)"
        echo " 4. Просмотр логов установки"
        echo " 5. Очистка хвостов старых установок"
        echo " 0. Выход"
        echo -e "${CYAN}=========================================================${NC}"
        read -r -p " Выберите действие (0-5): " PRE_CHOICE
        case "$PRE_CHOICE" in
            1) run_vps_base_setup ;;
            2) initial_install_wizard ;;
            3) restore_backup; read -r -p " Нажмите Enter..." ;;
            4) view_logs ;;
            5) force_cleanup_tails ;;
            0) clear; exit 0 ;;
            *) echo -e "${RED}Неверный ввод!${NC}"; sleep 1 ;;
        esac
        continue
    fi

    # Загружаем настройки и собираем метрики для дашборда
    load_settings 2>/dev/null || true

    _tui_hc_proto() {
        local _pk="$1" _hc_f="${ANGUM_HEALTH_CACHE:-/run/angum-health.cache.json}"
        [ -f "$_hc_f" ] || return 0
        python3 - "$_hc_f" "$_pk" << 'PY_TUI_HC' 2>/dev/null || true
import json, sys, time
d = json.load(open(sys.argv[1], encoding="utf-8"))
if (time.time() - int(d.get("ts", 0) or 0)) <= 86400:
    p = (d.get("protocols") or {}).get(sys.argv[2]) or {}
    if p.get("status") in ("fail", "warn"):
        print(f"{p['status']}|{p.get('note', '')}")
PY_TUI_HC
    }

    if [ "$HAS_AWG" -eq 1 ]; then
        if systemctl is-active --quiet awg-quick@wg0 && [ -d /sys/class/net/wg0 ]; then
            local _awg_hc=""
            _awg_hc=$(_tui_hc_proto "awg")
            if [[ "$_awg_hc" == fail\|* ]]; then
                AWGSTATUS="${RED}СБОЙ (${_awg_hc#fail|})${NC}"
            elif [[ "$_awg_hc" == warn\|* ]]; then
                AWGSTATUS="${YELLOW}ВНИМАНИЕ (${SERVER_IP:-?}:${SERVER_PORT})${NC}"
            else
                AWGSTATUS="${GREEN}РАБОТАЕТ (${SERVER_IP:-?}:${SERVER_PORT})${NC}"
            fi
        else
            AWGSTATUS="${RED}ОСТАНОВЛЕН (${SERVER_IP:-?}:${SERVER_PORT})${NC}"
        fi
        IFS='|' read -r TOTAL_CLIENTS ONLINE_COUNT PAUSED_CLIENTS <<< "$(get_awg_clients_counts)"
    fi

    if [ "$HAS_NAIVE" -eq 1 ]; then
        n_port="${NAIVE_PORT:-443}"
        if systemctl is-active --quiet angum-naive.service 2>/dev/null && ss -tln 2>/dev/null | grep -qE ":${n_port}([[:space:]]|$)"; then
            local _nv_hc=""
            _nv_hc=$(_tui_hc_proto "naive")
            if [[ "$_nv_hc" == fail\|* ]]; then
                NAIVE_HEADER="${RED}СБОЙ E2E (${NAIVE_DOMAIN}:${n_port})${NC}"
            elif [[ "$_nv_hc" == warn\|* ]]; then
                NAIVE_HEADER="${YELLOW}ВНИМАНИЕ (${NAIVE_DOMAIN}:${n_port})${NC}"
            else
                NAIVE_HEADER="${GREEN}РАБОТАЕТ (${NAIVE_DOMAIN}:${n_port})${NC}"
            fi
        else
            NAIVE_HEADER="${RED}ОСТАНОВЛЕН (${NAIVE_DOMAIN}:${n_port})${NC}"
        fi
        NAIVE_TOTAL=$(awk '/^([a-zA-Z0-9_-]+|#PAUSED#[a-zA-Z0-9_-]+):/ {c++} END {print c+0}' "$NAIVE_USERS" 2>/dev/null)
        NAIVE_PAUSED=$(awk '/^#PAUSED#[a-zA-Z0-9_-]+:/ {c++} END {print c+0}' "$NAIVE_USERS" 2>/dev/null)
        NAIVE_ONLINE=$(python3 - "/run/angum-naive-stats.json" "$NAIVE_USERS" << 'PY_EOF' 2>/dev/null || echo 0
import sys, os, json, time
st_p, u_p = sys.argv[1], sys.argv[2]
if not os.path.exists(st_p):
    print(0); sys.exit(0)
valid = set()
if os.path.exists(u_p):
    with open(u_p, "r", encoding="utf-8", errors="ignore") as f:
        for line in f:
            s = line.strip()
            if ":" in s and not s.startswith("#"):
                valid.add(s.split(":", 1)[0])
with open(st_p, "r", encoding="utf-8") as f:
    ns = json.load(f)
pid = int(ns.get("pid", 0) or 0)
try:
    if pid > 0:
        os.kill(pid, 0)
    else:
        print(0); sys.exit(0)
except OSError:
    print(0); sys.exit(0)
now_ts = int(time.time())
cnt = 0
for u, rec in ns.get("users", {}).items():
    if os.path.exists(u_p) and u not in valid:
        continue
    if int(rec.get("active", 0) or 0) > 0 or (now_ts - int(rec.get("last_seen", 0) or 0)) <= 180:
        cnt += 1
print(cnt)
PY_EOF
)
    fi

    if [ "$HAS_XRAY" -eq 1 ]; then
        IFS='|' read -r XRAY_TOTAL XRAY_ONLINE XRAY_PAUSED <<< "$(get_xray_clients_counts)"
        local_cdn_tag=""
        [ -n "${XRAY_CDN_DOMAIN:-}" ] && local_cdn_tag=" + CDN"
        if systemctl is-active --quiet angum-xray.service 2>/dev/null && ss -tln 2>/dev/null | grep -qE ":${XRAY_DIRECT_PORT:-10443}([[:space:]]|$)"; then
            local _xr_hc=""
            _xr_hc=$(_tui_hc_proto "xray")
            if [[ "$_xr_hc" == fail\|* ]]; then
                XRAY_HEADER="${RED}СБОЙ E2E (${XRAY_DOMAIN:-?}${local_cdn_tag})${NC}"
            elif [[ "$_xr_hc" == warn\|* ]]; then
                XRAY_HEADER="${YELLOW}ВНИМАНИЕ (${XRAY_DOMAIN:-?}${local_cdn_tag})${NC}"
            else
                XRAY_HEADER="${GREEN}РАБОТАЕТ (${XRAY_DOMAIN:-?}${local_cdn_tag})${NC}"
            fi
        else
            XRAY_HEADER="${RED}ОСТАНОВЛЕН (${XRAY_DOMAIN:-?}${local_cdn_tag})${NC}"
        fi
    fi

    if [ "$HAS_OPENFLUX" -eq 1 ]; then
        IFS='|' read -r OF_TOTAL OF_ONLINE OF_PAUSED <<< "$(get_openflux_clients_counts)"
        OF_RUNNING=$(_of_active_instances_count)
        if [ "${OPENFLUX_ENABLED:-off}" != "on" ]; then
            OPENFLUX_HEADER="${YELLOW}ОСТАНОВЛЕН ВРУЧНУЮ (${OPENFLUX_TRANSPORT:-?})${NC}"
        elif (( OF_RUNNING > 0 )); then
            OPENFLUX_HEADER="${GREEN}РАБОТАЕТ (каналов: ${OF_RUNNING}/${OF_TOTAL})${NC}"
        elif (( OF_TOTAL == 0 )); then
            OPENFLUX_HEADER="${CYAN}ГОТОВ (нет клиентов, по умолч.: ${OPENFLUX_TRANSPORT:-?})${NC}"
        else
            OPENFLUX_HEADER="${RED}ОСТАНОВЛЕН (0/${OF_TOTAL})${NC}"
        fi
    fi

    MONTH_TRAFFIC_HEADER=$(get_monthly_traffic)

    EXIT_IP_HEADER=$(get_real_exit_ip "0")
    SEC_EXIT_IP_HEADER=$(get_secondary_exit_ip "0")

    HEADER_TITLE="Angum"

    echo -e "${CYAN}=========================================================${NC}"
    printf " %-40s Версия: ${YELLOW}%s${NC}\n" "$HEADER_TITLE" "$ANGUM_VERSION"
    echo -e "${CYAN}=========================================================${NC}"

    [ "$HAS_AWG" -eq 1 ]      && echo -e " AmneziaWG 3.1: $AWGSTATUS"
    [ "$HAS_NAIVE" -eq 1 ]    && echo -e " NaiveProxy:    $NAIVE_HEADER"
    [ "$HAS_XRAY" -eq 1 ]     && echo -e " Xray (XHTTP):  $XRAY_HEADER"
    [ "$HAS_OPENFLUX" -eq 1 ] && echo -e " OpenFlux:      $OPENFLUX_HEADER"
    echo -e " IP выхода:     ${GREEN}${EXIT_IP_HEADER}${NC}"
    [ -n "$SEC_EXIT_IP_HEADER" ] && echo -e " IP сайтов:     ${GREEN}${SEC_EXIT_IP_HEADER}${NC}"
    echo -e " Трафик (мес):  ${YELLOW}${MONTH_TRAFFIC_HEADER}${NC}"

    if [ "$HAS_AWG" -eq 1 ]; then
        echo -e " Клиенты AWG:   Всего: ${YELLOW}${TOTAL_CLIENTS}${NC} | Онлайн: ${GREEN}${ONLINE_COUNT}${NC} | Пауза: ${YELLOW}${PAUSED_CLIENTS}${NC}"
    fi
    if [ "$HAS_NAIVE" -eq 1 ]; then
        echo -e " Клиенты Naive: Всего: ${YELLOW}${NAIVE_TOTAL}${NC} | Онлайн: ${GREEN}${NAIVE_ONLINE}${NC} | Пауза: ${YELLOW}${NAIVE_PAUSED}${NC}"
    fi
    if [ "$HAS_XRAY" -eq 1 ]; then
        echo -e " Клиенты Xray:  Всего: ${YELLOW}${XRAY_TOTAL}${NC} | Онлайн: ${GREEN}${XRAY_ONLINE}${NC} | Пауза: ${YELLOW}${XRAY_PAUSED}${NC}"
    fi
    if [ "$HAS_OPENFLUX" -eq 1 ]; then
        echo -e " Клиенты OF:    Всего: ${YELLOW}${OF_TOTAL}${NC} | Онлайн: ${GREEN}${OF_ONLINE}${NC} | Пауза: ${YELLOW}${OF_PAUSED}${NC}"
    fi

    echo -e "${CYAN}=========================================================${NC}"

    menu_actions=()
    if [ "$HAS_AWG" -eq 1 ] || [ "$HAS_NAIVE" -eq 1 ] || [ "$HAS_OPENFLUX" -eq 1 ]; then
        echo -e " ${YELLOW}--- Клиенты ---${NC}"
        menu_actions+=("create_client");         echo " ${#menu_actions[@]}. Создать нового клиента"
        menu_actions+=("list_clients");          echo " ${#menu_actions[@]}. Клиенты: список, управление, QR и ссылки"
        menu_actions+=("show_status");           echo " ${#menu_actions[@]}. Клиенты: статистика и трафик"
        echo ""
    fi
    echo -e " ${YELLOW}--- Протоколы ---${NC}"
    if [ "$HAS_AWG" -eq 1 ]; then
        menu_actions+=("awg_server_menu");       echo " ${#menu_actions[@]}. Настройки AmneziaWG 3.1"
    fi
    if [ "$HAS_NAIVE" -eq 1 ]; then
        menu_actions+=("naive_server_menu");     echo " ${#menu_actions[@]}. Настройки NaiveProxy и сайта-заглушки"
        if [ "$HAS_XRAY" -eq 1 ]; then
            menu_actions+=("xray_server_menu");  echo " ${#menu_actions[@]}. Настройки Xray (XHTTP)"
        else
            menu_actions+=("xray_server_menu");  echo " ${#menu_actions[@]}. Xray (XHTTP) — установить / настроить"
        fi
    fi
    if [ "$HAS_OPENFLUX" -eq 1 ]; then
        menu_actions+=("openflux_server_menu");  echo " ${#menu_actions[@]}. Настройки OpenFlux (белые списки)"
    fi
    echo ""
    echo -e " ${YELLOW}--- Сервер ---${NC}"
    menu_actions+=("external_routing_menu");     echo " ${#menu_actions[@]}. Маршрутизация трафика (Sing-box)"
    menu_actions+=("run_speedtest_menu");        echo " ${#menu_actions[@]}. Замер скорости и пинга"
    menu_actions+=("maintenance_menu");          echo " ${#menu_actions[@]}. Обслуживание сервера"
    echo " 0. Выход"
    echo -e "${CYAN}=========================================================${NC}"
    read -r -p " Выберите действие (0-${#menu_actions[@]}): " CHOICE
    if [ "$CHOICE" = "0" ]; then
        clear; exit 0
    elif [[ "$CHOICE" =~ ^[0-9]+$ ]] && (( CHOICE >= 1 && CHOICE <= ${#menu_actions[@]} )); then
        "${menu_actions[$((CHOICE - 1))]}"
    else
        echo -e "${RED}Неверный ввод!${NC}"; sleep 1
    fi
done
