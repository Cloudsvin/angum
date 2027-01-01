#!/bin/bash
# =============================================================================
# Angum — Core module (constants, locking, settings, atomic IO, self-updater)
# =============================================================================

# Цветовые переменные
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

# Репозиторий GitHub для самообновления (замените на ваш username/repo перед релизом)
ANGUM_REPO="${ANGUM_REPO:-Cloudsvin/angum}"
if [ -f /etc/angum-repo.conf ]; then
    # shellcheck source=/dev/null
    source /etc/angum-repo.conf 2>/dev/null || true
fi

# Пути установки модульной версии
ANGUM_INSTALL_BASE="${ANGUM_INSTALL_BASE:-/usr/local/lib/angum}"
ANGUM_RELEASES_DIR="${ANGUM_INSTALL_BASE}/releases"
ANGUM_CURRENT_LINK="${ANGUM_INSTALL_BASE}/current"

# Версия скрипта (читается из файла VERSION в корне релиза)
if [ -z "${ANGUM_VERSION:-}" ]; then
    if [ -f "${ANGUM_ROOT:-}/VERSION" ]; then
        ANGUM_VERSION="v$(tr -d ' \t\r\n' < "${ANGUM_ROOT}/VERSION")"
    else
        ANGUM_VERSION="v4.10.5"
    fi
fi

# Проверенный 40-символьный GPG-отпечаток PPA Amnezia (ppa:amnezia/ppa)
AMNEZIA_PPA_FPR="75C9DD72C799870E310542E24166F2C257290828"
AMNEZIA_PPA_KEYRING="/etc/apt/keyrings/amnezia-ppa.gpg"

# Пути базовой защиты VPS и SSH-харденинга
SSH_CUSTOM_CONF="/etc/ssh/sshd_config.d/00-custom.conf"
SSH_SOCKET_OVERRIDE_DIR="/etc/systemd/system/ssh.socket.d"
SSH_SOCKET_OVERRIDE_CONF="$SSH_SOCKET_OVERRIDE_DIR/override.conf"
SYSCTL_SEC_CONF="/etc/sysctl.d/98-vps-security.conf"
JOURNALD_LIMIT_CONF="/etc/systemd/journald.conf.d/99-limit-size.conf"
FAIL2BAN_JAIL_CONF="/etc/fail2ban/jail.d/99-sshd-custom.conf"
IPOPTS_GUARD_BIN="/usr/local/sbin/angum-ipopts-guard"
IPOPTS_GUARD_SVC="/etc/systemd/system/angum-ipopts-guard.service"
SSH_ROLLBACK_ACTIVE=0
SSH_ROLLBACK_DIR=""
SSH_ROLLBACK_PORT=""

# Базовые настройки и пути данных (не затрагиваются при обновлении кода Angum)
CONF_DIR="/etc/amnezia/amneziawg"
WG_CONF="$CONF_DIR/wg0.conf"
WORKDIR="/opt/angum"
SETTINGS_CONF="$WORKDIR/settings.conf"
CLIENTS_DIR="$WORKDIR/clients"
BACKUP_DIR="/root/angum-backups"
WATCHDOG_SCRIPT="$WORKDIR/ext_watchdog.sh"
WATCHDOG_SVC="/etc/systemd/system/angum-watchdog.service"
WATCHDOG_TMR="/etc/systemd/system/angum-watchdog.timer"
HEALTH_SVC="/etc/systemd/system/angum-health.service"
HEALTH_TMR="/etc/systemd/system/angum-health.timer"
OFFSITE_BKP_KEY="$WORKDIR/offsite_backup.key"
OFFSITE_BKP_STAMP="$WORKDIR/offsite_backup.last"
OFFSITE_BKP_SVC="/etc/systemd/system/angum-offsite-backup.service"
OFFSITE_BKP_TMR="/etc/systemd/system/angum-offsite-backup.timer"
AUDIT_LOG="$WORKDIR/audit.jsonl"
PSIPHON_DIR="$WORKDIR/psiphon"
PSIPHON_CONF="$PSIPHON_DIR/psiphon.config"
PSIPHON_BIN="$PSIPHON_DIR/psiphon-tunnel-core"
PSIPHON_SVC="/etc/systemd/system/angum-psiphon.service"
OPERA_DIR="$WORKDIR/opera"
OPERA_CONF="$OPERA_DIR/opera.conf"
OPERA_BIN="$OPERA_DIR/opera-proxy"
OPERA_SVC="/etc/systemd/system/angum-opera.service"
NAIVE_DIR="$WORKDIR/naive"
NAIVE_USERS="$NAIVE_DIR/users.conf"
NAIVE_CADDY_DIR="/etc/angum-naive"
NAIVE_CADDYFILE="$NAIVE_CADDY_DIR/Caddyfile"
NAIVE_BIN="/usr/local/bin/angum-naive"
NAIVE_SVC="/etc/systemd/system/angum-naive.service"
OPENFLUX_DIR="/var/lib/angum-openflux"
OPENFLUX_CONF="$OPENFLUX_DIR/server.conf"
OPENFLUX_CLIENTS_DIR="$OPENFLUX_DIR/clients"
OPENFLUX_RUNNER="$OPENFLUX_DIR/run-client.sh"
OPENFLUX_BIN="/usr/local/bin/openflux"
OPENFLUX_SVC_TPL="/etc/systemd/system/angum-openflux@.service"
OPENFLUX_USER="angum-openflux"
NGINX_DECOY_DIR="/var/www/angum-decoy"
NGINX_DECOY_XRAY_DIR="/var/www/angum-decoy-xray"
NGINX_DECOY_CDN_DIR="/var/www/angum-decoy-cdn"
NGINX_DECOY_CONF="/etc/nginx/sites-available/angum-decoy.conf"
XRAY_DIR="$WORKDIR/xray"
XRAY_BIN="$XRAY_DIR/xray"
XRAY_CONF="$XRAY_DIR/config.json"
XRAY_SVC="/etc/systemd/system/angum-xray.service"
XRAY_API_PORT="10085"
XRAY_DIRECT_PORT="10443"
XRAY_CDN_PORT="10444"
DECOY_TEMPLATE_BAK="$WORKDIR/decoy_template.tar.gz"
CLIENT_META="$WORKDIR/client_meta.json"
SUBS_DIR="/var/lib/angum-subs"
NGINX_SUBS_INC="/etc/nginx/angum-subs.inc"
NGINX_SUBS_MAP="/etc/nginx/conf.d/angum-subs-map.conf"
CLIENT_ROUTING_DIR="$WORKDIR/client-routing"
NODES_CONF="$WORKDIR/nodes.json"
VERSIONS_CONF="$WORKDIR/versions.conf"
TRAFFIC_STATE="$WORKDIR/traffic_state.conf"
SHORTCUT_BIN="/usr/local/bin/angum"
LOCK_FILE="/run/angum-installer.lock"
TRAFFIC_LOCK="/run/angum-traffic.lock"
EXIT_IP_CACHE="/run/angum-exit-ip.cache"
LOG_FILE="/var/log/angum-install.log"
EXTWG_DIR="$WORKDIR/extwg_configs"
WARP_CONF="$WORKDIR/warp.json"
SINGBOX_BIN="$WORKDIR/sing-box"
SINGBOX_CONF="$WORKDIR/singbox.json"
SINGBOX_SVC="/etc/systemd/system/angum-singbox.service"
SINGBOX_UP="$WORKDIR/sb-up.sh"
SINGBOX_DOWN="$WORKDIR/sb-down.sh"
SB_DOM_SITES="$WORKDIR/sb_domains_sites.txt"
SB_RULESETS_DIR="$WORKDIR/rulesets"
WARPSCOUT_BIN="$WORKDIR/warpscout"
WARPSCOUT_ACC="$WORKDIR/warp/warpscout-account.json"
BOT_CONF="$WORKDIR/bot.json"
BOT_HOOK_SCRIPT="$WORKDIR/bot_hook.sh"
BOT_SVC="/etc/systemd/system/angum-bot.service"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1

check_ubuntu_os() {
    if [ ! -f /etc/os-release ]; then
        echo -e " ${RED}Ошибка: Не найден файл /etc/os-release. Невозможно определить ОС.${NC}"
        exit 1
    fi
    # shellcheck source=/dev/null
    source /etc/os-release
    if [ "${ID:-}" != "ubuntu" ]; then
        echo -e " ${RED}Ошибка: Поддерживается только Ubuntu (обнаружено: ${ID:-unknown}).${NC}"
        echo -e " ${YELLOW}Установка и работа на Debian или других дистрибутивах отключена.${NC}"
        exit 1
    fi
}

