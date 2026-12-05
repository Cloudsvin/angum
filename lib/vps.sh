#!/bin/bash
# Angum — VPS Base Setup, SSH Hardening, UFW, Fail2Ban, IP-Options & Swap

get_ssh_ports() {
    local ports=()
    if [ -n "${SSH_CONNECTION:-}" ]; then
        local cur_p
        cur_p=$(echo "$SSH_CONNECTION" | awk '{print $4}')
        [[ "$cur_p" =~ ^[0-9]+$ ]] && ports+=("$cur_p")
    fi
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet ssh.socket 2>/dev/null; then
            local sock_ports
            sock_ports=$(systemctl show ssh.socket -p ListenStream --value 2>/dev/null | grep -oE '[0-9]+$')
            for p in $sock_ports; do
                [[ "$p" =~ ^[0-9]+$ ]] && ports+=("$p")
            done
        fi
    fi
    local ss_ports
    ss_ports=$(ss -tlnp 2>/dev/null | grep -iE '(sshd|ssh\.socket|\("systemd",[^)]*ssh)' | awk '{print $4}' | grep -oE '[0-9]+$')
    for p in $ss_ports; do
        [[ "$p" =~ ^[0-9]+$ ]] && ports+=("$p")
    done
    if [ -f /etc/ssh/sshd_config ]; then
        local cfg_ports
        cfg_ports=$(grep -iE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+$/){print $i; break}}')
        for p in $cfg_ports; do
            [[ "$p" =~ ^[0-9]+$ ]] && ports+=("$p")
        done
    fi
    if [ ${#ports[@]} -eq 0 ]; then
        ports+=("22")
    fi
    printf '%s\n' "${ports[@]}" | sort -u
}

_ensure_ufw_ssh_ports_allowed() {
    command -v ufw >/dev/null 2>&1 || return 0
    local ufw_st ssh_ports p
    ufw_st=$(ufw status 2>/dev/null || true)
    ssh_ports=$(get_ssh_ports)
    for p in $ssh_ports; do
        # Не понижаем существующее правило LIMIT (rate-limit) обратно до ALLOW
        if echo "$ufw_st" | grep -qE "(^|[[:space:]])${p}/tcp[[:space:]]+(LIMIT|ALLOW)([[:space:]]|$)"; then
            continue
        fi
        ufw allow "${p}/tcp" >> "$LOG_FILE" 2>&1 || true
    done
}

_vps_log_to_file() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $(echo -e "$1" | sed -r 's/\x1B\[[0-9;]*[mK]//g')" >> "$LOG_FILE" 2>/dev/null || true
}

