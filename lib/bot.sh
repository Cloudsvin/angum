#!/bin/bash
# =============================================================================
# Angum — Telegram Bot Setup, Interactive Pairing & Multi-Admin Management
# =============================================================================

_bot_resolve_py_path() {
    if [ -f "${ANGUM_CURRENT_LINK}/py/tg_bot.py" ]; then
        echo "${ANGUM_CURRENT_LINK}/py/tg_bot.py"
    else
        echo "${ANGUM_ROOT}/py/tg_bot.py"
    fi
}

_bot_write_service_and_hook() {
    local bot_py
    bot_py=$(_bot_resolve_py_path)
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"

    write_atomic "$BOT_HOOK_SCRIPT" 700 << 'HOOK_EOF'
#!/bin/bash
BOT_CONF="/opt/angum/bot.json"
[ -f "$BOT_CONF" ] || exit 0
BOT_PY="/usr/local/lib/angum/current/py/tg_bot.py"
if [ ! -f "$BOT_PY" ]; then
    ANGUM_SELF=$(readlink -f /usr/local/bin/angum 2>/dev/null || true)
    [ -n "$ANGUM_SELF" ] && BOT_PY="$(dirname "$ANGUM_SELF")/py/tg_bot.py"
fi
[ -f "$BOT_PY" ] || exit 0
exec /usr/bin/python3 "$BOT_PY" --notify "${1:-}" --config "$BOT_CONF"
HOOK_EOF

    write_atomic "$BOT_SVC" 644 <<EOF
[Unit]
Description=Angum Telegram Management Bot
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$WORKDIR
ExecStart=/usr/bin/python3 $bot_py --run --config $BOT_CONF --angum-bin $SHORTCUT_BIN
Restart=always
RestartSec=5
NoNewPrivileges=false

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload 2>/dev/null || true
}

_bot_run_interactive_pairing() {
    local token="$1"
    local mode="${2:-owner}" # owner | admin
    local bot_py
    bot_py=$(_bot_resolve_py_path)

    if [ ! -f "$bot_py" ]; then
        echo -e " ${RED}Ошибка: модуль ${bot_py} не найден!${NC}"
        return 1
    fi

    local was_active=0
    if systemctl is-active --quiet angum-bot.service 2>/dev/null; then
        was_active=1
        systemctl stop angum-bot.service >/dev/null 2>&1 || true
    fi

    local paired_id="" paired_name="" paired_user="" paired_role="" bot_uname="" pair_code="" pair_link=""
    local pair_fd="" pair_pid=0 rc=0

    exec {pair_fd}< <(python3 -u "$bot_py" --pair --token "$token" --mode "$mode" --timeout 180 --config "$BOT_CONF")
    pair_pid=$!

    while IFS= read -r line <&"$pair_fd"; do
        case "$line" in
            BOT_USERNAME=*)
                bot_uname="${line#BOT_USERNAME=}"
                ;;
            PAIR_CODE=*)
                pair_code="${line#PAIR_CODE=}"
                ;;
            PAIR_LINK=*)
                pair_link="${line#PAIR_LINK=}"
                ;;
            WAITING_SECONDS=*)
                local w_sec="${line#WAITING_SECONDS=}"
                echo -e "\n${CYAN}=========================================================${NC}"
                if [ "$mode" = "owner" ]; then
                    echo -e " Ожидание обращения для назначения Владельца (Owner)"
                else
                    echo -e " Ожидание обращения для добавления Администратора"
                fi
                echo -e "${CYAN}=========================================================${NC}"
                echo -e " Бот:              ${GREEN}${bot_uname}${NC}"
                echo -e " Одноразовый код:  ${YELLOW}${pair_code}${NC}"
                [ -n "$pair_link" ] && echo -e " Ссылка (1 клик):  ${CYAN}${pair_link}${NC}"
                echo -e "${CYAN}=========================================================${NC}"
                echo -e " 1. Откройте ${GREEN}${bot_uname}${NC} или перейдите по ссылке выше"
                echo -e " 2. Нажмите ${YELLOW}Start${NC} (или отправьте код ${YELLOW}${pair_code}${NC})"
                echo -e " Ожидание сообщения (до ${w_sec} сек, Ctrl+C — отмена)..."
                ;;
            PAIRED_ID=*)       paired_id="${line#PAIRED_ID=}" ;;
            PAIRED_NAME=*)     paired_name="${line#PAIRED_NAME=}" ;;
            PAIRED_USERNAME=*) paired_user="${line#PAIRED_USERNAME=}" ;;
            PAIRED_ROLE=*)     paired_role="${line#PAIRED_ROLE=}" ;;
        esac
    done
    exec {pair_fd}<&-
    wait "$pair_pid" || rc=$?

    if [ "$rc" -eq 0 ] && [ -n "$paired_id" ]; then
        local u_sfx=""
        [ -n "$paired_user" ] && u_sfx=" (@${paired_user})"
        echo -e "\n ${GREEN}[OK]${NC} Пользователь подтверждён: ${CYAN}${paired_name}${u_sfx}${NC} (ID: ${YELLOW}${paired_id}${NC}, роль: ${GREEN}${paired_role}${NC})"
        if [ "$was_active" -eq 1 ]; then
            systemctl start angum-bot.service >/dev/null 2>&1 || true
        fi
        return 0
    fi

    echo -e "\n ${RED}Привязка не завершена (таймаут или неверный токен).${NC}"
    if [ "$was_active" -eq 1 ]; then
        systemctl start angum-bot.service >/dev/null 2>&1 || true
    fi
    return 1
}