acquire_lock() {
    exec 200>"$LOCK_FILE"
    if ! flock -n 200; then
        if [ "$CLI_MODE" -eq 1 ] || [ ! -t 0 ]; then
            if flock -w 60 200; then
                return 0
            fi
            echo -e " ${RED}Ошибка: Angum занят другим процессом.${NC}" >&2
            exit 1
        fi

        if pgrep -f "$WATCHDOG_SCRIPT" >/dev/null 2>&1; then
            echo -e " ${CYAN}Ожидание завершения фоновой проверки Watchdog...${NC}"
            if flock -w 20 200; then
                return 0
            fi
        fi

        echo -e " ${YELLOW}Внимание: Angum уже выполняется в другом процессе.${NC}"
        local kill_ans
        read -r -p "Выгрузить зависшую/предыдущую сессию и открыть новую здесь? (y/n, Enter - y): " kill_ans
        if [[ -z "$kill_ans" || "$kill_ans" =~ ^[yY]$ ]]; then
            local pids
            pids=$(lsof -t "$LOCK_FILE" 2>/dev/null || fuser "$LOCK_FILE" 2>/dev/null || true)
            if [ -z "$pids" ]; then
                pids=$(pgrep -f "($0|$SHORTCUT_BIN|$WATCHDOG_SCRIPT)" 2>/dev/null || true)
            fi
            for pid in $pids; do
                if [ "$pid" != "$$" ] && [ "$pid" != "$PPID" ]; then
                    kill -TERM "$pid" 2>/dev/null || true
                fi
            done
            sleep 1
            for pid in $pids; do
                if [ "$pid" != "$$" ] && [ "$pid" != "$PPID" ]; then
                    kill -KILL "$pid" 2>/dev/null || true
                fi
            done
            if ! flock -w 3 200; then
                echo -e " ${RED}Ошибка: Не удалось перехватить блокировку процесса.${NC}"
                exit 1
            fi
            echo -e " ${GREEN}Предыдущая сессия выгружена. Запускаем новую сессию...${NC}"
            sleep 1
        else
            exit 1
        fi
    fi
}