_vps_validate_single_port() {
    local port_str="$1"
    if [[ "$port_str" =~ ^([0-9]+)$ ]]; then
        local p="${BASH_REMATCH[1]}"
        if (( 10#$p >= 1 && 10#$p <= 65535 )); then
            return 0
        fi
    fi
    return 1
}

_vps_validate_ufw_port_spec() {
    local port_str="$1"
    if [[ "$port_str" =~ ^([0-9]+)(/(tcp|udp))?$ ]]; then
        local p="${BASH_REMATCH[1]}"
        if (( 10#$p >= 1 && 10#$p <= 65535 )); then
            return 0
        fi
    elif [[ "$port_str" =~ ^([0-9]+):([0-9]+)(/(tcp|udp))?$ ]]; then
        local p1="${BASH_REMATCH[1]}"
        local p2="${BASH_REMATCH[2]}"
        if (( 10#$p1 >= 1 && 10#$p1 <= 65535 && 10#$p2 >= 1 && 10#$p2 <= 65535 && 10#$p1 < 10#$p2 )); then
            return 0
        fi
    fi
    return 1
}

_vps_get_free_tcp_port() {
    local port
    while :; do
        port=$((RANDOM % 40000 + 10000))
        if ! ss -tln 2>/dev/null | grep -qE ":${port}(\s|$)"; then
            echo "$port"
            return 0
        fi
    done
}

_vps_get_ssh_target_user() {
    local t_user="root" t_home="/root"
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        t_user="$SUDO_USER"
        t_home=$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6)
    fi
    [ -z "$t_home" ] && t_home="/root"
    echo "${t_user}|${t_home}"
}

_vps_detect_current_ssh_port() {
    local port=""
    mkdir -p /run/sshd && chmod 0755 /run/sshd 2>/dev/null || true
    if command -v sshd >/dev/null 2>&1; then
        port=$(sshd -T 2>/dev/null | awk '/^port / {print $2; exit}')
    fi
    if [ -z "$port" ] && systemctl is-active --quiet ssh.socket 2>/dev/null; then
        port=$(systemctl show ssh.socket -p ListenStream --value 2>/dev/null | grep -oE '[0-9]+$' | head -n 1)
    fi
    if [ -z "$port" ] && [ -n "${SSH_CONNECTION:-}" ]; then
        port=$(echo "$SSH_CONNECTION" | awk '{print $4}')
    fi
    [[ "$port" =~ ^[0-9]+$ ]] && echo "$port" || echo "22"
}

_vps_update_ssh_config() {
    local file="$1"
    local param="$2"
    local value="$3"
    [ -z "$file" ] || [ -z "$param" ] || [ -z "$value" ] && return 1
    touch "$file"

    if grep -qiE "^[[:space:]]*#?[[:space:]]*${param}[[:space:]]+" "$file" 2>/dev/null; then
        sed -i -E "s|^[[:space:]]*#?[[:space:]]*${param}[[:space:]]+.*|${param} ${value}|I" "$file"
    else
        echo "${param} ${value}" >> "$file"
    fi
}

_vps_apply_base_system_hardening() {
    local skip_ipopts="${1:-0}"
    # 1. Синхронизация точного системного времени (NTP)
    timedatectl set-ntp true >/dev/null 2>&1 || true
    systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true

    # 2. Ограничение размера системного журнала journald (до 100 МБ / 14 дней)
    write_atomic "$JOURNALD_LIMIT_CONF" 644 <<EOF
[Journal]
SystemMaxUse=100M
RuntimeMaxUse=50M
MaxRetentionSec=14day
EOF
    systemctl restart systemd-journald >/dev/null 2>&1 || true

    # 3. Защита сетевого стека ядра (SYN-cookies, запрет ICMP-редиректов и Source Routing)
    write_atomic "$SYSCTL_SEC_CONF" 644 <<EOF
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
EOF
    sysctl -p "$SYSCTL_SEC_CONF" >> "$LOG_FILE" 2>&1 || true

    # 4. Защита ядра от TCP-пакетов с IPv4 Options (CVE-2026-98432)
    if [ "$skip_ipopts" != "1" ]; then
        _vps_setup_ipopts_guard >> "$LOG_FILE" 2>&1 || true
    fi
}

_vps_setup_ipopts_guard() {
    if [ "${ANGUM_TESTING:-0}" != "1" ] && ! command -v nft >/dev/null 2>&1; then
        apt_safe install -y nftables >> "$LOG_FILE" 2>&1 || true
    fi

    mkdir -p "$(dirname "$IPOPTS_GUARD_BIN")"
    write_atomic "$IPOPTS_GUARD_BIN" 755 << 'IPOPTS_BIN_EOF'
#!/bin/bash
set -u
ACTION="${1:-status}"
TABLE_NAME="angum_ipopts_guard"

apply_rules() {
    if command -v nft >/dev/null 2>&1; then
        nft delete table ip "$TABLE_NAME" 2>/dev/null || true
        if nft -f - << 'NFT_IPOPTS_EOF' 2>/dev/null
table ip angum_ipopts_guard {
    chain prerouting {
        type filter hook prerouting priority raw; policy accept;
        ip protocol tcp ip hdrlength > 5 counter drop
    }
}
NFT_IPOPTS_EOF
        then
            return 0
        fi
    fi
    if command -v iptables >/dev/null 2>&1; then
        iptables -t raw -C PREROUTING -p tcp -m u32 --u32 "0>>24&0xF=6:15" -m comment --comment "$TABLE_NAME" -j DROP 2>/dev/null || \
            iptables -t raw -I PREROUTING -p tcp -m u32 --u32 "0>>24&0xF=6:15" -m comment --comment "$TABLE_NAME" -j DROP 2>/dev/null
        return $?
    fi
    return 1
}

remove_rules() {
    if command -v nft >/dev/null 2>&1; then
        nft delete table ip "$TABLE_NAME" 2>/dev/null || true
    fi
    if command -v iptables >/dev/null 2>&1; then
        while iptables -t raw -D PREROUTING -p tcp -m u32 --u32 "0>>24&0xF=6:15" -m comment --comment "$TABLE_NAME" -j DROP 2>/dev/null; do :; done
    fi
    return 0
}

check_status() {
    if command -v nft >/dev/null 2>&1 && nft list table ip "$TABLE_NAME" 2>/dev/null | grep -q "hdrlength > 5"; then
        echo "active (nftables)"
        return 0
    fi
    if command -v iptables >/dev/null 2>&1 && iptables -t raw -C PREROUTING -p tcp -m u32 --u32 "0>>24&0xF=6:15" -m comment --comment "$TABLE_NAME" -j DROP 2>/dev/null; then
        echo "active (iptables-raw)"
        return 0
    fi
    echo "inactive"
    return 1
}

case "$ACTION" in
    apply|start) apply_rules ;;
    remove|stop) remove_rules ;;
    status)      check_status ;;
    *)           echo "Usage: $0 {apply|remove|status}" >&2; exit 2 ;;
esac
IPOPTS_BIN_EOF

    write_atomic "$IPOPTS_GUARD_SVC" 644 << EOF
[Unit]
Description=Angum IPv4 TCP IP-Options Guard (CVE-2026-98432 mitigation)
DefaultDependencies=no
Before=network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${IPOPTS_GUARD_BIN} apply
ExecStop=${IPOPTS_GUARD_BIN} remove

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload 2>/dev/null || true
    if ! systemctl enable --now angum-ipopts-guard.service >/dev/null 2>&1; then
        if ! "$IPOPTS_GUARD_BIN" apply >/dev/null 2>&1; then
            systemctl disable angum-ipopts-guard.service >/dev/null 2>&1 || true
            rm -f "$IPOPTS_GUARD_SVC" "$IPOPTS_GUARD_BIN" 2>/dev/null || true
            systemctl daemon-reload 2>/dev/null || true
            return 1
        fi
    fi
    return 0
}

_vps_remove_ipopts_guard() {
    systemctl disable --now angum-ipopts-guard.service >/dev/null 2>&1 || true
    [ -x "$IPOPTS_GUARD_BIN" ] && "$IPOPTS_GUARD_BIN" remove >/dev/null 2>&1 || true
    rm -f "$IPOPTS_GUARD_SVC" "$IPOPTS_GUARD_BIN" 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
}

_vps_configure_fail2ban() {
    local ssh_port="${1:-$(_vps_detect_current_ssh_port)}"
    if ! command -v fail2ban-client >/dev/null 2>&1; then
        apt_safe update -q >> "$LOG_FILE" 2>&1 || true
        apt_safe install -y fail2ban >> "$LOG_FILE" 2>&1 || return 1
    fi

    write_atomic "$FAIL2BAN_JAIL_CONF" 644 <<EOF
[sshd]
enabled = true
port = $ssh_port
filter = sshd
backend = systemd
findtime = 600
maxretry = 3
bantime = 7200
bantime.increment = true
bantime.factor = 2
bantime.maxtime = 4w
EOF

    systemctl enable fail2ban >> "$LOG_FILE" 2>&1 || true
    systemctl restart fail2ban >> "$LOG_FILE" 2>&1 || true
    sleep 1
    systemctl is-active --quiet fail2ban
}

_vps_backup_ssh_state() {
    local bak_dir="$1"
    local cur_port="$2"
    rm -rf "$bak_dir" 2>/dev/null || true
    mkdir -p "$bak_dir" && chmod 700 "$bak_dir"
    [ -f /etc/ssh/sshd_config ] && cp -af /etc/ssh/sshd_config "$bak_dir/sshd_config"
    [ -d /etc/ssh/sshd_config.d ] && cp -af /etc/ssh/sshd_config.d "$bak_dir/sshd_config.d"
    if [ -f "$SSH_SOCKET_OVERRIDE_CONF" ]; then
        touch "$bak_dir/had_socket_override"
        cp -af "$SSH_SOCKET_OVERRIDE_CONF" "$bak_dir/override.conf"
    fi
    cp -af /etc/ssh/sshd_config "/etc/ssh/sshd_config.bak_$(date +%Y%m%d_%H%M%S)" 2>/dev/null || true
    SSH_ROLLBACK_DIR="$bak_dir"
    SSH_ROLLBACK_PORT="$cur_port"
    SSH_ROLLBACK_ACTIVE=1
}

_vps_clear_ssh_rollback() {
    SSH_ROLLBACK_ACTIVE=0
    [ -n "${SSH_ROLLBACK_DIR:-}" ] && rm -rf "$SSH_ROLLBACK_DIR" 2>/dev/null || true
    SSH_ROLLBACK_DIR=""
    SSH_ROLLBACK_PORT=""
}

_vps_rollback_ssh_state() {
    local bak_dir="$1"
    local cur_port="${2:-22}"
    echo -e "\n ${YELLOW}Выполняется автоматический откат конфигурации SSH...${NC}"
    if [ -d "$bak_dir" ]; then
        [ -f "$bak_dir/sshd_config" ] && cp -af "$bak_dir/sshd_config" /etc/ssh/sshd_config
        if [ -d "$bak_dir/sshd_config.d" ]; then
            rm -rf /etc/ssh/sshd_config.d
            cp -af "$bak_dir/sshd_config.d" /etc/ssh/sshd_config.d
        fi
        if [ -f "$bak_dir/had_socket_override" ]; then
            mkdir -p "$SSH_SOCKET_OVERRIDE_DIR"
            cp -af "$bak_dir/override.conf" "$SSH_SOCKET_OVERRIDE_CONF" 2>/dev/null || true
        else
            rm -f "$SSH_SOCKET_OVERRIDE_CONF" 2>/dev/null || true
        fi
    fi
    if [ -n "$cur_port" ] && command -v ufw >/dev/null 2>&1; then
        if ! ufw status 2>/dev/null | grep -qE "(^|[[:space:]])${cur_port}/tcp[[:space:]]+(LIMIT|ALLOW)([[:space:]]|$)"; then
            ufw allow "${cur_port}/tcp" >/dev/null 2>&1 || true
        fi
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl restart ssh.socket >/dev/null 2>&1 || true
    systemctl restart ssh >/dev/null 2>&1 || true
    _vps_clear_ssh_rollback
    echo -e " ${GREEN}[OK]${NC}   Прежняя конфигурация SSH успешно восстановлена."
}

_vps_count_valid_ssh_keys() {
    local auth_keys="$1"
    [ -s "$auth_keys" ] || { echo 0; return 0; }
    local cnt=0
    if command -v ssh-keygen >/dev/null 2>&1; then
        cnt=$(ssh-keygen -l -f "$auth_keys" 2>/dev/null | wc -l | tr -d '[:space:]')
    else
        cnt=$(grep -cE '^(ssh-|ecdsa-|sk-)' "$auth_keys" 2>/dev/null || echo 0)
    fi
    echo "${cnt:-0}"
}

_vps_apply_sshd_hardening_and_restart() {
    local new_port="$1"
    local cur_port="$2"
    local ssh_bak_dir="$SESSION_TMP/ssh_backup.$$"

    _vps_backup_ssh_state "$ssh_bak_dir" "$cur_port"
    mkdir -p /etc/ssh/sshd_config.d

    # Отключаем парольную аутентификацию и конфликтующий Port во всех drop-in файлах
    shopt -s nullglob
    local dropin_f
    for dropin_f in /etc/ssh/sshd_config.d/*.conf; do
        [ "$dropin_f" = "$SSH_CUSTOM_CONF" ] && continue
        if grep -qiE "^[[:space:]]*PasswordAuthentication" "$dropin_f" 2>/dev/null; then
            _vps_update_ssh_config "$dropin_f" "PasswordAuthentication" "no"
        fi
        if grep -qiE "^[[:space:]]*Port[[:space:]]+" "$dropin_f" 2>/dev/null; then
            sed -i -E 's/^[[:space:]]*Port[[:space:]]+/#Port /I' "$dropin_f"
        fi
    done
    shopt -u nullglob

    # Если в основном /etc/ssh/sshd_config был раскомментирован Port — синхронизируем его
    if grep -qiE "^[[:space:]]*Port[[:space:]]+" /etc/ssh/sshd_config 2>/dev/null; then
        _vps_update_ssh_config "/etc/ssh/sshd_config" "Port" "$new_port"
    fi

    write_atomic "$SSH_CUSTOM_CONF" 600 <<EOF
Port $new_port
PasswordAuthentication no
PubkeyAuthentication yes
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitEmptyPasswords no
PermitRootLogin prohibit-password
MaxAuthTries 3
LoginGraceTime 20
MaxStartups 10:30:60
X11Forwarding no
ClientAliveInterval 60
ClientAliveCountMax 3
EOF

    # Адаптация под systemd socket-activation (ssh.socket в Ubuntu 22.10 / 24.04)
    if systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
        mkdir -p "$SSH_SOCKET_OVERRIDE_DIR"
        write_atomic "$SSH_SOCKET_OVERRIDE_CONF" 644 <<EOF
[Socket]
ListenStream=
ListenStream=0.0.0.0:$new_port
ListenStream=[::]:$new_port
EOF
    fi

    mkdir -p /run/sshd && chmod 0755 /run/sshd
    if ! sshd -t 2>>"$LOG_FILE"; then
        echo -e " ${RED}[FAIL] Ошибка проверки синтаксиса sshd -t!${NC}"
        _vps_rollback_ssh_state "$ssh_bak_dir" "$cur_port"
        return 1
    fi
    echo -e " ${GREEN}[OK]${NC}   Синтаксис конфигурации SSH проверен (sshd -t)"

    systemctl daemon-reload
    if systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
        systemctl stop ssh.service >/dev/null 2>&1 || true
        if ! systemctl restart ssh.socket >> "$LOG_FILE" 2>&1; then
            echo -e " ${RED}[FAIL] Не удалось перезапустить ssh.socket!${NC}"
            _vps_rollback_ssh_state "$ssh_bak_dir" "$cur_port"
            return 1
        fi
        systemctl start ssh.service >> "$LOG_FILE" 2>&1 || true
    else
        if ! systemctl restart ssh >> "$LOG_FILE" 2>&1; then
            echo -e " ${RED}[FAIL] Не удалось перезапустить службу ssh!${NC}"
            _vps_rollback_ssh_state "$ssh_bak_dir" "$cur_port"
            return 1
        fi
    fi

    sleep 1
    if ! ss -tln 2>/dev/null | grep -qE ":${new_port}(\s|$)"; then
        # Если ssh.socket не перебиндил порт, переключаемся на классический демон ssh.service
        systemctl disable --now ssh.socket >> "$LOG_FILE" 2>&1 || true
        rm -f "$SSH_SOCKET_OVERRIDE_CONF" 2>/dev/null || true
        systemctl daemon-reload
        systemctl enable --now ssh.service >> "$LOG_FILE" 2>&1 || true
        systemctl restart ssh.service >> "$LOG_FILE" 2>&1 || true
        sleep 1
    fi

    if ! ss -tln 2>/dev/null | grep -qE ":${new_port}(\s|$)"; then
        echo -e " ${RED}[FAIL] Порт ${new_port}/tcp не открылся после перезапуска SSH!${NC}"
        _vps_rollback_ssh_state "$ssh_bak_dir" "$cur_port"
        return 1
    fi

    _vps_clear_ssh_rollback
    echo -e " ${GREEN}[OK]${NC}   Служба SSH успешно перезапущена и слушает порт ${YELLOW}${new_port}/tcp${NC}"
    return 0
}

run_vps_base_setup() {
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Первичная настройка и защита сервера VPS (Ubuntu)"
    echo -e "${CYAN}=========================================================${NC}"
    _vps_log_to_file "=== Старт базовой настройки VPS ==="

    # 1. Проверка системы, времени, логов, диска и сети
    echo -e "\n${CYAN}[1/6]${NC} Проверка системы, диска, времени и сетевого соединения..."

    local os_pretty free_mb disk_usage
    os_pretty=$(. /etc/os-release && echo "${PRETTY_NAME:-Ubuntu}")
    echo -e " ${GREEN}[OK]${NC}   Операционная система: ${CYAN}${os_pretty}${NC}"

    free_mb=$(df -Pm / | awk 'NR==2 {print $4}')
    disk_usage=$(df -P / | awk 'NR==2 {print $5}' | tr -d '%')
    if [ "${disk_usage:-0}" -gt 95 ] || [ "${free_mb:-0}" -lt 300 ]; then
        echo -e " ${RED}[FAIL] Критически мало места на диске: свободно ${free_mb} МБ (${disk_usage}% занято)!${NC}"
        read -r -p " Нажмите Enter..."
        return 1
    fi
    echo -e " ${GREEN}[OK]${NC}   Свободное место на диске: ${YELLOW}${free_mb} МБ${NC}"

    if ! curl -fsSLI --connect-timeout 5 --max-time 8 "http://archive.ubuntu.com" >/dev/null 2>&1 && \
       ! ping -c 2 -W 3 1.1.1.1 >/dev/null 2>&1; then
        echo -e " ${RED}[FAIL] Нет доступа к интернету или не работает DNS!${NC}"
        read -r -p " Нажмите Enter..."
        return 1
    fi
    echo -e " ${GREEN}[OK]${NC}   Сетевое соединение и DNS работают штатно"

    _vps_apply_base_system_hardening "1"
    echo -e " ${GREEN}[OK]${NC}   Синхронизация времени (NTP), лимит логов (100 МБ) и защита ядра применены"

    echo -e "        Обновление списков пакетов APT..."
    if ! apt_safe update -q >> "$LOG_FILE" 2>&1; then
        echo -e " ${RED}[FAIL] Не удалось обновить списки пакетов (apt-get update)!${NC}"
        read -r -p " Нажмите Enter..."
        return 1
    fi
    if ! apt_safe install -y apt-utils openssh-client >> "$LOG_FILE" 2>&1; then
        echo -e " ${RED}[FAIL] Ошибка установки базовых пакетов (apt-utils / openssh-client)!${NC}"
        read -r -p " Нажмите Enter..."
        return 1
    fi
    echo -e " ${GREEN}[OK]${NC}   Базовые утилиты и ssh-keygen готовы к работе"

    # 2. Настройка SSH-ключа
    local target_user user_home ssh_dir auth_keys existing_keys
    IFS='|' read -r target_user user_home <<< "$(_vps_get_ssh_target_user)"
    ssh_dir="$user_home/.ssh"
    auth_keys="$ssh_dir/authorized_keys"
    existing_keys=$(_vps_count_valid_ssh_keys "$auth_keys")

    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " [2/6] Добавление публичного SSH-ключа"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Пользователь: ${YELLOW}${target_user}${NC} | Уже в authorized_keys: ${CYAN}${existing_keys} шт.${NC}"
    echo -e " Скрипт проверит синтаксис вашего публичного ключа,"
    echo -e " добавит его в authorized_keys и выставит права 700/600."
    echo -e "${CYAN}=========================================================${NC}"

    local raw_pub_key pub_key temp_key_file key_fp
    while true; do
        if (( existing_keys > 0 )); then
            echo -e " ${YELLOW}Вставьте новый публичный SSH-ключ (Enter — оставить текущие ${existing_keys} шт.):${NC}"
        else
            echo -e " ${YELLOW}Вставьте ваш публичный SSH-ключ (ssh-ed25519 / ssh-rsa / ecdsa) или 0 для отмены:${NC}"
        fi
        read -r raw_pub_key
        pub_key=$(echo "$raw_pub_key" | tr -d '\r\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')

        if [ "$pub_key" = "0" ]; then
            echo -e " ${YELLOW}Базовая настройка отменена.${NC}"
            sleep 1
            return 0
        fi
        if [ -z "$pub_key" ]; then
            if (( existing_keys > 0 )); then
                echo -e " ${GREEN}[OK]${NC}   Оставлены существующие ключи (${existing_keys} шт.) в ${YELLOW}${auth_keys}${NC}"
                break
            fi
            echo -e " ${RED}Ошибка: Ключ не может быть пустым! Попробуйте еще раз.${NC}"
            continue
        fi

        temp_key_file="$SESSION_TMP/test_pub.$$.key"
        printf '%s\n' "$pub_key" > "$temp_key_file"

        if ! ssh-keygen -l -f "$temp_key_file" >/dev/null 2>&1; then
            echo -e " ${RED}Ошибка: Неверный формат SSH-ключа или опечатка при копировании!${NC}"
            rm -f "$temp_key_file"
            continue
        fi

        key_fp=$(ssh-keygen -l -f "$temp_key_file" 2>/dev/null | awk '{print $1, $2, $NF}')
        rm -f "$temp_key_file"
        echo -e " ${GREEN}[OK]${NC}   Ключ проверен: ${CYAN}${key_fp}${NC}"
        break
    done

    mkdir -p "$ssh_dir"
    if ! touch "$auth_keys"; then
        echo -e " ${RED}Ошибка: Не удалось создать файл $auth_keys!${NC}"
        read -r -p " Нажмите Enter..."
        return 1
    fi

    chmod go-w "$user_home" 2>/dev/null || true
    chmod 700 "$ssh_dir"
    chmod 600 "$auth_keys"

    if [ -n "$pub_key" ]; then
        if grep -qxF "$pub_key" "$auth_keys" 2>/dev/null; then
            echo -e " ${GREEN}[INFO]${NC} Ключ уже присутствует в ${YELLOW}${auth_keys}${NC}"
        else
            printf '%s\n' "$pub_key" >> "$auth_keys"
            echo -e " ${GREEN}[OK]${NC}   Ключ добавлен для пользователя ${YELLOW}${target_user}${NC} (${auth_keys})"
        fi
    fi
    chown -R "${target_user}:" "$ssh_dir"

    # 3. Выбор порта SSH
    local cur_ssh_port new_ssh_port ssh_port change_ssh_port
    cur_ssh_port=$(_vps_detect_current_ssh_port)
    ssh_port="$cur_ssh_port"

    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " [3/6] Настройка порта SSH"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Текущий порт SSH: ${YELLOW}${cur_ssh_port}${NC}"

    read -r -p " Изменить порт SSH? (y/n, Enter - n): " change_ssh_port
    if [[ "$change_ssh_port" =~ ^[yY]$ ]]; then
        while true; do
            read -r -p " Введите новый порт (1024-65535), 'R' для случайного или Enter для отмены: " new_ssh_port
            if [ -z "$new_ssh_port" ]; then
                echo -e " ${GREEN}[INFO]${NC} Оставлен текущий порт SSH: ${YELLOW}${ssh_port}${NC}"
                break
            elif [[ "$new_ssh_port" =~ ^[rR]$ ]]; then
                new_ssh_port=$(_vps_get_free_tcp_port)
                echo -e "        Выбран случайный свободный порт: ${YELLOW}${new_ssh_port}${NC}"
            fi

            if ! _vps_validate_single_port "$new_ssh_port"; then
                echo -e " ${RED}Ошибка: Введите корректный номер порта (1-65535)!${NC}"
                continue
            fi
            if [ "$new_ssh_port" -eq 80 ] || [ "$new_ssh_port" -eq 443 ]; then
                echo -e " ${RED}Ошибка: Порты 80 и 443 зарезервированы под HTTP/HTTPS!${NC}"
                continue
            fi
            if [ "$new_ssh_port" != "$cur_ssh_port" ] && ss -tln 2>/dev/null | grep -qE ":${new_ssh_port}(\s|$)"; then
                echo -e " ${RED}Ошибка: Порт $new_ssh_port уже занят другой службой!${NC}"
                continue
            fi

            ssh_port="$new_ssh_port"
            echo -e " ${GREEN}[OK]${NC}   Установлен новый порт SSH: ${YELLOW}${ssh_port}/tcp${NC}"
            break
        done
    else
        echo -e " ${GREEN}[OK]${NC}   Оставлен текущий порт SSH: ${YELLOW}${ssh_port}/tcp${NC}"
    fi

    # 4. Установка пакетов, UFW и Fail2Ban
    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " [4/6] Установка утилит, настройка UFW и Fail2Ban"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e "        Установка пакетов (curl, zstd, wget, vim, htop, git, make, nftables, ufw, fail2ban)..."

    if ! apt_safe install -y curl zstd wget vim htop git make nftables ufw fail2ban >> "$LOG_FILE" 2>&1; then
        echo -e " ${RED}[FAIL] Ошибка установки базовых пакетов защиты! Проверьте $LOG_FILE${NC}"
        read -r -p " Нажмите Enter..."
        return 1
    fi
    apt_safe purge -y telnet rpcbind >> "$LOG_FILE" 2>&1 || true
    echo -e " ${GREEN}[OK]${NC}   Системные утилиты, nftables, UFW и Fail2Ban установлены"

    if _vps_setup_ipopts_guard >> "$LOG_FILE" 2>&1; then
        echo -e " ${GREEN}[OK]${NC}   Защита IPv4 IP-Options (CVE-2026-98432) активирована"
    else
        echo -e " ${YELLOW}[WARN]${NC} Не удалось активировать защиту IP-Options (пропущено)"
    fi

    echo -e "        Настройка правил фаервола UFW..."
    ufw default deny incoming >> "$LOG_FILE" 2>&1 || true
    ufw default allow outgoing >> "$LOG_FILE" 2>&1 || true

    # Держим открытыми и старый, и новый порт SSH до успешного перезапуска sshd
    if [ "$ssh_port" != "$cur_ssh_port" ]; then
        ufw allow "${cur_ssh_port}/tcp" >> "$LOG_FILE" 2>&1 || true
    fi
    ufw limit "${ssh_port}/tcp" >> "$LOG_FILE" 2>&1 || ufw allow "${ssh_port}/tcp" >> "$LOG_FILE" 2>&1 || true
    echo -e " ${GREEN}[OK]${NC}   В фаерволе UFW открыт порт SSH (${YELLOW}${ssh_port}/tcp${NC}, с rate-limit)"

    local want_extra_ports extra_ports port
    read -r -p " Открыть дополнительные порты вручную? (y/n, Enter - n): " want_extra_ports
    if [[ "$want_extra_ports" =~ ^[yY]$ ]]; then
        echo -e " ${CYAN}Введите порты или диапазоны через пробел (пример: 80/tcp 443/tcp 34658/udp 10000:20000/tcp):${NC}"
        read -r extra_ports
        for port in $extra_ports; do
            if _vps_validate_ufw_port_spec "$port"; then
                if [[ "$port" =~ ^[0-9]+:[0-9]+$ ]]; then
                    ufw allow "${port}/tcp" >> "$LOG_FILE" 2>&1 && ufw allow "${port}/udp" >> "$LOG_FILE" 2>&1
                    echo -e " ${GREEN}[OK]${NC}   Открыт диапазон: ${YELLOW}${port} (tcp/udp)${NC}"
                else
                    ufw allow "$port" >> "$LOG_FILE" 2>&1
                    echo -e " ${GREEN}[OK]${NC}   Открыт порт: ${YELLOW}${port}${NC}"
                fi
            else
                echo -e " ${YELLOW}[WARN]${NC} Некорректный формат порта '${port}' — пропущен"
            fi
        done
    fi

    ufw --force enable >> "$LOG_FILE" 2>&1 || true
    echo -e " ${GREEN}[OK]${NC}   Фаервол UFW активирован"

    echo -e "        Настройка Fail2Ban (с прогрессивным увеличением времени бана)..."
    if _vps_configure_fail2ban "$ssh_port"; then
        echo -e " ${GREEN}[OK]${NC}   Служба Fail2Ban активна (бан от 2 ч до 4 недель при повторных атаках)"
    else
        echo -e " ${YELLOW}[WARN]${NC} Служба Fail2Ban не запустилась автоматически. Проверьте: systemctl status fail2ban"
    fi

    # 5. Конфигурация и перезапуск демона SSH
    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " [5/6] Настройка безопасности демона SSH (sshd)"
    echo -e "${CYAN}=========================================================${NC}"

    if ! _vps_apply_sshd_hardening_and_restart "$ssh_port" "$cur_ssh_port"; then
        echo -e " ${RED}Настройка SSH отменена после автоматического отката.${NC}"
        read -r -p " Нажмите Enter..."
        return 1
    fi

    # Если порт был изменен — закрываем старый порт в UFW
    if [ "$ssh_port" != "$cur_ssh_port" ]; then
        ufw --force delete allow "${cur_ssh_port}/tcp" >> "$LOG_FILE" 2>&1 || true
        ufw --force delete limit "${cur_ssh_port}/tcp" >> "$LOG_FILE" 2>&1 || true
        [ "$cur_ssh_port" = "22" ] && ufw --force delete allow OpenSSH >> "$LOG_FILE" 2>&1 || true
        echo -e " ${GREEN}[OK]${NC}   Старый порт SSH (${cur_ssh_port}/tcp) закрыт в UFW"
    fi

    _vps_log_to_file "[OK] Настройка безопасности SSH успешно завершена (Порт: $ssh_port)"

    local vps_pub_ip port_arg=""
    vps_pub_ip=$(curl -s --connect-timeout 3 --max-time 4 --ipv4 https://api.ipify.org 2>/dev/null || \
                 curl -s --connect-timeout 3 --max-time 4 --ipv4 https://ifconfig.me 2>/dev/null || \
                 hostname -I | awk '{print $1}')
    [ "$ssh_port" != "22" ] && port_arg="-p $ssh_port "

    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " ${GREEN}Настройка безопасности VPS успешно завершена!${NC}"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Пользователь:  ${YELLOW}${target_user}${NC}"
    echo -e " Порт SSH:      ${YELLOW}${ssh_port}/tcp${NC}"
    echo -e " Вход по ключу: ${GREEN}ВКЛЮЧЕН${NC} (Пароли отключены, лимит 3 попытки)"
    echo -e " Фаервол UFW:   ${GREEN}АКТИВЕН${NC}"
    echo -e " Fail2Ban:      ${GREEN}АКТИВЕН${NC} (Прогрессивный бан до 4 недель)"
    echo -e " Защита ядра:   ${GREEN}АКТИВНА${NC} (SYN-cookies, Anti-Redirect, NTP)"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " ${YELLOW}ВАЖНО — ПРОВЕРЬТЕ ДОСТУП ПЕРЕД ВЫХОДОМ:${NC}"
    echo -e " 1. ${RED}НЕ ЗАКРЫВАЙТЕ${NC} текущее окно терминала!"
    echo -e " 2. Откройте ${GREEN}НОВОЕ${NC} окно терминала на вашем компьютере."
    echo -e " 3. Проверьте вход командой:"
    echo -e "    ${CYAN}ssh -i /путь/к/приватному/ключу ${port_arg}${target_user}@${vps_pub_ip}${NC}"
    echo -e "${CYAN}=========================================================${NC}"

    # 6. Обновление системы и перезагрузка
    echo -e "\n${CYAN}[6/6]${NC} Обновление системных пакетов Ubuntu и перезагрузка"

    local do_update do_reboot
    read -r -p " Обновить все пакеты ОС Ubuntu (apt dist-upgrade) сейчас? (y/n, Enter - n): " do_update
    if [[ "$do_update" =~ ^[yY]$ ]]; then
        echo -e " ${CYAN}Выполняется полное обновление пакетов системы...${NC}"
        apt_safe update -q
        if apt_safe dist-upgrade -y; then
            apt_safe autoremove -y >/dev/null 2>&1 || true
            ensure_kernel_dkms_sync
            echo -e " ${GREEN}[OK]${NC}   Все системные пакеты Ubuntu успешно обновлены!"
        else
            echo -e " ${RED}[FAIL] Обновление завершилось с ошибками. Проверьте вывод выше.${NC}"
        fi
    fi

    if [ -f /var/run/reboot-required ]; then
        echo -e " ${YELLOW}[WARN] Обнаружен флаг /var/run/reboot-required${NC}"
        echo -e " ${YELLOW}       (требуется перезагрузка для обновления ядра).${NC}"
    fi

    echo ""
    read -r -p " Перезагрузить сервер VPS сейчас? (y/n, Enter - n): " do_reboot
    if [[ "$do_reboot" =~ ^[yY]$ ]]; then
        echo -e " ${CYAN}Перезагрузка сервера... Доступ вернется через 30–60 секунд.${NC}"
        sleep 2
        reboot
        exit 0
    else
        echo -e " ${GREEN}Базовая настройка завершена! Перезагрузка отложена.${NC}"
        read -r -p " Нажмите Enter, чтобы вернуться в меню..."
    fi
}

_vps_manage_ssh_keys_menu() {
    local target_user user_home ssh_dir auth_keys
    IFS='|' read -r target_user user_home <<< "$(_vps_get_ssh_target_user)"
    ssh_dir="$user_home/.ssh"
    auth_keys="$ssh_dir/authorized_keys"

    while true; do
        clear
        local key_cnt
        key_cnt=$(_vps_count_valid_ssh_keys "$auth_keys")
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Управление SSH-ключами (${YELLOW}${target_user}${NC})"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Файл: ${CYAN}${auth_keys}${NC} | Ключей: ${YELLOW}${key_cnt}${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        if [ -s "$auth_keys" ]; then
            local idx=1 line fp tmp_k
            while IFS= read -r line || [ -n "$line" ]; do
                [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
                tmp_k="$SESSION_TMP/k_${idx}.pub"
                printf '%s\n' "$line" > "$tmp_k"
                fp=$(ssh-keygen -l -f "$tmp_k" 2>/dev/null | awk '{print $1, $2, $NF}')
                rm -f "$tmp_k"
                [ -z "$fp" ] && fp="${line:0:45}..."
                echo -e " ${YELLOW}${idx})${NC} ${fp}"
                ((idx++))
            done < "$auth_keys"
        else
            echo -e " ${YELLOW}Ключи еще не добавлены.${NC}"
        fi
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Добавить новый публичный SSH-ключ"
        echo " 2. Удалить SSH-ключ по номеру"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"
        local k_opt
        read -r -p " Выбор (0-2): " k_opt
        case "${k_opt:-0}" in
            0) return 0 ;;
            1)
                local raw_k pub_k tmp_k fp
                echo -e " ${YELLOW}Вставьте публичный SSH-ключ (ssh-ed25519 / ssh-rsa / ecdsa):${NC}"
                read -r raw_k
                pub_k=$(echo "$raw_k" | tr -d '\r\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
                [ -z "$pub_k" ] && continue
                tmp_k="$SESSION_TMP/add_key.$$.pub"
                printf '%s\n' "$pub_k" > "$tmp_k"
                if ! ssh-keygen -l -f "$tmp_k" >/dev/null 2>&1; then
                    rm -f "$tmp_k"
                    echo -e " ${RED}Ошибка: Неверный формат SSH-ключа!${NC}"
                    sleep 2
                    continue
                fi
                fp=$(ssh-keygen -l -f "$tmp_k" 2>/dev/null | awk '{print $1, $2, $NF}')
                rm -f "$tmp_k"
                mkdir -p "$ssh_dir" && touch "$auth_keys"
                chmod go-w "$user_home" 2>/dev/null || true
                chmod 700 "$ssh_dir" && chmod 600 "$auth_keys"
                if grep -qxF "$pub_k" "$auth_keys" 2>/dev/null; then
                    echo -e " ${YELLOW}Этот ключ уже есть в authorized_keys.${NC}"
                else
                    printf '%s\n' "$pub_k" >> "$auth_keys"
                    chown -R "${target_user}:" "$ssh_dir"
                    echo -e " ${GREEN}Ключ добавлен: ${CYAN}${fp}${NC}"
                fi
                sleep 1
                ;;
            2)
                if (( key_cnt == 0 )); then
                    echo -e " ${YELLOW}Удалять нечего.${NC}"
                    sleep 1
                    continue
                fi
                local pw_auth
                pw_auth=$(sshd -T 2>/dev/null | awk '/^passwordauthentication / {print $2; exit}')
                if (( key_cnt <= 1 )) && [ "$pw_auth" = "no" ]; then
                    echo -e " ${RED}Заблокировано: это единственный SSH-ключ при отключённом входе по паролю!${NC}"
                    echo -e " ${YELLOW}Сначала добавьте запасной ключ, чтобы не потерять доступ к VPS.${NC}"
                    read -r -p " Нажмите Enter..."
                    continue
                fi
                local del_n
                read -r -p " Введите номер ключа для удаления (1-${key_cnt}): " del_n
                if [[ "$del_n" =~ ^[0-9]+$ ]] && (( del_n >= 1 && del_n <= key_cnt )); then
                    local tmp_ak="$SESSION_TMP/ak.$$.tmp"
                    awk -v target="$del_n" '
                        /^[[:space:]]*$/ || /^[[:space:]]*#/ { print; next }
                        { c++; if (c != target) print }
                    ' "$auth_keys" > "$tmp_ak"
                    chmod 600 "$tmp_ak"
                    mv -f "$tmp_ak" "$auth_keys"
                    chown "${target_user}:" "$auth_keys"
                    echo -e " ${GREEN}Ключ #${del_n} удалён.${NC}"
                    sleep 1
                fi
                ;;
        esac
    done
}

_vps_change_ssh_port_interactive() {
    local cur_port new_port
    cur_port=$(_vps_detect_current_ssh_port)

    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Изменение порта SSH (с автооткатом при ошибке)"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Текущий порт SSH: ${YELLOW}${cur_port}/tcp${NC}"
    echo -e "${CYAN}=========================================================${NC}"

    while true; do
        read -r -p " Новый порт (1024-65535), 'R' для случайного или Enter для отмены: " new_port
        [ -z "$new_port" ] && return 0
        if [[ "$new_port" =~ ^[rR]$ ]]; then
            new_port=$(_vps_get_free_tcp_port)
            echo -e " Выбран случайный свободный порт: ${YELLOW}${new_port}${NC}"
        fi
        if ! _vps_validate_single_port "$new_port"; then
            echo -e " ${RED}Некорректный порт!${NC}"; continue
        fi
        if [ "$new_port" -eq 80 ] || [ "$new_port" -eq 443 ]; then
            echo -e " ${RED}Порты 80 и 443 зарезервированы под HTTP/HTTPS!${NC}"; continue
        fi
        if [ "$new_port" = "$cur_port" ]; then
            echo -e " ${YELLOW}Этот порт уже установлен.${NC}"; sleep 1; return 0
        fi
        if ss -tln 2>/dev/null | grep -qE ":${new_port}(\s|$)"; then
            echo -e " ${RED}Порт ${new_port} уже занят!${NC}"; continue
        fi
        break
    done

    local target_user user_home auth_keys key_cnt
    IFS='|' read -r target_user user_home <<< "$(_vps_get_ssh_target_user)"
    auth_keys="$user_home/.ssh/authorized_keys"
    key_cnt=$(_vps_count_valid_ssh_keys "$auth_keys")
    if (( key_cnt == 0 )); then
        echo -e " ${YELLOW}Внимание: в ${auth_keys} нет SSH-ключей — сначала добавьте ключ (п. 2),${NC}"
        echo -e " ${YELLOW}иначе вход по паролю останется отключённым и вы потеряете доступ.${NC}"
        read -r -p " Нажмите Enter..."
        return 1
    fi

    if command -v ufw >/dev/null 2>&1; then
        ufw allow "${cur_port}/tcp" >> "$LOG_FILE" 2>&1 || true
        ufw limit "${new_port}/tcp" >> "$LOG_FILE" 2>&1 || ufw allow "${new_port}/tcp" >> "$LOG_FILE" 2>&1 || true
    fi

    if ! _vps_apply_sshd_hardening_and_restart "$new_port" "$cur_port"; then
        read -r -p " Нажмите Enter..."
        return 1
    fi

    if command -v fail2ban-client >/dev/null 2>&1; then
        _vps_configure_fail2ban "$new_port" >/dev/null 2>&1 || true
        echo -e " ${GREEN}[OK]${NC}   Порт в Fail2Ban обновлён на ${YELLOW}${new_port}${NC}"
    fi

    if command -v ufw >/dev/null 2>&1; then
        ufw --force delete allow "${cur_port}/tcp" >> "$LOG_FILE" 2>&1 || true
        ufw --force delete limit "${cur_port}/tcp" >> "$LOG_FILE" 2>&1 || true
        [ "$cur_port" = "22" ] && ufw --force delete allow OpenSSH >> "$LOG_FILE" 2>&1 || true
        echo -e " ${GREEN}[OK]${NC}   Старый порт ${cur_port}/tcp закрыт в UFW"
    fi

    echo -e "\n ${YELLOW}Проверьте подключение в новом окне терминала:${NC}"
    echo -e " ${CYAN}ssh -p ${new_port} ${target_user}@$(hostname -I | awk '{print $1}')${NC}"
    read -r -p " Нажмите Enter..."
}

_vps_manage_fail2ban_menu() {
    while true; do
        clear
        local f2b_st="${RED}НЕ УСТАНОВЛЕН${NC}" banned_now="0" banned_tot="0" cur_port
        cur_port=$(_vps_detect_current_ssh_port)
        if command -v fail2ban-client >/dev/null 2>&1; then
            if systemctl is-active --quiet fail2ban 2>/dev/null; then
                local f2b_out
                f2b_out=$(fail2ban-client status sshd 2>/dev/null || true)
                banned_now=$(echo "$f2b_out" | awk -F':' '/Currently banned:/ {gsub(/[[:space:]]/,"",$2); print $2}')
                banned_tot=$(echo "$f2b_out" | awk -F':' '/Total banned:/ {gsub(/[[:space:]]/,"",$2); print $2}')
                f2b_st="${GREEN}АКТИВЕН${NC} (сейчас: ${YELLOW}${banned_now:-0}${NC} | всего: ${CYAN}${banned_tot:-0}${NC})"
            else
                f2b_st="${YELLOW}ОСТАНОВЛЕН${NC}"
            fi
        fi

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Управление Fail2Ban (защита SSH)"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Статус Fail2Ban: $f2b_st"
        echo -e " Порт SSH:        ${YELLOW}${cur_port}/tcp${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Показать подробный статус и список забаненных IP"
        echo " 2. Установить / пересоздать конфиг под порт ${cur_port} и перезапустить"
        echo " 3. Разбанить конкретный IP-адрес"
        echo " 4. Разбанить ВСЕ IP-адреса в jail sshd"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"
        local f_opt
        read -r -p " Выбор (0-4): " f_opt
        case "${f_opt:-0}" in
            0) return 0 ;;
            1)
                echo ""
                if command -v fail2ban-client >/dev/null 2>&1 && systemctl is-active --quiet fail2ban; then
                    fail2ban-client status sshd 2>&1 || true
                else
                    echo -e " ${YELLOW}Fail2Ban не установлен или остановлен.${NC}"
                fi
                echo ""
                read -r -p " Нажмите Enter..."
                ;;
            2)
                echo -e " ${CYAN}Настройка и запуск Fail2Ban под порт ${cur_port}...${NC}"
                if _vps_configure_fail2ban "$cur_port"; then
                    echo -e " ${GREEN}Fail2Ban активен и отслеживает порт ${cur_port}/tcp!${NC}"
                else
                    echo -e " ${RED}Не удалось запустить Fail2Ban! Проверьте: journalctl -u fail2ban -n 30${NC}"
                fi
                sleep 2
                ;;
            3)
                local unban_ip
                read -r -p " Введите IP для разбана: " unban_ip
                unban_ip=$(echo "$unban_ip" | tr -d ' \t\r\n')
                if [[ "$unban_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                    fail2ban-client set sshd unbanip "$unban_ip" 2>&1 || true
                    sleep 1
                else
                    echo -e " ${RED}Некорректный IPv4 адрес!${NC}"
                    sleep 1
                fi
                ;;
            4)
                fail2ban-client unban --all 2>&1 || true
                echo -e " ${GREEN}Все IP-адреса разбанены.${NC}"
                sleep 1
                ;;
        esac
    done
}

_vps_manage_ufw_ports_menu() {
    if ! command -v ufw >/dev/null 2>&1; then
        echo -e " ${YELLOW}UFW не установлен. Устанавливаем...${NC}"
        apt_safe update -q >> "$LOG_FILE" 2>&1 || true
        apt_safe install -y ufw >> "$LOG_FILE" 2>&1 || { echo -e " ${RED}Ошибка установки UFW!${NC}"; sleep 2; return 1; }
    fi

    while true; do
        clear
        local cur_port
        cur_port=$(_vps_detect_current_ssh_port)
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Управление фаерволом UFW"
        echo -e "${CYAN}=========================================================${NC}"
        ufw status numbered 2>/dev/null || true
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Включить rate-limit для SSH (${cur_port}/tcp — ufw limit)"
        echo " 2. Открыть порт или диапазон (например 8443/tcp)"
        echo " 3. Удалить правило по номеру"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"
        local u_opt
        read -r -p " Выбор (0-3): " u_opt
        case "${u_opt:-0}" in
            0) return 0 ;;
            1)
                ufw limit "${cur_port}/tcp" >> "$LOG_FILE" 2>&1 || true
                ufw --force delete allow "${cur_port}/tcp" >> "$LOG_FILE" 2>&1 || true
                ufw --force enable >> "$LOG_FILE" 2>&1 || true
                echo -e " ${GREEN}Для порта ${cur_port}/tcp включён rate-limiting (ufw limit)!${NC}"
                sleep 1
                ;;
            2)
                local p_spec
                read -r -p " Введите порт/диапазон (пример: 8080/tcp или 10000:10100/udp): " p_spec
                p_spec=$(echo "$p_spec" | tr -d ' \t\r\n')
                if _vps_validate_ufw_port_spec "$p_spec"; then
                    if [[ "$p_spec" =~ ^[0-9]+:[0-9]+$ ]]; then
                        ufw allow "${p_spec}/tcp" >> "$LOG_FILE" 2>&1 && ufw allow "${p_spec}/udp" >> "$LOG_FILE" 2>&1
                    else
                        ufw allow "$p_spec" >> "$LOG_FILE" 2>&1
                    fi
                    echo -e " ${GREEN}Правило для ${p_spec} добавлено!${NC}"
                else
                    echo -e " ${RED}Некорректный формат порта!${NC}"
                fi
                sleep 1
                ;;
            3)
                local rule_num
                read -r -p " Введите номер правила UFW для удаления: " rule_num
                if [[ "$rule_num" =~ ^[0-9]+$ ]] && (( rule_num >= 1 )); then
                    local rule_txt
                    rule_txt=$(ufw status numbered 2>/dev/null | grep -E "^\[[[:space:]]*${rule_num}\]" || true)
                    if echo "$rule_txt" | grep -qE "(^|[[:space:]])${cur_port}/tcp"; then
                        local c_del
                        echo -e " ${RED}ВНИМАНИЕ: правило #${rule_num} относится к активному порту SSH (${cur_port}/tcp)!${NC}"
                        read -r -p " Всё равно удалить? (y/N): " c_del
                        [[ ! "$c_del" =~ ^[yY]$ ]] && continue
                    fi
                    ufw --force delete "$rule_num" >> "$LOG_FILE" 2>&1 && echo -e " ${GREEN}Правило #${rule_num} удалено.${NC}" || echo -e " ${RED}Не удалось удалить правило #${rule_num}.${NC}"
                    sleep 1
                fi
                ;;
        esac
    done
}

_vps_manage_swap_and_hardening() {
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Управление Swap-файлом и защитой IP-Options"
    echo -e "${CYAN}=========================================================${NC}"
    local ram_mb swap_mb
    ram_mb=$(awk '/MemTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    swap_mb=$(awk '/SwapTotal:/ {printf "%.0f", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
    local ipopts_st="${YELLOW}ВЫКЛЮЧЕНА${NC}"
    if [ -x "$IPOPTS_GUARD_BIN" ] && "$IPOPTS_GUARD_BIN" status >/dev/null 2>&1; then
        ipopts_st="${GREEN}АКТИВНА ($("$IPOPTS_GUARD_BIN" status 2>/dev/null))${NC}"
    fi
    echo -e " Оперативная память (RAM): ${YELLOW}${ram_mb} МБ${NC}"
    echo -e " Файл подкачки (Swap):     ${YELLOW}${swap_mb} МБ${NC}"
    echo -e " Защита IP-Options:        $ipopts_st"
    echo -e "${CYAN}=========================================================${NC}"
    echo " 1. Создать постоянный /swapfile (1 ГБ)"
    echo "    — рекомендуется при RAM <= 1 ГБ"
    echo " 2. Создать постоянный /swapfile (2 ГБ)"
    echo " 3. Включить / переустановить защиту IP-Options"
    echo " 4. Отключить защиту IP-Options"
    echo " 0. Назад"
    echo -e "${CYAN}=========================================================${NC}"
    local s_opt
    read -r -p " Выбор (0-4): " s_opt
    case "${s_opt:-0}" in
        0) return 0 ;;
        3)
            if _vps_setup_ipopts_guard; then
                echo -e " ${GREEN}[OK]${NC} Защита IP-Options активна!"
            else
                echo -e " ${RED}Не удалось применить правило IP-Options!${NC}"
            fi
            sleep 2
            ;;
        4)
            _vps_remove_ipopts_guard
            echo -e " ${YELLOW}Защита IP-Options отключена.${NC}"
            sleep 2
            ;;
        1|2)
            local sw_gb=1
            [ "$s_opt" = "2" ] && sw_gb=2
            if swapon --show 2>/dev/null | grep -q "/swapfile"; then
                echo -e " ${YELLOW}Файл /swapfile уже подключён (${swap_mb} МБ).${NC}"
                sleep 2
                return 0
            fi
            local free_mb
            free_mb=$(df -Pm / | awk 'NR==2 {print $4}')
            if (( free_mb < sw_gb * 1024 + 512 )); then
                echo -e " ${RED}Недостаточно свободного места на диске (${free_mb} МБ)!${NC}"
                sleep 2
                return 1
            fi
            echo -e " ${CYAN}Создание /swapfile (${sw_gb} ГБ)...${NC}"
            if ( fallocate -l "${sw_gb}G" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=$((sw_gb * 1024)) status=none ) && \
               chmod 600 /swapfile && mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile; then
                grep -q "^/swapfile " /etc/fstab 2>/dev/null || echo "/swapfile none swap sw 0 0" >> /etc/fstab
                sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
                echo -e " ${GREEN}[OK]${NC} Постоянный /swapfile (${sw_gb} ГБ) создан и активирован!"
            else
                rm -f /swapfile 2>/dev/null || true
                echo -e " ${RED}Ошибка создания /swapfile!${NC}"
            fi
            sleep 2
            ;;
    esac
}

ssh_hardening_menu() {
    while true; do
        clear
        local cur_port target_user user_home auth_keys key_cnt
        cur_port=$(_vps_detect_current_ssh_port)
        IFS='|' read -r target_user user_home <<< "$(_vps_get_ssh_target_user)"
        auth_keys="$user_home/.ssh/authorized_keys"
        key_cnt=$(_vps_count_valid_ssh_keys "$auth_keys")

        local pw_auth pw_st
        pw_auth=$(sshd -T 2>/dev/null | awk '/^passwordauthentication / {print $2; exit}')
        if [ "$pw_auth" = "no" ]; then
            pw_st="${GREEN}ОТКЛЮЧЕН (только ключи)${NC}"
        else
            pw_st="${RED}ВКЛЮЧЕН (рекомендуется отключить!)${NC}"
        fi

        local f2b_st="${YELLOW}НЕ УСТАНОВЛЕН${NC}"
        if command -v fail2ban-client >/dev/null 2>&1; then
            if systemctl is-active --quiet fail2ban 2>/dev/null; then
                local b_now
                b_now=$(fail2ban-client status sshd 2>/dev/null | awk -F':' '/Currently banned:/ {gsub(/[[:space:]]/,"",$2); print $2}')
                f2b_st="${GREEN}АКТИВЕН${NC} (забанено: ${YELLOW}${b_now:-0} IP${NC})"
            else
                f2b_st="${RED}ОСТАНОВЛЕН${NC}"
            fi
        fi

        local ufw_ssh_st="${YELLOW}НЕ НАСТРОЕН${NC}"
        if command -v ufw >/dev/null 2>&1; then
            local ufw_r
            ufw_r=$(ufw status 2>/dev/null || true)
            if echo "$ufw_r" | grep -qiwE "(active|активен)"; then
                if echo "$ufw_r" | grep -qE "(^|[[:space:]])${cur_port}/tcp[[:space:]]+LIMIT"; then
                    ufw_ssh_st="${GREEN}АКТИВЕН (LIMIT / rate-limit)${NC}"
                elif echo "$ufw_r" | grep -qE "(^|[[:space:]])${cur_port}/tcp[[:space:]]+ALLOW"; then
                    ufw_ssh_st="${CYAN}АКТИВЕН (ALLOW)${NC}"
                else
                    ufw_ssh_st="${YELLOW}АКТИВЕН${NC}"
                fi
            else
                ufw_ssh_st="${RED}ОТКЛЮЧЕН${NC}"
            fi
        fi

        local sys_st="${YELLOW}НЕ ПРИМЕНЕНА${NC}"
        if [ -f "$SYSCTL_SEC_CONF" ] && [ -f "$JOURNALD_LIMIT_CONF" ]; then
            if [ -x "$IPOPTS_GUARD_BIN" ] && "$IPOPTS_GUARD_BIN" status >/dev/null 2>&1; then
                sys_st="${GREEN}АКТИВНА (SYN-cookies / IP-Options / логи 100 МБ)${NC}"
            else
                sys_st="${GREEN}АКТИВНА (SYN-cookies / логи 100 МБ / NTP)${NC}"
            fi
        fi

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Защита SSH и харденинг сервера VPS"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Порт SSH:       ${YELLOW}${cur_port}/tcp${NC} (польз.: ${CYAN}${target_user}${NC})"
        echo -e " Вход по паролю: $pw_st"
        echo -e " SSH-ключи:      ${YELLOW}${key_cnt} шт.${NC}"
        echo -e " Fail2Ban:       $f2b_st"
        echo -e " UFW (SSH):      $ufw_ssh_st"
        echo -e " Защита ядра:    $sys_st"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Запустить полный мастер базовой настройки VPS (6 шагов)"
        echo " 2. Управление SSH-ключами (добавить / список / удалить)"
        echo " 3. Изменить порт SSH (с обновлением UFW и Fail2Ban)"
        echo " 4. Управление Fail2Ban (статус / забаненные IP / разбан)"
        echo " 5. Swap-файл и защита IP-Options"
        echo " 6. Управление правилами и портами UFW (rate-limit)"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"
        local h_opt
        read -r -p " Выберите действие (0-6): " h_opt
        case "${h_opt:-0}" in
            0) return 0 ;;
            1) run_vps_base_setup ;;
            2) _vps_manage_ssh_keys_menu ;;
            3) _vps_change_ssh_port_interactive ;;
            4) _vps_manage_fail2ban_menu ;;
            5) _vps_manage_swap_and_hardening ;;
            6) _vps_manage_ufw_ports_menu ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}