install_telegram_bot() {
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Установка и настройка Telegram-бота Angum"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " 1. Создайте бота в Telegram через ${YELLOW}@BotFather${NC} (/newbot)."
    echo -e " 2. Скопируйте выданный HTTP API Token."
    echo -e " 3. После ввода токена бот перейдёт в режим ожидания —"
    echo -e "    вы просто нажмёте Start, и ваш Telegram ID запишется"
    echo -e "    автоматически с правами Владельца (Owner)."
    echo -e "${CYAN}=========================================================${NC}"

    local token=""
    read -r -p " Введите токен бота от @BotFather (или 0 для отмены): " token
    token=$(echo "$token" | tr -d ' \t\r\n')
    if [[ -z "$token" || "$token" == "0" ]]; then
        return 0
    fi
    if [[ ! "$token" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]]; then
        echo -e " ${RED}Ошибка: некорректный формат токена!${NC}"
        sleep 2
        return 1
    fi

    if ! _bot_run_interactive_pairing "$token" "owner"; then
        read -r -p " Нажмите Enter..."
        return 1
    fi

    _bot_write_service_and_hook
    systemctl enable --now angum-bot.service >> "$LOG_FILE" 2>&1 || true
    systemctl restart angum-bot.service >> "$LOG_FILE" 2>&1 || true
    sleep 1

    if systemctl is-active --quiet angum-bot.service; then
        echo -e "\n ${GREEN}Telegram-бот Angum запущен и работает!${NC}"
        echo -e " Откройте бота в Telegram и отправьте ${YELLOW}/start${NC}."
        echo -e " Дополнительных админов можно добавлять прямо из бота (👑 Админы) или здесь."
    else
        echo -e "\n ${RED}Ошибка запуска angum-bot.service! Проверьте: journalctl -u angum-bot.service -n 30${NC}"
    fi
    read -r -p " Нажмите Enter..."
}

_bot_manage_admins_menu() {
    local bot_py
    bot_py=$(_bot_resolve_py_path)

    while true; do
        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Администраторы Telegram-бота Angum"
        echo -e "${CYAN}=========================================================${NC}"
        local idx=1 aid arole aname auser
        while IFS='|' read -r aid arole aname auser; do
            [ -z "$aid" ] && continue
            if [ "$arole" = "OWNER" ]; then
                echo -e " ${YELLOW}${idx})${NC} ${GREEN}[OWNER]${NC} ${aname} (${CYAN}${auser}${NC}) — ID: ${YELLOW}${aid}${NC}"
            else
                echo -e " ${YELLOW}${idx})${NC} ${CYAN}[ADMIN]${NC} ${aname} (${CYAN}${auser}${NC}) — ID: ${YELLOW}${aid}${NC}"
            fi
            ((idx++))
        done < <(python3 "$bot_py" --list-admins --config "$BOT_CONF" 2>/dev/null)
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Добавить админа через ожидание обращения в Telegram (авто-ID)"
        echo " 2. Добавить админа вручную по числовому Telegram ID"
        echo " 3. Удалить администратора по ID"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"

        local a_opt
        read -r -p " Выбор (0-3): " a_opt
        case "${a_opt:-0}" in
            0) return 0 ;;
            1)
                _bot_run_interactive_pairing "" "admin"
                read -r -p " Нажмите Enter..."
                ;;
            2)
                local new_id new_nm
                read -r -p " Введите числовой Telegram ID нового админа: " new_id
                new_id=$(echo "$new_id" | tr -d ' \t\r\n')
                [ -z "$new_id" ] && continue
                read -r -p " Имя / заметка (Enter — пропустить): " new_nm
                if python3 "$bot_py" --add-admin "$new_id" --name "$new_nm" --config "$BOT_CONF"; then
                    echo -e " ${GREEN}Администратор ${new_id} добавлен!${NC}"
                else
                    echo -e " ${RED}Не удалось добавить администратора.${NC}"
                fi
                sleep 1
                ;;
            3)
                local del_id
                read -r -p " Введите Telegram ID администратора для удаления: " del_id
                del_id=$(echo "$del_id" | tr -d ' \t\r\n')
                [ -z "$del_id" ] && continue
                if python3 "$bot_py" --remove-admin "$del_id" --config "$BOT_CONF"; then
                    echo -e " ${GREEN}Администратор ${del_id} удалён.${NC}"
                else
                    echo -e " ${RED}Не удалось удалить (Владельца удалить нельзя).${NC}"
                fi
                sleep 2
                ;;
        esac
    done
}