cleanup() {
    local exit_code=$?
    trap '' EXIT INT TERM
    if [ "${SSH_ROLLBACK_ACTIVE:-0}" -eq 1 ] && [ -n "${SSH_ROLLBACK_DIR:-}" ] && [ -d "$SSH_ROLLBACK_DIR" ]; then
        if declare -F _vps_rollback_ssh_state >/dev/null 2>&1; then
            _vps_rollback_ssh_state "$SSH_ROLLBACK_DIR" "${SSH_ROLLBACK_PORT:-22}"
        fi
    fi
    ip link del dev "angumtst$$" 2>/dev/null || true
    local _sw
    for _sw in "${ANGUM_BUILD_SWAP:-}" "/var/tmp/angum_build.swap" "${WORKDIR:-/opt/angum}/.build/angum_build.swap" "/tmp/angum_build.swap"; do
        [ -n "$_sw" ] && [ -f "$_sw" ] || continue
        swapoff "$_sw" 2>/dev/null || true
        rm -f "$_sw" 2>/dev/null || true
    done
    if [ -n "${ANGUM_BUILD_DIR:-}" ] && [ -d "$ANGUM_BUILD_DIR" ]; then
        chmod -R u+w "$ANGUM_BUILD_DIR" 2>/dev/null || true
        rm -rf "$ANGUM_BUILD_DIR" 2>/dev/null || true
    fi
    [ -n "${SESSION_TMP:-}" ] && rm -rf "$SESSION_TMP" 2>/dev/null || true
    rm -rf "$WORKDIR"/wg_sync.$$.* \
           "$WORKDIR"/wg_live.$$.* \
           "$WORKDIR"/*.tmp.$$.* \
           "$CONF_DIR"/*.tmp.$$.* \
           "$CLIENTS_DIR"/*.tmp.$$.* \
           "$PSIPHON_DIR"/*.tmp.$$* \
           "$PSIPHON_DIR"/*.base.$$* \
           "$OPERA_DIR"/*.tmp.$$* \
           "$NAIVE_DIR"/*.tmp.$$* \
           "$NAIVE_CADDY_DIR"/*.tmp.$$* \
           /etc/sysctl.d/*.tmp.$$.* 2>/dev/null
    exec 200>&- 2>/dev/null
    exit "$exit_code"
}

apt_safe() {
    env DEBIAN_FRONTEND=noninteractive \
        NEEDRESTART_MODE=a \
        NEEDRESTART_SUSPEND=1 \
        apt-get -o DPkg::Lock::Timeout=120 \
                -o Dpkg::Options::="--force-confdef" \
                -o Dpkg::Options::="--force-confold" \
                "$@"
}

install_shortcut() {
    local script_path
    script_path=$(readlink -f "$0" 2>/dev/null)
    if [ -n "$script_path" ] && [ -f "$script_path" ] && [[ "$script_path" != "/dev/"* ]]; then
        if [ "$script_path" != "$SHORTCUT_BIN" ]; then
            if [ -L "$SHORTCUT_BIN" ] && [ "$(readlink -f "$SHORTCUT_BIN" 2>/dev/null)" = "$script_path" ]; then
                return 0
            fi
            ln -sfn "$script_path" "$SHORTCUT_BIN" 2>/dev/null || true
        fi
    fi
}

_get_disk_build_base() {
    local base="${ANGUM_BUILD_BASE:-/var/tmp}"
    local fs_type=""
    if [ -d "$base" ]; then
        fs_type=$(stat -f -c %T "$base" 2>/dev/null || echo "")
    fi
    if [ ! -d "$base" ] || [[ "$fs_type" == "tmpfs" || "$fs_type" == "ramfs" ]]; then
        base="${WORKDIR:-/opt/angum}/.build"
        mkdir -p "$base" && chmod 700 "$base"
    fi
    echo "$base"
}

_cleanup_build_env() {
    local b_dir="${1:-}"
    local b_swap="${2:-}"
    if [ -n "$b_dir" ] && [ -d "$b_dir" ]; then
        chmod -R u+w "$b_dir" 2>/dev/null || true
        rm -rf "$b_dir" 2>/dev/null || true
    fi
    if [ -n "$b_swap" ] && [ -f "$b_swap" ]; then
        swapoff "$b_swap" 2>/dev/null || true
        rm -f "$b_swap" 2>/dev/null || true
    fi
    [ "${ANGUM_BUILD_DIR:-}" = "$b_dir" ] && ANGUM_BUILD_DIR=""
    [ "${ANGUM_BUILD_SWAP:-}" = "$b_swap" ] && ANGUM_BUILD_SWAP=""
}

_setup_build_swap_if_needed() {
    local build_base="$1"
    local min_avail_mb="${2:-1800}"
    local target_swap_mb="${3:-1536}"
    local avail_mb free_disk_mb swap_mb swap_path

    avail_mb=$(awk '/^(MemAvailable|SwapFree):/ {sum += $2} END {print int(sum / 1024)}' /proc/meminfo 2>/dev/null || echo 2048)
    if (( avail_mb >= min_avail_mb )); then
        return 0
    fi

    free_disk_mb=$(df -Pm "$build_base" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
    swap_mb="$target_swap_mb"
    if (( free_disk_mb < swap_mb + 2000 )); then
        swap_mb=$(( free_disk_mb - 2000 ))
    fi
    if (( swap_mb < 512 )); then
        return 0
    fi

    swap_path="${build_base}/angum_build.swap"
    echo -e " ${YELLOW}Доступно ОЗУ/Swap: ${avail_mb} МБ. Создание временного дискового swap (${swap_mb} МБ в ${build_base})...${NC}" >&2
    if dd if=/dev/zero of="$swap_path" bs=1M count="$swap_mb" status=none 2>/dev/null && \
       chmod 600 "$swap_path" && mkswap "$swap_path" >/dev/null 2>&1 && swapon "$swap_path" 2>/dev/null; then
        ANGUM_BUILD_SWAP="$swap_path"
        echo "$swap_path"
        return 0
    fi
    rm -f "$swap_path" 2>/dev/null || true
    return 0
}

write_atomic() {
    local target="$1"
    local perms="${2:-600}"
    local target_dir
    target_dir="$(dirname "$target")"
    mkdir -p "$target_dir"

    local tmp_file
    tmp_file=$(mktemp "${target}.tmp.$$.XXXXXX") || return 1
    cat > "$tmp_file"
    chmod "$perms" "$tmp_file"
    mv -f "$tmp_file" "$target"
}

_is_safe_tar_archive() {
    local archive="$1"
    local mode="${2:-default}" # default | strict (strict forbids all symlinks & caps size at 128 MiB)
    [ -f "$archive" ] || return 1
    python3 - "$archive" "$mode" << 'PY_SAFE_TAR' 2>/dev/null
import os, sys, tarfile

archive_p, mode = sys.argv[1], sys.argv[2]
max_files = 10000
max_bytes = (128 * 1024 * 1024) if mode == "strict" else (512 * 1024 * 1024)
allowed_backup_symlinks = {
    "etc/wireguard/extwg1.conf": "/etc/amnezia/amneziawg/extwg1.conf",
    "etc/wireguard/extwg2.conf": "/etc/amnezia/amneziawg/extwg2.conf",
}

try:
    with tarfile.open(archive_p, "r:*") as tf:
        members = tf.getmembers()
        if not members or len(members) > max_files:
            sys.exit(1)
        total_sz = 0
        for m in members:
            name = (m.name or "").replace("\\", "/")
            if not name or name.startswith("/"):
                sys.exit(1)
            parts = [p for p in name.split("/") if p]
            if ".." in parts:
                sys.exit(1)
            if m.isdev() or m.ischr() or m.isblk() or m.isfifo() or m.islnk():
                sys.exit(1)
            if m.issym():
                if mode == "strict":
                    sys.exit(1)
                norm_n = name.lstrip("./")
                if allowed_backup_symlinks.get(norm_n) != (m.linkname or ""):
                    sys.exit(1)
            total_sz += max(0, int(m.size or 0))
            if total_sz > max_bytes:
                sys.exit(1)
except Exception:
    sys.exit(1)
PY_SAFE_TAR
}

_write_cache_atomic() {
    local target="$1"
    local content="$2"
    local tmp_f
    tmp_f=$(mktemp "${target}.tmp.$$.XXXXXX" 2>/dev/null) || return 1
    printf '%s\n' "$content" > "$tmp_f"
    chmod 600 "$tmp_f" 2>/dev/null || true
    mv -f "$tmp_f" "$target" 2>/dev/null || { rm -f "$tmp_f"; return 1; }
}

invalidate_exit_ip_cache() {
    rm -f "$EXIT_IP_CACHE" /run/angum-exit-ip-sec.cache /run/angum-tunnels-rtt.cache /run/angum-openflux-relay.cache 2>/dev/null || true
}

rand_range() {
    local min=$1
    local max=$2
    if command -v shuf >/dev/null 2>&1; then
        shuf -i "${min}-${max}" -n 1
    else
        echo $(( RANDOM % (max - min + 1) + min ))
    fi
}

_angum_ram_mb() {
    if [[ "${ANGUM_MOCK_RAM_MB:-}" =~ ^[0-9]+$ ]]; then
        echo "$ANGUM_MOCK_RAM_MB"
        return 0
    fi
    local kb
    kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 1048576)
    [[ "$kb" =~ ^[0-9]+$ ]] || kb=1048576
    echo $(( kb / 1024 ))
}

_angum_go_memlimit() {
    local svc="${1:-singbox}"
    local ram_mb
    ram_mb=$(_angum_ram_mb)
    case "$svc" in
        singbox)
            if (( ram_mb <= 1536 )); then echo "256MiB"
            elif (( ram_mb <= 3072 )); then echo "384MiB"
            else echo "512MiB"
            fi
            ;;
        naive|xray|*)
            if (( ram_mb <= 1536 )); then echo "128MiB"
            elif (( ram_mb <= 3072 )); then echo "192MiB"
            else echo "256MiB"
            fi
            ;;
    esac
}

apply_sysctl_tuning() {
    local ram_mb buf_max
    ram_mb=$(_angum_ram_mb)
    if (( ram_mb <= 1200 )); then
        buf_max=4194304
    elif (( ram_mb <= 2500 )); then
        buf_max=8388608
    else
        buf_max=16777216
    fi

    write_atomic /etc/sysctl.d/99-angum.conf 644 <<EOF
net.ipv4.ip_forward = 1
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
net.ipv6.conf.all.forwarding = 0
net.ipv6.conf.default.forwarding = 0
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.tcp_window_scaling = 1
net.core.rmem_max = ${buf_max}
net.core.wmem_max = ${buf_max}
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.ipv4.tcp_rmem = 4096 131072 ${buf_max}
net.ipv4.tcp_wmem = 4096 65536 ${buf_max}
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.core.netdev_max_backlog = 16384
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
net.core.somaxconn = 8192
net.core.busy_poll = 0
net.core.busy_read = 0
EOF
    sysctl -p /etc/sysctl.d/99-angum.conf >> "$LOG_FILE" 2>&1 || true

    local wan_if
    wan_if=$(get_wan_interface)
    if [ -n "$wan_if" ] && command -v ethtool >/dev/null 2>&1; then
        if [ "${AWG_UDP_GRO:-off}" = "on" ]; then
            ethtool -K "$wan_if" rx-udp-gro-forwarding on rx-gro-list off >/dev/null 2>&1 || true
        else
            ethtool -K "$wan_if" rx-udp-gro-forwarding off >/dev/null 2>&1 || true
        fi
    fi

    if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        mkdir -p /etc/systemd/resolved.conf.d
        write_atomic /etc/systemd/resolved.conf.d/99-fast-dns.conf 644 <<EOF
[Resolve]
DNS=1.1.1.1 1.0.0.1
Cache=yes
DNSStubListener=yes
EOF
        systemctl restart systemd-resolved >/dev/null 2>&1 || true
    fi
}

format_bytes() {
    local bytes="${1:-0}"
    awk -v b="$bytes" 'BEGIN {
        if (b < 1024) { printf "%d B", b }
        else if (b < 1048576) { printf "%.2f KiB", b/1024 }
        else if (b < 1073741824) { printf "%.2f MiB", b/1048576 }
        else if (b < 1099511627776) { printf "%.2f GiB", b/1073741824 }
        else { printf "%.2f TiB", b/1099511627776 }
    }'
}

check_dependencies() {
    local missing=0
    for cmd in curl qrencode nft ss base64 python3 gawk tar; do
        if ! command -v "$cmd" &>/dev/null; then
            echo -e " ${RED}Ошибка: базовая утилита '$cmd' не найдена!${NC}"
            missing=1
        fi
    done

    if [ -f "$WG_CONF" ] && ! command -v awg &>/dev/null; then
        echo -e " ${RED}Ошибка: утилита 'awg' не найдена, но сервер числится установленным!${NC}"
        missing=1
    fi
    return $missing
}

get_wan_interface() {
    local iface
    iface=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'dev \K\S+' | grep -vE '^(wg|extwg|psiphon|opera|sb|tun|tap|awg)' | head -n 1)
    if [ -z "$iface" ]; then
        iface=$(ip -4 route show default 2>/dev/null | grep -oP 'dev \K\S+' | grep -vE '^(wg|extwg|psiphon|opera|sb|tun|tap|awg)' | head -n 1)
    fi
    echo "${iface:-eth0}"
}

get_network_info() {
    local DETECTED_IP
    DETECTED_IP=$(curl -s --connect-timeout 3 --max-time 5 --ipv4 https://api.ipify.org 2>/dev/null || curl -s --connect-timeout 3 --max-time 5 --ipv4 https://ifconfig.me 2>/dev/null)

    echo -e " Определен публичный IP сервера: ${YELLOW}${DETECTED_IP}${NC}"

    local CUSTOM_HOST
	echo -e " Введите доменное имя "
    read -r -p " или нажмите Enter, чтобы использовать IP: " CUSTOM_HOST

    if [ -n "$CUSTOM_HOST" ]; then
        local CLEAN_HOST
        CLEAN_HOST=$(echo "$CUSTOM_HOST" | tr -d ' ' | tr -d '"'\''\r\n')

        if [[ ! "$CLEAN_HOST" =~ ^[a-zA-Z0-9.-]+$ ]]; then
            echo -e " ${RED}Ошибка: Неверный формат доменного имени. Используем IP.${NC}"
            SERVER_IP="$DETECTED_IP"
        else
            echo -e " ${CYAN}Проверка DNS-записей для $CLEAN_HOST...${NC}"
            local RESOLVED_IP
            RESOLVED_IP=$(getent ahostsv4 "$CLEAN_HOST" | awk '{ print $1 }' | head -n 1)

            if [ -z "$RESOLVED_IP" ]; then
                echo -e " ${YELLOW}Внимание: Не удалось определить IP-адрес для домена $CLEAN_HOST.${NC}"
                local CONFIRM
                read -r -p " Всё равно использовать этот домен? (y/n): " CONFIRM
                if [[ ! "$CONFIRM" =~ ^[yY]$ ]]; then
                    SERVER_IP="$DETECTED_IP"
                else
                    SERVER_IP="$CLEAN_HOST"
                fi
            elif [ "$RESOLVED_IP" != "$DETECTED_IP" ]; then
                echo -e " ${YELLOW}Внимание: Домен резолвится в $RESOLVED_IP, но IP вашего сервера $DETECTED_IP.${NC}"
                local CONFIRM
                read -r -p " Всё равно использовать этот домен? (y/n): " CONFIRM
                if [[ ! "$CONFIRM" =~ ^[yY]$ ]]; then
                    SERVER_IP="$DETECTED_IP"
                else
                    SERVER_IP="$CLEAN_HOST"
                fi
            else
                echo -e " ${GREEN}Домен успешно проверен!${NC}"
                SERVER_IP="$CLEAN_HOST"
            fi
        fi
        echo -e " В конфигах клиентов будет указан адрес: ${GREEN}${SERVER_IP}${NC}"
    else
        SERVER_IP="$DETECTED_IP"
        echo -e " В конфигах клиентов будет указан адрес: ${GREEN}${SERVER_IP}${NC}"
    fi

    sleep 1

    while [ -z "$SERVER_IP" ]; do
        echo -e " ${YELLOW}Адрес не определен.${NC}"
        local MANUAL_IP
        read -r -p " Пожалуйста, введите IP или домен вручную: " MANUAL_IP
        MANUAL_IP=$(echo "$MANUAL_IP" | tr -d ' ' | tr -d '"'\''\r\n')
        if [[ "$MANUAL_IP" =~ ^[a-zA-Z0-9.-]+$ ]]; then
            SERVER_IP="$MANUAL_IP"
        else
            echo -e " ${RED}Ошибка: Неверный формат IP или домена!${NC}"
        fi
    done
}

get_free_udp_port() {
    local port
    while :; do
        port=$((RANDOM % 10000 + 20000))
        if ! ss -lun | grep -q -E ":$port(\s|$)"; then
            echo "$port"
            return 0
        fi
    done
}

check_file_permissions() {
    [ -d "$CONF_DIR" ] && chmod 700 "$CONF_DIR"
    [ -d "$WORKDIR" ] && chmod 700 "$WORKDIR"
    [ -d "$CLIENTS_DIR" ] && chmod 700 "$CLIENTS_DIR"
    [ -d "$BACKUP_DIR" ] && chmod 700 "$BACKUP_DIR"
    [ -f "$SETTINGS_CONF" ] && chmod 600 "$SETTINGS_CONF"
    [ -f "$WG_CONF" ] && chmod 600 "$WG_CONF"
}

get_number() {
    local prompt="$1"
    local default="$2"
    local var_name="$3"
    local input
    read -r -p "$prompt (текущее: $default): " input
    if [[ -z "$input" ]]; then
        printf -v "$var_name" '%s' "$default"
    elif [[ "$input" =~ ^[0-9]+$ ]]; then
        printf -v "$var_name" '%s' "$input"
    else
        echo -e "${YELLOW}Неверный ввод (ожидалось число). Используется: $default${NC}"
        printf -v "$var_name" '%s' "$default"
    fi
}

get_number_or_range() {
    local prompt="$1"
    local default="$2"
    local var_name="$3"
    local input
    read -r -p "$prompt (текущее: $default): " input
    if [[ -z "$input" ]]; then
        printf -v "$var_name" '%s' "$default"
    elif [[ "$input" =~ ^([0-9]+)(-([0-9]+))?$ ]]; then
        local r_min="${BASH_REMATCH[1]}"
        local r_max="${BASH_REMATCH[3]}"
        if [[ -n "$r_max" ]] && (( 10#$r_min > 10#$r_max )); then
            echo -e " ${YELLOW}Ошибка: начало диапазона ($r_min) больше конца ($r_max). Используется: $default${NC}"
            printf -v "$var_name" '%s' "$default"
        else
            printf -v "$var_name" '%s' "$input"
        fi
    else
        echo -e " ${YELLOW}Неверный формат. Используется: $default${NC}"
        printf -v "$var_name" '%s' "$default"
    fi
}

ensure_server_country() {
    local force="${1:-0}"
    load_settings 2>/dev/null || true
    if [ -n "${SERVER_COUNTRY:-}" ] && [ "$force" != "1" ]; then
        return 0
    fi
    # Skip live external Cloudflare query during unit tests unless explicitly forced
    if [ "${ANGUM_TESTING:-0}" = "1" ] && [ "$force" != "1" ] && [ -z "${ANGUM_CF_TRACE_URL:-}" ]; then
        return 0
    fi
    local c_py="${ANGUM_ROOT}/py/angum/country.py"
    [ -f "$c_py" ] || return 1
    local wan_if="" res="" cc="" cname=""
    wan_if=$(get_wan_interface 2>/dev/null || true)
    if [ -n "${ANGUM_CF_TRACE_URL:-}" ]; then
        res=$(python3 "$c_py" --trace-url "$ANGUM_CF_TRACE_URL" 2>/dev/null || true)
    else
        res=$(python3 "$c_py" ${wan_if:+--iface "$wan_if"} 2>/dev/null || true)
    fi
    if [[ "$res" == *"|"* ]]; then
        cc="${res%%|*}"
        cname="${res#*|}"
        if [ -n "$cname" ]; then
            SERVER_COUNTRY_CODE="$cc"
            SERVER_COUNTRY="$cname"
            save_settings 2>/dev/null || true
            return 0
        fi
    fi
    return 1
}

get_ip_country_code() {
    local ip="$1"
    [ -z "$ip" ] && { echo "??"; return 0; }
    local cc=""
    cc=$(curl -s --connect-timeout 2 --max-time 3 "http://ip-api.com/line/${ip}?fields=countryCode" 2>/dev/null | tr -d ' \t\r\n')
    if ! [[ "$cc" =~ ^[A-Z]{2}$ ]]; then
        cc=$(curl -s --connect-timeout 2 --max-time 3 "https://ipinfo.io/${ip}/country" 2>/dev/null | tr -d ' \t\r\n')
    fi
    [[ "$cc" =~ ^[A-Z]{2}$ ]] && echo "$cc" || echo "??"
}

load_settings() {
    SERVER_IP=""
    VPN_SUBNET="10.90"
    CLIENT_COUNTER="0"
    SERVER_PORT="51820"
    CLIENT_DNS="1.1.1.1, 1.0.0.1"
    HEADER_KEY=""
    RANDOM_TRAILERS="on"
    DISABLE_COOKIES="on"
    AWG_UDP_GRO="off"
    JC="4"; JMIN="10"; JMAX="50"
    S1="145"; S2="123"; S3="20"; S4="12"
    H1="1"; H2="2"; H3="3"; H4="4"
    CONTENT_PADDING="10-100"
    PERSISTENT_KEEPALIVE="20-30"
    I1=""; I2=""; I3=""; I4=""; I5=""
    REKEY_AFTER_TIME="100-120"
    REKEY_TIMEOUT="3-7"
    REJECT_AFTER_TIME="150-180"
    KEEPALIVE_TIMEOUT="5-15"
    MAX_HANDSHAKE_ATTEMPTS="15-20"
    PSIPHON_COUNTRY="CZ"
    OPERA_COUNTRY="EU"
    TORRENT_BLOCK="on"
    ACTIVE_EXTWG1_CFG=""
    ACTIVE_EXTWG2_CFG=""
    WARP_ENABLED="off"
    NAIVE_ENABLED="off"
    NAIVE_DOMAIN=""
    NAIVE_PORT="443"
    NAIVE_PROBE_HOST=""
    NAIVE_DECOY_MODE="builtin"
    NAIVE_DECOY_SRC=""
    OPENFLUX_ENABLED="off"
    OPENFLUX_TRANSPORT="yandex"
    OPENFLUX_URL=""
    OPENFLUX_ONEME_TOKEN=""
    OPENFLUX_ONEME_UID=""
    OPENFLUX_COOKIES_FILE=""
    OPENFLUX_ROUTE_MODE="skuid"
    SB_TUN_STACK="system"
    SB_SITES_PRESETS="google,youtube,ai,apple,spotify,telegram,geoblock"
    SB_URLTEST_INTERVAL="60s"
    SB_URLTEST_TOLERANCE="100"
    SB_MAIN_POOL=""
    SB_SITES_POOL=""
    NODE_ROLE="standalone"
    NODE_ID=""
    NODE_LABEL=""
    SERVER_COUNTRY=""
    SERVER_COUNTRY_CODE=""
    ANGUM_LOCAL_QUOTA_ENFORCE="on"
    XRAY_ENABLED="off"
    XRAY_DOMAIN=""
    XRAY_CDN_DOMAIN=""
    XRAY_PATH=""
    XRAY_CDN_PATH=""
    XRAY_ORIGIN_KEY=""
    XRAY_MODE="packet-up"
    XRAY_XMUX="on"
    XRAY_FP="chrome"
    WATCHDOG_INTERVAL_MIN="2"
    SHARING_GUARD="on"
    SHARING_MAX_IPS="3"
    SHARING_PAUSE_MIN="15"

    [ ! -f "$SETTINGS_CONF" ] && return 1

local line key val
  while IFS= read -r line || [ -n "$line" ]; do
      [[ -z "$line" || "$line" =~ ^[[:space:]]*# || "$line" != *=* ]] && continue
      key="${line%%=*}"
      val="${line#*=}"
      key="${key//[[:space:]]/}"
      val="${val%$'\r'}"
      val="${val#\"}"
      val="${val%\"}"
      case "$key" in
          SERVER_IP|VPN_SUBNET|CLIENT_COUNTER|SERVER_PORT|CLIENT_DNS|HEADER_KEY|\
          RANDOM_TRAILERS|DISABLE_COOKIES|AWG_UDP_GRO|JC|JMIN|JMAX|S1|S2|S3|S4|H1|H2|H3|H4|\
          CONTENT_PADDING|PERSISTENT_KEEPALIVE|I1|I2|I3|I4|I5|\
          REKEY_AFTER_TIME|REKEY_TIMEOUT|REJECT_AFTER_TIME|KEEPALIVE_TIMEOUT|MAX_HANDSHAKE_ATTEMPTS|\
          PSIPHON_COUNTRY|OPERA_COUNTRY|TORRENT_BLOCK|ACTIVE_EXTWG1_CFG|ACTIVE_EXTWG2_CFG|WARP_ENABLED|\
          NAIVE_ENABLED|NAIVE_DOMAIN|NAIVE_PORT|NAIVE_PROBE_HOST|NAIVE_DECOY_MODE|NAIVE_DECOY_SRC|\
          OPENFLUX_ENABLED|OPENFLUX_TRANSPORT|OPENFLUX_URL|OPENFLUX_ONEME_TOKEN|OPENFLUX_ONEME_UID|OPENFLUX_COOKIES_FILE|OPENFLUX_ROUTE_MODE|\
          SB_TUN_STACK|SB_SITES_PRESETS|SB_URLTEST_INTERVAL|SB_URLTEST_TOLERANCE|SB_MAIN_POOL|SB_SITES_POOL|\
          NODE_ROLE|NODE_ID|NODE_LABEL|SERVER_COUNTRY|SERVER_COUNTRY_CODE|ANGUM_LOCAL_QUOTA_ENFORCE|\
          XRAY_ENABLED|XRAY_DOMAIN|XRAY_CDN_DOMAIN|XRAY_PATH|XRAY_CDN_PATH|XRAY_ORIGIN_KEY|XRAY_MODE|XRAY_XMUX|XRAY_FP|WATCHDOG_INTERVAL_MIN|SHARING_GUARD|SHARING_MAX_IPS|SHARING_PAUSE_MIN)
              if [ -n "$val" ] || [[ "$key" =~ ^(SERVER_IP|HEADER_KEY|I[1-5]|ACTIVE_EXTWG1_CFG|ACTIVE_EXTWG2_CFG|NAIVE_DOMAIN|NAIVE_PROBE_HOST|NAIVE_DECOY_SRC|OPENFLUX_URL|OPENFLUX_ONEME_TOKEN|OPENFLUX_ONEME_UID|OPENFLUX_COOKIES_FILE|SB_SITES_PRESETS|SB_MAIN_POOL|SB_SITES_POOL|NODE_ID|NODE_LABEL|XRAY_DOMAIN|XRAY_CDN_DOMAIN|XRAY_PATH|XRAY_CDN_PATH|XRAY_ORIGIN_KEY)$ ]]; then
                  printf -v "$key" '%s' "$val"
              fi
              ;;
      esac
  done < "$SETTINGS_CONF"

  if [[ "$HEADER_KEY" =~ ^[A-Za-z0-9+/]{43}$ ]]; then
      HEADER_KEY="${HEADER_KEY}="
      sed -i -E "s|^HEADER_KEY=[A-Za-z0-9+/]{43}$|HEADER_KEY=${HEADER_KEY}|" "$SETTINGS_CONF" 2>/dev/null || true
  fi
  if [ -f "$WG_CONF" ] && grep -qE "^[[:space:]]*HeaderProtectionKey[[:space:]]*=[[:space:]]*[A-Za-z0-9+/]{43}[[:space:]]*$" "$WG_CONF" 2>/dev/null; then
      sed -i -E "s|^([[:space:]]*HeaderProtectionKey[[:space:]]*=[[:space:]]*[A-Za-z0-9+/]{43})[[:space:]]*$|\1=|" "$WG_CONF" 2>/dev/null || true
  fi

  local int_num="${SB_URLTEST_INTERVAL%s}"
  if ! [[ "$int_num" =~ ^[0-9]+$ ]] || (( 10#$int_num < 15 )); then
      SB_URLTEST_INTERVAL="60s"
  fi
  if ! [[ "${SB_URLTEST_TOLERANCE:-}" =~ ^[0-9]+$ ]]; then
      SB_URLTEST_TOLERANCE="100"
  fi

  if [[ "$VPN_SUBNET" =~ ^([0-9]+\.[0-9]+)\.0$ ]]; then
      VPN_SUBNET="${BASH_REMATCH[1]}"
  fi
  [[ ! "$VPN_SUBNET" =~ ^[0-9]+\.[0-9]+$ ]] && VPN_SUBNET="10.90"
  return 0
}

save_settings() {
    write_atomic "$SETTINGS_CONF" 600 <<EOF
SERVER_IP=$SERVER_IP
VPN_SUBNET=$VPN_SUBNET
CLIENT_COUNTER=${CLIENT_COUNTER:-0}
SERVER_PORT=$SERVER_PORT
CLIENT_DNS="$CLIENT_DNS"
HEADER_KEY=$HEADER_KEY
RANDOM_TRAILERS=$RANDOM_TRAILERS
DISABLE_COOKIES=$DISABLE_COOKIES
AWG_UDP_GRO="${AWG_UDP_GRO:-off}"
JC=$JC
JMIN=$JMIN
JMAX=$JMAX
S1=$S1
S2=$S2
S3=$S3
S4=$S4
H1="$H1"
H2="$H2"
H3="$H3"
H4="$H4"
CONTENT_PADDING="$CONTENT_PADDING"
PERSISTENT_KEEPALIVE="$PERSISTENT_KEEPALIVE"
I1="$I1"
I2="$I2"
I3="$I3"
I4="$I4"
I5="$I5"
REKEY_AFTER_TIME="$REKEY_AFTER_TIME"
REKEY_TIMEOUT="$REKEY_TIMEOUT"
REJECT_AFTER_TIME="$REJECT_AFTER_TIME"
KEEPALIVE_TIMEOUT="$KEEPALIVE_TIMEOUT"
MAX_HANDSHAKE_ATTEMPTS="$MAX_HANDSHAKE_ATTEMPTS"
PSIPHON_COUNTRY="${PSIPHON_COUNTRY:-CZ}"
OPERA_COUNTRY="${OPERA_COUNTRY:-EU}"
TORRENT_BLOCK="${TORRENT_BLOCK:-on}"
ACTIVE_EXTWG1_CFG="${ACTIVE_EXTWG1_CFG:-}"
ACTIVE_EXTWG2_CFG="${ACTIVE_EXTWG2_CFG:-}"
WARP_ENABLED="${WARP_ENABLED:-off}"
NAIVE_ENABLED="${NAIVE_ENABLED:-off}"
NAIVE_DOMAIN="${NAIVE_DOMAIN:-}"
NAIVE_PORT="${NAIVE_PORT:-443}"
NAIVE_PROBE_HOST="${NAIVE_PROBE_HOST:-}"
NAIVE_DECOY_MODE="${NAIVE_DECOY_MODE:-builtin}"
NAIVE_DECOY_SRC="${NAIVE_DECOY_SRC:-}"
SB_TUN_STACK="${SB_TUN_STACK:-system}"
SB_SITES_PRESETS="${SB_SITES_PRESETS:-google,youtube,ai,apple,spotify,telegram,geoblock}"
SB_URLTEST_INTERVAL="${SB_URLTEST_INTERVAL:-60s}"
SB_URLTEST_TOLERANCE="${SB_URLTEST_TOLERANCE:-100}"
SB_MAIN_POOL="${SB_MAIN_POOL:-}"
SB_SITES_POOL="${SB_SITES_POOL:-}"
OPENFLUX_ENABLED="${OPENFLUX_ENABLED:-off}"
OPENFLUX_TRANSPORT="${OPENFLUX_TRANSPORT:-yandex}"
OPENFLUX_URL="${OPENFLUX_URL:-}"
OPENFLUX_ONEME_TOKEN="${OPENFLUX_ONEME_TOKEN:-}"
OPENFLUX_ONEME_UID="${OPENFLUX_ONEME_UID:-}"
OPENFLUX_COOKIES_FILE="${OPENFLUX_COOKIES_FILE:-}"
OPENFLUX_ROUTE_MODE="${OPENFLUX_ROUTE_MODE:-skuid}"
NODE_ROLE="${NODE_ROLE:-standalone}"
NODE_ID="${NODE_ID:-}"
NODE_LABEL="${NODE_LABEL:-}"
SERVER_COUNTRY="${SERVER_COUNTRY:-}"
SERVER_COUNTRY_CODE="${SERVER_COUNTRY_CODE:-}"
ANGUM_LOCAL_QUOTA_ENFORCE="${ANGUM_LOCAL_QUOTA_ENFORCE:-on}"
XRAY_ENABLED="${XRAY_ENABLED:-off}"
XRAY_DOMAIN="${XRAY_DOMAIN:-}"
XRAY_CDN_DOMAIN="${XRAY_CDN_DOMAIN:-}"
XRAY_PATH="${XRAY_PATH:-}"
XRAY_CDN_PATH="${XRAY_CDN_PATH:-}"
XRAY_ORIGIN_KEY="${XRAY_ORIGIN_KEY:-}"
XRAY_MODE="${XRAY_MODE:-packet-up}"
XRAY_XMUX="${XRAY_XMUX:-on}"
XRAY_FP="${XRAY_FP:-chrome}"
WATCHDOG_INTERVAL_MIN="${WATCHDOG_INTERVAL_MIN:-2}"
SHARING_GUARD="${SHARING_GUARD:-on}"
SHARING_MAX_IPS="${SHARING_MAX_IPS:-3}"
SHARING_PAUSE_MIN="${SHARING_PAUSE_MIN:-15}"
EOF
}

ensure_base_deps_for_standalone() {
    apt_safe update -q >> "$LOG_FILE" 2>&1 || true
    apt_safe install -y curl gpg ca-certificates qrencode nftables iproute2 iputils-ping python3 gawk tar xz-utils psmisc lsof ethtool ufw >> "$LOG_FILE" 2>&1 || return 1
    apply_sysctl_tuning
    _vps_apply_base_system_hardening
    if command -v ufw >/dev/null 2>&1; then
        _ensure_ufw_ssh_ports_allowed
        ufw --force enable >> "$LOG_FILE" 2>&1 || true
    fi
}

initial_install_wizard() {
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Мастер установки сервера"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Выберите компоненты для установки:"
	echo -e " ${YELLOW}1.${NC} Установить AmneziaWG 3.1 + NaiveProxy(Nginx)"
    echo -e " ${YELLOW}2.${NC} Только AmneziaWG 3.1"
    echo -e " ${YELLOW}3.${NC} Только NaiveProxy + сайт-заглушка Nginx"
    echo -e " ${YELLOW}0.${NC} Отмена"
    echo -e "${CYAN}=========================================================${NC}"
    local inst_choice
    read -r -p " Ваш выбор (0-3): " inst_choice
    case "${inst_choice:-0}" in
	    1)
            CHAINED_INSTALL=1 install_server_awg || return 1
            echo -e "\n${CYAN} NaiveProxy установка...${NC}"
            sleep 1
            install_naive_server
            ;;
        2)
            install_server_awg
            ;;
        3)
            echo -e " Подготовка базового окружения для NaiveProxy..."
            ensure_base_deps_for_standalone || return 1
            install_naive_server
            ;;
        *)
            return 0
            ;;
    esac
}

set_resource_version() {
    local key="$1"
    local val="$2"
    mkdir -p "$WORKDIR"
    touch "$VERSIONS_CONF"
    chmod 600 "$VERSIONS_CONF"
    if grep -q "^${key}=" "$VERSIONS_CONF" 2>/dev/null; then
        sed -i "s|^${key}=.*|${key}=${val}|" "$VERSIONS_CONF"
    else
        echo "${key}=${val}" >> "$VERSIONS_CONF"
    fi
}

get_resource_version() {
    local key="$1"
    local default="${2:-Неизвестно}"
    if [ -f "$VERSIONS_CONF" ] && grep -q "^${key}=" "$VERSIONS_CONF" 2>/dev/null; then
        grep "^${key}=" "$VERSIONS_CONF" | head -n1 | cut -d'=' -f2-
    else
        echo "$default"
    fi
}

_pad_right() {
    local s="$1" w="$2" len
    len=${#s}
    if (( len < w )); then
        printf '%s%*s' "$s" $(( w - len )) ""
    else
        printf '%s' "${s:0:$w}"
    fi
}

get_remote_git_sha() {
    local repo_url="$1"
    git ls-remote "$repo_url" HEAD 2>/dev/null | awk '{print substr($1,1,7)}' | head -n1
}

get_remote_github_tag() {
    local repo="$1"
    local eff_url tag=""
    eff_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 3 --max-time 5 "https://github.com/${repo}/releases/latest" 2>/dev/null || true)
    if [[ "$eff_url" == *"/tag/"* ]]; then
        tag="${eff_url##*/tag/}"
        tag="${tag%%[?#]*}"
    fi
    if [ -z "$tag" ]; then
        tag=$(git ls-remote --tags --refs "https://github.com/${repo}.git" 2>/dev/null \
            | awk -F'/' '{print $NF}' \
            | grep -viE '(alpha|beta|rc|pre|dev)' \
            | sort -V | tail -n1)
    fi
    echo "$tag"
}