uninstall_telegram_bot() {
    local confirm
    read -r -p " Удалить Telegram-бота, службу angum-bot и конфиг bot.json? (y/N): " confirm
    [[ ! "$confirm" =~ ^[yY]$ ]] && return 0

    systemctl disable --now angum-bot.service >/dev/null 2>&1 || true
    rm -f "$BOT_SVC" "$BOT_CONF" "$BOT_HOOK_SCRIPT"
    systemctl daemon-reload 2>/dev/null || true
    echo -e " ${GREEN}Telegram-бот Angum удалён.${NC}"
    sleep 1
}

telegram_bot_menu() {
    while true; do
        clear
        local bot_st="${YELLOW}НЕ УСТАНОВЛЕН${NC}"
        local bot_uname="—" adm_cnt=0
        if [ -f "$BOT_CONF" ]; then
            if systemctl is-active --quiet angum-bot.service 2>/dev/null; then
                bot_st="${GREEN}РАБОТАЕТ${NC}"
            else
                bot_st="${RED}ОСТАНОВЛЕН${NC}"
            fi
            IFS='|' read -r bot_uname adm_cnt <<< "$(python3 - "$BOT_CONF" << 'PY_BOT_HDR' 2>/dev/null || echo "—|0"
import sys, json
d = json.load(open(sys.argv[1], "r", encoding="utf-8"))
u = d.get("bot_username") or "—"
if u != "—" and not u.startswith("@"):
    u = "@" + u
print(f"{u}|{len(d.get('admins', []))}")
PY_BOT_HDR
            )"
        fi

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Telegram-бот управления Angum"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Статус:         $bot_st"
        echo -e " Бот:            ${CYAN}${bot_uname}${NC}"
        echo -e " Админов:        ${YELLOW}${adm_cnt} шт.${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        if [ ! -f "$BOT_CONF" ]; then
            echo -e " 1. ${GREEN}Установить и привязать Telegram-бота (авто-ID)${NC}"
            echo " 0. Назад"
            echo -e "${CYAN}=========================================================${NC}"
            local b_opt
            read -r -p " Выбор (0-1): " b_opt
            case "${b_opt:-0}" in
                1) install_telegram_bot ;;
                0) return 0 ;;
            esac
        else
            echo " 1. Управление администраторами (добавить / список / удалить)"
            echo " 2. Перенастроить токен или перепривязать Владельца (Owner)"
            if systemctl is-active --quiet angum-bot.service 2>/dev/null; then
                echo " 3. Перезапустить Telegram-бота"
                echo " 4. Остановить Telegram-бота"
            else
                echo " 3. Запустить Telegram-бота"
                echo " 4. Перезапустить Telegram-бота"
            fi
            echo " 5. Просмотр логов бота (journalctl)"
            echo -e " 6. ${RED}Удалить Telegram-бота${NC}"
            echo " 0. Назад"
            echo -e "${CYAN}=========================================================${NC}"
            local b_opt
            read -r -p " Выберите действие (0-6): " b_opt
            case "${b_opt:-0}" in
                0) return 0 ;;
                1) _bot_manage_admins_menu ;;
                2) install_telegram_bot ;;
                3)
                    _bot_write_service_and_hook
                    systemctl enable --now angum-bot.service >/dev/null 2>&1 || true
                    systemctl restart angum-bot.service >/dev/null 2>&1 || true
                    echo -e " ${GREEN}Служба angum-bot.service перезапущена.${NC}"
                    sleep 1
                    ;;
                4)
                    if systemctl is-active --quiet angum-bot.service 2>/dev/null; then
                        systemctl stop angum-bot.service >/dev/null 2>&1 || true
                        echo -e " ${YELLOW}Telegram-бот остановлен.${NC}"
                    else
                        systemctl restart angum-bot.service >/dev/null 2>&1 || true
                        echo -e " ${GREEN}Telegram-бот запущен.${NC}"
                    fi
                    sleep 1
                    ;;
                5)
                    clear
                    journalctl -u angum-bot.service -n 50 --no-pager
                    echo ""
                    read -r -p " Нажмите Enter..."
                    ;;
                6) uninstall_telegram_bot ;;
                *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
            esac
        fi
    done
}