get_latest_angum_release_tag() {
    if [[ -z "${ANGUM_REPO:-}" || "$ANGUM_REPO" == *"YOUR_GITHUB_USER"* ]]; then
        return 1
    fi
    local eff_url tag=""
    # Метод 1: HTTP-редирект /releases/latest (без лимита GitHub API 60 req/h)
    eff_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 6 --max-time 10 \
        "https://github.com/${ANGUM_REPO}/releases/latest" 2>/dev/null || true)
    if [[ "$eff_url" =~ /releases/tag/(v?[0-9]+\.[0-9]+\.[0-9]+[^/?#]*) ]]; then
        tag="${BASH_REMATCH[1]}"
    fi
    # Метод 2: резервный через GitHub API
    if [ -z "$tag" ]; then
        tag=$(get_remote_github_tag "$ANGUM_REPO")
    fi
    [ -n "$tag" ] && echo "$tag"
}

get_angum_previous_release() {
    [ -d "$ANGUM_RELEASES_DIR" ] || return 1
    local cur_name=""
    if [ -L "$ANGUM_CURRENT_LINK" ]; then
        cur_name=$(basename "$(readlink -f "$ANGUM_CURRENT_LINK" 2>/dev/null || true)")
    fi
    local d name
    while IFS= read -r name; do
        [ -z "$name" ] && continue
        [ "$name" = "$cur_name" ] && continue
        if [ -f "$ANGUM_RELEASES_DIR/$name/angum.sh" ]; then
            echo "$name"
            return 0
        fi
    done < <(find "$ANGUM_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' 2>/dev/null | sort -rn | awk '{print $2}')
    return 1
}

check_angum_update() {
    if [[ -z "${ANGUM_REPO:-}" || "$ANGUM_REPO" == *"YOUR_GITHUB_USER"* ]]; then
        echo -e " ${YELLOW}Репозиторий GitHub (ANGUM_REPO) еще не настроен.${NC}"
        echo -e " Укажите ваш репозиторий в ${CYAN}lib/core.sh${NC} или в ${CYAN}/etc/angum-repo.conf${NC}."
        return 1
    fi
    local latest
    latest=$(get_latest_angum_release_tag)
    if [ -z "$latest" ]; then
        echo -e " ${RED}Не удалось получить информацию о релизах github.com/${ANGUM_REPO}.${NC}"
        return 1
    fi
    echo -e " Текущая версия Angum: ${YELLOW}${ANGUM_VERSION}${NC}"
    echo -e " Последний релиз:      ${GREEN}${latest}${NC} (${ANGUM_REPO})"
    if [ "$ANGUM_VERSION" = "$latest" ]; then
        echo -e " ${GREEN}У вас установлена актуальная версия!${NC}"
        return 0
    else
        echo -e " ${YELLOW}Доступно обновление! Запустите: angum --self-update${NC}"
        return 0
    fi
}

_angum_reexec_after_update() {
    # Освобождаем lock-дескриптор и temp-папку перед exec, чтобы новый процесс без проблем взял flock
    [ -n "${SESSION_TMP:-}" ] && rm -rf "$SESSION_TMP" 2>/dev/null || true
    trap '' EXIT INT TERM
    exec 200>&- 2>/dev/null || true
    exec "$SHORTCUT_BIN"
}

_restart_bot_after_update() {
    systemctl is-active --quiet angum-bot.service 2>/dev/null || return 0
    if grep -q "angum-bot.service" /proc/self/cgroup 2>/dev/null; then
        if command -v systemd-run >/dev/null 2>&1; then
            systemd-run --quiet --no-block --on-active=2s systemctl restart angum-bot.service >/dev/null 2>&1 && return 0
        fi
        nohup bash -c 'sleep 2; systemctl restart angum-bot.service' >/dev/null 2>&1 </dev/null &
        return 0
    fi
    systemctl restart angum-bot.service >/dev/null 2>&1 || true
    return 0
}

self_update_angum() {
    local requested_tag="${1:-}"
    local call_mode="${2:-cli}" # cli | menu

    if [[ -z "${ANGUM_REPO:-}" || "$ANGUM_REPO" == *"YOUR_GITHUB_USER"* ]]; then
        echo -e " ${RED}Ошибка: не задан GitHub-репозиторий ANGUM_REPO (сейчас: '${ANGUM_REPO:-}').${NC}"
        echo -e " ${YELLOW}Замените YOUR_GITHUB_USER/angum на ваш репозиторий или создайте /etc/angum-repo.conf:${NC}"
        echo -e "   echo 'ANGUM_REPO=\"ваш_ник/angum\"' > /etc/angum-repo.conf"
        return 1
    fi

    local target_tag="$requested_tag"
    if [ -z "$target_tag" ]; then
        echo -e " ${CYAN}Проверка последнего релиза на github.com/${ANGUM_REPO}...${NC}"
        target_tag=$(get_latest_angum_release_tag)
    fi

    if [ -z "$target_tag" ]; then
        echo -e " ${RED}Ошибка: не удалось определить версию релиза на GitHub!${NC}"
        return 1
    fi

    if [ "$target_tag" = "$ANGUM_VERSION" ] && [ -z "$requested_tag" ]; then
        echo -e " ${GREEN}Angum уже актуален (${ANGUM_VERSION}).${NC}"
        return 1
    fi

    local dl_base="${ANGUM_DOWNLOAD_BASE:-https://github.com/${ANGUM_REPO}/releases/download/${target_tag}}"
    local archive_name="angum-${target_tag}.tar.gz"
    local tmp_upd_dir
    tmp_upd_dir=$(mktemp -d "${SESSION_TMP:-/tmp}/angum-selfupd.XXXXXX") || return 1

    echo -e " ${CYAN}Загрузка релиза ${YELLOW}${target_tag}${CYAN} (${archive_name})...${NC}"
    if ! curl -fsSL --connect-timeout 10 --max-time 90 "${dl_base}/${archive_name}" -o "${tmp_upd_dir}/${archive_name}"; then
        echo -e " ${RED}Ошибка загрузки ${dl_base}/${archive_name}!${NC}"
        rm -rf "$tmp_upd_dir"
        return 1
    fi

    local sha_verified=0
    if curl -fsSL --connect-timeout 8 --max-time 20 "${dl_base}/SHA256SUMS" -o "${tmp_upd_dir}/SHA256SUMS" 2>/dev/null; then
        local expected_sha actual_sha
        expected_sha=$(awk -v f="$archive_name" '$2 == f || $2 == ("*" f) {print $1; exit}' "${tmp_upd_dir}/SHA256SUMS")
        if [ -n "$expected_sha" ]; then
            actual_sha=$(sha256sum "${tmp_upd_dir}/${archive_name}" | awk '{print $1}')
            if [ "$actual_sha" != "$expected_sha" ]; then
                echo -e " ${RED}[SECURITY] Контрольная сумма SHA-256 архива ${archive_name} НЕ СОВПАЛА!${NC}"
                echo -e "   Ожидалось: ${expected_sha}"
                echo -e "   Получено:  ${actual_sha}"
                rm -rf "$tmp_upd_dir"
                return 1
            fi
            sha_verified=1
            echo -e " ${GREEN}[OK]${NC}   Контрольная сумма SHA-256 подтверждена"
        fi
    fi
    if [ "$sha_verified" -ne 1 ]; then
        if [ "${ANGUM_ALLOW_UNVERIFIED:-0}" = "1" ]; then
            echo -e " ${YELLOW}[WARN]${NC} SHA256SUMS недоступен — продолжено по ANGUM_ALLOW_UNVERIFIED=1"
        else
            echo -e " ${RED}[SECURITY] Файл SHA256SUMS отсутствует или не содержит хэш для ${archive_name} — обновление отменено!${NC}"
            echo -e " ${YELLOW}Для принудительного обхода задайте ANGUM_ALLOW_UNVERIFIED=1.${NC}"
            rm -rf "$tmp_upd_dir"
            return 1
        fi
    fi

    if ! _is_safe_tar_archive "${tmp_upd_dir}/${archive_name}" "strict"; then
        echo -e " ${RED}[SECURITY] Архив поврежден или содержит небезопасные пути (Path Traversal)!${NC}"
        rm -rf "$tmp_upd_dir"
        return 1
    fi

    local stage_rel="${tmp_upd_dir}/stage"
    mkdir -p "$stage_rel"
    if ! tar -xzf "${tmp_upd_dir}/${archive_name}" -C "$stage_rel" --no-same-owner 2>/dev/null; then
        echo -e " ${RED}Ошибка распаковки архива ${archive_name}!${NC}"
        rm -rf "$tmp_upd_dir"
        return 1
    fi

    # Поддержка как плоского архива (angum.sh в корне), так и архива с одной корневой папкой
    local rel_src="$stage_rel"
    if [ ! -f "$rel_src/angum.sh" ]; then
        local found_entry
        found_entry=$(find "$stage_rel" -maxdepth 2 -name "angum.sh" | head -n 1)
        [ -n "$found_entry" ] && rel_src="$(dirname "$found_entry")"
    fi

    if [ ! -f "$rel_src/angum.sh" ] || [ ! -d "$rel_src/lib" ]; then
        echo -e " ${RED}Ошибка: архив не содержит модульной структуры Angum (angum.sh + lib/)!${NC}"
        rm -rf "$tmp_upd_dir"
        return 1
    fi

    # Префлайт нового релиза перед переключением (Bash + Python + модульная загрузка)
    local f_sh f_py
    for f_sh in "$rel_src/angum.sh" "$rel_src"/lib/*.sh; do
        [ -f "$f_sh" ] || continue
        if ! bash -n "$f_sh" 2>/dev/null; then
            echo -e " ${RED}Ошибка синтаксиса Bash в новом релизе: $(basename "$f_sh") — обновление отменено!${NC}"
            rm -rf "$tmp_upd_dir"
            return 1
        fi
    done
    for f_py in "$rel_src"/py/*.py "$rel_src"/py/angum/*.py; do
        [ -f "$f_py" ] || continue
        if ! python3 -m py_compile "$f_py" 2>/dev/null; then
            echo -e " ${RED}Ошибка синтаксиса Python в новом релизе: $(basename "$f_py") — обновление отменено!${NC}"
            rm -rf "$tmp_upd_dir"
            return 1
        fi
    done
    find "$rel_src" -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true

    if ! bash -c 'ANGUM_TESTING=1 source "$1"' _ "$rel_src/angum.sh" >/dev/null 2>&1; then
        echo -e " ${RED}Smoke-тест загрузки нового релиза не пройден — обновление отменено!${NC}"
        rm -rf "$tmp_upd_dir"
        return 1
    fi

    # 1. Baseline & Snapshot ДО переключения (для Health Gate и автоотката)
    local prev_rel_dir="" pre_score="" snap_dir=""
    prev_rel_dir=$(readlink -f "$ANGUM_CURRENT_LINK" 2>/dev/null || true)
    local active_svcs_before=() _svc_chk
    if [ "${ANGUM_TESTING:-0}" != "1" ]; then
        snap_dir="/run/angum-preupd-snap.$$"
        mkdir -p "$snap_dir" && chmod 700 "$snap_dir"
        for _svc_chk in awg-quick@wg0 angum-naive.service angum-xray.service angum-singbox.service nginx.service angum-bot.service; do
            if systemctl is-active --quiet "$_svc_chk" 2>/dev/null; then
                active_svcs_before+=("$_svc_chk")
            fi
        done
        [ -f "$NAIVE_CADDYFILE" ] && cp -f "$NAIVE_CADDYFILE" "$snap_dir/Caddyfile" 2>/dev/null || true
        [ -f "$XRAY_CONF" ]       && cp -f "$XRAY_CONF" "$snap_dir/xray.json" 2>/dev/null || true
        [ -f "$SINGBOX_CONF" ]    && cp -f "$SINGBOX_CONF" "$snap_dir/singbox.json" 2>/dev/null || true
        [ -f "$SETTINGS_CONF" ]   && cp -f "$SETTINGS_CONF" "$snap_dir/settings.conf" 2>/dev/null || true
        [ -f "$NAIVE_SVC" ]       && cp -f "$NAIVE_SVC" "$snap_dir/angum-naive.service" 2>/dev/null || true
        [ -f "$XRAY_SVC" ]        && cp -f "$XRAY_SVC" "$snap_dir/angum-xray.service" 2>/dev/null || true
        if [ -f "${ANGUM_ROOT}/py/angum/healthcheck.py" ]; then
            pre_score=$(run_health_check_py "deep" "json" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("score",""))' 2>/dev/null || true)
        fi
    fi

    mkdir -p "$ANGUM_RELEASES_DIR" && chmod 755 "$ANGUM_INSTALL_BASE" "$ANGUM_RELEASES_DIR"
    local final_rel_dir="${ANGUM_RELEASES_DIR}/${target_tag}"
    rm -rf "$final_rel_dir"
    mv "$rel_src" "$final_rel_dir"
    chmod 755 "$final_rel_dir" "$final_rel_dir/angum.sh"
    [ -d "$final_rel_dir/py" ] && chmod 700 "$final_rel_dir"/py/*.py 2>/dev/null || true
    [ -d "$final_rel_dir/py/angum" ] && chmod 755 "$final_rel_dir/py/angum" && chmod 644 "$final_rel_dir"/py/angum/*.py 2>/dev/null || true

    # 2. Атомарное переключение симлинков current и /usr/local/bin/angum
    ln -sfn "$final_rel_dir" "${ANGUM_CURRENT_LINK}.tmp.$$"
    mv -Tf "${ANGUM_CURRENT_LINK}.tmp.$$" "$ANGUM_CURRENT_LINK"
    ln -sfn "${ANGUM_CURRENT_LINK}/angum.sh" "$SHORTCUT_BIN"

    if [ -d "$WORKDIR" ]; then
        [ -f "${final_rel_dir}/py/vpn_gen.py" ] && cp -f "${final_rel_dir}/py/vpn_gen.py" "$WORKDIR/vpn_gen.py" && chmod 700 "$WORKDIR/vpn_gen.py"
        [ -f "${final_rel_dir}/py/decoy_personalize.py" ] && cp -f "${final_rel_dir}/py/decoy_personalize.py" "$WORKDIR/decoy_personalize.py" && chmod 700 "$WORKDIR/decoy_personalize.py"
    fi

    # 3. Контролируемые миграции --post-update (ANGUM_LOCK_HELD=1 устраняет deadlock блокировки!)
    local mig_summary="" post_score="" failed_after=()
    if [ "${ANGUM_TESTING:-0}" != "1" ] && [ -x "$SHORTCUT_BIN" ]; then
        echo -e " ${CYAN}Применение миграций конфигурации и служб (--post-update)...${NC}"
        mig_summary=$(ANGUM_LOCK_HELD=1 "$SHORTCUT_BIN" --post-update 2>&1 || true)
        if [ -n "$mig_summary" ]; then
            echo "$mig_summary" | sed 's/^/   /'
        fi

        # 4. Health Gate: проверяем, что все ранее активные службы живы после миграций
        sleep 1
        for _svc_chk in "${active_svcs_before[@]}"; do
            if ! systemctl is-active --quiet "$_svc_chk" 2>/dev/null; then
                failed_after+=("$_svc_chk")
            elif [ "$_svc_chk" = "angum-naive.service" ] && ! ss -tln 2>/dev/null | grep -qE ":${NAIVE_PORT:-443}([[:space:]]|$)"; then
                failed_after+=("angum-naive(:${NAIVE_PORT:-443})")
            elif [ "$_svc_chk" = "angum-singbox.service" ] && ! ss -tln 2>/dev/null | grep -qE ":10880([[:space:]]|$)"; then
                failed_after+=("angum-singbox(:10880)")
            fi
        done

        local _post_hc_json=""
        _post_hc_json=$(ANGUM_LOCK_HELD=1 "$SHORTCUT_BIN" --health-json 2>/dev/null || true)
        if [ -n "$_post_hc_json" ] && printf '%s\n' "${active_svcs_before[@]}" | grep -qx "angum-naive.service"; then
            local _nv_e2e_fail=""
            _nv_e2e_fail=$(python3 - "$_post_hc_json" << 'PY_HG_NV' 2>/dev/null || true
import json, sys
d = json.loads(sys.argv[1])
bad = []
for l in d.get("layers", []):
    if l.get("id") == "protocols":
        for c in l.get("checks", []):
            if c.get("id") in ("e2e_naive_connect", "e2e_naive_tls") and c.get("status") == "fail":
                bad.append(c["id"])
print(",".join(bad))
PY_HG_NV
            )
            [ -n "$_nv_e2e_fail" ] && failed_after+=("naive_e2e(${_nv_e2e_fail})")
        fi

        if [ ${#failed_after[@]} -gt 0 ] && [ -n "$prev_rel_dir" ] && [ -f "$prev_rel_dir/angum.sh" ]; then
            local fail_str
            fail_str=$(IFS=', '; echo "${failed_after[*]}")
            echo -e " ${RED}[HEALTH GATE] После обновления упали службы: ${fail_str}! Выполняется автооткат...${NC}"
            ln -sfn "$prev_rel_dir" "${ANGUM_CURRENT_LINK}.tmp.$$"
            mv -Tf "${ANGUM_CURRENT_LINK}.tmp.$$" "$ANGUM_CURRENT_LINK"
            ln -sfn "${ANGUM_CURRENT_LINK}/angum.sh" "$SHORTCUT_BIN"
            if [ -d "$snap_dir" ]; then
                [ -f "$snap_dir/Caddyfile" ]           && cp -f "$snap_dir/Caddyfile" "$NAIVE_CADDYFILE" 2>/dev/null || true
                [ -f "$snap_dir/xray.json" ]           && cp -f "$snap_dir/xray.json" "$XRAY_CONF" 2>/dev/null || true
                [ -f "$snap_dir/singbox.json" ]        && cp -f "$snap_dir/singbox.json" "$SINGBOX_CONF" 2>/dev/null || true
                [ -f "$snap_dir/settings.conf" ]       && cp -f "$snap_dir/settings.conf" "$SETTINGS_CONF" 2>/dev/null || true
                [ -f "$snap_dir/angum-naive.service" ] && cp -f "$snap_dir/angum-naive.service" "$NAIVE_SVC" 2>/dev/null || true
                [ -f "$snap_dir/angum-xray.service" ]  && cp -f "$snap_dir/angum-xray.service" "$XRAY_SVC" 2>/dev/null || true
                systemctl daemon-reload >/dev/null 2>&1 || true
            fi
            for _svc_chk in "${active_svcs_before[@]}"; do
                systemctl restart "$_svc_chk" >/dev/null 2>&1 || true
            done
            rm -rf "$tmp_upd_dir" "$snap_dir"
            _angum_emit_event "angum_update_rollback" "$target_tag" "failed:${fail_str}"
            echo -e " ${YELLOW}Автооткат завершён: восстановлена версия $(basename "$prev_rel_dir").${NC}"
            return 1
        fi

        post_score=$(printf '%s' "${_post_hc_json:-}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("score",""))' 2>/dev/null || true)
    fi

    # Храним 2 последних релиза (текущий + предыдущий для мгновенного отката)
    local cur_real d_rel d_real kept=0
    cur_real=$(readlink -f "$ANGUM_CURRENT_LINK" 2>/dev/null || true)
    while IFS= read -r d_rel; do
        [ -z "$d_rel" ] && continue
        d_real=$(readlink -f "$ANGUM_RELEASES_DIR/$d_rel" 2>/dev/null || true)
        if [ "$d_real" = "$cur_real" ]; then
            continue
        fi
        ((kept++))
        if (( kept > 1 )); then
            rm -rf "$ANGUM_RELEASES_DIR/$d_rel" 2>/dev/null || true
        fi
    done < <(find "$ANGUM_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' 2>/dev/null | sort -rn | awk '{print $2}')

    rm -rf "$tmp_upd_dir" ${snap_dir:+"$snap_dir"}

    local ev_det="from:${ANGUM_VERSION}"
    if [ -n "$pre_score" ] && [ -n "$post_score" ]; then
        ev_det+="|score:${pre_score}->${post_score}"
    elif [ -n "$post_score" ]; then
        ev_det+="|score:${post_score}"
    fi
    local mig_one=""
    [ -n "$mig_summary" ] && mig_one=$(echo "$mig_summary" | grep -oE '\[OK\][^|]+' | tr '\n' ',' | sed 's/,$//' | cut -c1-140)
    [ -n "$mig_one" ] && ev_det+="|mig:${mig_one}"

    _angum_emit_event "angum_updated" "$target_tag" "$ev_det"
    _restart_bot_after_update
    echo -e " ${GREEN}Angum успешно обновлён: ${YELLOW}${ANGUM_VERSION}${GREEN} -> ${YELLOW}${target_tag}${NC}"
    if [ -n "$pre_score" ] && [ -n "$post_score" ]; then
        echo -e " ${CYAN}Здоровье сервера: ${YELLOW}${pre_score}/100${CYAN} -> ${GREEN}${post_score}/100${NC}"
    fi
    if [ "${NAIVE_DECOY_MODE:-builtin}" = "builtin" ] && [ -f "$NAIVE_CADDYFILE" ]; then
        echo -e " ${CYAN}Подсказка: встроенная заглушка в релизе обновлена.${NC}"
        echo -e " ${CYAN}Для применения новой заглушки откройте NaiveProxy -> Настройка сайта-заглушки -> п. 1.${NC}"
    fi
    return 0
}

rollback_angum() {
    local call_mode="${1:-cli}"
    local prev_rel
    prev_rel=$(get_angum_previous_release 2>/dev/null || true)
    if [ -z "$prev_rel" ] || [ ! -f "$ANGUM_RELEASES_DIR/$prev_rel/angum.sh" ]; then
        echo -e " ${YELLOW}Предыдущая версия Angum не найдена в ${ANGUM_RELEASES_DIR}.${NC}"
        return 1
    fi

    local prev_dir="$ANGUM_RELEASES_DIR/$prev_rel"
    ln -sfn "$prev_dir" "${ANGUM_CURRENT_LINK}.tmp.$$"
    mv -Tf "${ANGUM_CURRENT_LINK}.tmp.$$" "$ANGUM_CURRENT_LINK"
    ln -sfn "${ANGUM_CURRENT_LINK}/angum.sh" "$SHORTCUT_BIN"

    if [ -d "$WORKDIR" ]; then
        [ -f "${prev_dir}/py/vpn_gen.py" ] && cp -f "${prev_dir}/py/vpn_gen.py" "$WORKDIR/vpn_gen.py" && chmod 700 "$WORKDIR/vpn_gen.py"
        [ -f "${prev_dir}/py/decoy_personalize.py" ] && cp -f "${prev_dir}/py/decoy_personalize.py" "$WORKDIR/decoy_personalize.py" && chmod 700 "$WORKDIR/decoy_personalize.py"
    fi

    _restart_bot_after_update
    echo -e " ${GREEN}Откат выполнен: активна версия ${YELLOW}${prev_rel}${GREEN}!${NC}"
    return 0
}
